import UIKit
import PDFKit

struct BoardCameraState: Codable, Equatable {
    let center: CGPoint
    let zoom: CGFloat
    // Positions saved before compact boards use the original 24-point page gap.
    var compactPages: Bool? = nil

    fileprivate var isValid: Bool { center.x.isFinite && center.y.isFinite && zoom.isFinite && zoom > 0 }
}

final class BoardDocument: UIDocument {
    private static let sourceName = "source.pdf"
    private static let manifestName = "board.plist"
    private static let studyName = "study.json"

    private struct StudyIndex: Decodable {
        let exercises: [BookExercise]
    }

    private struct Manifest: Codable {
        var version = 2
        var outlines: [Data] = []
        var camera: BoardCameraState?
        var highlights: [[HighlightLine]]?
    }

    private struct HighlightLine: Codable {
        let page: Int
        let bounds: CGRect

        func attach(to pdf: PDFDocument) -> PDFAnnotation? {
            guard (0..<pdf.pageCount).contains(page), let target = pdf.page(at: page),
                  !bounds.isEmpty, !bounds.isInfinite, bounds.minX.isFinite, bounds.minY.isFinite,
                  bounds.maxX.isFinite, bounds.maxY.isFinite else { return nil }
            let annotation = PDFHighlight.annotation(for: bounds)
            target.addAnnotation(annotation)
            return annotation
        }
    }

    // Board tiles may draw PDF annotations on a background thread.
    let pageDrawingLock = NSLock()
    @MainActor private var highlightAnnotations: [[PDFAnnotation]] = []
    @MainActor var canUndoHighlight: Bool { !highlightAnnotations.isEmpty }
    @MainActor private(set) var pdf = PDFDocument()
    @MainActor private(set) var exercises: [BookExercise] = []
    @MainActor private(set) var strokes: [CGPath] = []
    private enum StrokeEdit {
        case draw
        case erase([(index: Int, path: CGPath, data: Data)])
    }
    @MainActor private var strokeEdits: [StrokeEdit] = []
    @MainActor var canUndoStroke: Bool { !strokeEdits.isEmpty || !strokes.isEmpty }
    @MainActor var compactPages: Bool { manifest.version == 2 }
    @MainActor var camera: BoardCameraState? { manifest.camera }
    @MainActor var onReload: (() -> Void)?

    @MainActor private var manifest = Manifest()
    @MainActor private var sourceWrapper: FileWrapper?
    @MainActor private var studyWrapper: FileWrapper?

    /// Import once into a sibling staging directory, so an unsuccessful import leaves no partial board.
    static func create(fromPDF source: URL, at destination: URL) throws {
        guard source.isFileURL, destination.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let sourceAccess = source.startAccessingSecurityScopedResource()
        let destinationAccess = destination.startAccessingSecurityScopedResource()
        defer {
            if sourceAccess { source.stopAccessingSecurityScopedResource() }
            if destinationAccess { destination.stopAccessingSecurityScopedResource() }
        }
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var outcome: Result<Void, Error>?
        coordinator.coordinate(readingItemAt: source, options: .withoutChanges,
                               writingItemAt: destination, options: [], error: &coordinationError) { input, output in
            outcome = Result {
                let files = FileManager.default
                try requireRegularFile(input)
                guard !files.fileExists(atPath: output.path) else { throw CocoaError(.fileWriteFileExists) }
                let staging = output.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)", isDirectory: true)
                try files.createDirectory(at: staging, withIntermediateDirectories: false)
                defer { try? files.removeItem(at: staging) }
                let embedded = staging.appendingPathComponent(sourceName)
                try files.copyItem(at: input, to: embedded)
                _ = try openPDF(embedded)
                try encode(Manifest()).write(to: staging.appendingPathComponent(manifestName))
                try files.moveItem(at: staging, to: output)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw CocoaError(.fileWriteUnknown) }
        try outcome.get()
    }

    private static func requireRegularFile(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
    }

    private static func openPDF(_ url: URL) throws -> PDFDocument {
        guard let document = PDFDocument(url: url), !document.isLocked, document.pageCount > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return document
    }

    private static func encode(_ manifest: Manifest) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(manifest)
    }

    // UIDocument coordinates this read on its file-access queue. Keep the PDF file-backed.
    override func read(from url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
        let source = url.appendingPathComponent(Self.sourceName)
        let index = url.appendingPathComponent(Self.manifestName)
        try Self.requireRegularFile(source)
        try Self.requireRegularFile(index)
        var loaded = try PropertyListDecoder().decode(Manifest.self, from: Data(contentsOf: index))
        guard (1...2).contains(loaded.version), loaded.camera?.isValid != false else { throw CocoaError(.fileReadCorruptFile) }
        // Existing ink is stored in absolute board coordinates. Keep its page layout for the life of those marks.
        if loaded.version == 1 && loaded.outlines.isEmpty { loaded.version = 2 }
        let paths = try loaded.outlines.map(BoardPath.decode)
        let document = try Self.openPDF(source)
        let highlights = try (loaded.highlights ?? []).map { group in
            try group.map { line in
                guard let annotation = line.attach(to: document) else { throw CocoaError(.fileReadCorruptFile) }
                return annotation
            }
        }
        let wrapper = try FileWrapper(url: source, options: [])
        let studyURL = url.appendingPathComponent(Self.studyName)
        var study: FileWrapper?
        var exercises: [BookExercise] = []
        if FileManager.default.fileExists(atPath: studyURL.path) {
            try Self.requireRegularFile(studyURL)
            let file = try FileWrapper(url: studyURL, options: .immediate)
            study = file
            if let data = file.regularFileContents, let index = try? JSONDecoder().decode(StudyIndex.self, from: data) {
                exercises = index.exercises.filter { (1...document.pageCount).contains($0.page) && !$0.title.isEmpty }
            }
        }
        onModelQueue {
            self.pdf = document
            self.strokes = paths
            self.highlightAnnotations = highlights
            self.strokeEdits.removeAll()
            self.manifest = loaded
            self.sourceWrapper = wrapper
            self.studyWrapper = study
            self.exercises = exercises
            self.onReload?()
        }
    }

    // The returned directory and manifest are a new snapshot. The original source wrapper
    // retains its filename so the coordinated package writer can hard-link the unchanged PDF.
    override func contents(forType typeName: String) throws -> Any {
        let (source, snapshot, study) = onModelQueue { (self.sourceWrapper, self.manifest, self.studyWrapper) }
        guard let source else { throw CocoaError(.fileWriteUnknown) }
        let index = FileWrapper(regularFileWithContents: try Self.encode(snapshot))
        var files = [Self.sourceName: source, Self.manifestName: index]
        files[Self.studyName] = study
        return FileWrapper(directoryWithFileWrappers: files)
    }

    private func onModelQueue<T>(_ action: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated { action() } }
        return DispatchQueue.main.sync { action() }
    }

    @MainActor func appendStroke(_ path: CGPath) {
        guard let outline = path.copy(), let data = BoardPath.encode(outline) else { return }
        strokes.append(outline)
        manifest.outlines.append(data)
        strokeEdits.append(.draw)
        updateChangeCount(.done)
    }

    @MainActor func highlight(_ selection: PDFSelection) {
        let lines = PDFHighlight.lines(in: selection, document: pdf).map {
            HighlightLine(page: pdf.index(for: $0.page), bounds: $0.bounds)
        }
        guard !lines.isEmpty else { return }
        let annotations = pageDrawingLock.withLock { lines.compactMap { $0.attach(to: pdf) } }
        if manifest.highlights == nil { manifest.highlights = [] }
        manifest.highlights?.append(lines)
        highlightAnnotations.append(annotations)
        updateChangeCount(.done)
    }

    @MainActor func undoHighlight() {
        guard let group = highlightAnnotations.popLast() else { return }
        pageDrawingLock.withLock {
            for annotation in group { annotation.page?.removeAnnotation(annotation) }
        }
        manifest.highlights?.removeLast()
        updateChangeCount(.done)
    }

    @MainActor func eraseStrokes(at indices: IndexSet) {
        guard let last = indices.last, strokes.indices.contains(last) else { return }
        let removed = indices.map { (index: $0, path: strokes[$0], data: manifest.outlines[$0]) }
        for index in indices.reversed() {
            strokes.remove(at: index)
            manifest.outlines.remove(at: index)
        }
        strokeEdits.append(.erase(removed))
        updateChangeCount(.done)
    }

    @MainActor func undoStroke() {
        guard canUndoStroke else { return }
        if case .erase(let removed) = strokeEdits.popLast() {
            for stroke in removed {
                strokes.insert(stroke.path, at: stroke.index)
                manifest.outlines.insert(stroke.data, at: stroke.index)
            }
        } else {
            // With no session history, Undo still removes the newest persisted stroke.
            strokes.removeLast()
            manifest.outlines.removeLast()
        }
        updateChangeCount(.done)
    }

    @MainActor func saveCamera(_ value: BoardCameraState) {
        guard value.isValid, camera != value else { return }
        manifest.camera = value
        updateChangeCount(.done)
    }
}

// One command byte followed by its control points as little-endian Float64 pairs.
private enum BoardPath {
    private static func pointCount(_ type: CGPathElementType) -> Int {
        switch type {
        case .moveToPoint, .addLineToPoint: return 1
        case .addQuadCurveToPoint: return 2
        case .addCurveToPoint: return 3
        case .closeSubpath: return 0
        @unknown default: return -1
        }
    }

    private static func isDrawable(_ path: CGPath) -> Bool {
        let bounds = path.boundingBoxOfPath
        return !path.isEmpty && !bounds.isEmpty && !bounds.isInfinite &&
            bounds.minX.isFinite && bounds.minY.isFinite && bounds.maxX.isFinite && bounds.maxY.isFinite
    }

    static func encode(_ path: CGPath) -> Data? {
        guard isDrawable(path) else { return nil }
        var result = Data()
        var valid = true
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            let count = pointCount(element.type)
            guard count >= 0 else { valid = false; return }
            result.append(UInt8(element.type.rawValue))
            for i in 0..<count {
                let point = element.points[i]
                guard point.x.isFinite, point.y.isFinite else { valid = false; return }
                for coordinate in [point.x, point.y] {
                    var bits = Double(coordinate).bitPattern.littleEndian
                    withUnsafeBytes(of: &bits) { result.append(contentsOf: $0) }
                }
            }
        }
        return valid ? result : nil
    }

    static func decode(_ data: Data) throws -> CGPath {
        let path = CGMutablePath()
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            func coordinate() throws -> CGFloat {
                let bits = bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                offset += 8
                let value = Double(bitPattern: UInt64(littleEndian: bits))
                guard value.isFinite else { throw CocoaError(.fileReadCorruptFile) }
                return CGFloat(value)
            }
            func point() throws -> CGPoint { try CGPoint(x: coordinate(), y: coordinate()) }
            while offset < bytes.count {
                guard let type = CGPathElementType(rawValue: Int32(bytes[offset])) else { throw CocoaError(.fileReadCorruptFile) }
                offset += 1
                let count = pointCount(type)
                guard count >= 0, bytes.count - offset >= count * 16,
                      type == .moveToPoint || !path.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                switch type {
                case .moveToPoint: path.move(to: try point())
                case .addLineToPoint: path.addLine(to: try point())
                case .addQuadCurveToPoint:
                    let control = try point()
                    path.addQuadCurve(to: try point(), control: control)
                case .addCurveToPoint:
                    let control1 = try point(), control2 = try point()
                    path.addCurve(to: try point(), control1: control1, control2: control2)
                case .closeSubpath: path.closeSubpath()
                @unknown default: throw CocoaError(.fileReadCorruptFile)
                }
            }
        }
        guard isDrawable(path), let outline = path.copy() else { throw CocoaError(.fileReadCorruptFile) }
        return outline
    }
}
