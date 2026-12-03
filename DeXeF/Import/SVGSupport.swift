// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

// MARK: - Numbers and lengths

/// Reads the numbers of a path, a point list or a transform, which may be
/// packed with no separator at all: `1.5.5-2` is three numbers.
struct SVGNumberScanner {
    private let scalars: [Unicode.Scalar]
    private var index = 0

    init(_ text: String) {
        scalars = Array(text.unicodeScalars)
    }

    var isAtEnd: Bool {
        mutating get {
            skipSeparators()
            return index >= scalars.count
        }
    }

    /// The command letter that comes next, without consuming it.
    mutating func peekLetter() -> Character? {
        skipSeparators()
        guard index < scalars.count, CharacterSet.letters.contains(scalars[index]) else { return nil }
        return Character(scalars[index])
    }

    mutating func letter() -> Character? {
        guard let letter = peekLetter() else { return nil }
        index += 1
        return letter
    }

    mutating func number() -> Double? {
        skipSeparators()
        var end = index
        func at(_ offset: Int) -> Unicode.Scalar? { offset < scalars.count ? scalars[offset] : nil }
        func isDigit(_ scalar: Unicode.Scalar?) -> Bool { scalar.map { $0.value >= 48 && $0.value <= 57 } ?? false }

        if at(end) == "+" || at(end) == "-" { end += 1 }
        let digitsStart = end
        while isDigit(at(end)) { end += 1 }
        if at(end) == "." {
            end += 1
            while isDigit(at(end)) { end += 1 }
        }
        guard end > digitsStart, !(end == digitsStart + 1 && at(digitsStart) == ".") else { return nil }
        if at(end) == "e" || at(end) == "E" {
            var exponent = end + 1
            if at(exponent) == "+" || at(exponent) == "-" { exponent += 1 }
            if isDigit(at(exponent)) {
                while isDigit(at(exponent)) { exponent += 1 }
                end = exponent
            }
        }

        var text = String.UnicodeScalarView()
        text.append(contentsOf: scalars[index..<end])
        guard let value = Double(String(text)), value.isFinite else { return nil }
        index = end
        return value
    }

    /// An arc's flag: a single 0 or 1, which may touch the next number.
    mutating func flag() -> Bool? {
        skipSeparators()
        guard index < scalars.count, scalars[index] == "0" || scalars[index] == "1" else { return nil }
        defer { index += 1 }
        return scalars[index] == "1"
    }

    mutating func numbers(_ count: Int) -> [Double]? {
        var values: [Double] = []
        for _ in 0..<count {
            guard let value = number() else { return nil }
            values.append(value)
        }
        return values
    }

    mutating func allNumbers() -> [Double] {
        var values: [Double] = []
        while let value = number() {
            values.append(value)
        }
        return values
    }

    /// What has not been read yet: the unit after a length's number.
    var remainder: String {
        var text = String.UnicodeScalarView()
        text.append(contentsOf: scalars[min(index, scalars.count)...])
        return String(text)
    }

    /// Steps over one character that is neither a number nor a letter.
    mutating func skipOne() {
        if index < scalars.count { index += 1 }
    }

    private mutating func skipSeparators() {
        while index < scalars.count,
              scalars[index] == "," || CharacterSet.whitespacesAndNewlines.contains(scalars[index]) {
            index += 1
        }
    }
}

enum SVGLength {
    /// A length in CSS pixels, of which there are 96 to the inch.
    static func pixels(_ text: String?, fontSize: Double = 16, percentOf whole: Double? = nil) -> Double? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        var scanner = SVGNumberScanner(text)
        guard let value = scanner.number() else { return nil }
        switch scanner.remainder.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "px": return value
        case "pt": return value * 96 / 72
        case "pc": return value * 16
        case "in": return value * 96
        case "mm": return value * 96 / 25.4
        case "cm": return value * 96 / 2.54
        case "q": return value * 96 / 101.6
        case "em", "rem": return value * fontSize
        case "ex": return value * fontSize / 2
        case "%": return whole.map { value / 100 * $0 }
        default: return value
        }
    }
}

// MARK: - Transforms

enum SVGTransform {
    /// The matrix of a `transform` attribute. The functions are written
    /// outermost first, so the last one reaches the shape first.
    static func parse(_ text: String?) -> CGAffineTransform {
        guard let text else { return .identity }
        var result = CGAffineTransform.identity
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "("), let close = rest[open...].firstIndex(of: ")") {
            let name = rest[..<open].filter { $0.isLetter }
            var scanner = SVGNumberScanner(String(rest[rest.index(after: open)..<close]))
            let n = scanner.allNumbers()
            rest = rest[rest.index(after: close)...]

            var matrix = CGAffineTransform.identity
            switch name {
            case "matrix" where n.count == 6:
                matrix = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5])
            case "translate" where !n.isEmpty:
                matrix = CGAffineTransform(translationX: n[0], y: n.count > 1 ? n[1] : 0)
            case "scale" where !n.isEmpty:
                matrix = CGAffineTransform(scaleX: n[0], y: n.count > 1 ? n[1] : n[0])
            case "rotate" where !n.isEmpty:
                let rotation = CGAffineTransform(rotationAngle: n[0] * .pi / 180)
                if n.count >= 3 {
                    matrix = CGAffineTransform(translationX: -n[1], y: -n[2])
                        .concatenating(rotation)
                        .concatenating(CGAffineTransform(translationX: n[1], y: n[2]))
                } else {
                    matrix = rotation
                }
            case "skewX" where !n.isEmpty:
                matrix = CGAffineTransform(a: 1, b: 0, c: tan(n[0] * .pi / 180), d: 1, tx: 0, ty: 0)
            case "skewY" where !n.isEmpty:
                matrix = CGAffineTransform(a: 1, b: tan(n[0] * .pi / 180), c: 0, d: 1, tx: 0, ty: 0)
            default:
                break
            }
            result = matrix.concatenating(result)
        }
        return result
    }
}

// MARK: - Paint

enum SVGPaint: Equatable {
    case none
    case color(VectorColor)
    /// A gradient or a pattern: painted, but in no one colour.
    case other

    var isPainted: Bool { self != .none }

    var color: VectorColor? {
        if case let .color(color) = self { return color }
        return nil
    }

    static func parse(_ text: String, currentColor: VectorColor) -> SVGPaint? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch value {
        case "none", "transparent": return SVGPaint.none
        case "currentcolor": return .color(currentColor)
        case "inherit", "": return nil
        default: break
        }
        if value.hasPrefix("url(") {
            return .other
        }
        if let color = SVGColor.parse(value) {
            return .color(color)
        }
        return nil
    }
}

enum SVGColor {
    static func parse(_ text: String) -> VectorColor? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("#") {
            let hex = Array(value.dropFirst())
            guard hex.allSatisfy(\.isHexDigit) else { return nil }
            func byte(_ text: String) -> UInt8 { UInt8(text, radix: 16) ?? 0 }
            switch hex.count {
            case 3, 4:
                return VectorColor(
                    red: byte(String([hex[0], hex[0]])),
                    green: byte(String([hex[1], hex[1]])),
                    blue: byte(String([hex[2], hex[2]]))
                )
            case 6, 8:
                return VectorColor(
                    red: byte(String(hex[0...1])),
                    green: byte(String(hex[2...3])),
                    blue: byte(String(hex[4...5]))
                )
            default:
                return nil
            }
        }
        if value.hasPrefix("rgb"), let open = value.firstIndex(of: "("), let close = value.firstIndex(of: ")") {
            let parts = value[value.index(after: open)..<close]
                .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "/" })
            guard parts.count >= 3 else { return nil }
            func component(_ part: Substring) -> Double {
                if part.hasSuffix("%") {
                    return (Double(part.dropLast()) ?? 0) / 100
                }
                return (Double(part) ?? 0) / 255
            }
            return VectorColor(red: component(parts[0]), green: component(parts[1]), blue: component(parts[2]))
        }
        return named[value].map { VectorColor(red: UInt8($0 >> 16 & 0xff), green: UInt8($0 >> 8 & 0xff), blue: UInt8($0 & 0xff)) }
    }

    /// The colour names drawings use. The other hundred or so CSS names fall
    /// back to the inherited colour.
    private static let named: [String: Int] = [
        "black": 0x000000, "white": 0xffffff, "red": 0xff0000, "green": 0x008000, "blue": 0x0000ff,
        "yellow": 0xffff00, "cyan": 0x00ffff, "aqua": 0x00ffff, "magenta": 0xff00ff, "fuchsia": 0xff00ff,
        "gray": 0x808080, "grey": 0x808080, "silver": 0xc0c0c0, "maroon": 0x800000, "olive": 0x808000,
        "lime": 0x00ff00, "navy": 0x000080, "purple": 0x800080, "teal": 0x008080, "orange": 0xffa500,
        "brown": 0xa52a2a, "pink": 0xffc0cb, "gold": 0xffd700, "indigo": 0x4b0082, "violet": 0xee82ee,
        "darkgray": 0xa9a9a9, "darkgrey": 0xa9a9a9, "lightgray": 0xd3d3d3, "lightgrey": 0xd3d3d3,
        "dimgray": 0x696969, "dimgrey": 0x696969, "darkred": 0x8b0000, "darkgreen": 0x006400,
        "darkblue": 0x00008b, "lightblue": 0xadd8e6, "skyblue": 0x87ceeb, "steelblue": 0x4682b4,
        "royalblue": 0x4169e1, "crimson": 0xdc143c, "tomato": 0xff6347, "coral": 0xff7f50,
        "salmon": 0xfa8072, "khaki": 0xf0e68c, "tan": 0xd2b48c, "beige": 0xf5f5dc, "ivory": 0xfffff0,
        "turquoise": 0x40e0d0, "darkorange": 0xff8c00, "firebrick": 0xb22222, "forestgreen": 0x228b22,
        "slategray": 0x708090, "slategrey": 0x708090, "whitesmoke": 0xf5f5f5, "gainsboro": 0xdcdcdc,
    ]
}

// MARK: - Style sheets

/// The rules of a `<style>` element, as far as drawing programs write them:
/// selectors made of a tag, classes and an id, with no combinators.
struct SVGStyleSheet {
    private struct Rule {
        var tag: String?
        var classes: [String]
        var id: String?
        var declarations: [String: String]
        var order: Int

        var specificity: Int {
            (id == nil ? 0 : 100) + classes.count * 10 + (tag == nil ? 0 : 1)
        }
    }

    private var rules: [Rule] = []

    var isEmpty: Bool { rules.isEmpty }

    mutating func add(css: String) {
        var text = css
        while let open = text.range(of: "/*") {
            let close = text.range(of: "*/", range: open.upperBound..<text.endIndex)?.upperBound ?? text.endIndex
            text.removeSubrange(open.lowerBound..<close)
        }
        for block in text.split(separator: "}") {
            guard let brace = block.firstIndex(of: "{") else { continue }
            let selectors = block[..<brace]
            guard !selectors.contains("@") else { continue }
            let declarations = SVGStyleSheet.declarations(String(block[block.index(after: brace)...]))
            guard !declarations.isEmpty else { continue }
            for selector in selectors.split(separator: ",") {
                if var rule = SVGStyleSheet.rule(for: selector.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    rule.declarations = declarations
                    rule.order = rules.count
                    rules.append(rule)
                }
            }
        }
    }

    /// The declarations that apply to an element, the more specific rule and
    /// then the later one winning.
    func declarations(tag: String, classes: [String], id: String?) -> [String: String] {
        guard !rules.isEmpty else { return [:] }
        let matching = rules.filter { rule in
            (rule.tag == nil || rule.tag == tag)
                && (rule.id == nil || rule.id == id)
                && rule.classes.allSatisfy(classes.contains)
        }
        var result: [String: String] = [:]
        for rule in matching.sorted(by: { ($0.specificity, $0.order) < ($1.specificity, $1.order) }) {
            result.merge(rule.declarations) { _, new in new }
        }
        return result
    }

    static func declarations(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for declaration in text.split(separator: ";") {
            guard let colon = declaration.firstIndex(of: ":") else { continue }
            let name = declaration[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = declaration[declaration.index(after: colon)...]
                .replacingOccurrences(of: "!important", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !value.isEmpty {
                result[name] = value
            }
        }
        return result
    }

    private static func rule(for selector: String) -> Rule? {
        guard !selector.isEmpty,
              !selector.contains(where: { " >+~:[".contains($0) }) else { return nil }
        var rule = Rule(tag: nil, classes: [], id: nil, declarations: [:], order: 0)
        var kind: Character = "t"
        var token = ""
        func finish(_ rule: inout Rule) {
            guard !token.isEmpty else { return }
            switch kind {
            case ".": rule.classes.append(token)
            case "#": rule.id = token
            default: if token != "*" { rule.tag = token }
            }
        }
        for character in selector {
            if character == "." || character == "#" {
                finish(&rule)
                kind = character
                token = ""
            } else {
                token.append(character)
            }
        }
        finish(&rule)
        return rule
    }
}

// MARK: - Path data

enum SVGPathData {
    /// Adds the commands of a `d` attribute to a builder. Like a browser, it
    /// keeps what came before the first thing it cannot read.
    static func append(_ data: String, to builder: inout VectorPathBuilder, transform: CGAffineTransform) {
        var scanner = SVGNumberScanner(data)
        var lastCubicControl: CGPoint?
        var lastQuadraticControl: CGPoint?

        while let command = scanner.letter() {
            let isRelative = command.isLowercase
            var isFirst = true
            repeat {
                let origin = isRelative ? builder.point : .zero
                func at(_ values: [Double], _ index: Int) -> CGPoint {
                    CGPoint(x: origin.x + values[index], y: origin.y + values[index + 1])
                }
                var cubicControl: CGPoint?
                var quadraticControl: CGPoint?

                switch command.lowercased() {
                case "m":
                    guard let n = scanner.numbers(2) else { return }
                    // Coordinates after the first are lines.
                    if isFirst {
                        builder.move(to: at(n, 0), transform: transform)
                    } else {
                        builder.line(to: at(n, 0), transform: transform)
                    }
                case "l":
                    guard let n = scanner.numbers(2) else { return }
                    builder.line(to: at(n, 0), transform: transform)
                case "h":
                    guard let x = scanner.number() else { return }
                    builder.line(to: CGPoint(x: origin.x + x, y: builder.point.y), transform: transform)
                case "v":
                    guard let y = scanner.number() else { return }
                    builder.line(to: CGPoint(x: builder.point.x, y: origin.y + y), transform: transform)
                case "c":
                    guard let n = scanner.numbers(6) else { return }
                    cubicControl = at(n, 2)
                    builder.cubic(to: at(n, 4), control1: at(n, 0), control2: at(n, 2), transform: transform)
                case "s":
                    guard let n = scanner.numbers(4) else { return }
                    let reflected = reflection(of: lastCubicControl, about: builder.point)
                    cubicControl = at(n, 0)
                    builder.cubic(to: at(n, 2), control1: reflected, control2: at(n, 0), transform: transform)
                case "q":
                    guard let n = scanner.numbers(4) else { return }
                    quadraticControl = at(n, 0)
                    builder.quadratic(to: at(n, 2), control: at(n, 0), transform: transform)
                case "t":
                    guard let n = scanner.numbers(2) else { return }
                    let reflected = reflection(of: lastQuadraticControl, about: builder.point)
                    quadraticControl = reflected
                    builder.quadratic(to: at(n, 0), control: reflected, transform: transform)
                case "a":
                    guard let radii = scanner.numbers(3),
                          let large = scanner.flag(),
                          let sweep = scanner.flag(),
                          let n = scanner.numbers(2) else { return }
                    arc(
                        to: at(n, 0),
                        radii: CGSize(width: abs(radii[0]), height: abs(radii[1])),
                        rotation: radii[2] * .pi / 180,
                        largeArc: large,
                        sweep: sweep,
                        builder: &builder,
                        transform: transform
                    )
                case "z":
                    builder.close(transform: transform)
                default:
                    return
                }

                lastCubicControl = cubicControl
                lastQuadraticControl = quadraticControl
                isFirst = false
                // More numbers with no new letter repeat the command, except
                // after a close, where they are a mistake.
                if command.lowercased() == "z" { break }
            } while !scanner.isAtEnd && scanner.peekLetter() == nil
        }
    }

    private static func reflection(of control: CGPoint?, about point: CGPoint) -> CGPoint {
        guard let control else { return point }
        return CGPoint(x: 2 * point.x - control.x, y: 2 * point.y - control.y)
    }

    /// An elliptical arc as Béziers of at most a quarter turn each, by the
    /// endpoint-to-centre conversion of the SVG specification.
    static func arc(
        to end: CGPoint,
        radii: CGSize,
        rotation: Double,
        largeArc: Bool,
        sweep: Bool,
        builder: inout VectorPathBuilder,
        transform: CGAffineTransform
    ) {
        let start = builder.point
        guard start != end else { return }
        var rx = radii.width
        var ry = radii.height
        guard rx > 0, ry > 0 else {
            builder.line(to: end, transform: transform)
            return
        }

        let cosine = cos(rotation)
        let sine = sin(rotation)
        let dx = (start.x - end.x) / 2
        let dy = (start.y - end.y) / 2
        let x1 = cosine * dx + sine * dy
        let y1 = -sine * dx + cosine * dy

        // Radii too small to span the chord grow until they do.
        let lambda = x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry)
        if lambda > 1 {
            rx *= lambda.squareRoot()
            ry *= lambda.squareRoot()
        }

        let numerator = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var factor = denominator > 0 ? max(0, numerator / denominator).squareRoot() : 0
        if largeArc == sweep { factor = -factor }
        let cx1 = factor * rx * y1 / ry
        let cy1 = -factor * ry * x1 / rx
        let center = CGPoint(
            x: cosine * cx1 - sine * cy1 + (start.x + end.x) / 2,
            y: sine * cx1 + cosine * cy1 + (start.y + end.y) / 2
        )

        let startAngle = atan2((y1 - cy1) / ry, (x1 - cx1) / rx)
        let endAngle = atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx)
        var delta = endAngle - startAngle
        if sweep, delta < 0 { delta += 2 * .pi }
        if !sweep, delta > 0 { delta -= 2 * .pi }

        func point(_ angle: Double) -> CGPoint {
            let x = rx * cos(angle)
            let y = ry * sin(angle)
            return CGPoint(x: center.x + cosine * x - sine * y, y: center.y + sine * x + cosine * y)
        }
        func tangent(_ angle: Double) -> CGVector {
            let x = -rx * sin(angle)
            let y = ry * cos(angle)
            return CGVector(dx: cosine * x - sine * y, dy: sine * x + cosine * y)
        }

        let pieces = max(1, Int((abs(delta) / (.pi / 2) - 1e-9).rounded(.up)))
        let step = delta / Double(pieces)
        let handle = 4.0 / 3.0 * tan(step / 4)
        for piece in 0..<pieces {
            let a0 = startAngle + step * Double(piece)
            let a1 = a0 + step
            let p0 = point(a0)
            let p3 = piece == pieces - 1 ? end : point(a1)
            let t0 = tangent(a0)
            let t1 = tangent(a1)
            builder.cubic(
                to: p3,
                control1: CGPoint(x: p0.x + handle * t0.dx, y: p0.y + handle * t0.dy),
                control2: CGPoint(x: p3.x - handle * t1.dx, y: p3.y - handle * t1.dy),
                transform: transform
            )
        }
    }
}
