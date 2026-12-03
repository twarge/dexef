// Copyright (C) 2026 Twarge LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    // DXF is an ASCII text interchange format. Declaring it as `.image`
    // makes DocumentManager treat new documents as images, which breaks the
    // FileDocument serialize/import path used by NewDocumentButton on iOS
    // ("com.apple.DocumentManager error 1" / "Content serialization failed").
    static let dxf = UTType(exportedAs: "com.twarge.dexef.dxf", conformingTo: .text)
    static let libreOfficeDXF = UTType(importedAs: "org.libreoffice.dxf-document", conformingTo: .text)
    static let firmshellDXF = UTType(importedAs: "com.firmshell.dxfdrawing", conformingTo: .text)
}

struct DXFDocument: FileDocument, Identifiable {
    /// DXF under any of the type names that claim the extension. Which of
    /// them a file is given depends on what else is installed.
    private static var dxfContentTypes: [UTType] {
        uniqueContentTypes([
            .dxf,
            UTType(filenameExtension: "dxf"),
            UTType(filenameExtension: "DXF"),
            UTType(mimeType: "image/vnd.dxf"),
            .libreOfficeDXF,
            .firmshellDXF,
        ])
    }

    static var readableContentTypes: [UTType] {
        // Vector drawings in other formats open converted to DXF.
        uniqueContentTypes(dxfContentTypes + [.svg, .pdf])
    }

    /// A DXF file is saved where it is, whatever its type is called; a new
    /// one is the first of these.
    static var writableContentTypes: [UTType] {
        dxfContentTypes
    }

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

    init(configuration: ReadConfiguration) throws {
        let data = configuration.file.regularFileContents ?? Data()
        try self.init(
            displayName: configuration.file.preferredFilename ?? "Drawing.dxf",
            data: data,
            contentType: configuration.contentType
        )
    }

    /// The DXF a file holds, or the DXF an SVG or a PDF converts to. A
    /// converted drawing is from then on an ordinary DXF document: it is what
    /// Save, Export, Copy and Share hand on.
    private init(displayName: String, data: Data, contentType: UTType?) throws {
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

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        // Whatever asks, DXF is not written into an SVG or a PDF.
        guard Self.writableContentTypes.contains(where: { configuration.contentType.conforms(to: $0) }) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "The drawing was converted to DXF and can't be saved over the file it was opened from.",
                NSLocalizedRecoverySuggestionErrorKey: "Export it as a DXF file instead.",
            ])
        }
        let wrapper = FileWrapper(regularFileWithContents: data)
        wrapper.preferredFilename = displayName
        return wrapper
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

    private static func uniqueContentTypes(_ types: [UTType?]) -> [UTType] {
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
