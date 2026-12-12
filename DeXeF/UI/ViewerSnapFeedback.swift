// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The haptics the viewer plays.
enum ViewerHapticEvent: Equatable, Sendable {
    /// The cursor landed on a vertex while a measurement was under way.
    case snap
    /// A measurement reached what it was after: its second point is placed.
    case goalReached
}

/// When the cursor's snapping earns a tap: each time it lands on a vertex
/// while a measurement is under way, its first point placed and its second
/// still to choose, as a drag in Keynote taps at each guide it meets. Moving
/// the pointer about a drawing to look at it takes no tap at every vertex
/// passed over; nor does the vertex a click has just put the cursor on.
///
/// The cursor snaps to vertices alone as it moves. An edge or a curve is
/// snapped to only by the click that measures it, which is no landing.
///
/// Two limits keep a sweep from buzzing: no tap comes sooner than
/// `minimumInterval` after the last, so a sweep across a row of close
/// vertices taps at a steady pace rather than at every one; and the vertex
/// tapped last takes no tap again for `repeatInterval`, so a pointer resting
/// at the edge of the snap radius, where the snap flickers on and off, taps
/// once.
struct ViewerSnapFeedback {
    static let minimumInterval: TimeInterval = 0.07
    static let repeatInterval: TimeInterval = 0.5

    /// The vertex the cursor is on, whether or not it took a tap.
    private(set) var current: SIMD2<Float>?
    private var lastTap: (vertex: SIMD2<Float>, time: TimeInterval)?

    /// The cursor is on `vertex` now (nil: on none, or gone from the
    /// canvas), at `time` in seconds; `measuring` says a measurement is
    /// under way. True when that is a landing to tap for.
    mutating func cursorSnapped(
        to vertex: SIMD2<Float>?,
        at time: TimeInterval,
        measuring: Bool
    ) -> Bool {
        defer { current = vertex }
        guard measuring, let vertex, vertex != current else {
            return false
        }
        if let lastTap {
            let elapsed = time - lastTap.time
            if elapsed < Self.minimumInterval {
                return false
            }
            if lastTap.vertex == vertex, elapsed < Self.repeatInterval {
                return false
            }
        }
        lastTap = (vertex, time)
        return true
    }

    /// A click or tap put the cursor on `vertex`, to place a point of the
    /// measurement there or to take one back. The cursor went where it was
    /// sent, so the pointer found on that vertex next has landed nowhere new.
    mutating func cursorPlaced(on vertex: SIMD2<Float>) {
        current = vertex
    }
}
