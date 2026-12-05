import PDFKit
import UIKit

private let boardBackground = UIColor(white: 0.94, alpha: 1)

enum BoardScrollGuidance: String, CaseIterable {
    case off, standard, strong

    fileprivate var driftRatio: CGFloat {
        switch self {
        case .off: return 0
        case .standard: return 0.5
        case .strong: return 1
        }
    }
}

struct BoardPreferences: Equatable {
    var showsDots = true
    var spacingMM = 5.0
    var dotOpacity = 0.4
    var scrollGuidance = BoardScrollGuidance.standard

    static var saved: Self {
        let defaults = UserDefaults.standard
        var value = Self()
        value.showsDots = defaults.object(forKey: "BoardShowsDots") as? Bool ?? value.showsDots
        let spacing = defaults.double(forKey: "BoardDotSpacingMM")
        if (2...10).contains(spacing) { value.spacingMM = spacing }
        let opacity = defaults.double(forKey: "BoardDotOpacity")
        if (0.1...0.9).contains(opacity) { value.dotOpacity = opacity }
        if let name = defaults.string(forKey: "BoardScrollGuidance"), let guidance = BoardScrollGuidance(rawValue: name) {
            value.scrollGuidance = guidance
        }
        return value
    }

    fileprivate func save() {
        let defaults = UserDefaults.standard
        defaults.set(showsDots, forKey: "BoardShowsDots")
        defaults.set(spacingMM, forKey: "BoardDotSpacingMM")
        defaults.set(dotOpacity, forKey: "BoardDotOpacity")
        defaults.set(scrollGuidance.rawValue, forKey: "BoardScrollGuidance")
    }
}

/// Follow the book vertically until the swipe has a clear sideways component.
private struct BookPanGuide {
    private var driftRatio: CGFloat = 0
    private var sidewaysTravel: CGFloat = 0
    var followsPage: Bool { driftRatio > 0 }

    mutating func begin(onPage: Bool, guidance: BoardScrollGuidance) {
        driftRatio = onPage ? guidance.driftRatio : 0
        sidewaysTravel = 0
    }

    mutating func movement(for delta: CGPoint) -> CGPoint {
        guard followsPage else { return delta }
        // Measure in screen points so the gesture feels the same at every zoom.
        let x = sidewaysTravel + delta.x
        let driftAllowance = abs(delta.y) * driftRatio
        sidewaysTravel = x >= 0 ? max(0, x - driftAllowance) : min(0, x + driftAllowance)
        if abs(sidewaysTravel) >= 5 {
            driftRatio = 0
            return CGPoint(x: sidewaysTravel, y: delta.y)
        }
        return CGPoint(x: 0, y: delta.y)
    }
}

/// Pages and ink share a top-down world measured in PDF points.
final class BoardCanvas: UIView, UIGestureRecognizerDelegate {
    private let document: BoardDocument
    private let cameraKey: String
    private var pageSource: PDFDocument?
    private var pages: [CGRect] = []
    private var tiles: [Int: BoardPageTiles] = [:]
    private let dots = BoardDotGrid()
    private let savedInk = BoardInkView()
    private let liveInk = CAShapeLayer()
    private var livePath: CGPath?
    private var cameraCenter = CGPoint.zero
    private var scale: CGFloat = 1
    private var needsInitialFit = true
    private var cameraChanged = false
    private var pinchAnchor = CGPoint.zero
    private var previousPanTouches = 0
    private var restartPan = false
    private var directPan = false
    private var canCoast = false
    private var deceleration: CADisplayLink?
    private var velocity = CGPoint.zero
    private var lastFrameTime: CFTimeInterval = 0
    private let pan = UIPanGestureRecognizer()
    private var panGuide = BookPanGuide()
    private let pinch = UIPinchGestureRecognizer()
    private let eraser = UILongPressGestureRecognizer()
    private var lastErasePoint: CGPoint?
    private lazy var input = InkInput(boardView: self, worldPoint: { [weak self] p in
        self?.stopCoasting()
        return self?.worldPoint(p) ?? p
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
    var preferences = BoardPreferences.saved {
        didSet {
            guard preferences != oldValue else { return }
            preferences.save()
            dots.isHidden = !preferences.showsDots
            positionDots()
        }
    }
    var showsDots: Bool {
        get { preferences.showsDots }
        set { preferences.showsDots = newValue }
    }

    private func positionDots() {
        if showsDots {
            dots.position(in: bounds, center: cameraCenter, zoom: scale,
                          spacingMM: preferences.spacingMM, opacity: preferences.dotOpacity)
        }
    }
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
        input.setTool(enabled: inkEnabled, erasing: isErasing)
        eraser.isEnabled = inkEnabled && isErasing
    }

    init(document: BoardDocument, cameraKey: String) {
        self.document = document
        self.cameraKey = cameraKey
        super.init(frame: .zero)
        backgroundColor = boardBackground
        clipsToBounds = true
        isMultipleTouchEnabled = true
        dots.isHidden = !showsDots
        addSubview(dots)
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
        stopCoasting(save: false)
        input.finish()
        lastErasePoint = nil
        livePath = nil
        tiles.values.forEach { $0.removeFromSuperlayer() }
        tiles.removeAll()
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
            top = frame.maxY + (document.compactPages ? 0 : 24)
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
            cameraCenter = restoredCenter(position)
            scale = limitedZoom(position.zoom)
        }
        refreshInk()
        setNeedsLayout()
    }

    private func restoredCenter(_ camera: BoardCameraState) -> CGPoint {
        let oldCompact = camera.compactPages ?? false
        guard oldCompact != document.compactPages, !pages.isEmpty else { return camera.center }
        let oldGap: CGFloat = oldCompact ? 0 : 24
        let newGap: CGFloat = document.compactPages ? 0 : 24
        // Locate the camera in its saved layout and keep its offset from the same PDF page.
        let delta = oldGap - newGap
        var low = 0, high = pages.count
        while low < high {
            let mid = low + (high - low) / 2
            if pages[mid].minY + CGFloat(mid) * delta <= camera.center.y { low = mid + 1 } else { high = mid }
        }
        let i = max(0, low - 1)
        var y = camera.center.y - CGFloat(i) * delta
        if i + 1 < pages.count, oldGap > 0, y > pages[i].maxY {
            y = pages[i].maxY + (y - pages[i].maxY) * newGap / oldGap
        }
        return CGPoint(x: camera.center.x, y: y)
    }

    func refreshInk() { savedInk.replace(with: document.strokes) }

    func refreshHighlights() {
        for tile in tiles.values { tile.setNeedsDisplay() }
    }

    func finishStroke() {
        stopCoasting()
        input.finish()
        finishErase()
        rememberCamera()
    }

    @objc private func erased(_ gesture: UILongPressGestureRecognizer) {
        input.setEraserContact(gesture.state == .began || gesture.state == .changed)
        guard inkEnabled, isErasing else { return }
        switch gesture.state {
        case .began, .changed, .ended:
            if gesture.state != .began && lastErasePoint == nil { return }
            let point = worldPoint(gesture.location(in: self))
            savedInk.hideStrokes(from: lastErasePoint ?? point, to: point, radius: InkInput.eraserRadius / scale)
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
            let widths = pages.map(\.width).sorted()
            let bookWidth = max(first.width, widths[widths.count / 2])
            scale = limitedZoom(min(width / bookWidth, height / first.height))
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

    fileprivate func isOnPage(_ location: CGPoint) -> Bool {
        let point = worldPoint(location)
        let index = firstPage(endingAtOrAfter: point.y)
        return index < pages.count && pages[index].contains(point)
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

    func fitPageWidth() {
        finishStroke()
        layoutIfNeeded()
        guard !pages.isEmpty, bounds.width > 40 else { return }
        let page = pages[currentPageIndex]
        scale = limitedZoom((bounds.width - 40) / page.width)
        cameraCenter.x = page.midX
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
            let position = BoardCameraState(center: cameraCenter, zoom: scale, compactPages: document.compactPages)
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
        positionDots()
        while index < pages.count, pages[index].minY <= visible.maxY {
            let rect = pages[index]
            if visible.intersects(rect) {
                needed.insert(index)
                if tiles[index] == nil, let source = pageSource, let page = source.page(at: index) {
                    let tile = BoardPageTiles(page: page, document: source, lock: document.pageDrawingLock, size: rect.size,
                                              displayScale: traitCollection.displayScale,
                                              drawsDivider: document.compactPages && index > 0)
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
        let touches = g.numberOfTouches
        switch g.state {
        case .began, .changed, .ended:
            let delta = g.translation(in: self)
            if g.state == .began {
                stopCoasting()
                let point = g.location(in: self)
                let start = CGPoint(x: point.x - delta.x, y: point.y - delta.y)
                panGuide.begin(onPage: isOnPage(start), guidance: preferences.scrollGuidance)
                previousPanTouches = touches
                restartPan = false
                canCoast = false
            }
            g.setTranslation(.zero, in: self)
            if pinch.state == .began || pinch.state == .changed || restartPan ||
                (g.state == .changed && previousPanTouches != touches) {
                previousPanTouches = touches
                restartPan = false
                canCoast = false
                panGuide.begin(onPage: isOnPage(g.location(in: self)), guidance: preferences.scrollGuidance)
            } else if g.modifierFlags.contains(.command) {
                let location = g.location(in: self)
                zoom(to: scale * exp(delta.y / 250), around: location, keeping: worldPoint(location))
                canCoast = false
            } else {
                let movement = panGuide.movement(for: delta)
                if movement != .zero { translate(by: movement) }
                // Scroll devices deliver their own momentum. Only a physical finger drag needs a glide.
                if g.state != .ended { canCoast = directPan && touches == 1 }
            }
            if g.state == .ended {
                if canCoast {
                    var velocity = g.velocity(in: self)
                    if panGuide.followsPage { velocity.x = 0 }
                    startCoasting(velocity)
                }
                if deceleration == nil { rememberCamera() }
                canCoast = false
            }
        case .cancelled: canCoast = false; rememberCamera()
        default: break
        }
    }

    private func translate(by delta: CGPoint) {
        cameraCenter.x -= delta.x / scale
        cameraCenter.y -= delta.y / scale
        moveCamera()
    }

    #if targetEnvironment(macCatalyst)
    func scroll(by delta: CGPoint) {
        stopCoasting()
        translate(by: delta)
    }

    func scrollDidEnd() { rememberCamera() }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
        // The enclosing scroll view handles unmodified wheel deltas and their momentum.
        gestureRecognizer !== pan || event.type != .scroll || event.modifierFlags.contains(.command)
    }
    #endif

    private func startCoasting(_ initial: CGPoint) {
        guard !UIAccessibility.isReduceMotionEnabled, hypot(initial.x, initial.y) > 60 else { return }
        velocity = initial
        lastFrameTime = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(coast(_:)))
        deceleration = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func coast(_ link: CADisplayLink) {
        let dt = max(0, min(0.1, link.timestamp - lastFrameTime))
        lastFrameTime = link.timestamp
        let rate = 1000 * log(UIScrollView.DecelerationRate.normal.rawValue)
        let decay = exp(rate * dt)
        let travel = (decay - 1) / rate
        translate(by: CGPoint(x: velocity.x * travel, y: velocity.y * travel))
        velocity = CGPoint(x: velocity.x * decay, y: velocity.y * decay)
        if hypot(velocity.x, velocity.y) < 12 { stopCoasting() }
    }

    private func stopCoasting(save: Bool = true) {
        guard let deceleration else { return }
        deceleration.invalidate()
        self.deceleration = nil
        if save { rememberCamera() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopCoasting() }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        stopCoasting()
        if gestureRecognizer === pan { directPan = touch.type == .direct }
        return true
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        let location = g.location(in: self)
        switch g.state {
        case .began, .changed:
            if g.state == .began {
                stopCoasting()
                pinchAnchor = worldPoint(location)
                canCoast = false
            }
            zoom(to: scale * g.scale, around: location, keeping: pinchAnchor)
            g.scale = 1
        case .ended, .cancelled:
            restartPan = true
            pan.setTranslation(.zero, in: self)
            rememberCamera()
        default: break
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (gestureRecognizer === pinch && other === pan) || (gestureRecognizer === pan && other === pinch)
    }
}

#if targetEnvironment(macCatalyst)
/// Keep the board fixed in the viewport while native trackpad and wheel scrolling move its camera.
final class MacBoardViewport: UIScrollView, UIScrollViewDelegate {
    private let canvas: BoardCanvas
    private let midpoint: CGFloat = 32768
    private var previousOffset = CGPoint.zero
    private var repositioning = false
    private var scrollGuide = BookPanGuide()
    private var lastScrollTime: CFTimeInterval = 0
    private var pointerLocation: CGPoint?

    init(canvas: BoardCanvas) {
        self.canvas = canvas
        super.init(frame: .zero)
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        bounces = false
        scrollsToTop = false
        panGestureRecognizer.allowedTouchTypes = []
        canvas.translatesAutoresizingMaskIntoConstraints = false
        addSubview(canvas)
        NSLayoutConstraint.activate([
            canvas.leadingAnchor.constraint(equalTo: frameLayoutGuide.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: frameLayoutGuide.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: frameLayoutGuide.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: frameLayoutGuide.bottomAnchor)
        ])
        contentSize = CGSize(width: midpoint * 2, height: midpoint * 2)
        recenter()
        delegate = self
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:))))
    }

    required init?(coder: NSCoder) { fatalError("Use init(canvas:)") }

    private func recenter() {
        repositioning = true
        contentOffset = CGPoint(x: midpoint, y: midpoint)
        previousOffset = contentOffset
        repositioning = false
    }

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        pointerLocation = gesture.state == .began || gesture.state == .changed ? gesture.location(in: canvas) : nil
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        lastScrollTime = 0
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !repositioning else { return }
        let next = contentOffset
        let delta = CGPoint(x: previousOffset.x - next.x, y: previousOffset.y - next.y)
        previousOffset = next
        if delta != .zero {
            let now = CACurrentMediaTime()
            // Mouse wheels can deliver scroll deltas without drag begin/end callbacks.
            if lastScrollTime == 0 || now - lastScrollTime > 0.22 {
                let origin = pointerLocation ?? CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
                scrollGuide.begin(onPage: canvas.isOnPage(origin), guidance: canvas.preferences.scrollGuidance)
            }
            lastScrollTime = now
            let movement = scrollGuide.movement(for: delta)
            if movement != .zero { canvas.scroll(by: movement) }
        }
        if abs(next.x - midpoint) > midpoint / 2 || abs(next.y - midpoint) > midpoint / 2 { recenter() }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { canvas.scrollDidEnd() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { canvas.scrollDidEnd() }
}
#endif

/// The bitmap moves with the paper. Panning only shifts its layer, and pinching reuses it between scale levels.
private final class BoardDotGrid: UIView {
    private var cellSize: CGFloat = 0

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isOpaque = false
        backgroundColor = .clear
        layer.anchorPoint = .zero
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }

    func position(in viewport: CGRect, center: CGPoint, zoom: CGFloat, spacingMM: Double, opacity: Double) {
        guard !viewport.isEmpty else { return }
        var worldSpacing = spacingMM * 72 / 25.4
        // Thin every density at the same zoom so a tighter setting always has more dots.
        let referenceSpacing = 5 * 72.0 / 25.4 * zoom
        var reference = referenceSpacing
        while reference < 10 {
            worldSpacing *= 2
            reference *= 2
        }
        let spacing = worldSpacing * zoom
        let cell = pow(2, floor(log2(spacing)))
        let size = CGSize(width: viewport.width + 2 * cell, height: viewport.height + 2 * cell)
        if cellSize != cell || bounds.size != size {
            cellSize = cell
            bounds.size = size
            setNeedsDisplay()
        }
        func origin(_ midpoint: CGFloat, _ coordinate: CGFloat) -> CGFloat {
            let phase = midpoint - coordinate.truncatingRemainder(dividingBy: worldSpacing) * zoom - spacing / 2
            let remainder = phase.truncatingRemainder(dividingBy: spacing)
            return remainder > 0 ? remainder - spacing : remainder
        }
        layer.position = CGPoint(x: origin(viewport.midX, center.x), y: origin(viewport.midY, center.y))
        layer.setAffineTransform(CGAffineTransform(scaleX: spacing / cell, y: spacing / cell))
        layer.opacity = Float(opacity * max(0.35, min(1, referenceSpacing / 10)))
    }

    override func draw(_ rect: CGRect) {
        guard cellSize > 0 else { return }
        let format = UIGraphicsImageRendererFormat()
        format.scale = contentScaleFactor
        format.opaque = false
        let tile = UIGraphicsImageRenderer(size: CGSize(width: cellSize, height: cellSize), format: format).image { renderer in
            let radius: CGFloat = 0.7
            renderer.cgContext.setFillColor(gray: 0.36, alpha: 1)
            renderer.cgContext.fillEllipse(in: CGRect(x: cellSize / 2 - radius, y: cellSize / 2 - radius,
                                                      width: 2 * radius, height: 2 * radius))
        }
        tile.drawAsPattern(in: bounds)
    }
}

/// A visible page retains only the tiles needed at the current display resolution.
private final class BoardPageTiles: CATiledLayer {
    private let page: PDFPage?
    private let source: PDFDocument?
    private let drawingLock: NSLock
    private let drawsDivider: Bool
    // Computed under drawingLock on the first tile draw and reused across zoom levels.
    private lazy var textUnderlay: [CGRect] = {
        guard let page, let text = page.string else { return [] }
        let length = min(text.utf16.count, page.numberOfCharacters)
        let crop = page.bounds(for: .cropBox)
        var rects: [CGRect] = []
        Self.printedWords.enumerateMatches(in: text, range: NSRange(location: 0, length: length)) { match, _, _ in
            guard let match, let selection = page.selection(for: match.range) else { return }
            // A wrapped word can span two short segments on opposite sides of the page.
            for line in selection.selectionsByLine() {
                let box = line.bounds(for: page)
                guard !box.isEmpty, !box.isInfinite else { continue }
                let rect = box.insetBy(dx: -2, dy: -2).intersection(crop)
                if !rect.isEmpty { rects.append(rect) }
            }
        }
        return rects
    }()
    private static let printedWords = try! NSRegularExpression(pattern: #"\S+"#)

    init(page: PDFPage, document: PDFDocument, lock: NSLock, size: CGSize, displayScale: CGFloat, drawsDivider: Bool) {
        self.page = page
        source = document
        drawingLock = lock
        self.drawsDivider = drawsDivider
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
        drawsDivider = original?.drawsDivider ?? false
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
            // Cover the grid beneath words before compositing the PDF and its annotations.
            ctx.saveGState()
            ctx.setFillColor(boardBackground.cgColor)
            ctx.fill(textUnderlay)
            ctx.restoreGState()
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
        if drawsDivider {
            ctx.saveGState()
            ctx.setFillColor(gray: 0, alpha: 0.16)
            let pixel = 1 / max(1, hypot(ctx.ctm.c, ctx.ctm.d))
            ctx.fill(CGRect(x: 0, y: 0, width: bounds.width, height: pixel))
            ctx.restoreGState()
        }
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
