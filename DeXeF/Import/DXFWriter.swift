// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

/// Writes a `VectorDrawing` as an AutoCAD 2000 (AC1015) DXF in millimetres.
///
/// The file carries the tables, blocks and objects a 2000-format reader
/// expects, not only the entities, because the splines and lightweight
/// polylines it uses do not exist in the older, header-less format.
struct DXFWriter {
    struct Options {
        /// Also writes a solid hatch for every shape the source filled.
        var fillsShapes = false
    }

    static func text(for drawing: VectorDrawing, options: Options = Options()) -> String {
        var writer = DXFWriter(options: options)
        return writer.write(drawing)
    }

    private let options: Options
    private var out = ""
    private var nextHandle = 0x100
    private var minPoint = CGPoint(x: Double.infinity, y: Double.infinity)
    private var maxPoint = CGPoint(x: -Double.infinity, y: -Double.infinity)

    // Owners every record names. Handles below 0x100 are these fixed ones.
    private let modelSpaceRecord = "1F"
    private let paperSpaceRecord = "1B"

    private init(options: Options) {
        self.options = options
    }

    private mutating func write(_ drawing: VectorDrawing) -> String {
        var layerNames = ["0"]
        var layerOf: [String: String] = [:]
        for shape in drawing.shapes where layerOf[shape.layer] == nil {
            let name = Self.layerName(shape.layer)
            layerOf[shape.layer] = name
            if !layerNames.contains(name) {
                layerNames.append(name)
            }
        }

        // The entities come first so the header can state their extents and
        // the next free handle.
        for shape in drawing.shapes {
            write(shape, layer: layerOf[shape.layer] ?? "0")
        }
        let entities = out
        out = ""

        writeHeader()
        writeTables(layerNames: layerNames)
        writeBlocks()
        pair(0, "SECTION")
        pair(2, "ENTITIES")
        out += entities
        pair(0, "ENDSEC")
        writeObjects()
        pair(0, "EOF")
        return out
    }

    // MARK: - Entities

    private mutating func write(_ shape: VectorShape, layer: String) {
        switch shape.kind {
        case let .circle(center, radius):
            writeCircle(center: center, radius: radius, shape: shape, layer: layer)
            if shape.isFilled, options.fillsShapes {
                writeHatch(loops: [Self.circleLoop(center: center, radius: radius)], shape: shape, layer: layer)
            }
        case let .ellipse(center, majorAxis, ratio):
            beginEntity("ELLIPSE", subclass: "AcDbEllipse", shape: shape, layer: layer)
            point(10, center)
            pair(11, majorAxis.dx)
            pair(21, majorAxis.dy)
            pair(31, 0.0)
            pair(40, ratio)
            pair(41, 0.0)
            pair(42, 2 * Double.pi)
            extendCircle(center: center, radius: hypot(majorAxis.dx, majorAxis.dy))
            if shape.isFilled, options.fillsShapes {
                writeHatch(loops: [Self.ellipseLoop(center: center, majorAxis: majorAxis, ratio: ratio)], shape: shape, layer: layer)
            }
        case let .path(subpaths):
            let recovered = subpaths.map { $0.recoveringArcsAndLines() }.filter { !$0.segments.isEmpty }
            for subpath in recovered {
                write(subpath, shape: shape, layer: layer)
            }
            if shape.isFilled, options.fillsShapes {
                let loops = recovered.map(Self.flattened).filter { $0.count >= 3 }
                if !loops.isEmpty {
                    writeHatch(loops: loops, shape: shape, layer: layer)
                }
            }
        case let .text(text):
            write(text, shape: shape, layer: layer)
        }
    }

    private mutating func write(_ subpath: VectorSubpath, shape: VectorShape, layer: String) {
        if let circle = subpath.asCircle {
            writeCircle(center: circle.center, radius: circle.radius, shape: shape, layer: layer)
            return
        }

        // Lines and arcs go out together as one polyline, Béziers as one
        // spline; a path that mixes them is cut where it changes.
        var runStart = subpath.start
        var run: [VectorSegment] = []
        var runIsCurved = false
        var runs: [(start: CGPoint, segments: [VectorSegment], isCurved: Bool)] = []
        for segment in subpath.segments {
            let isCurved: Bool
            if case .cubic = segment { isCurved = true } else { isCurved = false }
            if !run.isEmpty, isCurved != runIsCurved {
                runs.append((runStart, run, runIsCurved))
                runStart = run.last?.end ?? runStart
                run = []
            }
            runIsCurved = isCurved
            run.append(segment)
        }
        if !run.isEmpty {
            runs.append((runStart, run, runIsCurved))
        }

        for run in runs {
            if run.isCurved {
                writeSpline(start: run.start, segments: run.segments, shape: shape, layer: layer)
            } else {
                writePolyline(
                    start: run.start,
                    segments: run.segments,
                    isClosed: subpath.isClosed && runs.count == 1,
                    shape: shape,
                    layer: layer
                )
            }
        }
    }

    private mutating func writePolyline(
        start: CGPoint,
        segments: [VectorSegment],
        isClosed: Bool,
        shape: VectorShape,
        layer: String
    ) {
        if segments.count == 1 {
            switch segments[0] {
            case let .line(end):
                beginEntity("LINE", subclass: "AcDbLine", shape: shape, layer: layer)
                point(10, start)
                point(11, end)
                extend(start)
                extend(end)
                return
            case let .arc(center, radius, sweep, end):
                // A DXF arc always runs counter-clockwise.
                let from = sweep > 0 ? start : end
                let to = sweep > 0 ? end : start
                beginEntity("ARC", subclass: "AcDbCircle", shape: shape, layer: layer)
                point(10, center)
                pair(40, radius)
                pair(100, "AcDbArc")
                pair(50, Self.degrees(atan2(from.y - center.y, from.x - center.x)))
                pair(51, Self.degrees(atan2(to.y - center.y, to.x - center.x)))
                extendCircle(center: center, radius: radius)
                return
            case .cubic:
                break
            }
        }

        var vertices: [(point: CGPoint, bulge: Double)] = []
        var previous = start
        for segment in segments {
            var bulge = 0.0
            if case let .arc(center, radius, sweep, _) = segment {
                bulge = tan(sweep / 4)
                extendCircle(center: center, radius: radius)
            }
            vertices.append((previous, bulge))
            previous = segment.end
        }
        // A closed polyline returns to its first vertex by itself.
        let returns = VectorGeometry.distance(previous, start) < VectorGeometry.coincidence
        if !(isClosed && returns) {
            vertices.append((previous, 0))
        }

        beginEntity("LWPOLYLINE", subclass: "AcDbPolyline", shape: shape, layer: layer)
        pair(90, vertices.count)
        pair(70, isClosed ? 1 : 0)
        for vertex in vertices {
            pair(10, vertex.point.x)
            pair(20, vertex.point.y)
            if vertex.bulge != 0 {
                pair(42, vertex.bulge)
            }
            extend(vertex.point)
        }
    }

    /// Consecutive cubic Béziers are exactly one degree-three spline whose
    /// inner knots are each repeated three times.
    private mutating func writeSpline(start: CGPoint, segments: [VectorSegment], shape: VectorShape, layer: String) {
        var controls = [start]
        for segment in segments {
            if case let .cubic(control1, control2, end) = segment {
                controls += [control1, control2, end]
            }
        }
        let count = segments.count
        var knots = [Double](repeating: 0, count: 4)
        for index in 1..<max(count, 1) {
            knots += [Double](repeating: Double(index), count: 3)
        }
        knots += [Double](repeating: Double(count), count: 4)

        beginEntity("SPLINE", subclass: "AcDbSpline", shape: shape, layer: layer)
        pair(210, 0.0)
        pair(220, 0.0)
        pair(230, 1.0)
        pair(70, 8)
        pair(71, 3)
        pair(72, knots.count)
        pair(73, controls.count)
        pair(74, 0)
        pair(42, 0.0000001)
        pair(43, 0.0000001)
        for knot in knots {
            pair(40, knot)
        }
        for control in controls {
            point(10, control)
            extend(control)
        }
    }

    private mutating func writeCircle(center: CGPoint, radius: Double, shape: VectorShape, layer: String) {
        beginEntity("CIRCLE", subclass: "AcDbCircle", shape: shape, layer: layer)
        point(10, center)
        pair(40, radius)
        extendCircle(center: center, radius: radius)
    }

    private mutating func write(_ text: VectorText, shape: VectorShape, layer: String) {
        let string = Self.escaped(text.string)
        guard !string.isEmpty, text.height.isFinite, text.height > 0 else { return }
        let alignment: Int
        switch text.anchor {
        case .start: alignment = 0
        case .middle: alignment = 1
        case .end: alignment = 2
        }
        beginEntity("TEXT", subclass: "AcDbText", shape: shape, layer: layer)
        point(10, text.origin)
        pair(40, text.height)
        pair(1, string)
        pair(50, text.rotation)
        pair(7, "Standard")
        if alignment != 0 {
            pair(72, alignment)
            point(11, text.origin)
        }
        pair(100, "AcDbText")
        extend(text.origin)
    }

    private mutating func writeHatch(loops: [[CGPoint]], shape: VectorShape, layer: String) {
        beginEntity("HATCH", subclass: "AcDbHatch", shape: shape, layer: layer)
        point(10, .zero)
        pair(210, 0.0)
        pair(220, 0.0)
        pair(230, 1.0)
        pair(2, "SOLID")
        pair(70, 1)
        pair(71, 0)
        pair(91, loops.count)
        for (index, loop) in loops.enumerated() {
            // 2 marks a polyline boundary; 1 the outermost one.
            pair(92, index == 0 ? 3 : 2)
            pair(72, 0)
            pair(73, 1)
            pair(93, loop.count)
            for vertex in loop {
                pair(10, vertex.x)
                pair(20, vertex.y)
            }
            pair(97, 0)
        }
        pair(75, 0)
        pair(76, 1)
        pair(98, 0)
    }

    private mutating func beginEntity(_ type: String, subclass: String, shape: VectorShape, layer: String) {
        pair(0, type)
        pair(5, handle())
        pair(330, modelSpaceRecord)
        pair(100, "AcDbEntity")
        pair(8, layer)
        if let color = shape.color {
            let index = Self.colorIndex(for: color)
            pair(62, index)
            // Black and white are colour 7, which every viewer draws in
            // whichever of the two shows against its background.
            if index != 7 {
                pair(420, Int(color.red) << 16 | Int(color.green) << 8 | Int(color.blue))
            }
        }
        pair(100, subclass)
    }

    // MARK: - Sections

    private mutating func writeHeader() {
        let hasExtents = minPoint.x <= maxPoint.x
        let low = hasExtents ? minPoint : .zero
        let high = hasExtents ? maxPoint : .zero
        pair(0, "SECTION")
        pair(2, "HEADER")
        pair(9, "$ACADVER")
        pair(1, "AC1015")
        pair(9, "$DWGCODEPAGE")
        pair(3, "ANSI_1252")
        pair(9, "$INSBASE")
        point(10, .zero)
        pair(9, "$EXTMIN")
        point(10, low)
        pair(9, "$EXTMAX")
        point(10, high)
        pair(9, "$INSUNITS")
        pair(70, 4)
        pair(9, "$MEASUREMENT")
        pair(70, 1)
        pair(9, "$HANDSEED")
        // The tables and blocks written after this take a few dozen more.
        pair(5, String(nextHandle + 0x100, radix: 16, uppercase: true))
        pair(0, "ENDSEC")
        pair(0, "SECTION")
        pair(2, "CLASSES")
        pair(0, "ENDSEC")
    }

    private mutating func writeTables(layerNames: [String]) {
        pair(0, "SECTION")
        pair(2, "TABLES")

        let hasExtents = minPoint.x <= maxPoint.x
        let center = hasExtents ? CGPoint(x: (minPoint.x + maxPoint.x) / 2, y: (minPoint.y + maxPoint.y) / 2) : .zero
        let height = hasExtents ? max(maxPoint.y - minPoint.y, maxPoint.x - minPoint.x, 1) : 1
        beginTable("VPORT", handle: "8", count: 1)
        beginRecord("VPORT", owner: "8", subclass: "AcDbViewportTableRecord", name: "*ACTIVE")
        pair(10, 0.0); pair(20, 0.0)
        pair(11, 1.0); pair(21, 1.0)
        pair(12, center.x); pair(22, center.y)
        pair(13, 0.0); pair(23, 0.0)
        pair(14, 10.0); pair(24, 10.0)
        pair(15, 10.0); pair(25, 10.0)
        pair(16, 0.0); pair(26, 0.0); pair(36, 1.0)
        pair(17, 0.0); pair(27, 0.0); pair(37, 0.0)
        pair(40, height * 1.1)
        pair(41, 1.5)
        pair(42, 50.0)
        pair(43, 0.0); pair(44, 0.0)
        pair(50, 0.0); pair(51, 0.0)
        pair(71, 0); pair(72, 100); pair(73, 1); pair(74, 3)
        pair(75, 0); pair(76, 0); pair(77, 0); pair(78, 0)
        pair(0, "ENDTAB")

        beginTable("LTYPE", handle: "5", count: 3)
        for (name, description) in [("ByBlock", ""), ("ByLayer", ""), ("Continuous", "Solid line")] {
            beginRecord("LTYPE", owner: "5", subclass: "AcDbLinetypeTableRecord", name: name)
            pair(3, description)
            pair(72, 65)
            pair(73, 0)
            pair(40, 0.0)
        }
        pair(0, "ENDTAB")

        beginTable("LAYER", handle: "2", count: layerNames.count)
        for name in layerNames {
            beginRecord("LAYER", owner: "2", subclass: "AcDbLayerTableRecord", name: name)
            pair(62, 7)
            pair(6, "Continuous")
        }
        pair(0, "ENDTAB")

        beginTable("STYLE", handle: "3", count: 1)
        beginRecord("STYLE", owner: "3", subclass: "AcDbTextStyleTableRecord", name: "Standard")
        pair(40, 0.0)
        pair(41, 1.0)
        pair(50, 0.0)
        pair(71, 0)
        pair(42, 2.5)
        pair(3, "txt")
        pair(4, "")
        pair(0, "ENDTAB")

        beginTable("VIEW", handle: "6", count: 0)
        pair(0, "ENDTAB")
        beginTable("UCS", handle: "7", count: 0)
        pair(0, "ENDTAB")

        beginTable("APPID", handle: "9", count: 1)
        beginRecord("APPID", owner: "9", subclass: "AcDbRegAppTableRecord", name: "ACAD")
        pair(0, "ENDTAB")

        beginTable("DIMSTYLE", handle: "A", count: 1)
        pair(100, "AcDbDimStyleTable")
        pair(0, "DIMSTYLE")
        pair(105, handle())
        pair(330, "A")
        pair(100, "AcDbSymbolTableRecord")
        pair(100, "AcDbDimStyleTableRecord")
        pair(2, "Standard")
        pair(70, 0)
        pair(0, "ENDTAB")

        beginTable("BLOCK_RECORD", handle: "1", count: 2)
        for (name, recordHandle) in [("*Model_Space", modelSpaceRecord), ("*Paper_Space", paperSpaceRecord)] {
            pair(0, "BLOCK_RECORD")
            pair(5, recordHandle)
            pair(330, "1")
            pair(100, "AcDbSymbolTableRecord")
            pair(100, "AcDbBlockTableRecord")
            pair(2, name)
        }
        pair(0, "ENDTAB")

        pair(0, "ENDSEC")
    }

    private mutating func writeBlocks() {
        pair(0, "SECTION")
        pair(2, "BLOCKS")
        for (name, record, isPaperSpace) in [("*Model_Space", modelSpaceRecord, false), ("*Paper_Space", paperSpaceRecord, true)] {
            pair(0, "BLOCK")
            pair(5, handle())
            pair(330, record)
            pair(100, "AcDbEntity")
            if isPaperSpace { pair(67, 1) }
            pair(8, "0")
            pair(100, "AcDbBlockBegin")
            pair(2, name)
            pair(70, 0)
            point(10, .zero)
            pair(3, name)
            pair(1, "")
            pair(0, "ENDBLK")
            pair(5, handle())
            pair(330, record)
            pair(100, "AcDbEntity")
            if isPaperSpace { pair(67, 1) }
            pair(8, "0")
            pair(100, "AcDbBlockEnd")
        }
        pair(0, "ENDSEC")
    }

    private mutating func writeObjects() {
        pair(0, "SECTION")
        pair(2, "OBJECTS")
        pair(0, "DICTIONARY")
        pair(5, "C")
        pair(330, "0")
        pair(100, "AcDbDictionary")
        pair(281, 1)
        pair(3, "ACAD_GROUP")
        pair(350, "D")
        pair(0, "DICTIONARY")
        pair(5, "D")
        pair(330, "C")
        pair(100, "AcDbDictionary")
        pair(281, 1)
        pair(0, "ENDSEC")
    }

    private mutating func beginTable(_ name: String, handle: String, count: Int) {
        pair(0, "TABLE")
        pair(2, name)
        pair(5, handle)
        pair(330, "0")
        pair(100, "AcDbSymbolTable")
        pair(70, count)
    }

    private mutating func beginRecord(_ type: String, owner: String, subclass: String, name: String) {
        pair(0, type)
        pair(5, handle())
        pair(330, owner)
        pair(100, "AcDbSymbolTableRecord")
        pair(100, subclass)
        pair(2, name)
        pair(70, 0)
    }

    // MARK: - Group codes

    private mutating func handle() -> String {
        defer { nextHandle += 1 }
        return String(nextHandle, radix: 16, uppercase: true)
    }

    private mutating func pair(_ code: Int, _ value: String) {
        out += "\(code)\n\(value)\n"
    }

    private mutating func pair(_ code: Int, _ value: Int) {
        out += "\(code)\n\(value)\n"
    }

    private mutating func pair(_ code: Int, _ value: Double) {
        out += "\(code)\n\(Self.number(value))\n"
    }

    /// A point as the x, y and z codes that start at `code`.
    private mutating func point(_ code: Int, _ value: CGPoint) {
        pair(code, value.x)
        pair(code + 10, value.y)
        pair(code + 20, 0.0)
    }

    private mutating func extend(_ value: CGPoint) {
        guard value.x.isFinite, value.y.isFinite else { return }
        minPoint = CGPoint(x: min(minPoint.x, value.x), y: min(minPoint.y, value.y))
        maxPoint = CGPoint(x: max(maxPoint.x, value.x), y: max(maxPoint.y, value.y))
    }

    private mutating func extendCircle(center: CGPoint, radius: Double) {
        extend(CGPoint(x: center.x - radius, y: center.y - radius))
        extend(CGPoint(x: center.x + radius, y: center.y + radius))
    }

    // MARK: - Values

    /// Six decimals, a nanometre in a millimetre drawing, with no exponent
    /// and no trailing zeros beyond the first.
    static func number(_ value: Double) -> String {
        guard value.isFinite else { return "0.0" }
        var text = String(format: "%.6f", value)
        while text.hasSuffix("0"), !text.hasSuffix(".0") {
            text.removeLast()
        }
        return text == "-0.0" ? "0.0" : text
    }

    private static func degrees(_ radians: Double) -> Double {
        var value = radians * 180 / .pi
        if value < 0 { value += 360 }
        return value
    }

    /// The nearest of the nine colours every reader knows by number, for the
    /// ones that ignore true colour.
    static func colorIndex(for color: VectorColor) -> Int {
        let table: [(index: Int, red: Int, green: Int, blue: Int)] = [
            (1, 255, 0, 0), (2, 255, 255, 0), (3, 0, 255, 0), (4, 0, 255, 255),
            (5, 0, 0, 255), (6, 255, 0, 255), (7, 255, 255, 255), (7, 0, 0, 0),
            (8, 128, 128, 128), (9, 192, 192, 192),
        ]
        // A grey too dark to tell from black is black: drawn in true colour
        // it would vanish against a dark background, as colour 7 it cannot.
        let low = min(color.red, color.green, color.blue)
        let high = max(color.red, color.green, color.blue)
        if high < 0x60, high - low < 0x10 {
            return 7
        }
        var best = 7
        var bestDistance = Int.max
        for entry in table {
            let red = Int(color.red) - entry.red
            let green = Int(color.green) - entry.green
            let blue = Int(color.blue) - entry.blue
            let distance = red * red + green * green + blue * blue
            if distance < bestDistance {
                bestDistance = distance
                best = entry.index
            }
        }
        // Only black and white themselves give up their true colour.
        if best == 7, bestDistance > 300 {
            let isDark = Int(color.red) + Int(color.green) + Int(color.blue) < 384
            return isDark ? 8 : 9
        }
        return best
    }

    /// A layer name without the characters DXF reserves.
    static func layerName(_ name: String) -> String {
        let reserved = Set("<>/\\\":;?*|=,`")
        var cleaned = ""
        for character in name {
            let isControl = character.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f }
            cleaned.append(reserved.contains(character) || isControl ? "_" : character)
        }
        cleaned = String(cleaned.trimmingCharacters(in: .whitespaces).prefix(200))
        return cleaned.isEmpty ? "0" : escapedUnicode(cleaned)
    }

    /// Text as a 2000-format DXF holds it: one line, characters outside
    /// ASCII as `\U+XXXX`, and a literal `%%` kept from reading as a code.
    static func escaped(_ string: String) -> String {
        var cleaned = ""
        for scalar in string.unicodeScalars {
            cleaned.unicodeScalars.append(scalar.value < 0x20 || scalar.value == 0x7f ? " " : scalar)
        }
        cleaned = cleaned
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "%%", with: "%%%%%%")
        return escapedUnicode(cleaned)
    }

    private static func escapedUnicode(_ string: String) -> String {
        var result = ""
        for scalar in string.unicodeScalars {
            if scalar.value < 0x80 {
                result.unicodeScalars.append(scalar)
            } else if scalar.value <= 0xffff {
                result += String(format: "\\U+%04X", scalar.value)
            } else {
                result += "?"
            }
        }
        return result
    }

    // MARK: - Hatch boundaries

    private static func flattened(_ subpath: VectorSubpath) -> [CGPoint] {
        var points = [subpath.start]
        var previous = subpath.start
        for segment in subpath.segments {
            switch segment {
            case let .line(end):
                points.append(end)
            case let .cubic(control1, control2, end):
                for step in 1...16 {
                    points.append(VectorGeometry.cubicPoint(previous, control1, control2, end, Double(step) / 16))
                }
            case let .arc(center, radius, sweep, end):
                let steps = max(2, Int((abs(sweep) / (.pi / 24)).rounded(.up)))
                let startAngle = atan2(previous.y - center.y, previous.x - center.x)
                for step in 1..<steps {
                    let angle = startAngle + sweep * Double(step) / Double(steps)
                    points.append(CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle)))
                }
                points.append(end)
            }
            previous = segment.end
        }
        if let last = points.last, VectorGeometry.distance(last, subpath.start) < VectorGeometry.coincidence {
            points.removeLast()
        }
        return points
    }

    private static func circleLoop(center: CGPoint, radius: Double) -> [CGPoint] {
        ellipseLoop(center: center, majorAxis: CGVector(dx: radius, dy: 0), ratio: 1)
    }

    private static func ellipseLoop(center: CGPoint, majorAxis: CGVector, ratio: Double) -> [CGPoint] {
        (0..<64).map { step in
            let angle = 2 * Double.pi * Double(step) / 64
            let along = cos(angle)
            let across = sin(angle) * ratio
            return CGPoint(
                x: center.x + majorAxis.dx * along - majorAxis.dy * across,
                y: center.y + majorAxis.dy * along + majorAxis.dx * across
            )
        }
    }
}
