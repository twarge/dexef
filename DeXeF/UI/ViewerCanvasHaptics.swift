// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Plays the viewer's haptics: a tap as the cursor snaps onto a vertex while
/// a measurement is under way (`ViewerSnapFeedback` decides when), and a
/// firmer one when the measurement's second point is placed.
///
/// On a Mac they play on a Force Touch trackpad, the snap as an alignment
/// tap, as Keynote's guides do, and the measurement as a level change; the
/// system plays nothing while no finger is on the trackpad, and nothing from
/// a mouse. On iPad and iPhone they go to a canvas feedback generator on the
/// canvas's view, at the place they happened, and the system picks what
/// plays them: on an iPad, which has no haptic engine of its own, an Apple
/// Pencil Pro or a trackpad. visionOS has no such generator, and plays none.
/// DeXeF has no setting for them: the system's haptic settings govern.
@MainActor
final class ViewerCanvasHaptics {
    private var snapFeedback = ViewerSnapFeedback()
    private var wasMeasuring = false

    #if !os(macOS)
    /// The canvas's view, which the generator plays for: Apple Pencil Pro
    /// takes a tap only from a generator on the view it is over.
    private weak var view: UIView?
    #endif
    #if os(iOS)
    private var generator: UICanvasFeedbackGenerator?
    #endif

    #if !os(macOS)
    /// The view the canvas's touches and hover land in, where a tap's
    /// location is.
    func attach(to view: UIView) {
        guard view !== self.view else {
            return
        }
        self.view = view
        #if os(iOS)
        generator = nil
        #endif
    }
    #endif

    /// The cursor moved to `location` in the canvas's view and snapped to
    /// `vertex` there (nil: to none, or it left the canvas, with `location`
    /// nil). `measuring` says a measurement is under way, its first point
    /// placed and its second still to choose: the only time a snap taps.
    func cursorSnapped(to vertex: SIMD2<Float>?, at location: CGPoint?, measuring: Bool) {
        if measuring, !wasMeasuring {
            prepare()
        }
        wasMeasuring = measuring
        let now = ProcessInfo.processInfo.systemUptime
        guard snapFeedback.cursorSnapped(to: vertex, at: now, measuring: measuring) else {
            return
        }
        play(.snap, at: location)
    }

    /// A click or tap put the cursor on `vertex`: see
    /// `ViewerSnapFeedback.cursorPlaced(on:)`.
    func cursorPlaced(on vertex: SIMD2<Float>) {
        snapFeedback.cursorPlaced(on: vertex)
    }

    /// Plays `event` at `location` in the canvas's view.
    func play(_ event: ViewerHapticEvent, at location: CGPoint?) {
        #if os(macOS)
        let pattern: NSHapticFeedbackManager.FeedbackPattern = switch event {
        case .snap: .alignment
        case .goalReached: .levelChange
        }
        // Now, as the cursor lands, rather than held for the window's next
        // draw.
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
        #elseif os(iOS)
        guard let generator = canvasGenerator(), let view else {
            return
        }
        let point = location ?? CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        switch event {
        case .snap:
            generator.alignmentOccurred(at: point)
            // Ready for the next vertex, or for the measurement's end.
            generator.prepare()
        case .goalReached:
            generator.pathCompleted(at: point)
        }
        #endif
    }

    /// Readies the haptic engine as a measurement starts, so its first tap
    /// isn't late.
    private func prepare() {
        #if os(iOS)
        canvasGenerator()?.prepare()
        #endif
    }

    #if os(iOS)
    private func canvasGenerator() -> UICanvasFeedbackGenerator? {
        if let generator {
            return generator
        }
        guard let view else {
            return nil
        }
        let made = UICanvasFeedbackGenerator(view: view)
        generator = made
        return made
    }
    #endif
}
