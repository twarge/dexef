// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Launch arguments that put DeXeF in a known state for screenshots, as
/// `Scripts/screenshots.sh` takes them. Without `-ScreenshotMode YES` none
/// of them does anything.
///
///     -ScreenshotMode YES         every window opens on the whole drawing,
///                                 fitted, whatever an earlier run left
///     -ScreenshotDemo YES         (iOS) opens the demo, DemoEntities.dxf, as
///                                 the document browser comes up
///     -ShowLayerSidebar YES       the layer sidebar open; on iPhone, the
///                                 layer list
///     -ScreenshotWindow 660x680   (macOS) the window's size, in points, with
///                                 the app brought to the front
///
/// On the Mac the script hands the app the demo file itself, as Finder
/// would. The app's own settings are launch arguments too:
/// `-preferences.theme dark` (macOS) and `-preferences.showsHUD YES`.
///
/// Each is a launch argument, so it lasts for that run only and is never
/// saved: the argument domain sits above the app's own settings.
enum ScreenshotMode {
    private static var defaults: UserDefaults { .standard }

    static var isOn: Bool { defaults.bool(forKey: "ScreenshotMode") }

    /// Whether a window opens with the layer sidebar showing.
    static var showsLayerSidebar: Bool { isOn && defaults.bool(forKey: "ShowLayerSidebar") }

    #if os(iOS) || os(visionOS)
    static var opensDemo: Bool { isOn && defaults.bool(forKey: "ScreenshotDemo") }

    /// Called once, as the app starts: with `-ScreenshotDemo`, opens the demo
    /// in the first window, the document browser's.
    @MainActor
    static func start() {
        guard opensDemo else { return }
        NotificationCenter.default.addObserver(
            forName: UIWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { notification in
            let window = notification.object as? UIWindow
            MainActor.assumeIsolated {
                guard !hasOpenedDemo, let window else { return }
                hasOpenedDemo = true
                openDemo(in: window, attempts: 240)
            }
        }
    }

    @MainActor private static var hasOpenedDemo = false

    /// Picks the demo in the document browser that `window` shows, as a tap
    /// on it would. The browser comes a moment after the window: it is
    /// looked for every quarter of a second, `attempts` times in all, and
    /// given a second to settle once it is there.
    @MainActor
    private static func openDemo(in window: UIWindow, attempts: Int) {
        guard let browser = window.rootViewController?.documentBrowser else {
            if attempts > 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    openDemo(in: window, attempts: attempts - 1)
                }
            } else {
                NSLog("DeXeF: no document browser to open the demo in, under %@",
                      String(describing: window.rootViewController))
            }
            return
        }
        guard let url = demoCopy() else {
            NSLog("DeXeF: no demo document to open for the screenshot")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard let pick = browser.delegate?.documentBrowser(_:didPickDocumentsAt:) else {
                NSLog("DeXeF: the document browser cannot be asked to open the demo")
                return
            }
            NSLog("DeXeF: opening the demo for the screenshot")
            pick(browser, [url])
        }
    }

    /// Notes, for the script, that a document is in front: it reads
    /// `tmp/ScreenshotDocumentShown` in the app's container to tell a
    /// capture of the document from one of a browser that never opened it.
    fileprivate static func noteDocumentShown(_ title: String) {
        let marker = FileManager.default.temporaryDirectory.appending(path: "ScreenshotDocumentShown")
        try? Data(title.utf8).write(to: marker, options: .atomic)
    }

    /// The bundled demo, copied into the app's temporary folder. Not into
    /// Documents: the Files service notices a new file there a while after
    /// it is written, and a document opened from it before then is closed
    /// again when it does.
    private static func demoCopy() -> URL? {
        let fileManager = FileManager.default
        guard let source = DemoDocument.bundledURL,
              let data = try? Data(contentsOf: source) else {
            return nil
        }
        let folder = fileManager.temporaryDirectory.appending(path: "Demo")
        let copy = folder.appending(path: source.lastPathComponent)
        if (try? Data(contentsOf: copy)) != data {
            do {
                try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: copy, options: .atomic)
            } catch {
                NSLog("DeXeF: could not copy the demo — %@", error.localizedDescription)
                return nil
            }
        }
        return copy
    }
    #endif

    #if os(macOS)
    /// Posted, with the window, once a screenshot has given a window its
    /// size. A sidebar asked for before then can have been folded away while
    /// the window was still too narrow for it, so the viewer lays itself out
    /// again.
    static let windowSized = Notification.Name("DeXeFScreenshotWindowSized")

    /// The window size the screenshot wants, from `-ScreenshotWindow WxH`.
    static var windowSize: CGSize? {
        guard isOn, let text = defaults.string(forKey: "ScreenshotWindow") else { return nil }
        let parts = text.lowercased().split(separator: "x").compactMap { Double($0) }
        guard parts.count == 2 else { return nil }
        return CGSize(width: parts[0], height: parts[1])
    }
    #endif
}

#if os(macOS)
extension View {
    /// Sizes and places a document window for a screenshot, and brings the
    /// app to the front so the window draws as the active one. Nothing
    /// otherwise.
    @ViewBuilder
    func screenshotWindow() -> some View {
        if let size = ScreenshotMode.windowSize {
            background(ScreenshotWindowSizer(size: size))
        } else {
            self
        }
    }
}

private struct ScreenshotWindowSizer: NSViewRepresentable {
    let size: CGSize

    func makeNSView(context: Context) -> NSView { SizingView(size: size) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class SizingView: NSView {
        let size: CGSize

        init(size: CGSize) {
            self.size = size
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // After SwiftUI has given the window its own size.
            DispatchQueue.main.async { [size] in
                let visible = window.screen?.visibleFrame ?? .zero
                window.isRestorable = false
                window.setFrame(
                    NSRect(x: visible.minX + 40, y: visible.maxY - size.height - 40,
                           width: size.width, height: size.height),
                    display: true
                )
                NSApp.activate()
                window.makeKeyAndOrderFront(nil)
                NotificationCenter.default.post(name: ScreenshotMode.windowSized, object: window)
            }
        }
    }
}
#else
extension View {
    /// Notes for the script when this view, a document's drawing, is in
    /// front in its window (see `ScreenshotMode.noteDocumentShown`). SwiftUI
    /// says a document's view has appeared before it is on screen, and on a
    /// launch where the simulator's Files service stalls it never is.
    @ViewBuilder
    func screenshotDocumentShown(title: String) -> some View {
        if ScreenshotMode.opensDemo {
            background(DocumentShownProbe(title: title))
        } else {
            self
        }
    }
}

private struct DocumentShownProbe: UIViewRepresentable {
    let title: String

    func makeUIView(context: Context) -> ProbeView { ProbeView(title: title) }
    func updateUIView(_ uiView: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        let title: String
        private var watch: Task<Void, Never>?

        init(title: String) {
            self.title = title
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            watch?.cancel()
            guard window != nil else { return }
            watch = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    if isInFront {
                        ScreenshotMode.noteDocumentShown(title)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
        }

        /// Whether the middle of the window belongs to the view this probe
        /// is behind, and not to the document browser over it.
        private var isInFront: Bool {
            guard let window, let content = owningController?.view,
                  let hit = window.hitTest(CGPoint(x: window.bounds.midX, y: window.bounds.midY), with: nil) else {
                return false
            }
            return hit.isDescendant(of: content)
        }

        private var owningController: UIViewController? {
            var responder: UIResponder? = next
            while let current = responder {
                if let controller = current as? UIViewController {
                    return controller
                }
                responder = current.next
            }
            return nil
        }
    }
}

private extension UIViewController {
    /// The document browser in this controller's hierarchy, presented
    /// controllers included.
    var documentBrowser: UIDocumentBrowserViewController? {
        if let browser = self as? UIDocumentBrowserViewController {
            return browser
        }
        for child in children {
            if let browser = child.documentBrowser {
                return browser
            }
        }
        return presentedViewController?.documentBrowser
    }
}
#endif
