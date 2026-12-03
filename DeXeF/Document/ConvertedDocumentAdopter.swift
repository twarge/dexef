// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Makes a drawing converted from an SVG or a PDF a new DXF document that
/// has not been saved yet, named after the file it came from. Save then asks
/// where to put the DXF, a change is kept as any unsaved document's is, and
/// nothing is ever written to the file that was opened.
///
/// It sits in the document's window, which is where the document it belongs
/// to can be found.
struct ConvertedDocumentAdopter: NSViewRepresentable {
    let isConverted: Bool

    func makeNSView(context: Context) -> ConvertedDocumentAdoptingView {
        let view = ConvertedDocumentAdoptingView()
        view.isConverted = isConverted
        return view
    }

    func updateNSView(_ view: ConvertedDocumentAdoptingView, context: Context) {
        view.isConverted = isConverted
        view.adopt()
    }
}

final class ConvertedDocumentAdoptingView: NSView {
    var isConverted = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        adopt()
        // The window may be given its document after its views.
        DispatchQueue.main.async { [weak self] in
            self?.adopt()
        }
    }

    func adopt() {
        guard isConverted,
              let window,
              let document = NSDocumentController.shared.document(for: window),
              let url = document.fileURL,
              let type = document.fileType,
              // Once saved as DXF it is an ordinary document of its own.
              !DXFDocument.writableContentTypes.contains(where: { $0.identifier == type }) else {
            return
        }

        document.fileURL = nil
        document.fileType = UTType.dxf.identifier
        document.displayName = url.deletingPathExtension().lastPathComponent
        for controller in document.windowControllers {
            controller.synchronizeWindowTitleWithDocumentName()
        }
    }
}
#endif
