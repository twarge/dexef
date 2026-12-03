// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import simd

/// Finds the entity at a point of the drawing: the one a click selects.
struct EntityPicker {
    private struct Segment {
        let start: SIMD2<Float>
        let end: SIMD2<Float>
        let entity: Int
    }

    private struct Fill {
        let loops: [[SIMD2<Float>]]
        let min: SIMD2<Float>
        let max: SIMD2<Float>
        let entity: Int

        var area: Float { (max.x - min.x) * (max.y - min.y) }
    }

    private let segments: [Segment]
    private let points: [RenderPoint]
    private let textBoxes: [RenderTextBox]
    private let fills: [Fill]

    /// Every entity with something of it showing.
    let entities: Set<Int>

    init(geometry: RenderGeometry) {
        segments = geometry.segments.compactMap { segment in
            segment.entity.map { Segment(start: segment.start, end: segment.end, entity: $0) }
        }
        points = geometry.points.filter { $0.entity != nil }
        textBoxes = geometry.textBoxes
        fills = geometry.filledPolygons.compactMap { polygon in
            guard let entity = polygon.entity,
                  let first = polygon.boundaryLoops.first?.first else {
                return nil
            }
            var bounds = DXFBounds(point: first)
            for point in polygon.boundaryLoops.joined() {
                bounds.include(point)
            }
            return Fill(loops: polygon.boundaryLoops, min: bounds.min, max: bounds.max, entity: entity)
        }

        var entities = Set(segments.map(\.entity))
        entities.formUnion(points.compactMap(\.entity))
        entities.formUnion(textBoxes.map(\.entity))
        entities.formUnion(fills.map(\.entity))
        self.entities = entities
    }

    /// The entity at `point`, to within `tolerance`, both in the drawing's
    /// units. A line under the point is taken before a text around it, and
    /// a text before a filled area: the thing hardest to hit comes first.
    /// Of two texts or two fills the smaller is taken, so that one lying on
    /// another can still be reached.
    func entity(at point: SIMD2<Float>, tolerance: Float) -> Int? {
        var nearest: (entity: Int, distance: Float)?
        func offer(_ entity: Int, _ distance: Float) {
            if distance <= tolerance, distance < nearest?.distance ?? .infinity {
                nearest = (entity, distance)
            }
        }

        for segment in segments {
            guard min(segment.start.x, segment.end.x) - tolerance <= point.x,
                  max(segment.start.x, segment.end.x) + tolerance >= point.x,
                  min(segment.start.y, segment.end.y) - tolerance <= point.y,
                  max(segment.start.y, segment.end.y) + tolerance >= point.y else {
                continue
            }
            offer(segment.entity, Self.distance(from: point, toSegmentFrom: segment.start, to: segment.end))
        }
        for candidate in points {
            if let entity = candidate.entity {
                offer(entity, simd_distance(point, candidate.center))
            }
        }
        if let nearest {
            return nearest.entity
        }

        let text = textBoxes
            .filter { $0.min.x <= point.x && $0.max.x >= point.x && $0.min.y <= point.y && $0.max.y >= point.y }
            .min { ($0.max.x - $0.min.x) * ($0.max.y - $0.min.y) < ($1.max.x - $1.min.x) * ($1.max.y - $1.min.y) }
        if let text {
            return text.entity
        }

        return fills
            .filter { $0.min.x <= point.x && $0.max.x >= point.x && $0.min.y <= point.y && $0.max.y >= point.y }
            .filter { Self.isInside(point, loops: $0.loops) }
            .min { $0.area < $1.area }?
            .entity
    }

    private static func distance(from point: SIMD2<Float>, toSegmentFrom start: SIMD2<Float>, to end: SIMD2<Float>) -> Float {
        let delta = end - start
        let lengthSquared = simd_length_squared(delta)
        guard lengthSquared.isFinite, lengthSquared > 0 else {
            return simd_distance(point, start)
        }
        let along = min(max(simd_dot(point - start, delta) / lengthSquared, 0), 1)
        return simd_distance(point, start + delta * along)
    }

    /// Inside by the even-odd rule, as a hatch is filled: a loop within a
    /// loop is a hole.
    private static func isInside(_ point: SIMD2<Float>, loops: [[SIMD2<Float>]]) -> Bool {
        var inside = false
        for loop in loops where loop.count >= 3 {
            var previous = loop[loop.count - 1]
            for current in loop {
                if (current.y > point.y) != (previous.y > point.y) {
                    let crossing = current.x + (point.y - current.y) / (previous.y - current.y) * (previous.x - current.x)
                    if point.x < crossing {
                        inside.toggle()
                    }
                }
                previous = current
            }
        }
        return inside
    }
}
