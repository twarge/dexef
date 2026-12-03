// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import CoreText
import Foundation

enum VectorImportError: LocalizedError {
    case unreadable(String)
    case locked
    case nothingToConvert(String)

    var errorDescription: String? {
        [failureReason, recoverySuggestion].compactMap(\.self).joined(separator: " ")
    }

    /// Why the file did not open. A document that fails to open is announced
    /// in the system's own words, and of the error only this and the
    /// suggestion below are shown with them: the description above is not.
    var failureReason: String? {
        switch self {
        case let .unreadable(kind):
            return "This \(kind) file could not be read."
        case .locked:
            return "This PDF is protected by a password."
        case let .nothingToConvert(kind):
            return "This \(kind) file has no lines, curves or text to convert."
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .unreadable, .locked:
            return nil
        case .nothingToConvert:
            return "A scanned page or a picture is an image, not a drawing."
        }
    }
}

/// Reads the vector content of a PDF: the paths every page strokes or fills,
/// and its text. Images, shadings and clipping are not drawings and are left
/// behind. Pages are laid side by side, left to right, each on its own layer.
enum PDFVectorReader {
    struct Options {
        /// Draws text as the outlines of its glyphs, in the font the page
        /// was set in, wherever that font's shapes can be had. Text in any
        /// other font, and all text with this off, stays text: a string at
        /// a point, for the reader of the DXF to show in a font of its own.
        ///
        /// It is off unless asked for because of what it costs. A glyph is
        /// a few kilobytes of DXF where a whole line of text is a few
        /// dozen bytes, so a lettered drawing grows a little and a page of
        /// prose a thousandfold.
        var outlinesText = false
    }

    /// Millimetres per PDF point.
    static let scale = 25.4 / 72.0
    /// The gap between pages, in millimetres.
    static let pageGap = 20.0

    static func drawing(from data: Data, options: Options = Options()) throws -> VectorDrawing {
        guard let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider) else {
            throw VectorImportError.unreadable("PDF")
        }
        if !document.isUnlocked, !document.unlockWithPassword("") {
            throw VectorImportError.locked
        }
        guard document.numberOfPages > 0, let table = PDFPageWalker.makeOperatorTable() else {
            throw VectorImportError.unreadable("PDF")
        }

        var drawing = VectorDrawing()
        var offset = 0.0
        let pageCount = document.numberOfPages
        for number in 1...pageCount {
            guard let page = document.page(at: number) else { continue }
            let box = page.getBoxRect(.cropBox)
            guard box.width > 0, box.height > 0 else { continue }
            let isSideways = abs(page.rotationAngle % 180) == 90
            let size = isSideways ? CGSize(width: box.height, height: box.width) : box.size

            // The page's own rotation and origin, then points to millimetres,
            // then this page's place in the row.
            let transform = page
                .getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true)
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: offset, y: 0))

            let pageRect = CGRect(x: offset, y: 0, width: size.width * scale, height: size.height * scale)
            let walker = PDFPageWalker(
                transform: transform,
                pageRect: pageRect,
                pageLayer: pageCount > 1 ? "Page \(number)" : nil,
                outlinesText: options.outlinesText
            )
            walker.table = table
            let stream = CGPDFContentStreamCreateWithPage(page)
            let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(walker).toOpaque())
            _ = withExtendedLifetime(walker) { CGPDFScannerScan(scanner) }
            CGPDFScannerRelease(scanner)
            CGPDFContentStreamRelease(stream)

            // A viewer clips to the page; here, what lies wholly off it is
            // dropped and straight lines that run off it are cut at its
            // edge. Left alone they would stretch the drawing and cross the
            // pages beside this one.
            drawing.shapes += walker.shapes.compactMap { $0.clipped(to: pageRect) }
            offset += size.width * scale + pageGap
        }

        drawing.joinTextRuns()
        guard !drawing.isEmpty else {
            throw VectorImportError.nothingToConvert("PDF")
        }
        return drawing
    }
}

/// The graphics state of one page as its content stream is walked. It is used
/// from the one thread that scans the page.
private final class PDFPageWalker {
    struct State {
        var ctm: CGAffineTransform
        var fill: VectorColor? = .black
        var stroke: VectorColor? = .black
        /// How many grey, RGB or CMYK components the colour space takes;
        /// nil for one whose numbers are not a colour by themselves.
        var fillComponents: Int? = 1
        var strokeComponents: Int? = 1
        /// Zero where the page paints with a wholly transparent brush.
        var fillAlpha = 1.0
        var strokeAlpha = 1.0
        var font: PDFFont?
        var fontSize = 0.0
        var characterSpacing = 0.0
        var wordSpacing = 0.0
        var horizontalScale = 1.0
        var leading = 0.0
        var rise = 0.0
        var renderMode = 0
    }

    var state: State
    var stack: [State] = []
    var path = VectorPathBuilder()
    var textMatrix = CGAffineTransform.identity
    var lineMatrix = CGAffineTransform.identity
    /// One entry per open marked-content section: the layer it names, if any.
    var layers: [String?] = []
    var shapes: [VectorShape] = []
    /// The page, where the drawing puts it.
    let pageRect: CGRect
    let pageLayer: String?
    let outlinesText: Bool
    var formDepth = 0
    /// Fonts already read, by the address of their dictionary.
    var fonts: [Int: PDFFont] = [:]
    /// The operator table, for the scanners that walk nested forms.
    var table: CGPDFOperatorTableRef?

    init(transform: CGAffineTransform, pageRect: CGRect, pageLayer: String?, outlinesText: Bool) {
        state = State(ctm: transform)
        self.pageRect = pageRect
        self.pageLayer = pageLayer
        self.outlinesText = outlinesText
    }

    var layer: String {
        pageLayer ?? layers.last(where: { $0 != nil }).flatMap { $0 } ?? "0"
    }

    // MARK: Paths

    func paint(stroke: Bool, fill: Bool, close: Bool) {
        if close {
            path.close(transform: state.ctm)
        }
        let subpaths = path.take()
        // Paint that cannot be seen draws nothing.
        let stroke = stroke && state.strokeAlpha > 0
        let fill = fill && state.fillAlpha > 0
        guard stroke || fill, !subpaths.isEmpty else { return }
        // A rectangle filled from edge to edge of the page is the paper,
        // which many programs lay down before anything else. It is no part
        // of the drawing.
        if fill, !stroke, subpaths.count == 1, let box = subpaths[0].asRectangle,
           box.insetBy(dx: -0.05, dy: -0.05).contains(pageRect) {
            return
        }
        shapes.append(VectorShape(
            layer: layer,
            color: stroke ? state.stroke : state.fill,
            isFilled: fill,
            kind: .path(subpaths)
        ))
    }

    // MARK: Colour

    static func color(_ components: [Double]) -> VectorColor? {
        switch components.count {
        case 1: return VectorColor(gray: components[0])
        case 3: return VectorColor(red: components[0], green: components[1], blue: components[2])
        case 4: return VectorColor(cyan: components[0], magenta: components[1], yellow: components[2], black: components[3])
        default: return nil
        }
    }

    /// How many components a colour space takes where they are grey, RGB or
    /// CMYK values; nil where they are an index, a spot ink's tint or a
    /// pattern.
    static func plainComponents(colorSpace name: String, scanner: CGPDFScannerRef) -> Int? {
        switch name {
        case "DeviceGray", "CalGray", "G": return 1
        case "DeviceRGB", "CalRGB", "RGB": return 3
        case "DeviceCMYK", "CMYK": return 4
        default: break
        }
        guard let object = CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner), "ColorSpace", name) else {
            return nil
        }
        var array: CGPDFArrayRef?
        if CGPDFObjectGetValue(object, .array, &array), let array {
            var family: UnsafePointer<CChar>?
            guard CGPDFArrayGetName(array, 0, &family), let family else { return nil }
            switch String(cString: family) {
            case "CalGray":
                return 1
            case "CalRGB":
                return 3
            case "ICCBased":
                // The profile says how many numbers it takes.
                var stream: CGPDFStreamRef?
                var count: CGPDFInteger = 0
                guard CGPDFArrayGetStream(array, 1, &stream), let stream,
                      let profile = CGPDFStreamGetDictionary(stream),
                      CGPDFDictionaryGetInteger(profile, "N", &count), [1, 3, 4].contains(count) else { return nil }
                return count
            default:
                return nil
            }
        }
        var direct: UnsafePointer<CChar>?
        if CGPDFObjectGetValue(object, .name, &direct), let direct {
            switch String(cString: direct) {
            case "DeviceGray": return 1
            case "DeviceRGB": return 3
            case "DeviceCMYK": return 4
            default: return nil
            }
        }
        return nil
    }

    /// Takes on what a named graphics state sets, as far as it matters
    /// here: whether paint can be seen at all.
    func apply(graphicsState name: String, scanner: CGPDFScannerRef) {
        guard let object = CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner), "ExtGState", name) else {
            return
        }
        var dictionary: CGPDFDictionaryRef?
        guard CGPDFObjectGetValue(object, .dictionary, &dictionary), let dictionary else { return }
        var alpha: CGPDFReal = 1
        if CGPDFDictionaryGetNumber(dictionary, "ca", &alpha) {
            state.fillAlpha = Double(alpha)
        }
        if CGPDFDictionaryGetNumber(dictionary, "CA", &alpha) {
            state.strokeAlpha = Double(alpha)
        }
    }

    // MARK: Text

    func show(_ pieces: [PDFTextPiece]) {
        guard let font = state.font else { return }
        var string = ""
        var advance = 0.0
        let size = state.fontSize
        // Each glyph, and how far along the run it starts.
        var placed: [(glyph: PDFFont.Glyph, offset: Double)] = []
        for piece in pieces {
            switch piece {
            case let .adjustment(amount):
                advance -= amount / 1000 * size * state.horizontalScale
                // A gap this wide is a space the producer left out.
                if amount < -200, !string.isEmpty, !string.hasSuffix(" ") {
                    string += " "
                }
            case let .bytes(bytes):
                for glyph in font.glyphs(in: bytes) {
                    placed.append((glyph, advance))
                    string += glyph.text
                    var width = glyph.width / 1000 * size + state.characterSpacing
                    if glyph.isSingleByteSpace {
                        width += state.wordSpacing
                    }
                    advance += width * state.horizontalScale
                }
            }
        }

        // Whatever is or is not drawn, the pen moves on by the whole run.
        let matrix = textMatrix.concatenating(state.ctm)
        defer { textMatrix = CGAffineTransform(translationX: advance, y: 0).concatenating(textMatrix) }

        // Modes 3 and 7 draw nothing: the hidden text layer of a scan.
        guard state.renderMode != 3, state.renderMode != 7 else { return }
        if outlinesText, let outlines = font.outlines, drawOutlines(of: placed, from: outlines, matrix: matrix) {
            return
        }
        guard !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let along = hypot(matrix.a, matrix.b)
        let up = hypot(matrix.c, matrix.d)
        let height = abs(size) * up * 0.7
        guard along > 0, height.isFinite, height > 1e-4 else { return }

        // Leading spaces move the anchor instead of being lost with the trim.
        var shift = 0.0
        let leadingSpaces = string.prefix(while: { $0 == " " }).count
        if leadingSpaces > 0, let space = font.spaceWidth {
            shift = Double(leadingSpaces) * (space / 1000 * size + state.characterSpacing + state.wordSpacing) * state.horizontalScale
            string = String(string.dropFirst(leadingSpaces))
        }
        append(
            string: string,
            origin: CGPoint(x: shift, y: state.rise).applying(matrix),
            height: height,
            matrix: matrix,
            advance: (advance - shift) * along
        )
    }

    /// Draws a run of text as the shapes of its glyphs. False, with
    /// nothing drawn, where the font lacks the shape of one of them: a run
    /// is better whole as text than with letters missing.
    private func drawOutlines(
        of glyphs: [(glyph: PDFFont.Glyph, offset: Double)],
        from outlines: PDFGlyphOutlines,
        matrix: CGAffineTransform
    ) -> Bool {
        var paths: [(path: CGPath, offset: Double)] = []
        for (glyph, offset) in glyphs {
            switch outlines.outline(for: glyph.code) {
            case let .path(path):
                paths.append((path, offset))
            case .blank:
                break
            case .missing:
                // A subset often leaves out the space, which has no shape.
                guard glyph.text.allSatisfy(\.isWhitespace) else { return false }
            }
        }

        // Modes 1 and 5 only stroke the glyphs; the rest fill them.
        let isStroked = state.renderMode == 1 || state.renderMode == 5
        guard (isStroked ? state.strokeAlpha : state.fillAlpha) > 0 else { return true }
        for (path, offset) in paths {
            // An em is the font size tall, and as wide but for the
            // horizontal scale; the glyph sits at its place along the run,
            // lifted by the rise.
            let transform = CGAffineTransform(
                a: state.fontSize * state.horizontalScale, b: 0,
                c: 0, d: state.fontSize,
                tx: offset, ty: state.rise
            ).concatenating(matrix)
            var builder = VectorPathBuilder()
            builder.addContours(of: path, transform: transform)
            let subpaths = builder.take()
            guard !subpaths.isEmpty else { continue }
            shapes.append(VectorShape(
                layer: layer,
                color: isStroked ? state.stroke : state.fill,
                isFilled: !isStroked,
                kind: .path(subpaths)
            ))
        }
        return true
    }

    private func append(string: String, origin: CGPoint, height: Double, matrix: CGAffineTransform, advance: Double) {
        shapes.append(VectorShape(
            layer: layer,
            color: state.fill,
            isFilled: false,
            kind: .text(VectorText(
                string: string,
                origin: origin,
                height: height,
                rotation: atan2(matrix.b, matrix.a) * 180 / .pi,
                anchor: .start,
                advance: advance
            ))
        ))
    }

    func nextLine() {
        lineMatrix = CGAffineTransform(translationX: 0, y: -state.leading).concatenating(lineMatrix)
        textMatrix = lineMatrix
    }

    func font(named name: String, scanner: CGPDFScannerRef) -> PDFFont? {
        guard let object = CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner), "Font", name) else {
            return nil
        }
        var dictionary: CGPDFDictionaryRef?
        guard CGPDFObjectGetValue(object, .dictionary, &dictionary), let dictionary else { return nil }
        let key = unsafeBitCast(dictionary, to: Int.self)
        if let font = fonts[key] {
            return font
        }
        let font = PDFFont(dictionary)
        fonts[key] = font
        return font
    }

    // MARK: Forms and layers

    func drawForm(named name: String, scanner: CGPDFScannerRef, table: CGPDFOperatorTableRef) {
        let parent = CGPDFScannerGetContentStream(scanner)
        guard formDepth < 16, let object = CGPDFContentStreamGetResource(parent, "XObject", name) else { return }
        var stream: CGPDFStreamRef?
        guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
              let dictionary = CGPDFStreamGetDictionary(stream) else { return }
        var subtype: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, "Subtype", &subtype), let subtype,
              String(cString: subtype) == "Form" else { return }

        var matrix = CGAffineTransform.identity
        var array: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(dictionary, "Matrix", &array), let array, CGPDFArrayGetCount(array) == 6 {
            var values = [CGPDFReal](repeating: 0, count: 6)
            for index in 0..<6 {
                CGPDFArrayGetNumber(array, index, &values[index])
            }
            matrix = CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
        }

        // A form draws inside its own saved state and its own text object.
        let savedState = state
        let savedStack = stack
        let savedText = (textMatrix, lineMatrix)
        let savedLayers = layers
        state.ctm = matrix.concatenating(state.ctm)
        _ = path.take()
        formDepth += 1

        // A form without resources of its own draws with its parent's, which
        // the parent stream supplies.
        var resources: CGPDFDictionaryRef?
        CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources)
        let content = CGPDFContentStreamCreateWithStream(stream, resources ?? dictionary, parent)
        let inner = CGPDFScannerCreate(content, table, Unmanaged.passUnretained(self).toOpaque())
        CGPDFScannerScan(inner)
        CGPDFScannerRelease(inner)
        CGPDFContentStreamRelease(content)

        formDepth -= 1
        _ = path.take()
        state = savedState
        stack = savedStack
        (textMatrix, lineMatrix) = savedText
        layers = savedLayers
    }

    /// The name of the optional-content group a marked-content section
    /// belongs to: what the producing program called a layer.
    static func layerName(tag: String?, property: String?, scanner: CGPDFScannerRef) -> String? {
        guard tag == "OC", let property,
              let object = CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner), "Properties", property) else {
            return nil
        }
        var dictionary: CGPDFDictionaryRef?
        var name: CGPDFStringRef?
        guard CGPDFObjectGetValue(object, .dictionary, &dictionary), let dictionary,
              CGPDFDictionaryGetString(dictionary, "Name", &name), let name,
              let text = CGPDFStringCopyTextString(name) else { return nil }
        let string = (text as String).trimmingCharacters(in: .whitespacesAndNewlines)
        return string.isEmpty ? nil : string
    }
}

enum PDFTextPiece {
    case bytes([UInt8])
    case adjustment(Double)
}

// MARK: - Operators

private extension PDFPageWalker {
    static func walker(_ info: UnsafeMutableRawPointer?) -> PDFPageWalker? {
        guard let info else { return nil }
        return Unmanaged<PDFPageWalker>.fromOpaque(info).takeUnretainedValue()
    }

    /// The last `count` numeric operands, in the order they were written.
    static func numbers(_ scanner: CGPDFScannerRef, _ count: Int) -> [Double]? {
        var values = [Double](repeating: 0, count: count)
        for index in stride(from: count - 1, through: 0, by: -1) {
            var value: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &value) else { return nil }
            values[index] = Double(value)
        }
        return values
    }

    static func name(_ scanner: CGPDFScannerRef) -> String? {
        var pointer: UnsafePointer<CChar>?
        guard CGPDFScannerPopName(scanner, &pointer), let pointer else { return nil }
        return String(cString: pointer)
    }

    static func bytes(_ string: CGPDFStringRef) -> [UInt8] {
        guard let pointer = CGPDFStringGetBytePtr(string) else { return [] }
        return Array(UnsafeBufferPointer(start: pointer, count: CGPDFStringGetLength(string)))
    }

    static func string(_ scanner: CGPDFScannerRef) -> [UInt8]? {
        var string: CGPDFStringRef?
        guard CGPDFScannerPopString(scanner, &string), let string else { return nil }
        return bytes(string)
    }

    static func point(_ values: [Double], _ index: Int) -> CGPoint {
        CGPoint(x: values[index], y: values[index + 1])
    }

    static func makeOperatorTable() -> CGPDFOperatorTableRef? {
        guard let table = CGPDFOperatorTableCreate() else { return nil }
        // A C callback captures nothing, so each names the type it calls on.

        // Graphics state
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            guard let w = PDFPageWalker.walker(info) else { return }
            w.stack.append(w.state)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            guard let w = PDFPageWalker.walker(info), let state = w.stack.popLast() else { return }
            w.state = state
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 6) else { return }
            w.state.ctm = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5]).concatenating(w.state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "gs") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let name = PDFPageWalker.name(scanner) else { return }
            w.apply(graphicsState: name, scanner: scanner)
        }

        // Path construction
        CGPDFOperatorTableSetCallback(table, "m") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 2) else { return }
            w.path.move(to: PDFPageWalker.point(n, 0), transform: w.state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "l") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 2) else { return }
            w.path.line(to: PDFPageWalker.point(n, 0), transform: w.state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "c") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 6) else { return }
            w.path.cubic(to: PDFPageWalker.point(n, 4), control1: PDFPageWalker.point(n, 0), control2: PDFPageWalker.point(n, 2), transform: w.state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "v") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 4) else { return }
            w.path.cubic(to: PDFPageWalker.point(n, 2), control1: w.path.point, control2: PDFPageWalker.point(n, 0), transform: w.state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "y") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 4) else { return }
            w.path.cubic(to: PDFPageWalker.point(n, 2), control1: PDFPageWalker.point(n, 0), control2: PDFPageWalker.point(n, 2), transform: w.state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "h") { _, info in
            guard let w = PDFPageWalker.walker(info) else { return }
            w.path.close(transform: w.state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "re") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 4) else { return }
            w.path.rectangle(CGRect(x: n[0], y: n[1], width: n[2], height: n[3]), transform: w.state.ctm)
        }

        // Path painting. A path ended with `n` was only a clip.
        CGPDFOperatorTableSetCallback(table, "S") { _, info in PDFPageWalker.walker(info)?.paint(stroke: true, fill: false, close: false) }
        CGPDFOperatorTableSetCallback(table, "s") { _, info in PDFPageWalker.walker(info)?.paint(stroke: true, fill: false, close: true) }
        CGPDFOperatorTableSetCallback(table, "f") { _, info in PDFPageWalker.walker(info)?.paint(stroke: false, fill: true, close: false) }
        CGPDFOperatorTableSetCallback(table, "F") { _, info in PDFPageWalker.walker(info)?.paint(stroke: false, fill: true, close: false) }
        CGPDFOperatorTableSetCallback(table, "f*") { _, info in PDFPageWalker.walker(info)?.paint(stroke: false, fill: true, close: false) }
        CGPDFOperatorTableSetCallback(table, "B") { _, info in PDFPageWalker.walker(info)?.paint(stroke: true, fill: true, close: false) }
        CGPDFOperatorTableSetCallback(table, "B*") { _, info in PDFPageWalker.walker(info)?.paint(stroke: true, fill: true, close: false) }
        CGPDFOperatorTableSetCallback(table, "b") { _, info in PDFPageWalker.walker(info)?.paint(stroke: true, fill: true, close: true) }
        CGPDFOperatorTableSetCallback(table, "b*") { _, info in PDFPageWalker.walker(info)?.paint(stroke: true, fill: true, close: true) }
        CGPDFOperatorTableSetCallback(table, "n") { _, info in PDFPageWalker.walker(info)?.paint(stroke: false, fill: false, close: false) }

        // Colour
        CGPDFOperatorTableSetCallback(table, "g") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 1) else { return }
            w.state.fill = PDFPageWalker.color(n)
            w.state.fillComponents = 1
        }
        CGPDFOperatorTableSetCallback(table, "G") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 1) else { return }
            w.state.stroke = PDFPageWalker.color(n)
            w.state.strokeComponents = 1
        }
        CGPDFOperatorTableSetCallback(table, "rg") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 3) else { return }
            w.state.fill = PDFPageWalker.color(n)
            w.state.fillComponents = 3
        }
        CGPDFOperatorTableSetCallback(table, "RG") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 3) else { return }
            w.state.stroke = PDFPageWalker.color(n)
            w.state.strokeComponents = 3
        }
        CGPDFOperatorTableSetCallback(table, "k") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 4) else { return }
            w.state.fill = PDFPageWalker.color(n)
            w.state.fillComponents = 4
        }
        CGPDFOperatorTableSetCallback(table, "K") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 4) else { return }
            w.state.stroke = PDFPageWalker.color(n)
            w.state.strokeComponents = 4
        }
        CGPDFOperatorTableSetCallback(table, "cs") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let space = PDFPageWalker.name(scanner) else { return }
            w.state.fillComponents = PDFPageWalker.plainComponents(colorSpace: space, scanner: scanner)
            w.state.fill = .black
        }
        CGPDFOperatorTableSetCallback(table, "CS") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let space = PDFPageWalker.name(scanner) else { return }
            w.state.strokeComponents = PDFPageWalker.plainComponents(colorSpace: space, scanner: scanner)
            w.state.stroke = .black
        }
        // These take as many numbers as the colour space has components.
        // Asking the scanner for an operand of the wrong kind, or for one
        // more than there are, costs the operands there were, so the count
        // has to be known beforehand.
        for op in ["sc", "scn"] {
            CGPDFOperatorTableSetCallback(table, op) { scanner, info in
                guard let w = PDFPageWalker.walker(info) else { return }
                w.state.fill = w.state.fillComponents
                    .flatMap { PDFPageWalker.numbers(scanner, $0) }
                    .flatMap(PDFPageWalker.color) ?? .black
            }
        }
        for op in ["SC", "SCN"] {
            CGPDFOperatorTableSetCallback(table, op) { scanner, info in
                guard let w = PDFPageWalker.walker(info) else { return }
                w.state.stroke = w.state.strokeComponents
                    .flatMap { PDFPageWalker.numbers(scanner, $0) }
                    .flatMap(PDFPageWalker.color) ?? .black
            }
        }

        // Text
        CGPDFOperatorTableSetCallback(table, "BT") { _, info in
            guard let w = PDFPageWalker.walker(info) else { return }
            w.textMatrix = .identity
            w.lineMatrix = .identity
        }
        CGPDFOperatorTableSetCallback(table, "Tf") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let size = PDFPageWalker.numbers(scanner, 1), let font = PDFPageWalker.name(scanner) else { return }
            w.state.fontSize = size[0]
            w.state.font = w.font(named: font, scanner: scanner)
        }
        CGPDFOperatorTableSetCallback(table, "Tc") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 1) else { return }
            w.state.characterSpacing = n[0]
        }
        CGPDFOperatorTableSetCallback(table, "Tw") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 1) else { return }
            w.state.wordSpacing = n[0]
        }
        CGPDFOperatorTableSetCallback(table, "Tz") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 1) else { return }
            w.state.horizontalScale = n[0] / 100
        }
        CGPDFOperatorTableSetCallback(table, "TL") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 1) else { return }
            w.state.leading = n[0]
        }
        CGPDFOperatorTableSetCallback(table, "Ts") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 1) else { return }
            w.state.rise = n[0]
        }
        CGPDFOperatorTableSetCallback(table, "Tr") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 1) else { return }
            w.state.renderMode = Int(n[0])
        }
        CGPDFOperatorTableSetCallback(table, "Td") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 2) else { return }
            w.lineMatrix = CGAffineTransform(translationX: n[0], y: n[1]).concatenating(w.lineMatrix)
            w.textMatrix = w.lineMatrix
        }
        CGPDFOperatorTableSetCallback(table, "TD") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 2) else { return }
            w.state.leading = -n[1]
            w.lineMatrix = CGAffineTransform(translationX: n[0], y: n[1]).concatenating(w.lineMatrix)
            w.textMatrix = w.lineMatrix
        }
        CGPDFOperatorTableSetCallback(table, "Tm") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let n = PDFPageWalker.numbers(scanner, 6) else { return }
            w.lineMatrix = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5])
            w.textMatrix = w.lineMatrix
        }
        CGPDFOperatorTableSetCallback(table, "T*") { _, info in PDFPageWalker.walker(info)?.nextLine() }
        CGPDFOperatorTableSetCallback(table, "Tj") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let text = PDFPageWalker.string(scanner) else { return }
            w.show([.bytes(text)])
        }
        CGPDFOperatorTableSetCallback(table, "'") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let text = PDFPageWalker.string(scanner) else { return }
            w.nextLine()
            w.show([.bytes(text)])
        }
        CGPDFOperatorTableSetCallback(table, "\"") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let text = PDFPageWalker.string(scanner), let n = PDFPageWalker.numbers(scanner, 2) else { return }
            w.state.wordSpacing = n[0]
            w.state.characterSpacing = n[1]
            w.nextLine()
            w.show([.bytes(text)])
        }
        CGPDFOperatorTableSetCallback(table, "TJ") { scanner, info in
            var array: CGPDFArrayRef?
            guard let w = PDFPageWalker.walker(info), CGPDFScannerPopArray(scanner, &array), let array else { return }
            var pieces: [PDFTextPiece] = []
            for index in 0..<CGPDFArrayGetCount(array) {
                var text: CGPDFStringRef?
                var number: CGPDFReal = 0
                if CGPDFArrayGetString(array, index, &text), let text {
                    pieces.append(.bytes(PDFPageWalker.bytes(text)))
                } else if CGPDFArrayGetNumber(array, index, &number) {
                    pieces.append(.adjustment(Double(number)))
                }
            }
            w.show(pieces)
        }

        // Forms and layers
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            guard let w = PDFPageWalker.walker(info), let form = PDFPageWalker.name(scanner), let table = w.table else { return }
            w.drawForm(named: form, scanner: scanner, table: table)
        }
        CGPDFOperatorTableSetCallback(table, "BMC") { scanner, info in
            guard let w = PDFPageWalker.walker(info) else { return }
            _ = PDFPageWalker.name(scanner)
            w.layers.append(nil)
        }
        CGPDFOperatorTableSetCallback(table, "BDC") { scanner, info in
            guard let w = PDFPageWalker.walker(info) else { return }
            // The properties are a name in the resources or a dictionary
            // written in place; only a named one can be a layer. Whichever
            // it is comes off the stack as it is: asking for a name where
            // there is a dictionary would lose it and the tag below it.
            var object: CGPDFObjectRef?
            var pointer: UnsafePointer<CChar>?
            var property: String?
            if CGPDFScannerPopObject(scanner, &object), let object,
               CGPDFObjectGetValue(object, .name, &pointer), let pointer {
                property = String(cString: pointer)
            }
            w.layers.append(PDFPageWalker.layerName(tag: PDFPageWalker.name(scanner), property: property, scanner: scanner))
        }
        CGPDFOperatorTableSetCallback(table, "EMC") { _, info in
            guard let w = PDFPageWalker.walker(info), !w.layers.isEmpty else { return }
            w.layers.removeLast()
        }

        return table
    }
}

// MARK: - Fonts

/// What is needed of a font to read its text: which characters its codes
/// stand for, and how far each moves the pen.
final class PDFFont {
    struct Glyph {
        var code: Int
        var text: String
        var width: Double
        var isSingleByteSpace: Bool
    }

    /// The shapes of the font's glyphs, where they can be had. They are
    /// only looked for when text is first drawn as outlines.
    private(set) lazy var outlines = PDFGlyphOutlines(font: dictionary)

    private let dictionary: CGPDFDictionaryRef
    private let isComposite: Bool
    private var unicode: [Int: String] = [:]
    private var widths: [Int: Double] = [:]
    private var defaultWidth = 500.0

    init(_ dictionary: CGPDFDictionaryRef) {
        self.dictionary = dictionary
        var subtype: UnsafePointer<CChar>?
        CGPDFDictionaryGetName(dictionary, "Subtype", &subtype)
        isComposite = subtype.map { String(cString: $0) } == "Type0"

        var stream: CGPDFStreamRef?
        if CGPDFDictionaryGetStream(dictionary, "ToUnicode", &stream), let stream {
            var format = CGPDFDataFormat.raw
            if let data = CGPDFStreamCopyData(stream, &format) {
                unicode = PDFFont.unicodeMap(from: data as Data)
            }
        }

        if isComposite {
            readCompositeWidths(dictionary)
        } else {
            readSimpleWidths(dictionary)
        }
    }

    /// The width of a space, where the font has one.
    var spaceWidth: Double? {
        isComposite ? nil : widths[32] ?? defaultWidth
    }

    func glyphs(in bytes: [UInt8]) -> [Glyph] {
        var glyphs: [Glyph] = []
        if isComposite {
            var index = 0
            while index < bytes.count {
                let code = index + 1 < bytes.count ? Int(bytes[index]) << 8 | Int(bytes[index + 1]) : Int(bytes[index])
                glyphs.append(Glyph(code: code, text: unicode[code] ?? "", width: widths[code] ?? defaultWidth, isSingleByteSpace: false))
                index += 2
            }
        } else {
            for byte in bytes {
                let code = Int(byte)
                let text = unicode[code] ?? PDFFont.windowsLatin(byte)
                glyphs.append(Glyph(code: code, text: text, width: widths[code] ?? defaultWidth, isSingleByteSpace: code == 32))
            }
        }
        return glyphs
    }

    /// The reading most simple fonts without a character map intend.
    private static func windowsLatin(_ byte: UInt8) -> String {
        guard byte >= 0x20 else { return "" }
        return String(bytes: [byte], encoding: .windowsCP1252) ?? ""
    }

    private func readSimpleWidths(_ dictionary: CGPDFDictionaryRef) {
        var descriptor: CGPDFDictionaryRef?
        var missing: CGPDFReal = 0
        if CGPDFDictionaryGetDictionary(dictionary, "FontDescriptor", &descriptor), let descriptor,
           CGPDFDictionaryGetNumber(descriptor, "MissingWidth", &missing), missing > 0 {
            defaultWidth = Double(missing)
        }

        var first: CGPDFInteger = 0
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetInteger(dictionary, "FirstChar", &first),
              CGPDFDictionaryGetArray(dictionary, "Widths", &array), let array else {
            readStandardWidths(dictionary)
            return
        }
        for index in 0..<CGPDFArrayGetCount(array) {
            var width: CGPDFReal = 0
            if CGPDFArrayGetNumber(array, index, &width) {
                widths[first + index] = Double(width)
            }
        }
    }

    /// The fourteen standard fonts (Times, Helvetica, Courier and theirs)
    /// may be used without stating their widths, which every reader is
    /// expected to know. The system's font of that name supplies them.
    private func readStandardWidths(_ dictionary: CGPDFDictionaryRef) {
        var pointer: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, "BaseFont", &pointer), let pointer else { return }
        var name = String(cString: pointer)
        if let plus = name.firstIndex(of: "+") {
            name = String(name[name.index(after: plus)...])
        }
        let font = CTFontCreateWithName(name as CFString, 1000, nil)
        for code in 32...255 {
            let characters = Array(PDFFont.windowsLatin(UInt8(code)).utf16)
            guard characters.count == 1 else { continue }
            var glyph = CGGlyph(0)
            guard CTFontGetGlyphsForCharacters(font, characters, &glyph, 1), glyph != 0 else { continue }
            let advance = CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, nil, 1)
            if advance > 0 {
                widths[code] = advance
            }
        }
    }

    private func readCompositeWidths(_ dictionary: CGPDFDictionaryRef) {
        defaultWidth = 1000
        var descendants: CGPDFArrayRef?
        var descendant: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetArray(dictionary, "DescendantFonts", &descendants), let descendants,
              CGPDFArrayGetDictionary(descendants, 0, &descendant), let descendant else { return }
        var width: CGPDFReal = 0
        if CGPDFDictionaryGetNumber(descendant, "DW", &width) {
            defaultWidth = Double(width)
        }

        // `c [w1 w2 …]` gives consecutive codes their widths; `c1 c2 w` gives
        // a run of codes one width.
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(descendant, "W", &array), let array else { return }
        let count = CGPDFArrayGetCount(array)
        var index = 0
        while index + 1 < count {
            var first: CGPDFInteger = 0
            guard CGPDFArrayGetInteger(array, index, &first) else { break }
            var list: CGPDFArrayRef?
            var last: CGPDFInteger = 0
            if CGPDFArrayGetArray(array, index + 1, &list), let list {
                for offset in 0..<CGPDFArrayGetCount(list) where CGPDFArrayGetNumber(list, offset, &width) {
                    widths[first + offset] = Double(width)
                }
                index += 2
            } else if index + 2 < count, CGPDFArrayGetInteger(array, index + 1, &last),
                      CGPDFArrayGetNumber(array, index + 2, &width), last >= first, last - first < 70_000 {
                for code in first...last {
                    widths[code] = Double(width)
                }
                index += 3
            } else {
                break
            }
        }
    }

    /// Reads the `bfchar` and `bfrange` tables of a ToUnicode character map.
    static func unicodeMap(from data: Data) -> [Int: String] {
        guard let source = String(data: data, encoding: .isoLatin1) else { return [:] }

        enum Token {
            case hex(String)
            case open
            case close
            case word(String)
        }
        var tokens: [Token] = []
        var index = source.startIndex
        while index < source.endIndex {
            let character = source[index]
            if character == "<" {
                let end = source[index...].firstIndex(of: ">") ?? source.endIndex
                tokens.append(.hex(String(source[source.index(after: index)..<end]).filter(\.isHexDigit)))
                index = end < source.endIndex ? source.index(after: end) : end
            } else if character == "[" {
                tokens.append(.open)
                index = source.index(after: index)
            } else if character == "]" {
                tokens.append(.close)
                index = source.index(after: index)
            } else if character.isLetter {
                var end = index
                while end < source.endIndex, source[end].isLetter || source[end].isNumber {
                    end = source.index(after: end)
                }
                tokens.append(.word(String(source[index..<end])))
                index = end
            } else {
                index = source.index(after: index)
            }
        }

        func string(_ hex: String, adding offset: Int = 0) -> String? {
            var units: [UInt16] = []
            var position = hex.startIndex
            while position < hex.endIndex {
                let end = hex.index(position, offsetBy: 4, limitedBy: hex.endIndex) ?? hex.endIndex
                guard let unit = UInt16(hex[position..<end], radix: 16) else { return nil }
                units.append(unit)
                position = end
            }
            guard !units.isEmpty else { return nil }
            units[units.count - 1] = units[units.count - 1] &+ UInt16(truncatingIfNeeded: offset)
            return String(decoding: units, as: UTF16.self)
        }

        var map: [Int: String] = [:]
        var cursor = 0
        while cursor < tokens.count {
            guard case let .word(word) = tokens[cursor] else {
                cursor += 1
                continue
            }
            cursor += 1
            if word == "beginbfchar" {
                while cursor + 1 < tokens.count,
                      case let .hex(code) = tokens[cursor],
                      case let .hex(value) = tokens[cursor + 1] {
                    if let code = Int(code, radix: 16), let text = string(value) {
                        map[code] = text
                    }
                    cursor += 2
                }
            } else if word == "beginbfrange" {
                while cursor + 2 < tokens.count,
                      case let .hex(lowText) = tokens[cursor],
                      case let .hex(highText) = tokens[cursor + 1] {
                    let low = Int(lowText, radix: 16) ?? 0
                    let high = Int(highText, radix: 16) ?? -1
                    cursor += 2
                    if case let .hex(value) = tokens[cursor] {
                        if high >= low, high - low < 70_000 {
                            for code in low...high {
                                map[code] = string(value, adding: code - low)
                            }
                        }
                        cursor += 1
                    } else if case .open = tokens[cursor] {
                        cursor += 1
                        var code = low
                        while cursor < tokens.count {
                            if case let .hex(value) = tokens[cursor] {
                                map[code] = string(value)
                                code += 1
                                cursor += 1
                            } else {
                                break
                            }
                        }
                        if cursor < tokens.count, case .close = tokens[cursor] {
                            cursor += 1
                        }
                    } else {
                        break
                    }
                }
            }
        }
        return map
    }
}
