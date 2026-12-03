// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The Edit menu's Cut to Select All. Delete and Select All act on the
/// drawing's entities; everywhere text is being edited, all five do what
/// they do to text.
///
/// The system's own items would only ever reach a view with keyboard focus,
/// which the canvas does not take, so they are replaced with ones that know
/// about the viewer.
struct EditingCommands: Commands {
    @FocusedValue(\.viewerDocument) private var viewerDocument
    @FocusedValue(\.deleteSelectionAction) private var deleteSelection
    @FocusedValue(\.selectAllEntitiesAction) private var selectAllEntities

    var body: some Commands {
        CommandGroup(replacing: .pasteboard) {
            Button("Cut") {
                EditAction.cut.send()
            }
            .keyboardShortcut("x", modifiers: [.command])

            Button("Copy") {
                EditAction.copy.send()
            }
            .keyboardShortcut("c", modifiers: [.command])

            Button("Paste") {
                EditAction.paste.send()
            }
            .keyboardShortcut("v", modifiers: [.command])

            Button("Delete") {
                EditAction.delete.perform(inViewer: resolvedDeleteSelection)
            }
            .keyboardShortcut(.delete, modifiers: [])
            .disabled(deleteIsDisabled)

            Button("Select All") {
                EditAction.selectAll.perform(inViewer: resolvedSelectAllEntities)
            }
            .keyboardShortcut("a", modifiers: [.command])
        }
    }

    // On iOS focused values do not reach commands (see
    // DocumentTransferCommands), so the viewer last active answers.
    private var resolvedDeleteSelection: (() -> Void)? {
        #if os(macOS)
        return deleteSelection
        #else
        return deleteSelection ?? ActiveViewerDocument.shared.deleteSelectionAction
        #endif
    }

    private var resolvedSelectAllEntities: (() -> Void)? {
        #if os(macOS)
        return selectAllEntities
        #else
        return selectAllEntities ?? ActiveViewerDocument.shared.selectAllEntitiesAction
        #endif
    }

    /// In a viewer's window Delete is for the selection, and has nothing to
    /// do without one. In any other window it is left to the text there.
    private var deleteIsDisabled: Bool {
        #if os(macOS)
        return viewerDocument != nil && deleteSelection == nil
        #else
        return false
        #endif
    }
}

/// One of the standard editing actions, as text views understand them.
@MainActor
private enum EditAction {
    case cut
    case copy
    case paste
    case delete
    case selectAll

    /// Does the action in the viewer, unless text is being edited: then it
    /// is the text's.
    func perform(inViewer viewerAction: (() -> Void)?) {
        #if os(macOS)
        // A field's editor is the first responder while it is typed in.
        if let viewerAction, !(NSApp.keyWindow?.firstResponder is NSText) {
            viewerAction()
        } else {
            send()
        }
        #else
        // Only something editing text takes these.
        if !send() {
            viewerAction?()
        }
        #endif
    }

    /// Sends the action to whatever has keyboard focus, and says whether
    /// anything took it.
    @discardableResult
    func send() -> Bool {
        #if os(macOS)
        return NSApp.sendAction(selector, to: nil, from: nil)
        #else
        return UIApplication.shared.sendAction(selector, to: nil, from: nil, for: nil)
        #endif
    }

    private var selector: Selector {
        #if os(macOS)
        switch self {
        case .cut: return #selector(NSText.cut(_:))
        case .copy: return #selector(NSText.copy(_:))
        case .paste: return #selector(NSText.paste(_:))
        case .delete: return #selector(NSText.delete(_:))
        case .selectAll: return #selector(NSText.selectAll(_:))
        }
        #else
        switch self {
        case .cut: return #selector(UIResponderStandardEditActions.cut(_:))
        case .copy: return #selector(UIResponderStandardEditActions.copy(_:))
        case .paste: return #selector(UIResponderStandardEditActions.paste(_:))
        case .delete: return #selector(UIResponderStandardEditActions.delete(_:))
        case .selectAll: return #selector(UIResponderStandardEditActions.selectAll(_:))
        }
        #endif
    }
}

private struct DeleteSelectionActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

private struct SelectAllEntitiesActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    /// Removes the selected entities. Absent when nothing is selected or
    /// the drawing cannot be changed.
    var deleteSelectionAction: (() -> Void)? {
        get { self[DeleteSelectionActionKey.self] }
        set { self[DeleteSelectionActionKey.self] = newValue }
    }

    var selectAllEntitiesAction: (() -> Void)? {
        get { self[SelectAllEntitiesActionKey.self] }
        set { self[SelectAllEntitiesActionKey.self] = newValue }
    }
}
