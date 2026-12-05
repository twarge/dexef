// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    // DXF is an ASCII text interchange format. Declaring it as `.image`
    // makes DocumentManager treat new documents as images, which breaks the
    // serialize/import path used by NewDocumentButton on iOS
    // ("com.apple.DocumentManager error 1" / "Content serialization failed").
    static let dxf = UTType(exportedAs: "com.twarge.dexef.dxf", conformingTo: .text)
    static let libreOfficeDXF = UTType(importedAs: "org.libreoffice.dxf-document", conformingTo: .text)
    static let firmshellDXF = UTType(importedAs: "com.firmshell.dxfdrawing", conformingTo: .text)
}

/// What a DXF document holds: the drawing as it was read, and what editing
/// has taken out of it. A value, so it can be parsed and written away from
/// the main actor and handed to whatever exports, copies or shares it.
struct DXFDrawing: Identifiable, Sendable {
    /// A drawing with nothing in it.
    private static let emptyText = "0\nSECTION\n2\nENTITIES\n0\nENDSEC\n0\nEOF\n"

    let id = UUID()
    let displayName: String
    /// The DXF the document was opened with: the text of a DXF file, or
    /// what an SVG or a PDF converted to. Editing leaves it as it is and
    /// keeps a note of what was removed; `text` is the two together.
    let sourceText: String
    /// True when the file that was opened is not this DXF but a drawing it
    /// was converted from, which saving must never write over.
    let isConverted: Bool
    private let sourceEncoding: String.Encoding
    private let sourceScene: DXFScene
    /// What is drawn: the source's scene less the entities removed.
    private(set) var scene: DXFScene
    /// The entities removed by editing, by their place in `scene.entities`.
    private(set) var removedEntities: Set<Int> = []

    init() {
        self.init(displayName: "Untitled.dxf", sourceText: Self.emptyText)
    }

    init(displayName: String, sourceText: String, encoding: String.Encoding = .utf8, isConverted: Bool = false) {
        self.displayName = displayName
        self.sourceText = sourceText
        self.isConverted = isConverted
        sourceEncoding = encoding
        sourceScene = DXFParser.parse(sourceText)
        scene = sourceScene
    }

    init(url: URL) throws {
        let data = try Data(contentsOf: url)
        let type = UTType(filenameExtension: url.pathExtension)
        try self.init(displayName: url.lastPathComponent, data: data, contentType: type)
    }

    /// The DXF a file holds, or the DXF an SVG or a PDF converts to. A
    /// converted drawing is from then on an ordinary DXF document: it is what
    /// Save, Export, Copy and Share hand on.
    init(displayName: String, data: Data, contentType: UTType?) throws {
        let drawing: VectorDrawing
        if contentType?.conforms(to: .svg) == true {
            drawing = try SVGVectorReader.drawing(from: data)
        } else if contentType?.conforms(to: .pdf) == true || data.starts(with: Array("%PDF-".utf8)) {
            var options = PDFVectorReader.Options()
            options.outlinesText = UserDefaults.standard.bool(forKey: PreferenceKeys.importOutlinesText)
            drawing = try PDFVectorReader.drawing(from: data, options: options)
        } else {
            let (text, encoding) = Self.decode(data: data)
            self.init(displayName: displayName, sourceText: text, encoding: encoding)
            return
        }

        var options = DXFWriter.Options()
        options.fillsShapes = UserDefaults.standard.bool(forKey: PreferenceKeys.importFillsShapes)
        self.init(displayName: displayName, sourceText: DXFWriter.text(for: drawing, options: options), isConverted: true)
    }

    /// What to call the document where there is no file to name it: a
    /// converted drawing is not the SVG or PDF it was opened from.
    var title: String {
        isConverted ? (displayName as NSString).deletingPathExtension : displayName
    }

    // MARK: Editing

    /// Removes entities from the drawing.
    mutating func removeEntities(_ entities: Set<Int>) {
        restoreRemovedEntities(removedEntities.union(entities))
    }

    /// Makes the removed entities exactly these, bringing back any others:
    /// how a removal is undone and redone.
    mutating func restoreRemovedEntities(_ entities: Set<Int>) {
        let entities = entities.filter { sourceScene.entities.indices.contains($0) }
        guard entities != removedEntities else { return }
        removedEntities = entities
        scene = sourceScene.removing(entities)
    }

    /// The document as DXF: the source without the lines of the entities
    /// removed, and otherwise character for character as it was read.
    var text: String {
        guard !removedEntities.isEmpty else { return sourceText }
        return DXFSourceLines.removing(removedEntities.map { sourceScene.entities[$0].lines }, from: sourceText)
    }

    /// `text` in the encoding the source was read in.
    var data: Data {
        let text = text
        return text.data(using: sourceEncoding) ?? Data(text.utf8)
    }

    /// A DXF before AutoCAD 2007 is in a Windows code page, not UTF-8. Read
    /// as Latin-1 every byte is a character, so written back in Latin-1 the
    /// file is byte for byte what it was.
    private static func decode(data: Data) -> (text: String, encoding: String.Encoding) {
        if let text = String(data: data, encoding: .utf8) {
            return (text, .utf8)
        }
        if let text = String(data: data, encoding: .isoLatin1) {
            return (text, .isoLatin1)
        }
        return (String(decoding: data, as: UTF8.self), .utf8)
    }
}

/// A DXF file open in a window. The file is read and parsed away from the
/// main actor, so the document is there before its drawing is: `drawing` is
/// nil until the file has been read.
@MainActor
@Observable
final class DXFDocument: Document {
    /// DXF under any of the type names that claim the extension. Which of
    /// them a file is given depends on what else is installed.
    private nonisolated static var dxfContentTypes: [UTType] {
        uniqueContentTypes([
            .dxf,
            UTType(filenameExtension: "dxf"),
            UTType(filenameExtension: "DXF"),
            UTType(mimeType: "image/vnd.dxf"),
            .libreOfficeDXF,
            .firmshellDXF,
        ])
    }

    nonisolated static var readableContentTypes: [UTType] {
        // Vector drawings in other formats open converted to DXF.
        uniqueContentTypes(dxfContentTypes + [.svg, .pdf])
    }

    /// A DXF file is saved where it is, whatever its type is called; a new
    /// one is the first of these.
    nonisolated static var writableContentTypes: [UTType] {
        dxfContentTypes
    }

    /// The drawing, once the file has been read. A document with no file is
    /// a new one and has its drawing from the start.
    ///
    /// Whether there is a file is asked each time and not once in `init`:
    /// on the Mac a document can be made before it is told where its file is.
    var drawing: DXFDrawing? {
        if let readDrawing {
            return readDrawing
        }
        guard fileURL == nil else { return nil }
        if unreadDrawing == nil {
            unreadDrawing = newDrawing()
        }
        return unreadDrawing
    }

    /// What was read from the file, with what editing has done to it since.
    private var readDrawing: DXFDrawing?
    /// What a new document is until it is edited or read.
    @ObservationIgnored private var unreadDrawing: DXFDrawing?

    @ObservationIgnored private let configuration: URLDocumentConfiguration
    /// What a new document starts as.
    @ObservationIgnored private let newDrawing: @MainActor () -> DXFDrawing

    /// Where the document is kept, once it is kept somewhere. It follows a
    /// rename and a save elsewhere.
    var fileURL: URL? { configuration.fileURL }

    init(configuration: URLDocumentConfiguration, newDrawing: @escaping @MainActor () -> DXFDrawing = { DXFDrawing() }) {
        self.configuration = configuration
        self.newDrawing = newDrawing
    }

    // MARK: Editing

    /// Changes the drawing, and tells the undo manager how to put back the
    /// entities the change removed or restored. That registration is also
    /// what marks the document as edited: changing the drawing alone does
    /// not.
    func edit(undoManager: UndoManager?, _ change: (inout DXFDrawing) -> Void) {
        guard var changed = drawing else { return }
        let before = changed.removedEntities
        change(&changed)
        guard changed.removedEntities != before else { return }
        readDrawing = changed
        undoManager?.registerUndo(withTarget: self) { document in
            MainActor.assumeIsolated {
                document.edit(undoManager: undoManager) { $0.restoreRemovedEntities(before) }
            }
        }
    }

    // MARK: Reading

    /// Reads and parses the file away from the main actor; a large DXF takes
    /// a while. An SVG or a PDF is converted to DXF here too.
    nonisolated func reader(configuration: sending ReadConfiguration) -> sending FileWrapperDocumentReader<DXFDrawing> {
        let contentType = configuration.contentType
        return FileWrapperDocumentReader(configuration) { file in
            try DXFDrawing(
                displayName: file.preferredFilename ?? file.filename ?? "Drawing.dxf",
                data: file.regularFileContents ?? Data(),
                contentType: contentType
            )
        }
    }

    func apply(snapshot: sending DXFDrawing, previous: sending DXFDrawing?) async throws {
        readDrawing = snapshot
    }

    // MARK: Writing

    nonisolated func writer(configuration: sending WriteConfiguration) -> sending FileWrapperDocumentWriter<DXFDrawing> {
        let contentType = configuration.contentType
        return FileWrapperDocumentWriter(configuration) { drawing, _ in
            // Whatever asks, DXF is not written into an SVG or a PDF.
            guard Self.writableContentTypes.contains(where: { contentType.conforms(to: $0) }) else {
                let reason = "The drawing was converted to DXF and can't be saved over the file it was opened from."
                throw CocoaError(.fileWriteUnknown, userInfo: [
                    NSLocalizedDescriptionKey: reason,
                    NSLocalizedFailureReasonErrorKey: reason,
                    NSLocalizedRecoverySuggestionErrorKey: "Export it as a DXF file instead.",
                ])
            }
            let wrapper = FileWrapper(regularFileWithContents: drawing.data)
            wrapper.preferredFilename = drawing.displayName
            return wrapper
        }
    }

    func snapshot(contentType: UTType) async throws -> sending DXFDrawing {
        if let drawing {
            return drawing
        }
        // Asked before anything was read, for a document that has a file.
        // On iOS and visionOS that is how a new document's file comes to be:
        // the document is made for a file that is not there yet and is at
        // once asked what to put in it. A file that is there and not read
        // yet is never written over.
        if let fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedFailureReasonErrorKey: "The drawing has not finished opening.",
            ])
        }
        return newDrawing()
    }

    private nonisolated static func uniqueContentTypes(_ types: [UTType?]) -> [UTType] {
        var seen: Set<String> = []
        var uniqueTypes: [UTType] = []

        for type in types.compactMap(\.self) where seen.insert(type.identifier).inserted {
            uniqueTypes.append(type)
        }

        return uniqueTypes
    }
}

/// The lines of a DXF's text, as the parser counts them.
enum DXFSourceLines {
    /// `text` without the given lines. Everything else stays as it is,
    /// each line break included: LF, CR or CRLF.
    static func removing(_ ranges: [Range<Int>], from text: String) -> String {
        let bytes = Array(text.utf8)
        // Where each line starts; one more entry than there are lines, so
        // that a line's end is the next one's start.
        var starts = [0]
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x0D {
                if index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                    index += 1
                }
                starts.append(index + 1)
            } else if bytes[index] == 0x0A {
                starts.append(index + 1)
            }
            index += 1
        }
        starts.append(bytes.count)

        var kept: [UInt8] = []
        kept.reserveCapacity(bytes.count)
        var cursor = 0
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            let from = starts[min(max(range.lowerBound, 0), starts.count - 1)]
            let to = starts[min(max(range.upperBound, 0), starts.count - 1)]
            guard to > cursor else { continue }
            if from > cursor {
                kept.append(contentsOf: bytes[cursor..<from])
            }
            cursor = to
        }
        kept.append(contentsOf: bytes[cursor...])
        return String(decoding: kept, as: UTF8.self)
    }
}
