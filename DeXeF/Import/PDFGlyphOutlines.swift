// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import CoreText
import Foundation

/// The shapes of a PDF font's glyphs. A DXF cannot carry a font, and whoever
/// opens one rarely has the font a page was set in, so text that is to look
/// as the page shows it is drawn as outlines. The shapes come from the font
/// program the PDF embeds or, for a font it only names, from the system's
/// font of that name.
///
/// Core Graphics reads the outlines of every kind of program a PDF embeds.
/// What is left to do here is what a PDF reader does on top of that: find
/// the glyph a character code selects.
final class PDFGlyphOutlines {
    enum Outline {
        /// The font has no glyph for the code.
        case missing
        /// The glyph draws nothing, as a space does.
        case blank
        /// The glyph's contours, in units of the font size: one em is 1.
        case path(CGPath)
    }

    private enum Mapping {
        /// A composite font whose character identifiers are glyph numbers.
        case identity
        /// A composite font's glyph for each character identifier.
        case table([Int: CGGlyph])
        /// A font of single-byte codes, each named by an encoding.
        case simple(SimpleEncoding)
    }

    private struct SimpleEncoding {
        /// The names the PDF gives single codes, over any other encoding.
        var differences: [Int: String] = [:]
        /// The standard encoding the PDF names for the rest.
        var base: String?
        /// The font program's own encoding, as glyphs or as their names.
        var ownGlyphs: [Int: CGGlyph] = [:]
        var ownNames: [Int: String] = [:]
        var isTrueType = false
        var characterMaps = TrueTypeCharacterMaps()
    }

    private let font: CTFont
    private let graphicsFont: CGFont
    private let unitsPerEm: Double
    private let mapping: Mapping
    private var outlines: [Int: Outline] = [:]

    /// Nil where the font's shapes cannot be had: a Type 3 font, whose
    /// glyphs are little drawings of their own; a composite font read
    /// through a character map other than the identity; a font that is
    /// neither embedded nor installed.
    init?(font dictionary: CGPDFDictionaryRef) {
        let subtype = PDFValue.name(dictionary, "Subtype")
        guard subtype != "Type3" else { return nil }

        var fontDictionary = dictionary
        let isComposite = subtype == "Type0"
        if isComposite {
            var descendants: CGPDFArrayRef?
            var descendant: CGPDFDictionaryRef?
            guard let encoding = PDFValue.name(dictionary, "Encoding"), encoding.hasPrefix("Identity-"),
                  CGPDFDictionaryGetArray(dictionary, "DescendantFonts", &descendants), let descendants,
                  CGPDFArrayGetDictionary(descendants, 0, &descendant), let descendant else { return nil }
            fontDictionary = descendant
        }

        var descriptor: CGPDFDictionaryRef?
        CGPDFDictionaryGetDictionary(fontDictionary, "FontDescriptor", &descriptor)
        var program: Data?
        var programKey = ""
        if let descriptor {
            for key in ["FontFile", "FontFile2", "FontFile3"] {
                if let data = PDFValue.streamData(descriptor, key) {
                    program = data
                    programKey = key
                    break
                }
            }
        }

        if let program, let provider = CGDataProvider(data: program as CFData), let embedded = CGFont(provider) {
            graphicsFont = embedded
        } else {
            program = nil
            var flags: CGPDFInteger = 0
            if let descriptor {
                CGPDFDictionaryGetInteger(descriptor, "Flags", &flags)
            }
            // A symbolic font's codes mean what its own program says, which
            // a font that only shares its name need not agree with.
            guard !isComposite, flags & 4 == 0,
                  let name = PDFValue.name(fontDictionary, "BaseFont"),
                  let system = Self.systemFont(named: name) else { return nil }
            graphicsFont = system
        }
        unitsPerEm = Double(max(graphicsFont.unitsPerEm, 1))
        font = CTFontCreateWithGraphicsFont(graphicsFont, CGFloat(unitsPerEm), nil, nil)

        let isTrueType = graphicsFont.table(for: Self.tag("glyf")) != nil
        // A CFF program comes bare, where it starts with its version, or
        // as a table of an OpenType one.
        let compactData = program.flatMap { $0.first == 1 ? $0 : nil } ?? graphicsFont.table(for: Self.tag("CFF ")) as Data?
        if isComposite {
            // A TrueType program may come with a table from character
            // identifier to glyph; a CID-keyed CFF program has its own.
            if let map = PDFValue.streamData(fontDictionary, "CIDToGIDMap") {
                var table: [Int: CGGlyph] = [:]
                let bytes = [UInt8](map)
                for identifier in 0..<bytes.count / 2 {
                    let glyph = UInt16(bytes[identifier * 2]) << 8 | UInt16(bytes[identifier * 2 + 1])
                    if glyph != 0 {
                        table[identifier] = glyph
                    }
                }
                mapping = .table(table)
            } else if let compactData {
                // Guessing at glyphs would draw the wrong letters.
                guard let compact = CFFProgram(compactData) else { return nil }
                mapping = compact.isCIDKeyed ? .table(compact.glyphForCID) : .identity
            } else {
                mapping = .identity
            }
            return
        }

        var encoding = SimpleEncoding()
        encoding.isTrueType = isTrueType
        var object: CGPDFObjectRef?
        if CGPDFDictionaryGetObject(fontDictionary, "Encoding", &object), let object {
            var name: UnsafePointer<CChar>?
            var details: CGPDFDictionaryRef?
            if CGPDFObjectGetValue(object, .name, &name), let name {
                encoding.base = String(cString: name)
            } else if CGPDFObjectGetValue(object, .dictionary, &details), let details {
                encoding.base = PDFValue.name(details, "BaseEncoding")
                var array: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(details, "Differences", &array), let array {
                    // `65 /A /B` names code 65 and the one after it.
                    var code = 0
                    for index in 0..<CGPDFArrayGetCount(array) {
                        var number: CGPDFInteger = 0
                        if CGPDFArrayGetName(array, index, &name), let name {
                            encoding.differences[code] = String(cString: name)
                            code += 1
                        } else if CGPDFArrayGetInteger(array, index, &number) {
                            code = number
                        }
                    }
                }
            }
        }
        if let program {
            if isTrueType, let table = graphicsFont.table(for: Self.tag("cmap")) {
                encoding.characterMaps = TrueTypeCharacterMaps(table as Data)
            } else if programKey == "FontFile" {
                encoding.ownNames = Type1Program.encoding(program)
            } else if let compactData, let compact = CFFProgram(compactData) {
                encoding.ownGlyphs = compact.glyphForCode
            }
        }
        mapping = .simple(encoding)
    }

    /// The shape a character code draws.
    func outline(for code: Int) -> Outline {
        if let known = outlines[code] {
            return known
        }
        var outline = Outline.missing
        // Glyph 0 is the box a font shows for a character it lacks.
        if let glyph = glyph(for: code), glyph != 0, Int(glyph) < graphicsFont.numberOfGlyphs {
            var scale = CGAffineTransform(scaleX: 1 / unitsPerEm, y: 1 / unitsPerEm)
            if let path = CTFontCreatePathForGlyph(font, glyph, &scale), !path.isEmpty {
                outline = .path(path)
            } else {
                outline = .blank
            }
        }
        outlines[code] = outline
        return outline
    }

    // MARK: Codes to glyphs

    private func glyph(for code: Int) -> CGGlyph? {
        switch mapping {
        case .identity:
            return CGGlyph(exactly: code)
        case let .table(table):
            return table[code]
        case let .simple(encoding):
            return glyph(for: code, in: encoding)
        }
    }

    private func glyph(for code: Int, in encoding: SimpleEncoding) -> CGGlyph? {
        // The PDF's own word comes first: the name it gives the code, or
        // the one the encoding it names does.
        var names: [String] = []
        if let name = encoding.differences[code] {
            names = [name]
        } else if let base = encoding.base {
            names = PDFGlyphNames.names(code: code, encoding: base)
        }
        // Where the PDF says nothing, every font is taken to have the
        // standard encoding, unless its program has one of its own.
        let standard = PDFGlyphNames.names(code: code, encoding: "StandardEncoding")

        guard encoding.isTrueType else {
            if names.isEmpty, encoding.base == nil {
                if let glyph = encoding.ownGlyphs[code] {
                    return glyph
                }
                if let name = encoding.ownNames[code] {
                    names = [name]
                } else if encoding.ownGlyphs.isEmpty, encoding.ownNames.isEmpty {
                    names = standard
                }
            }
            for name in names {
                if let glyph = glyph(named: name) ?? PDFGlyphNames.scalar(for: name).flatMap({ self.glyph(for: $0) }) {
                    return glyph
                }
            }
            return nil
        }

        // A TrueType program is asked through its character maps: by the
        // character a name stands for, by that character's Mac Roman code,
        // and only then by the names the program may carry.
        func firstGlyph(among names: [String]) -> CGGlyph? {
            for name in names {
                if let scalar = PDFGlyphNames.scalar(for: name) {
                    if let glyph = glyph(for: scalar) {
                        return glyph
                    }
                    if let byte = String(scalar).data(using: .macOSRoman)?.first,
                       let glyph = encoding.characterMaps.macRoman[Int(byte)] {
                        return glyph
                    }
                }
                if let glyph = glyph(named: name) {
                    return glyph
                }
            }
            return nil
        }
        if let glyph = firstGlyph(among: names) {
            return glyph
        }
        // A font of symbols, or any the PDF gives no encoding for, is
        // asked by the code itself, with or without the 0xF000 a Windows
        // symbol map adds to it.
        for offset in [0xF000, 0, 0xF100, 0xF200] {
            if let glyph = encoding.characterMaps.symbol[offset + code] {
                return glyph
            }
        }
        if let glyph = encoding.characterMaps.macRoman[code] {
            return glyph
        }
        return names.isEmpty && encoding.base == nil ? firstGlyph(among: standard) : nil
    }

    private func glyph(named name: String) -> CGGlyph? {
        let glyph = graphicsFont.getGlyphWithGlyphName(name: name as CFString)
        return glyph == 0 ? nil : glyph
    }

    private func glyph(for scalar: Unicode.Scalar) -> CGGlyph? {
        var characters = Array(String(scalar).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        guard CTFontGetGlyphsForCharacters(font, &characters, &glyphs, characters.count), glyphs[0] != 0 else {
            return nil
        }
        return glyphs[0]
    }

    // MARK: Fonts that are not embedded

    /// The fourteen fonts a PDF may use without embedding them, by the
    /// names the system's stand-ins go by where it has not the font itself.
    private static let standIns = [
        "Times-Roman": "TimesNewRomanPSMT",
        "Times-Bold": "TimesNewRomanPS-BoldMT",
        "Times-Italic": "TimesNewRomanPS-ItalicMT",
        "Times-BoldItalic": "TimesNewRomanPS-BoldItalicMT",
        "Helvetica": "ArialMT",
        "Helvetica-Bold": "Arial-BoldMT",
        "Helvetica-Oblique": "Arial-ItalicMT",
        "Helvetica-BoldOblique": "Arial-BoldItalicMT",
        "Courier": "CourierNewPSMT",
        "Courier-Bold": "CourierNewPS-BoldMT",
        "Courier-Oblique": "CourierNewPS-ItalicMT",
        "Courier-BoldOblique": "CourierNewPS-BoldItalicMT",
    ]

    private static func systemFont(named name: String) -> CGFont? {
        var name = name
        // A subset is named `ABCDEF+Name`.
        if let plus = name.firstIndex(of: "+") {
            name = String(name[name.index(after: plus)...])
        }
        // These two have encodings all their own, which are not known
        // here; their text stays text.
        guard name != "Symbol", name != "ZapfDingbats" else { return nil }
        for candidate in [name, standIns[name]].compactMap({ $0 }) {
            // Core Text answers any name with some font; only the one that
            // was asked for will do.
            let font = CTFontCreateWithName(candidate as CFString, 1000, nil)
            if CTFontCopyPostScriptName(font) as String == candidate {
                return CTFontCopyGraphicsFont(font, nil)
            }
        }
        return nil
    }

    private static func tag(_ name: String) -> UInt32 {
        name.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }
}

private enum PDFValue {
    static func name(_ dictionary: CGPDFDictionaryRef, _ key: String) -> String? {
        var pointer: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, key, &pointer), let pointer else { return nil }
        return String(cString: pointer)
    }

    /// A stream's contents, with its filters undone.
    static func streamData(_ dictionary: CGPDFDictionaryRef, _ key: String) -> Data? {
        var stream: CGPDFStreamRef?
        var format = CGPDFDataFormat.raw
        guard CGPDFDictionaryGetStream(dictionary, key, &stream), let stream,
              let data = CGPDFStreamCopyData(stream, &format), format == .raw else { return nil }
        return data as Data
    }
}

/// Big-endian numbers out of a font table, nil past its end.
private struct FontBytes {
    let bytes: [UInt8]

    func number(at offset: Int, size: Int = 1) -> Int? {
        guard offset >= 0, size > 0, size <= 4, offset + size <= bytes.count else { return nil }
        return bytes[offset..<offset + size].reduce(0) { $0 << 8 | Int($1) }
    }
}

// MARK: - Font programs

/// What a CFF font program says about which glyph a code selects. Its
/// outlines are left to Core Graphics.
struct CFFProgram {
    /// The program numbers its glyphs by character identifier, not by name.
    private(set) var isCIDKeyed = false
    /// The glyph of each character identifier of a CID-keyed program.
    private(set) var glyphForCID: [Int: CGGlyph] = [:]
    /// The glyph of each code in the program's own encoding, where it
    /// spells one out instead of naming the standard one.
    private(set) var glyphForCode: [Int: CGGlyph] = [:]

    init?(_ data: Data) {
        let font = FontBytes(bytes: [UInt8](data))
        // A header, then the index of font names, then the index holding
        // the dictionary that says where everything else is.
        guard font.number(at: 0) == 1, let headerSize = font.number(at: 2),
              let names = Self.index(at: headerSize, in: font),
              let dictionaries = Self.index(at: names.end, in: font),
              let top = dictionaries.objects.first else { return nil }

        var operands: [Int] = []
        var charsetOffset = 0
        var encodingOffset = 0
        var charStringsOffset: Int?
        var position = top.lowerBound
        while position < top.upperBound {
            guard let byte = font.number(at: position) else { return nil }
            switch byte {
            case 12:
                // A two-byte operator; 30 gives the registry, ordering and
                // supplement only a CID-keyed program has.
                if font.number(at: position + 1) == 30 {
                    isCIDKeyed = true
                }
                operands = []
                position += 2
            case 0...21:
                switch byte {
                case 15: charsetOffset = operands.last ?? 0
                case 16: encodingOffset = operands.last ?? 0
                case 17: charStringsOffset = operands.last
                default: break
                }
                operands = []
                position += 1
            case 28:
                guard let value = font.number(at: position + 1, size: 2) else { return nil }
                operands.append(value >= 0x8000 ? value - 0x10000 : value)
                position += 3
            case 29:
                guard let value = font.number(at: position + 1, size: 4) else { return nil }
                operands.append(value >= 0x8000_0000 ? value - 0x1_0000_0000 : value)
                position += 5
            case 30:
                // A real number, in half-bytes up to one that is all ones.
                position += 1
                while let pair = font.number(at: position) {
                    position += 1
                    if pair & 0x0f == 0x0f || pair >> 4 == 0x0f { break }
                }
                operands.append(0)
            case 32...246:
                operands.append(byte - 139)
                position += 1
            case 247...254:
                guard let next = font.number(at: position + 1) else { return nil }
                operands.append(byte < 251 ? (byte - 247) * 256 + next + 108 : -(byte - 251) * 256 - next - 108)
                position += 2
            default:
                position += 1
            }
        }

        guard let charStringsOffset, let glyphCount = font.number(at: charStringsOffset, size: 2), glyphCount > 0 else {
            return nil
        }

        // The charset gives every glyph but the first its character
        // identifier or the number of its name. Offsets 0 to 2 stand for
        // lists every reader knows, where glyph and number agree.
        var numbers = Array(0..<glyphCount)
        if charsetOffset > 2, let format = font.number(at: charsetOffset) {
            var position = charsetOffset + 1
            var glyph = 1
            while glyph < glyphCount {
                guard let first = font.number(at: position, size: 2) else { break }
                if format == 0 {
                    numbers[glyph] = first
                    glyph += 1
                    position += 2
                } else {
                    // A run of consecutive numbers, its length in one byte
                    // or in two.
                    let size = format == 1 ? 1 : 2
                    guard format <= 2, let left = font.number(at: position + 2, size: size) else { break }
                    for step in 0...left where glyph < glyphCount {
                        numbers[glyph] = first + step
                        glyph += 1
                    }
                    position += 2 + size
                }
            }
        }

        if isCIDKeyed {
            for (glyph, identifier) in numbers.enumerated() {
                glyphForCID[identifier] = CGGlyph(glyph)
            }
            return
        }

        // Offsets 0 and 1 name the standard and the expert encoding.
        guard encodingOffset > 1, let format = font.number(at: encodingOffset),
              let count = font.number(at: encodingOffset + 1) else { return }
        position = encodingOffset + 2
        if format & 0x7f == 0 {
            for index in 0..<count {
                guard let code = font.number(at: position + index), index + 1 < glyphCount else { break }
                glyphForCode[code] = CGGlyph(index + 1)
            }
            position += count
        } else {
            var glyph = 1
            for _ in 0..<count {
                guard let first = font.number(at: position), let left = font.number(at: position + 1) else { break }
                for step in 0...left where glyph < glyphCount {
                    glyphForCode[first + step] = CGGlyph(glyph)
                    glyph += 1
                }
                position += 2
            }
        }
        // Codes that select a glyph some other code already has.
        if format & 0x80 != 0, let extras = font.number(at: position) {
            for index in 0..<extras {
                guard let code = font.number(at: position + 1 + index * 3),
                      let number = font.number(at: position + 2 + index * 3, size: 2) else { break }
                if let glyph = numbers.firstIndex(of: number) {
                    glyphForCode[code] = CGGlyph(glyph)
                }
            }
        }
    }

    /// The byte ranges of the objects in the index at `offset`, and where
    /// the index ends.
    private static func index(at offset: Int, in font: FontBytes) -> (objects: [Range<Int>], end: Int)? {
        guard let count = font.number(at: offset, size: 2) else { return nil }
        guard count > 0 else { return ([], offset + 2) }
        guard let size = font.number(at: offset + 2), size >= 1, size <= 4 else { return nil }
        // Offsets count from the byte before the first object.
        let base = offset + 3 + (count + 1) * size - 1
        var objects: [Range<Int>] = []
        var previous: Int?
        for index in 0...count {
            guard let value = font.number(at: offset + 3 + index * size, size: size) else { return nil }
            if let previous {
                guard value >= previous, base + value <= font.bytes.count else { return nil }
                objects.append(base + previous..<base + value)
            }
            previous = value
        }
        return (objects, base + (previous ?? 1))
    }
}

/// The two character maps of a TrueType program that go by a font's own
/// codes. Core Text reads the Unicode ones.
struct TrueTypeCharacterMaps {
    /// Platform 3, encoding 0: a Windows symbol font.
    private(set) var symbol: [Int: CGGlyph] = [:]
    /// Platform 1, encoding 0: Mac Roman, or simply the codes in use.
    private(set) var macRoman: [Int: CGGlyph] = [:]

    init() {}

    init(_ data: Data) {
        let font = FontBytes(bytes: [UInt8](data))
        guard let count = font.number(at: 2, size: 2) else { return }
        for index in 0..<count {
            let record = 4 + index * 8
            guard let platform = font.number(at: record, size: 2),
                  let encoding = font.number(at: record + 2, size: 2),
                  let offset = font.number(at: record + 4, size: 4) else { break }
            if platform == 3, encoding == 0, symbol.isEmpty {
                symbol = Self.glyphs(at: offset, in: font)
            } else if platform == 1, encoding == 0, macRoman.isEmpty {
                macRoman = Self.glyphs(at: offset, in: font)
            }
        }
    }

    private static func glyphs(at offset: Int, in font: FontBytes) -> [Int: CGGlyph] {
        var glyphs: [Int: CGGlyph] = [:]
        func set(_ code: Int, _ glyph: Int?) {
            if let glyph, glyph != 0, let glyph = CGGlyph(exactly: glyph) {
                glyphs[code] = glyph
            }
        }
        // A sound table names each code once; one that does not is not
        // followed forever.
        var budget = 0x20000

        switch font.number(at: offset, size: 2) {
        case 0:
            // A glyph for each of 256 codes.
            for code in 0..<256 {
                set(code, font.number(at: offset + 6 + code))
            }
        case 6:
            // A glyph for each code of one run.
            guard let first = font.number(at: offset + 6, size: 2),
                  let count = font.number(at: offset + 8, size: 2) else { break }
            for index in 0..<count {
                set(first + index, font.number(at: offset + 10 + index * 2, size: 2))
            }
        case 4:
            // Runs of codes, each either a fixed step from its glyphs or an
            // offset into a list of them.
            guard let doubled = font.number(at: offset + 6, size: 2) else { break }
            let ends = offset + 14
            let starts = ends + doubled + 2
            let deltas = starts + doubled
            let ranges = deltas + doubled
            for segment in stride(from: 0, to: doubled, by: 2) {
                guard let end = font.number(at: ends + segment, size: 2),
                      let start = font.number(at: starts + segment, size: 2),
                      let delta = font.number(at: deltas + segment, size: 2),
                      let range = font.number(at: ranges + segment, size: 2),
                      start <= end, start < 0xFFFF else { continue }
                // The table ends with a run of the one code 0xFFFF, which
                // is no character.
                for code in start...min(end, 0xFFFE) {
                    budget -= 1
                    guard budget > 0 else { return glyphs }
                    if range == 0 {
                        set(code, (code + delta) & 0xFFFF)
                    } else if let glyph = font.number(at: ranges + segment + range + (code - start) * 2, size: 2), glyph != 0 {
                        set(code, (glyph + delta) & 0xFFFF)
                    }
                }
            }
        default:
            break
        }
        return glyphs
    }
}

enum Type1Program {
    /// The names a Type 1 program gives its codes: the `dup 65 /A put`
    /// lines in the readable part that comes before the encrypted one. A
    /// program that settles for the standard encoding has none.
    static func encoding(_ data: Data) -> [Int: String] {
        guard let text = String(data: data.prefix(1 << 16), encoding: .isoLatin1),
              let start = text.range(of: "/Encoding") else { return [:] }
        let end = text.range(of: "eexec", range: start.upperBound..<text.endIndex)?.lowerBound ?? text.endIndex
        // A name may follow its code with no space between them.
        let words = text[start.upperBound..<end]
            .replacingOccurrences(of: "/", with: " /")
            .split(whereSeparator: \.isWhitespace)
        var names: [Int: String] = [:]
        var index = 0
        while index + 3 < words.count {
            if words[index] == "dup", let code = Int(words[index + 1]),
               words[index + 2].hasPrefix("/"), words[index + 3] == "put" {
                names[code] = String(words[index + 2].dropFirst())
                index += 4
            } else {
                index += 1
            }
        }
        return names
    }
}

// MARK: - Glyph names

/// The names PostScript fonts give their glyphs, for the characters of the
/// encodings a PDF can name.
enum PDFGlyphNames {
    /// The names a code may go by in one of the standard encodings.
    static func names(code: Int, encoding: String) -> [String] {
        guard let byte = UInt8(exactly: code) else { return [] }
        let stringEncoding: String.Encoding
        switch encoding {
        case "StandardEncoding":
            return standard[code].map { [$0] } ?? []
        case "WinAnsiEncoding":
            // Its no-break space and soft hyphen are the plain ones.
            if code == 0xA0 { return ["space"] }
            if code == 0xAD { return ["hyphen"] }
            stringEncoding = .windowsCP1252
        case "MacRomanEncoding":
            if code == 0xCA { return ["space"] }
            // Where the Mac later put the euro, a PDF keeps the old sign.
            if code == 0xDB { return ["currency", "Euro"] }
            stringEncoding = .macOSRoman
        default:
            return []
        }
        guard byte >= 0x20, let scalar = String(bytes: [byte], encoding: stringEncoding)?.unicodeScalars.first,
              let name = table.names[scalar.value] else { return [] }
        return [name]
    }

    /// The character a glyph name stands for.
    static func scalar(for name: String) -> Unicode.Scalar? {
        if let value = table.scalars[name] {
            return Unicode.Scalar(value)
        }
        // `uni20AC` and `u1F600` spell the character out.
        for (prefix, digits) in [("uni", 4...4), ("u", 4...6)] where name.hasPrefix(prefix) {
            let hex = name.dropFirst(prefix.count)
            if digits.contains(hex.count), hex.allSatisfy({ $0.isHexDigit && !$0.isLowercase }),
               let value = UInt32(hex, radix: 16) {
                return Unicode.Scalar(value)
            }
        }
        return nil
    }

    /// Adobe's standard encoding: ASCII but for its two quotes, and a
    /// scattering of signs and accents above it.
    private static let standard: [Int: String] = {
        var names: [Int: String] = [:]
        for code in 0x20...0x7E {
            names[code] = table.names[UInt32(code)]
        }
        names[0x27] = "quoteright"
        names[0x60] = "quoteleft"
        let upper = """
            161 exclamdown cent sterling fraction yen florin section currency quotesingle quotedblleft guillemotleft \
            guilsinglleft guilsinglright fi fl 177 endash dagger daggerdbl periodcentered 182 paragraph bullet \
            quotesinglbase quotedblbase quotedblright guillemotright ellipsis perthousand 191 questiondown 193 grave \
            acute circumflex tilde macron breve dotaccent dieresis 202 ring cedilla 205 hungarumlaut ogonek caron \
            emdash 225 AE 227 ordfeminine 232 Lslash Oslash OE ordmasculine 241 ae 245 dotlessi 248 lslash oslash oe \
            germandbls
            """
        var code = 0
        for word in upper.split(separator: " ") {
            if let number = Int(word) {
                code = number
            } else {
                names[code] = String(word)
                code += 1
            }
        }
        return names
    }()

    private static let table: (names: [UInt32: String], scalars: [String: UInt32]) = {
        // `@` and a character's number in hexadecimal, then the names of it
        // and of the characters that follow it.
        let list = """
            @20 space exclam quotedbl numbersign dollar percent ampersand quotesingle parenleft parenright asterisk \
            plus comma hyphen period slash zero one two three four five six seven eight nine colon semicolon less \
            equal greater question at @5B bracketleft backslash bracketright asciicircum underscore grave \
            @7B braceleft bar braceright asciitilde @A1 exclamdown cent sterling currency yen brokenbar section \
            dieresis copyright ordfeminine guillemotleft logicalnot @AE registered macron degree plusminus \
            twosuperior threesuperior acute mu paragraph periodcentered cedilla onesuperior ordmasculine \
            guillemotright onequarter onehalf threequarters questiondown Agrave Aacute Acircumflex Atilde \
            Adieresis Aring AE Ccedilla Egrave Eacute Ecircumflex Edieresis Igrave Iacute Icircumflex Idieresis \
            Eth Ntilde Ograve Oacute Ocircumflex Otilde Odieresis multiply Oslash Ugrave Uacute Ucircumflex \
            Udieresis Yacute Thorn germandbls agrave aacute acircumflex atilde adieresis aring ae ccedilla egrave \
            eacute ecircumflex edieresis igrave iacute icircumflex idieresis eth ntilde ograve oacute ocircumflex \
            otilde odieresis divide oslash ugrave uacute ucircumflex udieresis yacute thorn ydieresis \
            @131 dotlessi @141 Lslash lslash @152 OE oe @160 Scaron scaron @178 Ydieresis @17D Zcaron zcaron \
            @192 florin @2C6 circumflex caron @2D8 breve dotaccent ring ogonek tilde hungarumlaut @3A9 Omega \
            @3C0 pi @2013 endash emdash @2018 quoteleft quoteright quotesinglbase @201C quotedblleft quotedblright \
            quotedblbase @2020 dagger daggerdbl bullet @2026 ellipsis @2030 perthousand @2039 guilsinglleft \
            guilsinglright @2044 fraction @20AC Euro @2122 trademark @2126 Omega @2202 partialdiff @2206 Delta \
            @220F product @2211 summation minus @221A radical @221E infinity @222B integral @2248 approxequal \
            @2260 notequal @2264 lessequal greaterequal @25CA lozenge @F8FF apple @FB01 fi fl
            """
        var names: [UInt32: String] = [:]
        var scalars: [String: UInt32] = [:]
        var value: UInt32 = 0
        for word in list.split(whereSeparator: \.isWhitespace) {
            if word.hasPrefix("@") {
                value = UInt32(word.dropFirst(), radix: 16) ?? value
                continue
            }
            names[value] = String(word)
            // A name two characters share stands for the first of them.
            if scalars[String(word)] == nil {
                scalars[String(word)] = value
            }
            value += 1
        }
        // A letter's name is the letter.
        for letter in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".unicodeScalars {
            names[letter.value] = String(letter)
            scalars[String(letter)] = letter.value
        }
        return (names, scalars)
    }()
}
