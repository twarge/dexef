// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

/// Reads the shapes and text of an SVG. Gradients, filters, masks, clipping
/// and embedded pictures are not drawings and are left behind; a shape filled
/// with a gradient keeps its outline.
enum SVGVectorReader {
    /// Millimetres per CSS pixel.
    static let scale = 25.4 / 96.0

    static func drawing(from data: Data) throws -> VectorDrawing {
        let builder = SVGTreeBuilder()
        let parser = XMLParser(data: data)
        parser.delegate = builder
        parser.shouldResolveExternalEntities = false
        // A file cut short still yields the elements that were complete.
        _ = parser.parse()
        guard let root = builder.root, root.name == "svg" else {
            throw VectorImportError.unreadable("SVG")
        }

        var renderer = SVGRenderer(ids: builder.ids, styleSheet: builder.styleSheet)
        renderer.render(root: root)
        guard !renderer.drawing.isEmpty else {
            throw VectorImportError.nothingToConvert("SVG")
        }
        return renderer.drawing
    }
}

// MARK: - The element tree

final class SVGNode {
    enum Child {
        case element(SVGNode)
        case text(String)
    }

    let name: String
    let attributes: [String: String]
    var children: [Child] = []
    weak var parent: SVGNode?

    init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }

    var id: String? { attributes["id"] }

    var elements: [SVGNode] {
        children.compactMap { child in
            if case let .element(node) = child { return node }
            return nil
        }
    }

    var text: String {
        children.map { child in
            switch child {
            case let .text(text): return text
            case let .element(node): return node.text
            }
        }.joined()
    }
}

private final class SVGTreeBuilder: NSObject, XMLParserDelegate {
    var root: SVGNode?
    var ids: [String: SVGNode] = [:]
    var styleSheet = SVGStyleSheet()
    private var open: [SVGNode] = []

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        // `svg:rect` is `rect`; attribute prefixes are kept, since
        // `inkscape:label` and `xlink:href` are told apart by them.
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        let node = SVGNode(name: name, attributes: attributes)
        node.parent = open.last
        open.last?.children.append(.element(node))
        if root == nil { root = node }
        if let id = node.id, ids[id] == nil { ids[id] = node }
        open.append(node)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        guard let node = open.popLast() else { return }
        if node.name == "style" {
            styleSheet.add(css: node.text)
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        open.last?.children.append(.text(string))
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let text = String(data: CDATABlock, encoding: .utf8) {
            open.last?.children.append(.text(text))
        }
    }
}

// MARK: - Rendering

private struct SVGStyle {
    var fill = SVGPaint.color(.black)
    var stroke = SVGPaint.none
    var color = VectorColor.black
    var fontSize = 16.0
    var anchor = VectorText.Anchor.start
    var isVisible = true

    mutating func apply(_ properties: [String: String]) {
        if let value = properties["color"], let parsed = SVGColor.parse(value) {
            color = parsed
        }
        if let value = properties["fill"], let paint = SVGPaint.parse(value, currentColor: color) {
            fill = paint
        }
        if let value = properties["stroke"], let paint = SVGPaint.parse(value, currentColor: color) {
            stroke = paint
        }
        if let value = properties["font-size"], let size = SVGLength.pixels(value, fontSize: fontSize, percentOf: fontSize), size > 0 {
            fontSize = size
        }
        switch properties["text-anchor"] {
        case "start": anchor = .start
        case "middle": anchor = .middle
        case "end": anchor = .end
        default: break
        }
        switch properties["visibility"] {
        case "hidden", "collapse": isVisible = false
        case "visible": isVisible = true
        default: break
        }
    }
}

private struct SVGRenderer {
    let ids: [String: SVGNode]
    let styleSheet: SVGStyleSheet
    var drawing = VectorDrawing()
    /// The size percentages are of.
    private var viewport = CGSize.zero

    /// The properties that may be written as attributes as well as in CSS.
    private static let presentationAttributes = [
        "fill", "stroke", "color", "display", "visibility", "font-size", "text-anchor",
    ]

    /// Elements that draw nothing where they stand: definitions, effects and
    /// what is not a drawing.
    private static let unrendered: Set<String> = [
        "defs", "symbol", "clipPath", "mask", "pattern", "marker", "linearGradient", "radialGradient",
        "filter", "style", "script", "metadata", "title", "desc", "foreignObject", "image", "namedview",
    ]

    init(ids: [String: SVGNode], styleSheet: SVGStyleSheet) {
        self.ids = ids
        self.styleSheet = styleSheet
    }

    mutating func render(root: SVGNode) {
        var box: CGRect?
        if let viewBox = root.attributes["viewBox"] {
            var scanner = SVGNumberScanner(viewBox)
            if let n = scanner.numbers(4), n[2] > 0, n[3] > 0 {
                box = CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
            }
        }
        var width = SVGLength.pixels(root.attributes["width"])
        var height = SVGLength.pixels(root.attributes["height"])

        // User units to pixels: the view box stretched over the stated size.
        var toPixels = CGAffineTransform.identity
        if let box {
            if width == nil, let height { width = height * box.width / box.height }
            if height == nil, let width { height = width * box.height / box.width }
            let size = CGSize(width: width ?? box.width, height: height ?? box.height)
            let factor = min(size.width / box.width, size.height / box.height)
            toPixels = CGAffineTransform(translationX: -box.minX, y: -box.minY)
                .concatenating(CGAffineTransform(scaleX: factor, y: factor))
            viewport = box.size
            height = size.height
        } else {
            viewport = CGSize(width: width ?? 0, height: height ?? 0)
        }

        // Pixels, y down, to millimetres, y up.
        let scale = SVGVectorReader.scale
        let toDrawing = CGAffineTransform(a: scale, b: 0, c: 0, d: -scale, tx: 0, ty: (height ?? 0) * scale)
        var style = SVGStyle()
        guard properties(of: root, style: &style) != nil else { return }
        renderChildren(of: root, transform: toPixels.concatenating(toDrawing), style: style, layer: "0", depth: 0)
    }

    /// The element's own properties, applied to `style`. Nil when the
    /// element, and so everything in it, is not displayed.
    private func properties(of node: SVGNode, style: inout SVGStyle) -> [String: String]? {
        var properties: [String: String] = [:]
        for name in Self.presentationAttributes {
            if let value = node.attributes[name] {
                properties[name] = value
            }
        }
        if !styleSheet.isEmpty {
            let classes = node.attributes["class"]?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
            properties.merge(styleSheet.declarations(tag: node.name, classes: classes, id: node.id)) { _, new in new }
        }
        if let inline = node.attributes["style"] {
            properties.merge(SVGStyleSheet.declarations(inline)) { _, new in new }
        }
        if properties["display"]?.lowercased() == "none" {
            return nil
        }
        style.apply(properties)
        return properties
    }

    private mutating func renderChildren(
        of node: SVGNode,
        transform: CGAffineTransform,
        style: SVGStyle,
        layer: String,
        depth: Int
    ) {
        for child in node.elements {
            render(child, transform: transform, style: style, layer: layer, depth: depth)
        }
    }

    private mutating func render(
        _ node: SVGNode,
        transform parentTransform: CGAffineTransform,
        style parentStyle: SVGStyle,
        layer parentLayer: String,
        depth: Int,
        isReferenced: Bool = false
    ) {
        guard depth < 64, isReferenced || !Self.unrendered.contains(node.name) else { return }
        var style = parentStyle
        guard properties(of: node, style: &style) != nil else { return }
        let transform = SVGTransform.parse(node.attributes["transform"]).concatenating(parentTransform)
        let fontSize = style.fontSize
        func length(_ name: String, of whole: Double) -> Double {
            SVGLength.pixels(node.attributes[name], fontSize: fontSize, percentOf: whole) ?? 0
        }

        switch node.name {
        case "g", "a", "switch", "svg", "symbol":
            var groupTransform = transform
            if node.name == "svg" {
                groupTransform = CGAffineTransform(
                    translationX: length("x", of: viewport.width),
                    y: length("y", of: viewport.height)
                ).concatenating(transform)
            }
            renderChildren(
                of: node,
                transform: groupTransform,
                style: style,
                layer: layerName(of: node) ?? parentLayer,
                depth: depth + 1
            )

        case "use":
            guard let reference = node.attributes["href"] ?? node.attributes["xlink:href"],
                  reference.hasPrefix("#"),
                  let target = ids[String(reference.dropFirst())] else { return }
            // No element may be drawn inside itself.
            var ancestor: SVGNode? = node
            while let current = ancestor {
                if current === target { return }
                ancestor = current.parent
            }
            let placed = CGAffineTransform(
                translationX: length("x", of: viewport.width),
                y: length("y", of: viewport.height)
            ).concatenating(transform)
            render(target, transform: placed, style: style, layer: parentLayer, depth: depth + 1, isReferenced: true)

        case "path":
            var builder = VectorPathBuilder()
            SVGPathData.append(node.attributes["d"] ?? "", to: &builder, transform: transform)
            add(path: &builder, style: style, layer: parentLayer)

        case "rect":
            let width = length("width", of: viewport.width)
            let height = length("height", of: viewport.height)
            guard width > 0, height > 0 else { return }
            let x = length("x", of: viewport.width)
            let y = length("y", of: viewport.height)
            // One corner radius given stands for both.
            var rx = SVGLength.pixels(node.attributes["rx"], fontSize: fontSize, percentOf: viewport.width)
            var ry = SVGLength.pixels(node.attributes["ry"], fontSize: fontSize, percentOf: viewport.height)
            rx = rx ?? ry
            ry = ry ?? rx
            let cornerX = min(max(rx ?? 0, 0), width / 2)
            let cornerY = min(max(ry ?? 0, 0), height / 2)

            var builder = VectorPathBuilder()
            if cornerX > 0, cornerY > 0 {
                let radii = CGSize(width: cornerX, height: cornerY)
                func corner(_ point: CGPoint) {
                    SVGPathData.arc(to: point, radii: radii, rotation: 0, largeArc: false, sweep: true, builder: &builder, transform: transform)
                }
                builder.move(to: CGPoint(x: x + cornerX, y: y), transform: transform)
                builder.line(to: CGPoint(x: x + width - cornerX, y: y), transform: transform)
                corner(CGPoint(x: x + width, y: y + cornerY))
                builder.line(to: CGPoint(x: x + width, y: y + height - cornerY), transform: transform)
                corner(CGPoint(x: x + width - cornerX, y: y + height))
                builder.line(to: CGPoint(x: x + cornerX, y: y + height), transform: transform)
                corner(CGPoint(x: x, y: y + height - cornerY))
                builder.line(to: CGPoint(x: x, y: y + cornerY), transform: transform)
                corner(CGPoint(x: x + cornerX, y: y))
                builder.close(transform: transform)
            } else {
                builder.rectangle(CGRect(x: x, y: y, width: width, height: height), transform: transform)
            }
            add(path: &builder, style: style, layer: parentLayer)

        case "circle", "ellipse":
            let diagonal = hypot(viewport.width, viewport.height) / 2.0.squareRoot()
            let rx = node.name == "circle" ? length("r", of: diagonal) : length("rx", of: viewport.width)
            let ry = node.name == "circle" ? rx : length("ry", of: viewport.height)
            guard rx > 0, ry > 0 else { return }
            let center = CGPoint(x: length("cx", of: viewport.width), y: length("cy", of: viewport.height))
            guard let kind = VectorGeometry.roundShape(
                center: center.applying(transform),
                a: CGVector(dx: transform.a * rx, dy: transform.b * rx),
                b: CGVector(dx: transform.c * ry, dy: transform.d * ry)
            ) else { return }
            add(kind, style: style, layer: parentLayer)

        case "line":
            var builder = VectorPathBuilder()
            builder.move(to: CGPoint(x: length("x1", of: viewport.width), y: length("y1", of: viewport.height)), transform: transform)
            builder.line(to: CGPoint(x: length("x2", of: viewport.width), y: length("y2", of: viewport.height)), transform: transform)
            // A line has no inside, so only its stroke can show.
            style.fill = .none
            add(path: &builder, style: style, layer: parentLayer)

        case "polyline", "polygon":
            var scanner = SVGNumberScanner(node.attributes["points"] ?? "")
            let n = scanner.allNumbers()
            guard n.count >= 4 else { return }
            var builder = VectorPathBuilder()
            builder.move(to: CGPoint(x: n[0], y: n[1]), transform: transform)
            for index in stride(from: 2, to: n.count - 1, by: 2) {
                builder.line(to: CGPoint(x: n[index], y: n[index + 1]), transform: transform)
            }
            if node.name == "polygon" {
                builder.close(transform: transform)
            }
            add(path: &builder, style: style, layer: parentLayer)

        case "text":
            renderText(node, transform: transform, style: style, layer: parentLayer)

        default:
            break
        }
    }

    // MARK: Shapes

    private mutating func add(path builder: inout VectorPathBuilder, style: SVGStyle, layer: String) {
        let subpaths = builder.take()
        guard !subpaths.isEmpty else { return }
        add(.path(subpaths), style: style, layer: layer)
    }

    private mutating func add(_ kind: VectorShape.Kind, style: SVGStyle, layer: String) {
        guard style.isVisible, style.stroke.isPainted || style.fill.isPainted else { return }
        // The edge takes the stroke's colour where there is one, since that
        // is the line the source drew.
        let paint = style.stroke.isPainted ? style.stroke : style.fill
        drawing.shapes.append(VectorShape(
            layer: layer,
            color: paint.color ?? .black,
            isFilled: style.fill.isPainted,
            kind: kind
        ))
    }

    // MARK: Text

    private struct TextRun {
        var position: CGPoint
        var string = ""
        var style: SVGStyle
    }

    private mutating func renderText(_ node: SVGNode, transform: CGAffineTransform, style: SVGStyle, layer: String) {
        func first(_ name: String, in node: SVGNode, fontSize: Double, of whole: Double) -> Double? {
            guard let value = node.attributes[name]?.split(whereSeparator: { $0 == "," || $0.isWhitespace }).first else { return nil }
            return SVGLength.pixels(String(value), fontSize: fontSize, percentOf: whole)
        }

        let start = CGPoint(
            x: first("x", in: node, fontSize: style.fontSize, of: viewport.width) ?? 0,
            y: first("y", in: node, fontSize: style.fontSize, of: viewport.height) ?? 0
        )
        var runs = [TextRun(position: start, style: style)]

        // A span that states where it goes starts a run of its own; one that
        // only restyles carries on in the run around it.
        func gather(_ node: SVGNode, style: SVGStyle, depth: Int) {
            for child in node.children {
                switch child {
                case let .text(text):
                    runs[runs.count - 1].string += text
                case let .element(span):
                    guard depth < 16, span.name == "tspan" || span.name == "a" || span.name == "textPath" else { continue }
                    var spanStyle = style
                    guard properties(of: span, style: &spanStyle) != nil else { continue }
                    let x = first("x", in: span, fontSize: spanStyle.fontSize, of: viewport.width)
                    let y = first("y", in: span, fontSize: spanStyle.fontSize, of: viewport.height)
                    let dy = first("dy", in: span, fontSize: spanStyle.fontSize, of: viewport.height)
                    if x != nil || y != nil || (dy ?? 0) != 0 {
                        let last = runs[runs.count - 1].position
                        runs.append(TextRun(
                            position: CGPoint(x: x ?? last.x, y: (y ?? last.y) + (dy ?? 0)),
                            style: spanStyle
                        ))
                    }
                    gather(span, style: spanStyle, depth: depth + 1)
                }
            }
        }
        gather(node, style: style, depth: 0)

        // The y axis was turned over on the way to the drawing, so text that
        // reads normally has a negative determinant here.
        let determinant = transform.a * transform.d - transform.b * transform.c
        guard determinant < 0 else { return }
        let factor = abs(determinant).squareRoot()
        let rotation = atan2(transform.b, transform.a) * 180 / .pi

        for run in runs where run.style.isVisible && (run.style.fill.isPainted || run.style.stroke.isPainted) {
            let string = run.string
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            guard !string.isEmpty else { continue }
            let paint = run.style.fill.isPainted ? run.style.fill : run.style.stroke
            drawing.shapes.append(VectorShape(
                layer: layer,
                color: paint.color ?? .black,
                isFilled: false,
                kind: .text(VectorText(
                    string: string,
                    origin: run.position.applying(transform),
                    height: run.style.fontSize * factor * 0.7,
                    rotation: rotation,
                    anchor: run.style.anchor
                ))
            ))
        }
    }

    // MARK: Layers

    /// The layer a group stands for: an Inkscape layer, or a named group at
    /// the top of the file, which is how other programs export theirs.
    private func layerName(of node: SVGNode) -> String? {
        guard node.name == "g" else { return nil }
        let label = node.attributes["inkscape:label"] ?? node.attributes["serif:id"] ?? node.attributes["data-name"]
        if node.attributes["inkscape:groupmode"] == "layer" {
            return label ?? node.id.map(Self.readable)
        }
        guard node.parent?.parent == nil else { return nil }
        if let label { return label }
        // An id like "g12" is one the program numbered, not a name.
        guard let id = node.id, !(id.hasPrefix("g") && id.dropFirst().allSatisfy(\.isNumber)) else { return nil }
        return Self.readable(id)
    }

    /// Illustrator writes the characters an id cannot hold as `_x5F_`.
    private static func readable(_ id: String) -> String {
        var result = ""
        var rest = Substring(id)
        while let marker = rest.range(of: "_x") {
            let digits = rest[marker.upperBound...].prefix(while: \.isHexDigit)
            let after = rest[marker.upperBound...].dropFirst(digits.count)
            if !digits.isEmpty, digits.count <= 4, after.hasPrefix("_"),
               let value = UInt32(digits, radix: 16), let scalar = Unicode.Scalar(value) {
                result += rest[..<marker.lowerBound]
                result.unicodeScalars.append(scalar)
                rest = after.dropFirst()
            } else {
                result += rest[..<marker.upperBound]
                rest = rest[marker.upperBound...]
            }
        }
        return result + rest
    }
}
