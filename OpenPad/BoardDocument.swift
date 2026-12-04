import UIKit
import PDFKit

struct BoardCameraState: Codable, Equatable {
    let center: CGPoint
    let zoom: CGFloat

    fileprivate var isValid: Bool { center.x.isFinite && center.y.isFinite && zoom.isFinite && zoom > 0 }
}

final class BoardDocument: UIDocument {
    private static let sourceName = "source.pdf"
    private static let manifestName = "board.plist"

    private struct Manifest: Codable {
        var version = 1
        var outlines: [Data] = []
        var camera: BoardCameraState?
    }

    @MainActor private(set) var pdf = PDFDocument()
    @MainActor private(set) var strokes: [CGPath] = []
    @MainActor var camera: BoardCameraState? { manifest.camera }
    @MainActor var onReload: (() -> Void)?

    @MainActor private var manifest = Manifest()
    @MainActor private var sourceWrapper: FileWrapper?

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
        let loaded = try PropertyListDecoder().decode(Manifest.self, from: Data(contentsOf: index))
        guard loaded.version == 1, loaded.camera?.isValid != false else { throw CocoaError(.fileReadCorruptFile) }
        let paths = try loaded.outlines.map(BoardPath.decode)
        let document = try Self.openPDF(source)
        let wrapper = try FileWrapper(url: source, options: [])
        onModelQueue {
            self.pdf = document
            self.strokes = paths
            self.manifest = loaded
            self.sourceWrapper = wrapper
            self.onReload?()
        }
    }

    // The returned directory and manifest are a new snapshot. The original source wrapper
    // retains its filename so the coordinated package writer can hard-link the unchanged PDF.
    override func contents(forType typeName: String) throws -> Any {
        let (source, snapshot) = onModelQueue { (self.sourceWrapper, self.manifest) }
        guard let source else { throw CocoaError(.fileWriteUnknown) }
        let index = FileWrapper(regularFileWithContents: try Self.encode(snapshot))
        return FileWrapper(directoryWithFileWrappers: [Self.sourceName: source, Self.manifestName: index])
    }

    private func onModelQueue<T>(_ action: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated { action() } }
        return DispatchQueue.main.sync { action() }
    }

    @MainActor func appendStroke(_ path: CGPath) {
        guard let outline = path.copy(), let data = BoardPath.encode(outline) else { return }
        strokes.append(outline)
        manifest.outlines.append(data)
        updateChangeCount(.done)
    }

    @MainActor func undoStroke() {
        guard !strokes.isEmpty else { return }
        strokes.removeLast()
        manifest.outlines.removeLast()
        // Removing a persisted stroke is also a new document edit.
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
