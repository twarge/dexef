// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

/// What the SVG and PDF readers produce and the DXF writer consumes: shapes in
/// millimetres, y up, every transform already applied.
struct VectorDrawing {
    var shapes: [VectorShape] = []

    var isEmpty: Bool { shapes.isEmpty }
}

struct VectorColor: Hashable {
    var red: UInt8
    var green: UInt8
    var blue: UInt8

    static let black = VectorColor(red: UInt8(0), green: 0, blue: 0)

    init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// Components in 0...1; anything outside is clamped.
    init(red: Double, green: Double, blue: Double) {
        func byte(_ value: Double) -> UInt8 {
            UInt8((min(max(value.isFinite ? value : 0, 0), 1) * 255).rounded())
        }
        self.init(red: byte(red), green: byte(green), blue: byte(blue))
    }

    init(gray: Double) {
        self.init(red: gray, green: gray, blue: gray)
    }

    init(cyan: Double, magenta: Double, yellow: Double, black: Double) {
        self.init(
            red: (1 - cyan) * (1 - black),
            green: (1 - magenta) * (1 - black),
            blue: (1 - yellow) * (1 - black)
        )
    }
}

struct VectorShape {
    var layer: String
    var color: VectorColor?
    /// The source painted the inside of the shape, not only its edge.
    var isFilled: Bool
    var kind: Kind

    enum Kind {
        case path([VectorSubpath])
        case circle(center: CGPoint, radius: Double)
        /// `majorAxis` runs from the centre to the end of the longer axis;
        /// `ratio` is the shorter axis over the longer.
        case ellipse(center: CGPoint, majorAxis: CGVector, ratio: Double)
        case text(VectorText)
    }
}

extension VectorShape {
    /// A box around the shape; for text, only its anchor.
    var bounds: CGRect {
        switch kind {
        case let .circle(center, radius):
            return CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        case let .ellipse(center, majorAxis, _):
            let radius = hypot(majorAxis.dx, majorAxis.dy)
            return CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        case let .text(text):
            return CGRect(origin: text.origin, size: .zero)
        case let .path(subpaths):
            var box = CGRect.null
            func add(_ point: CGPoint) {
                box = box.union(CGRect(origin: point, size: .zero))
            }
            for subpath in subpaths {
                add(subpath.start)
                for segment in subpath.segments {
                    if case let .cubic(control1, control2, _) = segment {
                        add(control1)
                        add(control2)
                    }
                    add(segment.end)
                }
            }
            return box
        }
    }
}

struct VectorSubpath {
    var start: CGPoint
    var segments: [VectorSegment] = []
    var isClosed = false

    var end: CGPoint { segments.last?.end ?? start }
}

extension VectorSubpath {
    /// The rectangle this subpath is, if it is one whose sides run along
    /// the axes.
    var asRectangle: CGRect? {
        var corners = [start]
        for segment in segments {
            guard case let .line(end) = segment else { return nil }
            corners.append(end)
        }
        if corners.count == 5, VectorGeometry.distance(corners[4], start) < VectorGeometry.coincidence {
            corners.removeLast()
        }
        guard corners.count == 4 else { return nil }
        // Each side changes x or y, never both, and the two take turns.
        for index in 0..<4 {
            let a = corners[index]
            let b = corners[(index + 1) % 4]
            let c = corners[(index + 2) % 4]
            let firstIsLevel = abs(a.y - b.y) < VectorGeometry.coincidence
            let secondIsLevel = abs(b.y - c.y) < VectorGeometry.coincidence
            guard firstIsLevel != secondIsLevel,
                  firstIsLevel || abs(a.x - b.x) < VectorGeometry.coincidence else { return nil }
        }
        let xs = corners.map(\.x)
        let ys = corners.map(\.y)
        guard let left = xs.min(), let right = xs.max(), let bottom = ys.min(), let top = ys.max(),
              right > left, top > bottom else { return nil }
        return CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
    }
}

enum VectorSegment {
    case line(CGPoint)
    case cubic(control1: CGPoint, control2: CGPoint, end: CGPoint)
    /// A circular arc from the previous point to `end`. `sweep` is in
    /// radians, positive counter-clockwise.
    case arc(center: CGPoint, radius: Double, sweep: Double, end: CGPoint)

    var end: CGPoint {
        switch self {
        case let .line(end): return end
        case let .cubic(_, _, end): return end
        case let .arc(_, _, _, end): return end
        }
    }
}

struct VectorText {
    enum Anchor {
        case start
        case middle
        case end
    }

    var string: String
    /// The anchor point on the baseline.
    var origin: CGPoint
    /// Capital height.
    var height: Double
    /// Degrees counter-clockwise.
    var rotation: Double
    var anchor: Anchor = .start
    /// How far the source's own font carried the pen along the baseline,
    /// when the reader knows it. It is only used to join runs into lines.
    var advance: Double?
}

/// Collects path commands into subpaths, applying a transform as it goes.
struct VectorPathBuilder {
    private(set) var subpaths: [VectorSubpath] = []
    private var current: VectorSubpath?
    /// The current point, in the caller's own coordinates.
    private(set) var point = CGPoint.zero
    private var subpathStart = CGPoint.zero

    var isEmpty: Bool { subpaths.isEmpty && current == nil }

    mutating func move(to target: CGPoint, transform: CGAffineTransform) {
        finishCurrent()
        current = VectorSubpath(start: target.applying(transform))
        point = target
        subpathStart = target
    }

    mutating func line(to target: CGPoint, transform: CGAffineTransform) {
        begin(transform)
        current?.segments.append(.line(target.applying(transform)))
        point = target
    }

    mutating func cubic(to target: CGPoint, control1: CGPoint, control2: CGPoint, transform: CGAffineTransform) {
        begin(transform)
        current?.segments.append(.cubic(
            control1: control1.applying(transform),
            control2: control2.applying(transform),
            end: target.applying(transform)
        ))
        point = target
    }

    mutating func quadratic(to target: CGPoint, control: CGPoint, transform: CGAffineTransform) {
        let start = point
        let control1 = CGPoint(x: start.x + (control.x - start.x) * 2 / 3, y: start.y + (control.y - start.y) * 2 / 3)
        let control2 = CGPoint(x: target.x + (control.x - target.x) * 2 / 3, y: target.y + (control.y - target.y) * 2 / 3)
        cubic(to: target, control1: control1, control2: control2, transform: transform)
    }

    mutating func close(transform: CGAffineTransform) {
        guard var subpath = current else { return }
        if VectorGeometry.distance(subpath.end, subpath.start) > VectorGeometry.coincidence {
            subpath.segments.append(.line(subpath.start))
        }
        subpath.isClosed = true
        current = subpath
        finishCurrent()
        // A command after a close starts again from the subpath's first point.
        point = subpathStart
    }

    mutating func rectangle(_ rect: CGRect, transform: CGAffineTransform) {
        move(to: CGPoint(x: rect.minX, y: rect.minY), transform: transform)
        line(to: CGPoint(x: rect.maxX, y: rect.minY), transform: transform)
        line(to: CGPoint(x: rect.maxX, y: rect.maxY), transform: transform)
        line(to: CGPoint(x: rect.minX, y: rect.maxY), transform: transform)
        close(transform: transform)
    }

    /// Adds the contours of a glyph. Each is closed, as filling it would
    /// close it, whether or not the font troubled to.
    mutating func addContours(of path: CGPath, transform: CGAffineTransform) {
        path.applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint:
                close(transform: transform)
                move(to: points[0], transform: transform)
            case .addLineToPoint:
                line(to: points[0], transform: transform)
            case .addQuadCurveToPoint:
                quadratic(to: points[1], control: points[0], transform: transform)
            case .addCurveToPoint:
                cubic(to: points[2], control1: points[0], control2: points[1], transform: transform)
            case .closeSubpath:
                close(transform: transform)
            @unknown default:
                break
            }
        }
        close(transform: transform)
    }

    /// The finished subpaths; the builder is left empty.
    mutating func take() -> [VectorSubpath] {
        finishCurrent()
        defer { subpaths = [] }
        return subpaths
    }

    private mutating func begin(_ transform: CGAffineTransform) {
        if current == nil {
            current = VectorSubpath(start: point.applying(transform))
            subpathStart = point
        }
    }

    private mutating func finishCurrent() {
        if let subpath = current, !subpath.segments.isEmpty {
            subpaths.append(subpath)
        }
        current = nil
    }
}

enum VectorGeometry {
    /// Two points this close, in millimetres, are one point.
    static let coincidence = 1e-6

    static func distance(_ a: CGPoint, _ b: CGPoint) -> Double {
        hypot(a.x - b.x, a.y - b.y)
    }

    static func cubicPoint(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, _ t: Double) -> CGPoint {
        let u = 1 - t
        let a = u * u * u
        let b = 3 * u * u * t
        let c = 3 * u * t * t
        let d = t * t * t
        return CGPoint(
            x: a * p0.x + b * p1.x + c * p2.x + d * p3.x,
            y: a * p0.y + b * p1.y + c * p2.y + d * p3.y
        )
    }

    /// The circle a transformed unit circle becomes, or the ellipse. `a` and
    /// `b` are the images of the unit x and y vectors.
    static func roundShape(center: CGPoint, a: CGVector, b: CGVector) -> VectorShape.Kind? {
        let aa = a.dx * a.dx + a.dy * a.dy
        let bb = b.dx * b.dx + b.dy * b.dy
        let ab = a.dx * b.dx + a.dy * b.dy
        // |a cos t + b sin t| is longest and shortest a quarter turn apart.
        let angle = 0.5 * atan2(2 * ab, aa - bb)
        func axis(_ t: Double) -> CGVector {
            CGVector(dx: a.dx * cos(t) + b.dx * sin(t), dy: a.dy * cos(t) + b.dy * sin(t))
        }
        var major = axis(angle)
        var minor = axis(angle + .pi / 2)
        var majorLength = hypot(major.dx, major.dy)
        var minorLength = hypot(minor.dx, minor.dy)
        if minorLength > majorLength {
            swap(&major, &minor)
            swap(&majorLength, &minorLength)
        }
        guard majorLength.isFinite, majorLength > coincidence, minorLength > coincidence else { return nil }
        let ratio = minorLength / majorLength
        if ratio > 0.99999 {
            return .circle(center: center, radius: majorLength)
        }
        return .ellipse(center: center, majorAxis: major, ratio: ratio)
    }
}

// MARK: - Arcs and lines hiding in Béziers

extension VectorSubpath {
    /// PDF has no arc, and SVG path arcs are turned into Béziers on the way
    /// in, so a circle arrives as four curves. This puts back every arc and
    /// straight line that a curve only approximated, which is what a laser
    /// cutter or a CAM program wants to be given.
    func recoveringArcsAndLines() -> VectorSubpath {
        var result = VectorSubpath(start: start, isClosed: isClosed)
        var previous = start
        for segment in segments {
            defer { previous = segment.end }
            guard case let .cubic(control1, control2, end) = segment else {
                result.segments.append(segment)
                continue
            }
            if Self.isStraight(previous, control1, control2, end) {
                if VectorGeometry.distance(previous, end) > VectorGeometry.coincidence {
                    result.segments.append(.line(end))
                }
            } else if let arc = Self.arc(previous, control1, control2, end) {
                result.segments.append(arc)
            } else {
                result.segments.append(segment)
            }
        }
        return result
    }

    /// The whole circle this subpath is, if it is one.
    var asCircle: (center: CGPoint, radius: Double)? {
        guard isClosed, segments.count >= 2 else { return nil }
        var total = 0.0
        var first: (center: CGPoint, radius: Double)?
        for segment in segments {
            guard case let .arc(center, radius, sweep, _) = segment else { return nil }
            if let first {
                let tolerance = max(first.radius * 1e-3, VectorGeometry.coincidence)
                guard VectorGeometry.distance(center, first.center) < tolerance,
                      abs(radius - first.radius) < tolerance,
                      (sweep > 0) == (total > 0) else { return nil }
            } else {
                first = (center, radius)
            }
            total += sweep
        }
        guard let first, abs(abs(total) - 2 * .pi) < 1e-3 else { return nil }
        return first
    }

    private static func isStraight(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint) -> Bool {
        let chord = VectorGeometry.distance(p0, p3)
        guard chord > VectorGeometry.coincidence else {
            // A curve that ends where it began is a loop unless it never left.
            return VectorGeometry.distance(p0, p1) < VectorGeometry.coincidence
                && VectorGeometry.distance(p0, p2) < VectorGeometry.coincidence
        }
        let dx = (p3.x - p0.x) / chord
        let dy = (p3.y - p0.y) / chord
        let tolerance = max(chord * 1e-5, VectorGeometry.coincidence)
        for control in [p1, p2] {
            let offset = abs((control.x - p0.x) * dy - (control.y - p0.y) * dx)
            let along = (control.x - p0.x) * dx + (control.y - p0.y) * dy
            guard offset < tolerance, along > -tolerance, along < chord + tolerance else { return false }
        }
        return true
    }

    private static func arc(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint) -> VectorSegment? {
        let chord = VectorGeometry.distance(p0, p3)
        let t0 = CGVector(dx: p1.x - p0.x, dy: p1.y - p0.y)
        let t3 = CGVector(dx: p3.x - p2.x, dy: p3.y - p2.y)
        let l0 = hypot(t0.dx, t0.dy)
        let l3 = hypot(t3.dx, t3.dy)
        guard chord > VectorGeometry.coincidence, l0 > chord * 1e-6, l3 > chord * 1e-6 else { return nil }

        // The centre lies on the normal at each end. Where the normals are
        // parallel the curve is a half circle and the centre is mid-chord.
        let n0 = CGVector(dx: -t0.dy / l0, dy: t0.dx / l0)
        let n3 = CGVector(dx: -t3.dy / l3, dy: t3.dx / l3)
        let cross = n0.dx * n3.dy - n0.dy * n3.dx
        let center: CGPoint
        if abs(cross) < 1e-9 {
            center = CGPoint(x: (p0.x + p3.x) / 2, y: (p0.y + p3.y) / 2)
        } else {
            let s = ((p3.x - p0.x) * n3.dy - (p3.y - p0.y) * n3.dx) / cross
            center = CGPoint(x: p0.x + n0.dx * s, y: p0.y + n0.dy * s)
        }

        let radius = VectorGeometry.distance(center, p0)
        // A curve this flat has its centre too far away to be found exactly.
        guard radius.isFinite, radius > VectorGeometry.coincidence, radius < chord * 50 else { return nil }
        let tolerance = radius * 1e-3
        guard abs(VectorGeometry.distance(center, p3) - radius) < tolerance else { return nil }
        for t in [0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.875] {
            let point = VectorGeometry.cubicPoint(p0, p1, p2, p3, t)
            guard abs(VectorGeometry.distance(center, point) - radius) < tolerance else { return nil }
        }

        // The end tangents must be the circle's own, or a curve that merely
        // crosses the circle at the sample points would pass.
        let r0 = CGVector(dx: (p0.x - center.x) / radius, dy: (p0.y - center.y) / radius)
        let r3 = CGVector(dx: (p3.x - center.x) / radius, dy: (p3.y - center.y) / radius)
        guard abs(r0.dx * t0.dx + r0.dy * t0.dy) < l0 * 1e-2,
              abs(r3.dx * t3.dx + r3.dy * t3.dy) < l3 * 1e-2 else { return nil }

        let turn = r0.dx * t0.dy - r0.dy * t0.dx
        guard turn != 0 else { return nil }
        let startAngle = atan2(r0.dy, r0.dx)
        let endAngle = atan2(r3.dy, r3.dx)
        var sweep = endAngle - startAngle
        if turn > 0 {
            while sweep <= 0 { sweep += 2 * .pi }
        } else {
            while sweep >= 0 { sweep -= 2 * .pi }
        }
        // One Bézier cannot follow more than a half circle this closely.
        guard abs(sweep) < .pi * 1.01 else { return nil }
        return .arc(center: center, radius: radius, sweep: sweep, end: p3)
    }
}

// MARK: - Joining text runs

extension VectorDrawing {
    /// A PDF often shows a line of text a word, or a letter, at a time. Runs
    /// that follow one another along one baseline become one text again.
    mutating func joinTextRuns() {
        var joined: [VectorShape] = []
        for shape in shapes {
            guard case let .text(next) = shape.kind,
                  let last = joined.last,
                  case var .text(text) = last.kind,
                  last.layer == shape.layer,
                  last.color == shape.color,
                  let advance = text.advance,
                  text.anchor == .start, next.anchor == .start,
                  abs(text.height - next.height) < text.height * 0.02,
                  abs(text.rotation - next.rotation) < 0.01 else {
                joined.append(shape)
                continue
            }

            let angle = text.rotation * .pi / 180
            let dx = next.origin.x - text.origin.x
            let dy = next.origin.y - text.origin.y
            let along = dx * cos(angle) + dy * sin(angle)
            let across = -dx * sin(angle) + dy * cos(angle)
            let gap = along - advance
            // The advance is an estimate where the font does not state its
            // widths, and may overshoot. A run that starts anywhere along the
            // one before it, on its baseline, continues it.
            guard abs(across) < text.height * 0.1, along > 0, gap < text.height * 1.5 else {
                joined.append(shape)
                continue
            }

            if gap > text.height * 0.2, !text.string.hasSuffix(" "), !next.string.hasPrefix(" ") {
                text.string += " "
            }
            text.string += next.string
            text.advance = next.advance.map { along + $0 }
            joined[joined.count - 1].kind = .text(text)
        }
        shapes = joined
    }
}

// MARK: - Clipping to a page

extension VectorShape {
    /// The shape as far as it lies inside `rect`. A path that crosses the
    /// edge is cut there, its curves first becoming short straight lines;
    /// circles, ellipses and text that cross it are kept whole.
    func clipped(to rect: CGRect) -> VectorShape? {
        let box = bounds
        guard !box.isNull, rect.insetBy(dx: -0.01, dy: -0.01).intersects(box.insetBy(dx: -0.01, dy: -0.01)) else {
            return nil
        }
        guard case let .path(subpaths) = kind else { return self }

        var pieces: [VectorSubpath] = []
        var wasCut = false
        let inside = rect.insetBy(dx: -0.01, dy: -0.01)
        for whole in subpaths {
            // A subpath that stays on the page keeps its curves. The curve
            // itself is tested, since its control points may lie off a page
            // it never leaves.
            var points = [whole.start]
            var reached = whole.start
            for segment in whole.segments {
                if case let .cubic(control1, control2, end) = segment {
                    for step in 1..<8 {
                        points.append(VectorGeometry.cubicPoint(reached, control1, control2, end, Double(step) / 8))
                    }
                }
                points.append(segment.end)
                reached = segment.end
            }
            guard !points.allSatisfy(inside.contains) else {
                pieces.append(whole)
                continue
            }

            var subpath = VectorSubpath(start: whole.start, isClosed: whole.isClosed)
            var from = whole.start
            for segment in whole.segments {
                switch segment {
                case let .cubic(control1, control2, end):
                    for step in 1...24 {
                        subpath.segments.append(.line(VectorGeometry.cubicPoint(from, control1, control2, end, Double(step) / 24)))
                    }
                case let .arc(_, _, _, end), let .line(end):
                    subpath.segments.append(.line(end))
                }
                from = segment.end
            }

            var kept: [VectorSubpath] = []
            var previous = subpath.start
            for segment in subpath.segments {
                defer { previous = segment.end }
                guard let (from, to) = Self.clip(previous, segment.end, to: rect) else { continue }
                if let last = kept.last, VectorGeometry.distance(last.end, from) < VectorGeometry.coincidence {
                    kept[kept.count - 1].segments.append(.line(to))
                } else {
                    kept.append(VectorSubpath(start: from, segments: [.line(to)]))
                }
            }
            if kept.count == 1, subpath.isClosed,
               kept[0].segments.count == subpath.segments.count,
               VectorGeometry.distance(kept[0].start, subpath.start) < VectorGeometry.coincidence {
                // Nothing was cut away.
                pieces.append(subpath)
            } else {
                wasCut = true
                pieces += kept
            }
        }

        guard !pieces.isEmpty else { return nil }
        var result = self
        result.kind = .path(pieces)
        // What is left of a cut outline no longer encloses anything.
        if wasCut { result.isFilled = false }
        return result
    }

    /// The part of a segment inside a rectangle, by Liang and Barsky's method.
    private static func clip(_ a: CGPoint, _ b: CGPoint, to rect: CGRect) -> (CGPoint, CGPoint)? {
        let dx = b.x - a.x
        let dy = b.y - a.y
        var enter = 0.0
        var leave = 1.0
        for (p, q) in [(-dx, a.x - rect.minX), (dx, rect.maxX - a.x), (-dy, a.y - rect.minY), (dy, rect.maxY - a.y)] {
            if p == 0 {
                if q < 0 { return nil }
            } else if p < 0 {
                enter = max(enter, q / p)
            } else {
                leave = min(leave, q / p)
            }
        }
        guard enter <= leave else { return nil }
        let from = enter == 0 ? a : CGPoint(x: a.x + dx * enter, y: a.y + dy * enter)
        let to = leave == 1 ? b : CGPoint(x: a.x + dx * leave, y: a.y + dy * leave)
        guard VectorGeometry.distance(from, to) > VectorGeometry.coincidence else { return nil }
        return (from, to)
    }
}
