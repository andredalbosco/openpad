import PDFKit
import UIKit

/// Pages and ink share a top-down world measured in PDF points.
final class BoardCanvas: UIView, UIGestureRecognizerDelegate {
    private let document: BoardDocument
    private let cameraKey: String
    private var pageSource: PDFDocument?
    private var pages: [CGRect] = []
    private var tiles: [Int: BoardPageTiles] = [:]
    private var renderLock = NSLock()
    private let savedInk = BoardInkView()
    private let liveInk = CAShapeLayer()
    private var livePath: CGPath?
    private var cameraCenter = CGPoint.zero
    private var scale: CGFloat = 1
    private var needsInitialFit = true
    private var cameraChanged = false
    private var pinchAnchor = CGPoint.zero
    private let pan = UIPanGestureRecognizer()
    private let pinch = UIPinchGestureRecognizer()
    private let eraser = UILongPressGestureRecognizer()
    private var lastErasePoint: CGPoint?
    private lazy var input = InkInput(boardView: self, worldPoint: { [weak self] p in
        self?.worldPoint(p) ?? p
    }, zoom: { [weak self] in self?.scale ?? 1 }, preview: { [weak self] path in
        self?.livePath = path
        self?.displayLiveInk()
    }, commit: { [weak self] path in
        guard let self, self.inkEnabled, self.pageSource === self.document.pdf else { return }
        self.document.appendStroke(path)
        self.savedInk.append(path)
        self.onStrokeCommitted?()
    })

    var onStrokeCommitted: (() -> Void)?
    var isErasing = false {
        didSet { finishStroke(); updateTool() }
    }
    var inkEnabled = false {
        didSet { updateTool() }
    }

    private func updateTool() {
        if !inkEnabled, lastErasePoint != nil {
            lastErasePoint = nil
            refreshInk()
        }
        input.isEnabled = inkEnabled && !isErasing
        eraser.isEnabled = inkEnabled && isErasing
    }

    init(document: BoardDocument, cameraKey: String) {
        self.document = document
        self.cameraKey = cameraKey
        super.init(frame: .zero)
        backgroundColor = UIColor(white: 0.94, alpha: 1)
        clipsToBounds = true
        isMultipleTouchEnabled = true
        savedInk.isOpaque = false
        savedInk.backgroundColor = .clear
        savedInk.isUserInteractionEnabled = false
        addSubview(savedInk)
        liveInk.fillColor = UIColor.black.cgColor
        liveInk.anchorPoint = .zero
        layer.addSublayer(liveInk)

        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        #if targetEnvironment(macCatalyst)
        pan.allowedTouchTypes.append(NSNumber(value: UITouch.TouchType.indirectPointer.rawValue))
        #endif
        pan.allowedScrollTypesMask = .all
        pan.addTarget(self, action: #selector(panned(_:)))
        pinch.addTarget(self, action: #selector(pinched(_:)))
        pan.delegate = self
        pinch.delegate = self
        addGestureRecognizer(pan)
        addGestureRecognizer(pinch)
        eraser.minimumPressDuration = 0
        eraser.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        eraser.addTarget(self, action: #selector(erased(_:)))
        addGestureRecognizer(eraser)
        updateTool()
        reload()
    }

    required init?(coder: NSCoder) { fatalError("Use init(document:)") }

    func reload() {
        input.finish()
        lastErasePoint = nil
        livePath = nil
        tiles.values.forEach { $0.removeFromSuperlayer() }
        tiles.removeAll()
        renderLock = NSLock()
        let pdf = document.pdf
        pageSource = pdf
        let reference = pdf.documentRef
        var top: CGFloat = 0
        pages = (0..<pdf.pageCount).map { index in
            let size: CGSize = autoreleasepool {
                let box: CGRect, rotation: Int
                if let page = reference?.page(at: index + 1) {
                    box = page.getBoxRect(.cropBox)
                    rotation = Int(page.rotationAngle)
                } else if let page = pdf.page(at: index) {
                    box = page.bounds(for: .cropBox)
                    rotation = page.rotation
                } else {
                    return CGSize(width: 612, height: 792)
                }
                guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else {
                    return CGSize(width: 612, height: 792)
                }
                return rotation % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
            }
            let frame = CGRect(x: -size.width / 2, y: top, width: size.width, height: size.height)
            top = frame.maxY + 24
            return frame
        }
        cameraChanged = false
        var camera = document.camera
        #if targetEnvironment(macCatalyst)
        if let data = UserDefaults.standard.data(forKey: cameraKey),
           let local = try? PropertyListDecoder().decode(BoardCameraState.self, from: data),
           local.center.x.isFinite, local.center.y.isFinite, local.zoom.isFinite, local.zoom > 0 { camera = local }
        #endif
        needsInitialFit = camera == nil
        if let position = camera {
            cameraCenter = position.center
            scale = limitedZoom(position.zoom)
        }
        refreshInk()
        setNeedsLayout()
    }

    func refreshInk() { savedInk.replace(with: document.strokes) }

    func finishStroke() {
        input.finish()
        finishErase()
        rememberCamera()
    }

    @objc private func erased(_ gesture: UILongPressGestureRecognizer) {
        guard inkEnabled, isErasing else { return }
        switch gesture.state {
        case .began, .changed, .ended:
            if gesture.state != .began && lastErasePoint == nil { return }
            let point = worldPoint(gesture.location(in: self))
            savedInk.hideStrokes(from: lastErasePoint ?? point, to: point, radius: 8 / scale)
            lastErasePoint = point
            if gesture.state == .ended { finishErase() }
        case .cancelled, .failed:
            lastErasePoint = nil
            refreshInk()
        default: break
        }
    }

    private func finishErase() {
        guard lastErasePoint != nil else { return }
        lastErasePoint = nil
        guard !savedInk.hiddenStrokes.isEmpty else { return }
        document.eraseStrokes(at: savedInk.hiddenStrokes)
        refreshInk()
        onStrokeCommitted?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        savedInk.frame = bounds
        if needsInitialFit, let first = pages.first {
            let width = max(1, bounds.width - 40), height = max(1, bounds.height - 40)
            scale = limitedZoom(min(width / first.width, height / first.height))
            cameraCenter = CGPoint(x: first.midX, y: first.midY)
            needsInitialFit = false
        }
        displayCamera()
    }

    private func worldPoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: cameraCenter.x + (p.x - bounds.midX) / scale, y: cameraCenter.y + (p.y - bounds.midY) / scale)
    }

    private func viewPoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: bounds.midX + (p.x - cameraCenter.x) * scale, y: bounds.midY + (p.y - cameraCenter.y) * scale)
    }

    private func firstPage(endingAtOrAfter y: CGFloat) -> Int {
        var low = 0, high = pages.count
        while low < high {
            let middle = low + (high - low) / 2
            if pages[middle].maxY < y { low = middle + 1 } else { high = middle }
        }
        return low
    }

    var currentPageIndex: Int {
        guard !pages.isEmpty else { return 0 }
        let next = min(pages.count - 1, firstPage(endingAtOrAfter: cameraCenter.y))
        if next > 0, pages[next].minY - cameraCenter.y > cameraCenter.y - pages[next - 1].maxY { return next - 1 }
        return next
    }

    func goToPage(_ index: Int) {
        guard pages.indices.contains(index) else { return }
        finishStroke()
        layoutIfNeeded()
        let rect = pages[index]
        cameraCenter = CGPoint(x: rect.midX, y: rect.minY + min(rect.height / 2, max(0, bounds.height / 2 - 20) / scale))
        moveCamera()
        rememberCamera()
    }

    func zoom(by factor: CGFloat) {
        guard factor.isFinite, factor > 0 else { return }
        finishStroke()
        scale = limitedZoom(scale * factor)
        moveCamera()
        rememberCamera()
    }

    private func limitedZoom(_ value: CGFloat) -> CGFloat { min(32, max(1 / 64, value)) }

    private func zoom(to value: CGFloat, around location: CGPoint, keeping anchor: CGPoint) {
        scale = limitedZoom(value)
        cameraCenter = CGPoint(x: anchor.x - (location.x - bounds.midX) / scale,
                         y: anchor.y - (location.y - bounds.midY) / scale)
        moveCamera()
    }

    private func moveCamera() {
        needsInitialFit = false
        cameraChanged = true
        displayCamera()
    }

    private func rememberCamera() {
        if cameraChanged {
            let position = BoardCameraState(center: cameraCenter, zoom: scale)
            #if targetEnvironment(macCatalyst)
            if let data = try? PropertyListEncoder().encode(position) { UserDefaults.standard.set(data, forKey: cameraKey) }
            #else
            document.saveCamera(position)
            #endif
            cameraChanged = false
        }
    }

    private func displayCamera() {
        let start = worldPoint(CGPoint(x: bounds.minX - 40, y: bounds.minY - 40))
        let visible = CGRect(origin: start, size: CGSize(width: (bounds.width + 80) / scale,
                                                        height: (bounds.height + 80) / scale))
        var needed: Set<Int> = []
        var index = firstPage(endingAtOrAfter: visible.minY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        while index < pages.count, pages[index].minY <= visible.maxY {
            let rect = pages[index]
            if visible.intersects(rect) {
                needed.insert(index)
                if tiles[index] == nil, let source = pageSource, let page = source.page(at: index) {
                    let tile = BoardPageTiles(page: page, document: source, lock: renderLock, size: rect.size,
                                              displayScale: traitCollection.displayScale)
                    layer.insertSublayer(tile, below: savedInk.layer)
                    tiles[index] = tile
                }
                tiles[index]?.position = viewPoint(rect.origin)
                tiles[index]?.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
            }
            index += 1
        }
        for index in tiles.keys.filter({ !needed.contains($0) }) {
            tiles.removeValue(forKey: index)?.removeFromSuperlayer()
        }
        CATransaction.commit()
        savedInk.setCamera(center: cameraCenter, scale: scale)
        displayLiveInk()
    }

    private func displayLiveInk() {
        var transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                          tx: bounds.midX - cameraCenter.x * scale, ty: bounds.midY - cameraCenter.y * scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        liveInk.bounds = CGRect(origin: .zero, size: bounds.size)
        liveInk.position = bounds.origin
        liveInk.path = livePath?.copy(using: &transform)
        CATransaction.commit()
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began, .changed:
            let delta = g.translation(in: self)
            g.setTranslation(.zero, in: self)
            guard pinch.state != .began, pinch.state != .changed else { return }
            if g.modifierFlags.contains(.command) {
                let location = g.location(in: self)
                zoom(to: scale * exp(delta.y / 250), around: location, keeping: worldPoint(location))
            } else {
                cameraCenter.x -= delta.x / scale
                cameraCenter.y -= delta.y / scale
                moveCamera()
            }
        case .ended, .cancelled: rememberCamera()
        default: break
        }
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        let location = g.location(in: self)
        switch g.state {
        case .began, .changed:
            if g.state == .began { pinchAnchor = worldPoint(location) }
            zoom(to: scale * g.scale, around: location, keeping: pinchAnchor)
            g.scale = 1
        case .ended, .cancelled: rememberCamera()
        default: break
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (gestureRecognizer === pinch && other === pan) || (gestureRecognizer === pan && other === pinch)
    }
}

/// A visible page retains only the tiles needed at the current display resolution.
private final class BoardPageTiles: CATiledLayer {
    private let page: PDFPage?
    private let source: PDFDocument?
    private let drawingLock: NSLock

    init(page: PDFPage, document: PDFDocument, lock: NSLock, size: CGSize, displayScale: CGFloat) {
        self.page = page
        source = document
        drawingLock = lock
        super.init()
        anchorPoint = .zero
        bounds = CGRect(origin: .zero, size: size)
        isOpaque = false
        contentsScale = max(1, displayScale)
        tileSize = CGSize(width: 512, height: 512)
        levelsOfDetail = 12
        levelsOfDetailBias = 5
    }

    override init(layer: Any) {
        let original = layer as? BoardPageTiles
        page = original?.page
        source = original?.source
        drawingLock = original?.drawingLock ?? NSLock()
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("Use init(page:document:lock:size:displayScale:)") }
    override class func fadeDuration() -> CFTimeInterval { 0 }

    override func draw(in ctx: CGContext) {
        guard let page else { return }
        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.clip(to: bounds)
        drawingLock.lock()
        if let reference = page.pageRef {
            ctx.saveGState()
            ctx.concatenate(reference.getDrawingTransform(.cropBox, rect: bounds, rotate: 0, preserveAspectRatio: true))
            ctx.drawPDFPage(reference)
            ctx.restoreGState()
            // PDFKit applies the crop offset and page rotation to each annotation itself.
            if page.displaysAnnotations {
                for annotation in page.annotations where annotation.shouldDisplay {
                    ctx.saveGState()
                    annotation.draw(with: .cropBox, in: ctx)
                    ctx.restoreGState()
                }
            }
        } else {
            page.draw(with: .cropBox, to: ctx)
        }
        drawingLock.unlock()
        ctx.restoreGState()
    }
}

private final class BoardInkView: UIView {
    private var strokes: [(path: CGPath, bounds: CGRect)] = []
    private(set) var hiddenStrokes = IndexSet()
    private var centerPoint = CGPoint.zero
    private var scale: CGFloat = 1

    func replace(with paths: [CGPath]) {
        hiddenStrokes.removeAll()
        strokes = paths.map { ($0, $0.boundingBoxOfPath) }
        setNeedsDisplay()
    }

    func append(_ path: CGPath) {
        let box = path.boundingBoxOfPath
        strokes.append((path, box))
        setNeedsDisplay(box.applying(worldTransform).insetBy(dx: -1, dy: -1))
    }

    func hideStrokes(from start: CGPoint, to end: CGPoint, radius: CGFloat) {
        let eraser: CGPath
        if start == end {
            let circle = CGRect(x: start.x - radius, y: start.y - radius, width: radius * 2, height: radius * 2)
            eraser = CGPath(ellipseIn: circle, transform: nil)
        } else {
            let line = CGMutablePath()
            line.move(to: start)
            line.addLine(to: end)
            eraser = line.copy(strokingWithWidth: 2 * radius, lineCap: .round, lineJoin: .round, miterLimit: 1)
        }
        let bounds = eraser.boundingBoxOfPath
        for (index, stroke) in strokes.enumerated() where !hiddenStrokes.contains(index) && bounds.intersects(stroke.bounds) {
            if eraser.intersects(stroke.path) {
                hiddenStrokes.insert(index)
                setNeedsDisplay(stroke.bounds.applying(worldTransform).insetBy(dx: -1, dy: -1))
            }
        }
    }

    func setCamera(center: CGPoint, scale: CGFloat) {
        centerPoint = center
        self.scale = scale
        setNeedsDisplay()
    }

    private var worldTransform: CGAffineTransform {
        CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                          tx: bounds.midX - centerPoint.x * scale, ty: bounds.midY - centerPoint.y * scale)
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let camera = worldTransform
        let visible = rect.applying(camera.inverted())
        ctx.concatenate(camera)
        ctx.setFillColor(gray: 0, alpha: 1)
        for (index, stroke) in strokes.enumerated() where visible.intersects(stroke.bounds) && !hiddenStrokes.contains(index) {
            ctx.addPath(stroke.path)
            ctx.fillPath()
        }
    }
}
