// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SwiftUI
import simd
#if os(macOS)
import AppKit
#endif

struct ViewerView: View {
    let document: DXFDrawing
    /// False for a file that can only be read: nothing in it is changed.
    let isEditable: Bool
    /// Where the document is kept, once it is kept somewhere.
    let fileURL: URL?
    /// Changes the document where it is kept, which hands the view the
    /// changed drawing in turn. The undo manager is the one to tell how
    /// the change is undone.
    ///
    /// The view is given the drawing as a value and not the document it
    /// belongs to: it is drawn again when the drawing is another one (see
    /// `==`) and not for anything else that happens to the document.
    private let editDocument: (_ undoManager: UndoManager?, _ change: (inout DXFDrawing) -> Void) -> Void
    /// What the view was made for: see `==`.
    private nonisolated let identity: Identity

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.undoManager) private var undoManager
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS) || os(visionOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @AppStorage(PreferenceKeys.lineThickness) private var lineThickness = DXFRenderStyle.defaultLineThickness
    @AppStorage(PreferenceKeys.lightPalette) private var lightPaletteRawValue = PalettePreset.studio.rawValue
    @AppStorage(PreferenceKeys.darkPalette) private var darkPaletteRawValue = PalettePreset.studio.rawValue
    @AppStorage(PreferenceKeys.lightPaletteColors) private var lightPaletteColors = ""
    @AppStorage(PreferenceKeys.darkPaletteColors) private var darkPaletteColors = ""
    @AppStorage(PreferenceKeys.coordinateDisplayUnit) private var coordinateDisplayUnitRawValue = CoordinateDisplayUnit.drawing.rawValue
    @AppStorage(PreferenceKeys.showsHUD) private var showsHUD = false
    @AppStorage(PreferenceKeys.distractionFree) private var distractionFreeChrome = false
    @AppStorage(PreferenceKeys.showsGridMarks) private var showsGridMarks = true
    @AppStorage(PreferenceKeys.selectsCurveSegments) private var selectsCurveSegments = false
    @AppStorage(PreferenceKeys.textFontName) private var textFontName = DXFRenderStyle.defaultTextFontName
    // Side by side (iPad, macOS) a document opens on the drawing alone; the
    // system sidebar toggle shows the layers, and each window remembers it.
    @SceneStorage("viewer.sidebar.visibility") private var sidebarVisibilityRawValue = NavigationSplitViewVisibility.detailOnly.storageValue
    @SceneStorage("viewer.viewport.saved") private var hasSavedViewport = false
    @SceneStorage("viewer.viewport.zoom") private var storedZoom = 1.0
    @SceneStorage("viewer.viewport.panX") private var storedPanX = 0.0
    @SceneStorage("viewer.viewport.panY") private var storedPanY = 0.0

    @State private var visibleLayers: Set<String>
    @State private var isShowingPreferences = false
    @State private var pendingExport: PendingDocumentExport?
    #if os(macOS)
    // Mirrors the AppKit auto-hide state; drives the value-based toolbar
    // visibility toggle so the canvas is never structurally rebuilt.
    @State private var macChromeAutoHidden = false
    #endif
    #if os(iOS) || os(visionOS)
    // Distraction-free chrome is pointer-gated: bars only hide once a pointer
    // has been seen, so touch-only use is unaffected.
    @State private var hasSeenDistractionFreePointer = false
    @State private var isPointerInChromeRevealArea = false
    @State private var distractionFreeLastHoverY: CGFloat?
    @State private var distractionFreeHideTask: Task<Void, Never>?
    #endif
    @State private var pointerLocation: CGPoint?
    @State private var selectedVertices: [SIMD2<Float>] = []
    @State private var selectedEdge: ViewerSelectedEdge?
    @State private var selectedCurve: ViewerSelectedCurve?
    // Whole entities, by their place in the scene's list: what Delete
    // removes. The vertices, edge and curve above are for measuring.
    @State private var selectedEntities: Set<Int> = []
    #if os(macOS)
    // macOS measures its window toolbar and sidebar directly; iOS takes both
    // from the detail column's safe area.
    @State private var sidebarWidth: CGFloat = 260
    @State private var toolbarTopInset: CGFloat = 0
    #endif
    // Collapsed to one column (iPhone), a document opens on the drawing; the
    // system back button leads to the layer list and the Document row returns.
    @State private var preferredCompactColumn = NavigationSplitViewColumn.detail
    @State private var interactionGeometry: ViewerInteractionGeometry?
    @State private var viewport = ViewportController()
    @State private var haptics = ViewerCanvasHaptics()

    init(
        document: DXFDrawing,
        isEditable: Bool,
        fileURL: URL?,
        editDocument: @escaping (_ undoManager: UndoManager?, _ change: (inout DXFDrawing) -> Void) -> Void
    ) {
        self.document = document
        self.isEditable = isEditable
        self.fileURL = fileURL
        self.editDocument = editDocument
        let scene = document.scene
        identity = Identity(document: document.id, scene: scene.id, isEditable: isEditable, fileURL: fileURL)
        let initialVisibleLayers = Set(scene.layers.filter(\.isVisibleByDefault).map(\.name))
        _visibleLayers = State(initialValue: initialVisibleLayers)
        _interactionGeometry = State(initialValue: ViewerInteractionGeometry(scene: scene, visibleLayers: initialVisibleLayers, textFontName: DXFRenderStyle.defaultTextFontName, selectsCurveSegments: false))
    }

    // The shell is layered into named sub-views so each modifier chain stays
    // small enough for the editor's type-checker (one giant chain times out
    // SourceKit's live diagnostics even when full builds succeed).
    var body: some View {
        wiredShell
    }

    private var navigationShell: some View {
        NavigationSplitView(
            columnVisibility: sidebarVisibility,
            preferredCompactColumn: $preferredCompactColumn
        ) {
            sidebarColumn
        } detail: {
            documentSurface
        }
    }

    private var sidebarColumn: some View {
        LayerSidebar(
            scene: document.scene,
            documentName: documentTitle,
            palette: renderStyle.palette,
            showsLayerActions: showsLayerActions,
            onShowDocument: showDocumentColumn,
            visibleLayers: $visibleLayers
        )
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 340)
            #if os(macOS)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: SidebarWidthPreferenceKey.self, value: proxy.size.width)
                }
            }
            #endif
    }

    private var chromeShell: some View {
        #if os(macOS)
        return navigationShell
            .toolbar(macOSChromeHidden ? .hidden : .visible, for: .windowToolbar)
            .background(DistractionFreeWindowChromeConfigurator(
                isEnabled: distractionFreeChrome,
                onChromeHiddenChange: { macChromeAutoHidden = $0 }
            ))
            .background(WindowChromeConfigurator())
            .background(ConvertedDocumentAdopter(isConverted: document.isConverted))
        #else
        return navigationShell
        #endif
    }

    private var presentingShell: some View {
        chromeShell
            .focusedSceneValue(\.defaultZoomAction, { viewport.reset() })
            .focusedSceneValue(\.clearSelectionAction, { clearSelection() })
            .focusedSceneValue(\.deleteSelectionAction, canDeleteSelection ? { deleteSelection() } : nil)
            .focusedSceneValue(\.selectAllEntitiesAction, { selectAllEntities() })
            .focusedSceneValue(\.showsHUD, $showsHUD)
            .focusedSceneValue(\.viewerDocument, document)
            .focusedSceneValue(\.exportDocumentAction, { format in requestExport(format) })
            .fileExporter(
                isPresented: exportPresentationBinding,
                document: pendingExport.map { DataExportDocument(data: $0.data) },
                contentType: pendingExport?.format.contentType ?? .dxf,
                defaultFilename: pendingExport.map { DocumentTransfer.exportFilename(for: document, format: $0.format) }
            ) { _ in
                pendingExport = nil
            }
            #if os(macOS)
            .background(ToolbarTopInsetReporter { topInset in
                if abs(toolbarTopInset - topInset) > 0.5 {
                    toolbarTopInset = topInset
                }
            })
            #endif
            .sheet(isPresented: $isShowingPreferences) {
                NavigationStack {
                    PreferencesView()
                }
            }
    }

    private var wiredShell: some View {
        presentingShell
            .onAppear {
                prepareForCurrentDocument()
            }
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: ScreenshotMode.windowSized)) { _ in
                applyScreenshotLayout()
            }
            #endif
            .onChange(of: document.id) { _, _ in
                prepareForCurrentDocument()
            }
            .onChange(of: document.scene.id) { _, _ in
                sceneDidChange()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    publishActiveDocument()
                }
            }
            .onChange(of: visibleLayers) { _, _ in
                pointerLocation = nil
                clearSelection()
                interactionGeometry = ViewerInteractionGeometry(scene: document.scene, visibleLayers: visibleLayers, textFontName: textFontName, selectsCurveSegments: selectsCurveSegments)
            }
            .onChange(of: textFontName) { _, _ in
                pointerLocation = nil
                clearSelection()
                interactionGeometry = ViewerInteractionGeometry(scene: document.scene, visibleLayers: visibleLayers, textFontName: textFontName, selectsCurveSegments: selectsCurveSegments)
            }
            .onChange(of: selectsCurveSegments) { _, _ in
                pointerLocation = nil
                clearSelection()
                interactionGeometry = ViewerInteractionGeometry(scene: document.scene, visibleLayers: visibleLayers, textFontName: textFontName, selectsCurveSegments: selectsCurveSegments)
            }
            .onChange(of: viewport.zoom) { _, newValue in
                storedZoom = Double(newValue)
                hasSavedViewport = true
            }
            .onChange(of: viewport.pan) { _, newValue in
                storedPanX = Double(newValue.x)
                storedPanY = Double(newValue.y)
                hasSavedViewport = true
            }
            #if os(macOS)
            .onPreferenceChange(SidebarWidthPreferenceKey.self) { width in
                if width > 0 {
                    sidebarWidth = width
                }
            }
            #endif
    }

    // The drawing is full-bleed, but it fits and centers inside this reader's
    // safe area, which already accounts for the bars (including iPhone Duo's
    // vertical bar), a floating sidebar and the home indicator.
    private var documentSurface: some View {
        GeometryReader { proxy in
            documentCanvas(contentInsets: viewportContentInsets(safeAreaInsets: proxy.safeAreaInsets))
        }
        #if !os(macOS)
        .navigationTitle(detailNavigationTitle)
        .toolbar {
            if canDeleteSelection {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) {
                        deleteSelection()
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }

            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    ForEach(DocumentExportFormat.allCases) { format in
                        let file = DocumentShareFile(document: document, format: format)
                        ShareLink(item: file, preview: SharePreview(file.filename)) {
                            Text(format.menuTitle)
                        }
                    }
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }

            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isShowingPreferences = true
                } label: {
                    Label("Preferences", systemImage: "gearshape")
                }
            }
        }
        .toolbar(iosToolbarVisibility, for: .navigationBar)
        .animation(.easeInOut(duration: 0.18), value: shouldHideIOSChrome)
        .onChange(of: distractionFreeChrome) { _, enabled in
            handleDistractionFreePreferenceChange(enabled)
        }
        .onDisappear {
            cancelDistractionFreeHide()
        }
        #endif
    }

    private func documentCanvas(contentInsets: ViewportInsets) -> some View {
        ZStack(alignment: .bottomLeading) {
            MetalCanvas(
                scene: document.scene,
                visibleLayers: visibleLayers,
                renderStyle: renderStyle,
                selectionState: metalSelectionState,
                viewport: viewport,
                minimumContentInsets: contentInsets,
                haptics: haptics,
                onPointerMoved: { location, size, canvasInsets in
                    pointerLocation = location
                    cursorMoved(to: location, in: size, contentInsets: canvasInsets)
                },
                onPointerEnded: {
                    pointerLocation = nil
                    haptics.cursorSnapped(to: nil, at: nil, measuring: isMeasuring)
                },
                onSelectAt: selectGeometry
            )
                .ignoresSafeArea(.container)

            ViewerInteractionOverlay(
                renderStyle: renderStyle,
                viewport: viewport,
                interactionGeometry: interactionGeometry,
                pointerLocation: pointerLocation,
                showsHUD: showsHUD,
                declaredUnit: document.scene.unit,
                displayUnit: CoordinateDisplayUnit.stored(coordinateDisplayUnitRawValue),
                minimumContentInsets: contentInsets,
                selectedVertices: selectedVertices,
                selectedEdge: selectedEdge,
                selectedCurve: selectedCurve
            )
            .allowsHitTesting(false)

            if document.scene.primitives.isEmpty {
                ContentUnavailableView("No Drawable Geometry", systemImage: "doc.text.magnifyingglass")
            }
        }
        .background {
            renderStyle.palette.background.swiftUIColor
                .ignoresSafeArea(.container)
        }
        .ignoresSafeArea(.container)
        #if !os(macOS)
        .screenshotDocumentShown(title: documentTitle)
        // Attached to the full-bleed layer so hover heights stay measured from
        // the top edge of the window, where the hidden chrome returns.
        .overlay(alignment: .top) {
            distractionFreeRevealTouchTarget
        }
        .onContinuousHover { phase in
            handleDistractionFreeHover(phase)
        }
        #endif
    }

    /// A click or tap. What is under it becomes the selection; with Shift
    /// or Command held it is added to the selection, or taken out of it.
    /// The vertex, edge or curve under it is also picked out for measuring,
    /// as it was before entities could be selected.
    private func selectGeometry(at location: CGPoint, in size: CGSize, contentInsets: ViewportInsets, extending: Bool) {
        guard let snapshot = interactionSnapshot(size: size, contentInsets: contentInsets) else {
            clearSelection()
            return
        }

        let entity = snapshot.pickedEntity(near: location)
        if extending {
            clearMeasurement()
            if let entity {
                selectedEntities.formSymmetricDifference([entity])
            }
            return
        }
        selectedEntities = entity.map { [$0] } ?? []

        if let snap = snapshot.snappedVertex(near: location) {
            selectedEdge = nil
            selectedCurve = nil
            // The click put the cursor here: no landing for a haptic to mark.
            haptics.cursorPlaced(on: snap.point)

            if let existingIndex = selectedVertices.firstIndex(where: { simd_distance($0, snap.point) <= snapshot.modelTolerance }) {
                selectedVertices.remove(at: existingIndex)
                return
            }

            selectedVertices.append(snap.point)
            if selectedVertices.count > 2 {
                selectedVertices.removeFirst(selectedVertices.count - 2)
            }
            if selectedVertices.count == 2 {
                // The second point: there is a distance to read.
                haptics.play(.goalReached, at: snap.screenPoint)
            }
            return
        }

        if let curveSnap = snapshot.snappedCurve(near: location) {
            selectedVertices.removeAll()
            selectedEdge = nil
            if selectedCurve?.id == curveSnap.curve.id {
                selectedCurve = nil
            } else {
                selectedCurve = curveSnap.curve
            }
            return
        }

        if let edgeSnap = snapshot.snappedEdge(near: location) {
            selectedVertices.removeAll()
            selectedCurve = nil
            if selectedEdge?.id == edgeSnap.edge.id {
                selectedEdge = nil
            } else {
                selectedEdge = edgeSnap.edge
            }
            return
        }

        clearMeasurement()
    }

    private func clearSelection() {
        clearMeasurement()
        selectedEntities.removeAll()
    }

    private func clearMeasurement() {
        selectedVertices.removeAll()
        selectedEdge = nil
        selectedCurve = nil
    }

    /// A measurement is under way: its first point is placed, and its second
    /// is still to choose.
    private var isMeasuring: Bool {
        selectedVertices.count == 1
    }

    /// The pointer moved over the canvas, or a click brought the cursor
    /// there. The vertex it snaps to is the one the snap marker shows, and
    /// landing on it during a measurement takes a haptic tap
    /// (`ViewerCanvasHaptics`).
    private func cursorMoved(to location: CGPoint, in size: CGSize, contentInsets: ViewportInsets) {
        let snap = interactionSnapshot(size: size, contentInsets: contentInsets)?.snappedVertex(near: location)
        haptics.cursorSnapped(to: snap?.point, at: snap?.screenPoint, measuring: isMeasuring)
    }

    // MARK: Editing

    /// A converted drawing is edited as a new document on the Mac, which
    /// asks where to save it. Elsewhere a document is saved where it was
    /// opened, and that file is the SVG or PDF: there it is not edited.
    private var canEdit: Bool {
        #if os(macOS)
        return isEditable
        #else
        return isEditable && !document.isConverted
        #endif
    }

    private var canDeleteSelection: Bool {
        canEdit && !selectedEntities.isEmpty
    }

    private func deleteSelection() {
        guard canDeleteSelection else { return }
        let entities = selectedEntities
        editDocument(undoManager) { $0.removeEntities(entities) }
        undoManager?.setActionName("Delete")
    }

    private func selectAllEntities() {
        clearMeasurement()
        selectedEntities = interactionGeometry?.picker.entities ?? []
    }

    /// The drawing changed: an entity was removed, or a removal undone.
    /// What was selected may be gone, and what is there to pick has changed.
    private func sceneDidChange() {
        pointerLocation = nil
        clearSelection()
        interactionGeometry = ViewerInteractionGeometry(scene: document.scene, visibleLayers: visibleLayers, textFontName: textFontName, selectsCurveSegments: selectsCurveSegments)
        publishActiveDocument()
    }

    private var exportPresentationBinding: Binding<Bool> {
        Binding {
            pendingExport != nil
        } set: { isPresented in
            if !isPresented {
                pendingExport = nil
            }
        }
    }

    private func requestExport(_ format: DocumentExportFormat) {
        guard let data = DocumentTransfer.data(for: document, format: format) else { return }
        pendingExport = PendingDocumentExport(format: format, data: data)
    }

    // Runs on appearance and whenever the document changes — synchronously,
    // within a view update, because `restoreViewport()` reads `@SceneStorage`
    // values and SwiftUI only serves those while the view is installed
    // (reading them from `.task`/escaping closures warns and returns defaults).
    private func prepareForCurrentDocument() {
        publishActiveDocument()
        applyScreenshotLayout()
        visibleLayers = Set(document.scene.layers.filter(\.isVisibleByDefault).map(\.name))
        pointerLocation = nil
        clearSelection()
        restoreViewport()
        interactionGeometry = ViewerInteractionGeometry(scene: document.scene, visibleLayers: visibleLayers, textFontName: textFontName, selectsCurveSegments: selectsCurveSegments)
    }

    // Mirrors this viewer's document into the shared broker that iOS menu
    // commands read, since focused scene values don't reach commands without
    // an on-screen focus owner there.
    private func publishActiveDocument() {
        #if os(iOS) || os(visionOS)
        ActiveViewerDocument.shared.document = document
        ActiveViewerDocument.shared.exportAction = { format in requestExport(format) }
        ActiveViewerDocument.shared.deleteSelectionAction = { deleteSelection() }
        ActiveViewerDocument.shared.selectAllEntitiesAction = { selectAllEntities() }
        #endif
    }

    // Restore the persisted zoom/pan on (re)appearance — including scene state
    // restoration — falling back to a fitted reset when nothing is stored yet.
    private func restoreViewport() {
        if hasSavedViewport && !ScreenshotMode.isOn {
            viewport.restore(zoom: Float(storedZoom), pan: SIMD2(Float(storedPanX), Float(storedPanY)))
        } else {
            viewport.reset()
        }
    }

    // Screenshot mode opens every window the same way: the layer sidebar as
    // `-ShowLayerSidebar` asks, and the drawing fitted (see `restoreViewport()`),
    // whatever the window was left as. On the Mac it is applied again once the
    // window has its screenshot size (`ScreenshotMode.windowSized`).
    private func applyScreenshotLayout() {
        guard ScreenshotMode.isOn else { return }
        let showsSidebar = ScreenshotMode.showsLayerSidebar
        sidebarVisibilityRawValue = (showsSidebar ? NavigationSplitViewVisibility.all : .detailOnly).storageValue
        preferredCompactColumn = showsSidebar ? .sidebar : .detail
    }

    private func showDocumentColumn() {
        preferredCompactColumn = .detail
    }

    private func interactionSnapshot(size: CGSize, contentInsets: ViewportInsets) -> ViewerInteractionSnapshot? {
        guard let interactionGeometry else { return nil }

        return ViewerInteractionSnapshot(
            geometry: interactionGeometry,
            viewport: viewport,
            size: size,
            contentInsets: contentInsets
        )
    }

    private var renderStyle: DXFRenderStyle {
        let mode = RenderColorMode(colorScheme)
        let preset = mode == .dark
            ? PalettePreset.stored(darkPaletteRawValue)
            : PalettePreset.stored(lightPaletteRawValue)
        let storedColors = mode == .dark ? darkPaletteColors : lightPaletteColors

        return DXFRenderStyle(
            palette: preset.palette(for: mode).applyingStoredColors(storedColors),
            lineThickness: Float(lineThickness),
            showsGridMarks: showsGridMarks,
            textFontName: textFontName
        )
    }

    private var metalSelectionState: MetalSelectionState {
        MetalSelectionState(
            vertices: selectedVertices,
            edge: selectedEdge.map { MetalSelectionEdge(start: $0.start, end: $0.end) },
            curve: selectedCurve.map { curve in
                MetalSelectionCurve(
                    points: curve.points,
                    isClosed: curve.isClosed,
                    anchors: curve.anchors.map {
                        MetalSelectionAnchor(point: $0.point, role: MetalSelectionAnchorRole($0.role))
                    }
                )
            },
            entities: selectedEntities
        )
    }

    private var sidebarVisibility: Binding<NavigationSplitViewVisibility> {
        Binding {
            NavigationSplitViewVisibility(storageValue: sidebarVisibilityRawValue)
        } set: { newValue in
            sidebarVisibilityRawValue = newValue.storageValue
        }
    }

    private var isSidebarOpen: Bool {
        isSidebarOpen(NavigationSplitViewVisibility(storageValue: sidebarVisibilityRawValue))
    }

    private func isSidebarOpen(_ visibility: NavigationSplitViewVisibility) -> Bool {
        switch visibility {
        case .all, .doubleColumn:
            return true
        case .automatic:
            return true
        default:
            return false
        }
    }

    // Show All / Hide All act on the layer list, so they appear while it's on
    // screen: always on iPhone, where it's its own screen, and on iPad/macOS
    // while the sidebar column is open.
    private var showsLayerActions: Bool {
        #if os(iOS) || os(visionOS)
        if horizontalSizeClass == .compact {
            return true
        }
        #endif
        return isSidebarOpen
    }

    private func viewportContentInsets(safeAreaInsets: EdgeInsets) -> ViewportInsets {
        #if os(macOS)
        return ViewportInsets(
            top: effectiveTopInset(Float(toolbarTopInset)),
            leading: isSidebarOpen ? Float(sidebarWidth) : 0,
            bottom: 0,
            trailing: 0
        )
        #else
        var insets = ViewportInsets(safeAreaInsets)
        insets.top = effectiveTopInset(insets.top)
        return insets
        #endif
    }

    // While distraction-free is on, the top viewport inset is pinned so the
    // drawing doesn't shift each time the chrome auto-hides and reveals.
    private func effectiveTopInset(_ chromeTopInset: Float) -> Float {
        if distractionFreeChrome {
            #if os(macOS)
            return Self.distractionFreeTopInset
            #else
            return max(chromeTopInset, Self.distractionFreeTopInset)
            #endif
        }
        return chromeTopInset
    }

    private static var distractionFreeTopInset: Float { 52 }

    #if os(macOS)
    private var macOSChromeHidden: Bool {
        distractionFreeChrome && macChromeAutoHidden
    }
    #endif

    #if os(iOS) || os(visionOS)
    private static let distractionFreeRevealHeight: CGFloat = 112
    private static let distractionFreeHideHeight: CGFloat = 152
    private static let distractionFreeHideDelay: UInt64 = 220_000_000

    private var shouldHideIOSChrome: Bool {
        distractionFreeChrome && hasSeenDistractionFreePointer && !isPointerInChromeRevealArea
    }

    private var iosToolbarVisibility: Visibility {
        shouldHideIOSChrome ? .hidden : .visible
    }

    // Distraction-free hides the navigation bar, and the system sidebar toggle
    // and Share/Preferences with it, so nothing native is left to bring it
    // back. A pointer does it by hovering near the top, but touches don't
    // hover, so this invisible tap target exists only while the chrome is
    // hidden. It's not a sidebar control and takes no part in layout.
    @ViewBuilder
    private var distractionFreeRevealTouchTarget: some View {
        if shouldHideIOSChrome {
            Color.clear
                .contentShape(Rectangle())
                .frame(height: Self.distractionFreeRevealHeight)
                .ignoresSafeArea(.container, edges: .top)
                .onTapGesture {
                    revealDistractionFreeChrome()
                }
                .onContinuousHover { phase in
                    handleDistractionFreeHover(phase)
                }
        }
    }

    private func handleDistractionFreeHover(_ phase: HoverPhase) {
        guard distractionFreeChrome else { return }
        switch phase {
        case .active(let location):
            hasSeenDistractionFreePointer = true
            distractionFreeLastHoverY = location.y
            if location.y <= Self.distractionFreeRevealHeight {
                cancelDistractionFreeHide()
                setDistractionFreeChromeRevealed(true)
            } else if location.y >= Self.distractionFreeHideHeight {
                scheduleDistractionFreeHide()
            }
        case .ended:
            // Crossing toolbar buttons can emit transient `.ended` phases even
            // though the pointer is still in the reveal region; only hide once
            // the pointer has actually been seen below the hysteresis band.
            if let distractionFreeLastHoverY,
               distractionFreeLastHoverY >= Self.distractionFreeHideHeight {
                scheduleDistractionFreeHide()
            }
        }
    }

    private func revealDistractionFreeChrome() {
        hasSeenDistractionFreePointer = true
        distractionFreeLastHoverY = 0
        cancelDistractionFreeHide()
        setDistractionFreeChromeRevealed(true)
    }

    private func handleDistractionFreePreferenceChange(_ enabled: Bool) {
        guard !enabled else { return }
        cancelDistractionFreeHide()
        hasSeenDistractionFreePointer = false
        distractionFreeLastHoverY = nil
        setDistractionFreeChromeRevealed(false)
    }

    private func setDistractionFreeChromeRevealed(_ isRevealed: Bool) {
        guard isPointerInChromeRevealArea != isRevealed else { return }
        isPointerInChromeRevealArea = isRevealed
    }

    private func scheduleDistractionFreeHide() {
        guard isPointerInChromeRevealArea else { return }
        cancelDistractionFreeHide()
        distractionFreeHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.distractionFreeHideDelay)
            guard !Task.isCancelled else { return }
            setDistractionFreeChromeRevealed(false)
        }
    }

    private func cancelDistractionFreeHide() {
        distractionFreeHideTask?.cancel()
        distractionFreeHideTask = nil
    }
    #endif

    // On iPhone (compact) the layer sidebar and the drawing are separate
    // stacked screens; the document name titles the sidebar instead, so the
    // graphical view shows no title. On iPad/macOS the two columns are visible
    // together and the detail keeps the document name.
    private var detailNavigationTitle: String {
        #if os(iOS) || os(visionOS)
        if horizontalSizeClass == .compact {
            return ""
        }
        #endif
        return documentTitle
    }

    /// The name of the DXF file the document is kept in, which changes when
    /// it is renamed or saved elsewhere; before it is kept anywhere, the
    /// name it was opened with.
    private var documentTitle: String {
        if let fileURL, fileURL.pathExtension.lowercased() == "dxf" {
            return fileURL.lastPathComponent
        }
        return document.title
    }
}

extension ViewerView: Equatable {
    fileprivate struct Identity: Equatable, Sendable {
        let document: UUID
        let scene: UUID
        let isEditable: Bool
        let fileURL: URL?
    }

    /// The same view while it shows the same drawing of the same document.
    /// The scene makes the closure that changes the document anew every
    /// time it is evaluated, and one closure is never equal to another: left
    /// to compare the views itself, SwiftUI would draw this one again each
    /// time. Used through `equatable()`.
    nonisolated static func == (lhs: ViewerView, rhs: ViewerView) -> Bool {
        lhs.identity == rhs.identity
    }
}

private struct PendingDocumentExport {
    let format: DocumentExportFormat
    let data: Data
}

#if os(macOS)
private struct SidebarWidthPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
#endif

private struct ViewerInteractionOverlay: View {
    let renderStyle: DXFRenderStyle
    let viewport: ViewportController
    let interactionGeometry: ViewerInteractionGeometry?
    let pointerLocation: CGPoint?
    let showsHUD: Bool
    let declaredUnit: DXFUnit
    let displayUnit: CoordinateDisplayUnit
    let minimumContentInsets: ViewportInsets
    let selectedVertices: [SIMD2<Float>]
    let selectedEdge: ViewerSelectedEdge?
    let selectedCurve: ViewerSelectedCurve?

    var body: some View {
        GeometryReader { proxy in
            let contentInsets = ViewportInsets(proxy.safeAreaInsets).merged(withMinimum: minimumContentInsets)
            let snapshot = interactionGeometry.flatMap {
                ViewerInteractionSnapshot(
                    geometry: $0,
                    viewport: viewport,
                    size: proxy.size,
                    contentInsets: contentInsets
                )
            }

            ZStack(alignment: .bottomTrailing) {
                if let snapshot {
                    snapMarker(snapshot: snapshot)
                    measurementOverlay(snapshot: snapshot)
                }

                if showsHUD {
                    // The overlay is full-bleed, so the insets stand in for its
                    // safe area: the readout keeps clear of a trailing bar and
                    // the home indicator, and of the rounded corner past them.
                    Color.clear
                        .cornerAdaptiveOverlay(alignment: .bottomTrailing, padding: 12) {
                            CoordinateReadout(
                                pointerState: snapshot.flatMap { snapshot in
                                    pointerLocation.map { snapshot.pointerState(at: $0) }
                                },
                                gridSpacing: renderStyle.showsGridMarks ? snapshot?.gridSpacing : nil,
                                declaredUnit: declaredUnit,
                                displayUnit: displayUnit,
                                selectedVertices: selectedVertices,
                                selectedEdge: selectedEdge,
                                selectedCurve: selectedCurve
                            )
                        }
                        .safeAreaPadding(EdgeInsets(
                            top: 0,
                            leading: 0,
                            bottom: CGFloat(contentInsets.bottom),
                            trailing: CGFloat(contentInsets.trailing)
                        ))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottomTrailing)
        }
    }

    @ViewBuilder
    private func snapMarker(snapshot: ViewerInteractionSnapshot) -> some View {
        if let pointerLocation {
            let pointerState = snapshot.pointerState(at: pointerLocation)
            if pointerState.snap != nil {
                CursorSnapMarker()
                    .position(pointerState.screenPoint)
            }
        }
    }

    @ViewBuilder
    private func measurementOverlay(snapshot: ViewerInteractionSnapshot) -> some View {
        if let measurement = measuredSegment(snapshot: snapshot) {
            MeasurementBadgeOverlay(
                start: measurement.start,
                end: measurement.end,
                drawsLine: measurement.drawsLine,
                text: measurement.text
            )
        }
    }

    private func measuredSegment(
        snapshot: ViewerInteractionSnapshot
    ) -> (start: CGPoint, end: CGPoint, drawsLine: Bool, text: String)? {
        if selectedVertices.count == 2 {
            return (
                snapshot.screenPoint(for: selectedVertices[0]),
                snapshot.screenPoint(for: selectedVertices[1]),
                true,
                measurementText(simd_distance(selectedVertices[0], selectedVertices[1]))
            )
        }

        if let selectedEdge {
            return (
                snapshot.screenPoint(for: selectedEdge.start),
                snapshot.screenPoint(for: selectedEdge.end),
                true,
                measurementText(selectedEdge.length)
            )
        }

        if let selectedCurve, let midPoint = selectedCurve.points.middleElement {
            // The curve itself is already highlighted by the renderer; just pin
            // the length badge to its middle.
            let point = snapshot.screenPoint(for: midPoint)
            return (point, point, false, measurementText(selectedCurve.length))
        }

        return nil
    }

    private func measurementText(_ value: Float) -> String {
        let displayValue = displayUnit.displayValue(value, from: declaredUnit)
        let formatted = formatMeasurementValue(Double(displayValue))
        // Unitless drawings (no INSUNITS) still get a label on the pill, using
        // generic drawing units.
        let abbreviation = displayUnit.displayAbbreviation(from: declaredUnit) ?? "units"
        return "\(formatted) \(abbreviation)"
    }

    private func formatMeasurementValue(_ value: Double) -> String {
        let absoluteValue = abs(value)
        if absoluteValue == 0 || absoluteValue >= 0.001 {
            return String(format: "%.3f", value)
        }
        return String(format: "%.6g", value)
    }
}

/// The measurement affordance: a solid accent line between the two selected
/// points with the distance in a flat accent pill at the midpoint. The pill
/// runs parallel to the line on screen and flips to stay upright when the line
/// runs right-to-left.
private struct MeasurementBadgeOverlay: View {
    let start: CGPoint
    let end: CGPoint
    let drawsLine: Bool
    let text: String

    var body: some View {
        ZStack {
            if drawsLine {
                Path { path in
                    path.move(to: start)
                    path.addLine(to: end)
                }
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }

            Text(text)
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background {
                    // Corner radius ≈ 0.42 × pill height: a near-capsule chip,
                    // flat accent fill, no border or shadow.
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.accentColor)
                }
                .rotationEffect(labelAngle)
                .position(midpoint)
        }
    }

    private var midpoint: CGPoint {
        CGPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5)
    }

    private var labelAngle: Angle {
        guard drawsLine else { return .zero }
        var angle = atan2(end.y - start.y, end.x - start.x)
        // Keep the text upright: flip 180° when the line runs right-to-left.
        if angle > .pi / 2 {
            angle -= .pi
        } else if angle < -.pi / 2 {
            angle += .pi
        }
        return .radians(angle)
    }
}

private extension Array {
    var middleElement: Element? {
        guard !isEmpty else { return nil }
        return self[count / 2]
    }
}

private struct CoordinateReadout: View {
    let pointerState: ViewerPointerState?
    let gridSpacing: Float?
    let declaredUnit: DXFUnit
    let displayUnit: CoordinateDisplayUnit
    let selectedVertices: [SIMD2<Float>]
    let selectedEdge: ViewerSelectedEdge?
    let selectedCurve: ViewerSelectedCurve?

    private let coordinateLabelWidth: CGFloat = 18
    private let coordinateValueWidth: CGFloat = 92
    private let cornerRadius: CGFloat = 8

    // Concentric with the window or display corner the readout sits in, and
    // never tighter than `cornerRadius`.
    private var panelShape: ConcentricRectangle {
        ConcentricRectangle(corners: .concentric(minimum: .fixed(cornerRadius)))
    }

    var body: some View {
        let coordinate = formattedCoordinate

        HStack(alignment: .firstTextBaseline, spacing: 12) {
            if let distance = distanceMeasurement {
                readout(label: "Distance:", value: distance)
            }

            if let gridSpacing {
                readout(label: "Grid:", value: formatMeasurement(gridSpacing))
            }

            coordinateReadout(label: "X:", value: coordinate.x)
            coordinateReadout(label: "Y:", value: coordinate.y)

            if let unit = coordinate.unit {
                Text(unit)
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .font(.system(.caption, design: .monospaced))
        .monospacedDigit()
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background {
            panelShape
                .fill(.ultraThinMaterial)
            panelShape
                .fill(.white.opacity(0.08))
                .blendMode(.overlay)
        }
        .overlay {
            panelShape
                .stroke(.white.opacity(0.24), lineWidth: 0.6)
        }
        .shadow(color: .black.opacity(0.16), radius: 14, y: 5)
    }

    private var formattedCoordinate: (x: String, y: String, unit: String?) {
        let unit = displayUnit.displayAbbreviation(from: declaredUnit)
        guard let point = pointerState?.displayPoint else {
            return ("--", "--", unit)
        }

        let x = displayUnit.displayValue(point.x, from: declaredUnit)
        let y = displayUnit.displayValue(point.y, from: declaredUnit)
        return (format(x), format(y), unit)
    }

    private var distanceMeasurement: String? {
        if let selectedEdge {
            return formatMeasurement(selectedEdge.length)
        }
        if let selectedCurve {
            return formatMeasurement(selectedCurve.length)
        }
        guard selectedVertices.count == 2 else { return nil }
        return formatMeasurement(simd_distance(selectedVertices[0], selectedVertices[1]))
    }

    private func readout(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value)
                .foregroundStyle(.primary)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func coordinateReadout(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: coordinateLabelWidth, alignment: .trailing)
            Text(value)
                .foregroundStyle(.primary)
                .frame(width: coordinateValueWidth, alignment: .trailing)
                .minimumScaleFactor(0.8)
        }
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(2)
    }

    private func format(_ value: Float) -> String {
        format(Double(value))
    }

    private func format(_ value: Double) -> String {
        let absoluteValue = abs(value)
        if absoluteValue == 0 || absoluteValue >= 0.001 {
            return String(format: "%.3f", value)
        }
        return String(format: "%.6g", value)
    }

    private func formatMeasurement(_ value: Float) -> String {
        let displayValue = displayUnit.displayValue(value, from: declaredUnit)
        guard let abbreviation = displayUnit.displayAbbreviation(from: declaredUnit) else { return format(displayValue) }
        return "\(format(displayValue)) \(abbreviation)"
    }
}

private struct CursorSnapMarker: View {
    var body: some View {
        ZStack {
            Rectangle()
                .fill(color)
                .frame(width: 24, height: 1.5)
            Rectangle()
                .fill(color)
                .frame(width: 1.5, height: 24)

            Circle()
                .stroke(color, lineWidth: 1.5)
                .frame(width: 11, height: 11)
        }
        .frame(width: 32, height: 32)
        .shadow(color: .black.opacity(0.18), radius: 4, y: 1)
    }

    private var color: Color {
        .yellow
    }
}

private struct ViewerPointerState {
    let screenPoint: CGPoint
    let displayPoint: SIMD2<Float>
    let snap: ViewerSnap?
}

private struct ViewerSnap {
    let point: SIMD2<Float>
    let screenPoint: CGPoint
    let distance: CGFloat
}

private struct ViewerEdgeSnap {
    let edge: ViewerSelectedEdge
    let screenPoint: CGPoint
    let distance: CGFloat
}

private struct ViewerCurveSnap {
    let curve: ViewerSelectedCurve
    let screenPoint: CGPoint
    let distance: CGFloat
}

private struct ViewerSelectedEdge: Equatable, Identifiable {
    let id: Int
    let start: SIMD2<Float>
    let end: SIMD2<Float>

    var length: Float {
        simd_distance(start, end)
    }
}

private enum ViewerCurveAnchorRole: Equatable {
    case center
    case endpoint
    case controlPoint
    case fitPoint

    init(_ role: DXFCurveAnchorRole) {
        switch role {
        case .center:
            self = .center
        case .endpoint:
            self = .endpoint
        case .controlPoint:
            self = .controlPoint
        case .fitPoint:
            self = .fitPoint
        }
    }
}

private extension MetalSelectionAnchorRole {
    init(_ role: ViewerCurveAnchorRole) {
        switch role {
        case .center:
            self = .center
        case .endpoint:
            self = .endpoint
        case .controlPoint:
            self = .controlPoint
        case .fitPoint:
            self = .fitPoint
        }
    }
}

private struct ViewerCurveAnchor: Equatable, Identifiable {
    let id: Int
    let point: SIMD2<Float>
    let role: ViewerCurveAnchorRole
}

private struct ViewerSelectedCurve: Equatable, Identifiable {
    let id: Int
    let points: [SIMD2<Float>]
    let isClosed: Bool
    let anchors: [ViewerCurveAnchor]

    var length: Float {
        guard points.count >= 2 else { return 0 }
        var total: Float = 0
        for index in 0..<(points.count - 1) {
            total += simd_distance(points[index], points[index + 1])
        }
        if isClosed,
           let first = points.first,
           let last = points.last,
           simd_distance(first, last) > 0.00001 {
            total += simd_distance(last, first)
        }
        return total
    }
}

private struct ViewerCurve {
    let id: Int
    let points: [SIMD2<Float>]
    let isClosed: Bool
    let anchors: [ViewerCurveAnchor]
    let minX: Float
    let maxX: Float
    let minY: Float
    let maxY: Float

    init?(id: Int, points: [SIMD2<Float>], isClosed: Bool, anchors: [ViewerCurveAnchor]) {
        guard points.count >= 2,
              points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            return nil
        }

        self.id = id
        self.points = points
        self.isClosed = isClosed
        self.anchors = anchors
        minX = points.map(\.x).min() ?? 0
        maxX = points.map(\.x).max() ?? 0
        minY = points.map(\.y).min() ?? 0
        maxY = points.map(\.y).max() ?? 0
    }

    var selectedCurve: ViewerSelectedCurve {
        ViewerSelectedCurve(id: id, points: points, isClosed: isClosed, anchors: anchors)
    }
}

private struct ViewerEdge {
    let id: Int
    let start: SIMD2<Float>
    let end: SIMD2<Float>
    let minX: Float
    let maxX: Float
    let minY: Float
    let maxY: Float
    let length: Float

    init?(id: Int, segment: RenderSegment) {
        let length = simd_distance(segment.start, segment.end)
        guard length.isFinite, length > 0 else { return nil }

        self.id = id
        start = segment.start
        end = segment.end
        minX = min(segment.start.x, segment.end.x)
        maxX = max(segment.start.x, segment.end.x)
        minY = min(segment.start.y, segment.end.y)
        maxY = max(segment.start.y, segment.end.y)
        self.length = length
    }

    var selectedEdge: ViewerSelectedEdge {
        ViewerSelectedEdge(id: id, start: start, end: end)
    }
}

private struct ViewerInteractionGeometry {
    let bounds: DXFBounds
    let vertices: [SIMD2<Float>]
    let verticesByX: [SIMD2<Float>]
    let edgesByMinX: [ViewerEdge]
    let curves: [ViewerCurve]
    let picker: EntityPicker

    init?(scene: DXFScene, visibleLayers: Set<String>, textFontName: String, selectsCurveSegments: Bool) {
        let geometry = GeometryBuilder.build(
            scene: scene,
            visibleLayers: visibleLayers,
            palette: .standardDark,
            includeTextFills: false,
            textFontName: textFontName
        )
        guard let bounds = geometry.bounds else { return nil }

        let curves = Self.curves(in: scene, visibleLayers: visibleLayers)
        let selectableSegments = geometry.segments.filter {
            $0.isSelectable && (selectsCurveSegments || !$0.isCurveApproximation)
        }
        let selectablePoints = geometry.points.filter(\.isSelectable).map(\.center)
        let curveAnchors = curves.flatMap { $0.anchors.map(\.point) }
        let vertices = Self.uniqueVertices(from: selectableSegments, points: selectablePoints + curveAnchors)
        self.bounds = bounds
        self.vertices = vertices
        self.curves = curves
        picker = EntityPicker(geometry: geometry)
        verticesByX = vertices.sorted {
            if $0.x == $1.x {
                return $0.y < $1.y
            }
            return $0.x < $1.x
        }
        edgesByMinX = selectableSegments.enumerated().compactMap { index, segment in
            ViewerEdge(id: index, segment: segment)
        }
        .sorted {
            if $0.minX == $1.minX {
                return $0.minY < $1.minY
            }
            return $0.minX < $1.minX
        }
    }

    func xRange(near point: SIMD2<Float>, tolerance: Float) -> Range<Int> {
        lowerBound(forX: point.x - tolerance)..<lowerBound(forX: point.x + tolerance)
    }

    func edgeRange(near point: SIMD2<Float>, tolerance: Float) -> Range<Int> {
        edgesByMinX.startIndex..<upperBoundForEdgeMinX(point.x + tolerance)
    }

    private func lowerBound(forX value: Float) -> Int {
        var low = verticesByX.startIndex
        var high = verticesByX.endIndex

        while low < high {
            let middle = low + (high - low) / 2
            if verticesByX[middle].x < value {
                low = middle + 1
            } else {
                high = middle
            }
        }

        return low
    }

    private func upperBoundForEdgeMinX(_ value: Float) -> Int {
        var low = edgesByMinX.startIndex
        var high = edgesByMinX.endIndex

        while low < high {
            let middle = low + (high - low) / 2
            if edgesByMinX[middle].minX <= value {
                low = middle + 1
            } else {
                high = middle
            }
        }

        return low
    }

    private static func uniqueVertices(from segments: [RenderSegment], points: [SIMD2<Float>]) -> [SIMD2<Float>] {
        var seen: Set<VertexKey> = []
        var vertices: [SIMD2<Float>] = []

        for point in points {
            append(point, seen: &seen, vertices: &vertices)
        }

        for segment in segments {
            append(segment.start, seen: &seen, vertices: &vertices)
            append(segment.end, seen: &seen, vertices: &vertices)
        }

        return vertices
    }

    private static func curves(in scene: DXFScene, visibleLayers: Set<String>) -> [ViewerCurve] {
        scene.primitives.enumerated().compactMap { index, primitive in
            guard primitive.isSelectable,
                  visibleLayers.contains(primitive.layerName) else {
                return nil
            }

            switch primitive.kind {
            case let .circle(center, radius):
                guard radius > 0 else { return nil }
                let points = arcPoints(center: center, radius: radius, startAngle: 0, endAngle: 360)
                let anchors = [ViewerCurveAnchor(id: 0, point: center, role: .center)]
                return ViewerCurve(id: index, points: points, isClosed: true, anchors: anchors)

            case let .arc(center, radius, startAngle, endAngle):
                guard radius > 0 else { return nil }
                let points = arcPoints(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle)
                var anchors = [ViewerCurveAnchor(id: 0, point: center, role: .center)]
                if let first = points.first {
                    anchors.append(ViewerCurveAnchor(id: 1, point: first, role: .endpoint))
                }
                if let last = points.last {
                    anchors.append(ViewerCurveAnchor(id: 2, point: last, role: .endpoint))
                }
                return ViewerCurve(id: index, points: points, isClosed: false, anchors: anchors)

            case let .curve(curve):
                let anchors = uniqueCurveAnchors(curve.anchors)
                return ViewerCurve(id: index, points: curve.points, isClosed: curve.isClosed, anchors: anchors)

            default:
                return nil
            }
        }
    }

    private static func uniqueCurveAnchors(_ anchors: [DXFCurveAnchor]) -> [ViewerCurveAnchor] {
        var seen: Set<VertexKey> = []
        var result: [ViewerCurveAnchor] = []

        for anchor in anchors {
            let key = VertexKey(anchor.point)
            if seen.insert(key).inserted {
                result.append(ViewerCurveAnchor(id: result.count, point: anchor.point, role: ViewerCurveAnchorRole(anchor.role)))
            }
        }

        return result
    }

    private static func arcPoints(
        center: SIMD2<Float>,
        radius: Float,
        startAngle: Float,
        endAngle: Float
    ) -> [SIMD2<Float>] {
        let sweep = normalizedSweep(from: startAngle, to: endAngle)
        let segmentCount = max(12, min(192, Int(ceil(abs(sweep) / 8.0))))
        return (0...segmentCount).map { step in
            let t = Float(step) / Float(segmentCount)
            let angle = (startAngle + sweep * t) * .pi / 180
            return SIMD2(center.x + cos(angle) * radius, center.y + sin(angle) * radius)
        }
    }

    private static func normalizedSweep(from startAngle: Float, to endAngle: Float) -> Float {
        var sweep = endAngle - startAngle
        while sweep <= 0 {
            sweep += 360
        }
        return sweep
    }

    private static func append(_ point: SIMD2<Float>, seen: inout Set<VertexKey>, vertices: inout [SIMD2<Float>]) {
        let key = VertexKey(point)
        if seen.insert(key).inserted {
            vertices.append(point)
        }
    }
}

private struct ViewerInteractionSnapshot {
    let geometry: ViewerInteractionGeometry
    let bounds: DXFBounds
    let size: CGSize
    let pan: SIMD2<Float>
    let fitOffset: SIMD2<Float>
    let scaleX: Float
    let scaleY: Float
    let pixelsPerUnit: Float

    init?(
        geometry: ViewerInteractionGeometry,
        viewport: ViewportController,
        size: CGSize,
        contentInsets: ViewportInsets
    ) {
        guard size.width > 0, size.height > 0 else { return nil }

        let bounds = geometry.bounds

        let width = Float(size.width)
        let height = Float(size.height)
        let leading = min(max(contentInsets.leading, 0), width - 1)
        let trailing = min(max(contentInsets.trailing, 0), width - leading - 1)
        let top = min(max(contentInsets.top, 0), height - 1)
        let bottom = min(max(contentInsets.bottom, 0), height - top - 1)
        let contentWidth = max(width - leading - trailing, 1)
        let contentHeight = max(height - top - bottom, 1)
        let pixelsPerUnit = min(contentWidth / bounds.width, contentHeight / bounds.height) * 0.92 * viewport.zoom

        guard pixelsPerUnit.isFinite, pixelsPerUnit > 0 else { return nil }

        self.geometry = geometry
        self.bounds = bounds
        self.size = size
        self.pan = viewport.pan
        self.pixelsPerUnit = pixelsPerUnit
        self.scaleX = 2.0 * pixelsPerUnit / width
        self.scaleY = 2.0 * pixelsPerUnit / height
        self.fitOffset = SIMD2(
            (leading + contentWidth * 0.5) / width * 2.0 - 1.0,
            1.0 - (top + contentHeight * 0.5) / height * 2.0
        )
    }

    var modelTolerance: Float {
        max(8.0 / pixelsPerUnit, 0.0001)
    }

    var gridSpacing: Float {
        AdaptiveGrid.spacing(forPixelsPerUnit: pixelsPerUnit)
    }

    func pointerState(at location: CGPoint) -> ViewerPointerState {
        if let snap = snappedVertex(near: location) {
            return ViewerPointerState(screenPoint: snap.screenPoint, displayPoint: snap.point, snap: snap)
        }

        return ViewerPointerState(screenPoint: location, displayPoint: worldPoint(for: location), snap: nil)
    }

    func snappedVertex(near location: CGPoint, maxDistance: CGFloat = 12) -> ViewerSnap? {
        var best: ViewerSnap?
        let worldLocation = worldPoint(for: location)
        let modelTolerance = Float(maxDistance) / pixelsPerUnit
        let range = geometry.xRange(near: worldLocation, tolerance: modelTolerance)

        for vertex in geometry.verticesByX[range] where abs(vertex.y - worldLocation.y) <= modelTolerance {
            let screenPoint = screenPoint(for: vertex)
            guard screenPoint.x.isFinite, screenPoint.y.isFinite else { continue }

            let distance = hypot(screenPoint.x - location.x, screenPoint.y - location.y)
            if distance <= maxDistance, best == nil || distance < best!.distance {
                best = ViewerSnap(point: vertex, screenPoint: screenPoint, distance: distance)
            }
        }

        return best
    }

    func snappedEdge(near location: CGPoint, maxDistance: CGFloat = 10) -> ViewerEdgeSnap? {
        var best: ViewerEdgeSnap?
        let worldLocation = worldPoint(for: location)
        let modelTolerance = Float(maxDistance) / pixelsPerUnit
        let range = geometry.edgeRange(near: worldLocation, tolerance: modelTolerance)

        for edge in geometry.edgesByMinX[range] {
            guard edge.maxX >= worldLocation.x - modelTolerance,
                  edge.minY <= worldLocation.y + modelTolerance,
                  edge.maxY >= worldLocation.y - modelTolerance else {
                continue
            }

            let closestWorldPoint = closestPoint(on: edge, to: worldLocation)
            let screenPoint = screenPoint(for: closestWorldPoint)
            guard screenPoint.x.isFinite, screenPoint.y.isFinite else { continue }

            let distance = hypot(screenPoint.x - location.x, screenPoint.y - location.y)
            if distance <= maxDistance, best == nil || distance < best!.distance {
                best = ViewerEdgeSnap(edge: edge.selectedEdge, screenPoint: screenPoint, distance: distance)
            }
        }

        return best
    }

    func snappedCurve(near location: CGPoint, maxDistance: CGFloat = 10) -> ViewerCurveSnap? {
        var best: ViewerCurveSnap?
        let worldLocation = worldPoint(for: location)
        let modelTolerance = Float(maxDistance) / pixelsPerUnit

        for curve in geometry.curves {
            guard curve.maxX >= worldLocation.x - modelTolerance,
                  curve.minX <= worldLocation.x + modelTolerance,
                  curve.maxY >= worldLocation.y - modelTolerance,
                  curve.minY <= worldLocation.y + modelTolerance else {
                continue
            }

            for segment in curveSegments(for: curve) {
                let closestWorldPoint = closestPoint(from: segment.start, to: segment.end, near: worldLocation)
                let screenPoint = screenPoint(for: closestWorldPoint)
                guard screenPoint.x.isFinite, screenPoint.y.isFinite else { continue }

                let distance = hypot(screenPoint.x - location.x, screenPoint.y - location.y)
                if distance <= maxDistance, best == nil || distance < best!.distance {
                    best = ViewerCurveSnap(curve: curve.selectedCurve, screenPoint: screenPoint, distance: distance)
                }
            }
        }

        return best
    }

    /// The entity a click at `location` selects.
    func pickedEntity(near location: CGPoint, maxDistance: CGFloat = 8) -> Int? {
        geometry.picker.entity(at: worldPoint(for: location), tolerance: Float(maxDistance) / pixelsPerUnit)
    }

    func worldPoint(for screenPoint: CGPoint) -> SIMD2<Float> {
        let clip = clipPoint(for: screenPoint)
        let center = bounds.center
        return SIMD2(
            (clip.x - fitOffset.x - pan.x) / scaleX + center.x,
            (clip.y - fitOffset.y - pan.y) / scaleY + center.y
        )
    }

    func screenPoint(for worldPoint: SIMD2<Float>) -> CGPoint {
        let center = bounds.center
        let clipX = (worldPoint.x - center.x) * scaleX + fitOffset.x + pan.x
        let clipY = (worldPoint.y - center.y) * scaleY + fitOffset.y + pan.y

        return CGPoint(
            x: CGFloat((clipX + 1.0) * 0.5) * size.width,
            y: CGFloat((1.0 - clipY) * 0.5) * size.height
        )
    }

    private func clipPoint(for point: CGPoint) -> SIMD2<Float> {
        SIMD2(
            Float(point.x / size.width) * 2.0 - 1.0,
            1.0 - Float(point.y / size.height) * 2.0
        )
    }

    private func closestPoint(on edge: ViewerEdge, to point: SIMD2<Float>) -> SIMD2<Float> {
        closestPoint(from: edge.start, to: edge.end, near: point)
    }

    private func closestPoint(from start: SIMD2<Float>, to end: SIMD2<Float>, near point: SIMD2<Float>) -> SIMD2<Float> {
        let delta = end - start
        let lengthSquared = simd_length_squared(delta)
        guard lengthSquared.isFinite, lengthSquared > 0 else { return start }

        let t = simd_dot(point - start, delta) / lengthSquared
        return start + delta * min(max(t, 0), 1)
    }

    private func curveSegments(for curve: ViewerCurve) -> [(start: SIMD2<Float>, end: SIMD2<Float>)] {
        guard curve.points.count >= 2 else { return [] }

        var segments = (0..<(curve.points.count - 1)).map { index in
            (start: curve.points[index], end: curve.points[index + 1])
        }
        if curve.isClosed,
           let first = curve.points.first,
           let last = curve.points.last,
           simd_distance(first, last) > 0.00001 {
            segments.append((start: last, end: first))
        }
        return segments
    }

}

private struct VertexKey: Hashable {
    let x: Int
    let y: Int

    init(_ point: SIMD2<Float>) {
        x = Int((point.x * 1000).rounded())
        y = Int((point.y * 1000).rounded())
    }
}


private extension NavigationSplitViewVisibility {
    init(storageValue: String) {
        switch storageValue {
        case "all":
            self = .all
        case "doubleColumn":
            self = .doubleColumn
        case "detailOnly":
            self = .detailOnly
        default:
            self = .automatic
        }
    }

    var storageValue: String {
        switch self {
        case .automatic:
            return "automatic"
        case .all:
            return "all"
        case .doubleColumn:
            return "doubleColumn"
        case .detailOnly:
            return "detailOnly"
        default:
            return "automatic"
        }
    }
}

/// The axis a view anchored in a container's corner moves along to clear it.
enum CornerAdaptationAxis: Sendable {
    case horizontal
    case vertical
}

extension View {
    /// Overlays `content` at `alignment`, inset by `padding` and moved along
    /// `axis` far enough to clear the container's rounded corner there — the
    /// display's corner on iPhone, the window's on Mac and iPad — and system
    /// UI in that corner, such as window controls.
    func cornerAdaptiveOverlay<Content: View>(
        alignment: Alignment,
        padding: CGFloat = 16,
        axis: CornerAdaptationAxis = .horizontal,
        @ViewBuilder content: () -> Content
    ) -> some View {
        overlay {
            CornerAdaptiveAnchor(alignment: alignment, padding: padding, axis: axis, content: content())
        }
    }
}

private struct CornerAdaptiveAnchor<Content: View>: View {
    let alignment: Alignment
    let padding: CGFloat
    let axis: CornerAdaptationAxis
    let content: Content

    var body: some View {
        GeometryReader { proxy in
            content
                .padding(insets(in: proxy))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        }
    }

    private func insets(in proxy: GeometryProxy) -> EdgeInsets {
        var insets = EdgeInsets(top: padding, leading: padding, bottom: padding, trailing: padding)
        let corners = proxy.containerCornerInsets
        let safe = proxy.safeAreaInsets
        let top = alignment.vertical == .top
        let bottom = alignment.vertical == .bottom
        guard top || bottom else { return insets }
        let leading = alignment.horizontal != .trailing
        let trailing = alignment.horizontal != .leading

        func adapt(_ region: CGSize, vertical: CGFloat, horizontal: CGFloat, _ edge: Edge) {
            var region = region
            #if os(macOS)
            // AppKit measures the window controls from the window's edge even
            // where the toolbar's safe area already holds them, so take off
            // what the safe area covers; elsewhere the size is measured from
            // the safe area already.
            region.width -= horizontal
            region.height -= vertical
            #endif
            // Placed `padding` in from the safe area, the content's corner
            // clears the region unless it falls inside it on both axes.
            guard region.width > padding, region.height > padding else { return }
            switch edge {
            case .leading: insets.leading = max(insets.leading, region.width)
            case .trailing: insets.trailing = max(insets.trailing, region.width)
            case .top: insets.top = max(insets.top, region.height)
            case .bottom: insets.bottom = max(insets.bottom, region.height)
            }
        }

        let verticalEdge: Edge = top ? .top : .bottom
        let verticalSafe = top ? safe.top : safe.bottom
        if leading {
            adapt(top ? corners.topLeading : corners.bottomLeading, vertical: verticalSafe, horizontal: safe.leading,
                  axis == .horizontal ? .leading : verticalEdge)
        }
        if trailing {
            adapt(top ? corners.topTrailing : corners.bottomTrailing, vertical: verticalSafe, horizontal: safe.trailing,
                  axis == .horizontal ? .trailing : verticalEdge)
        }
        // Centred content stays centred: what one side needs, both get.
        if alignment.horizontal == .center {
            insets.leading = max(insets.leading, insets.trailing)
            insets.trailing = insets.leading
        }
        return insets
    }
}

#if os(macOS)
private struct ToolbarTopInsetReporter: NSViewRepresentable {
    let onChange: (CGFloat) -> Void

    func makeNSView(context: Context) -> ToolbarTopInsetReportingView {
        let view = ToolbarTopInsetReportingView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ToolbarTopInsetReportingView, context: Context) {
        view.onChange = onChange
        view.reportSoon()
    }
}

private final class ToolbarTopInsetReportingView: NSView {
    var onChange: ((CGFloat) -> Void)?
    private var lastReportedTopInset: CGFloat = -1
    private var resizeObserver: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let resizeObserver {
            NotificationCenter.default.removeObserver(resizeObserver)
            self.resizeObserver = nil
        }

        if let window {
            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                // Delivered on the main queue, so it is safe to assume isolation.
                MainActor.assumeIsolated {
                    self?.reportSoon()
                }
            }
        }

        reportSoon()
    }

    override func layout() {
        super.layout()
        reportSoon()
    }

    isolated deinit {
        if let resizeObserver {
            NotificationCenter.default.removeObserver(resizeObserver)
        }
    }

    func reportSoon() {
        DispatchQueue.main.async { [weak self] in
            self?.report()
            DispatchQueue.main.async { [weak self] in
                self?.report()
            }
        }
    }

    private func report() {
        let topInset = measuredTopInset()
        guard topInset.isFinite, abs(topInset - lastReportedTopInset) > 0.5 else { return }
        lastReportedTopInset = topInset
        onChange?(topInset)
    }

    private func measuredTopInset() -> CGFloat {
        guard let window, let contentView = window.contentView else {
            return safeAreaInsets.top
        }

        let contentBounds = contentView.bounds
        let contentLayoutRect = window.contentLayoutRect
        var candidates: [CGFloat] = [safeAreaInsets.top]

        appendTopInsetCandidate(from: contentLayoutRect, in: contentBounds, to: &candidates)
        appendTopInsetCandidate(from: contentView.convert(contentLayoutRect, from: nil), in: contentBounds, to: &candidates)

        let frameDifference = window.frame.height - contentLayoutRect.height
        if frameDifference.isFinite {
            candidates.append(frameDifference)
        }

        return candidates
            .filter { $0.isFinite && $0 >= 0 && $0 <= 240 }
            .max() ?? 0
    }

    private func appendTopInsetCandidate(from rect: CGRect, in bounds: CGRect, to candidates: inout [CGFloat]) {
        let topInset = bounds.maxY - rect.maxY
        if topInset.isFinite {
            candidates.append(topInset)
        }
    }
}

private struct WindowChromeConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            configure(window: view.window)
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            configure(window: view.window)
        }
    }

    private func configure(window: NSWindow?) {
        guard let window else { return }
        // Full-size content keeps the canvas able to occupy the titlebar
        // region when distraction-free auto-hides the toolbar; the titlebar
        // itself uses the standard opaque appearance.
        window.styleMask.insert(.fullSizeContentView)
        window.toolbarStyle = .unified
        // A screenshot gives the window its own size (see ScreenshotMode).
        guard !ScreenshotMode.isOn else { return }
        window.setFrameAutosaveName("DeXeFDocumentWindow")
        window.isRestorable = true
    }
}
#endif
