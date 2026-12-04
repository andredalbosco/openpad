import PDFKit
import UIKit
import UIKit.UIGestureRecognizerSubclass

@MainActor
final class InkInput: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private static let unitsPerPoint = 11.0 / 6.0

    private struct Surface {
        let origin: CGPoint
        let yDown: Bool
        let zoom: CGFloat
        let convert: (CGPoint) -> CGPoint?
        let preview: (CGPath?) -> Void
        let commit: (CGPath) -> Void
    }

    private struct Sample {
        let id: Int
        let point: InkPoint
        let time: Double
        let force: Double
        let maximumForce: Double
    }

    @MainActor
    private final class Stroke {
        let surface: Surface
        let displayScale: Double
        var pen: FountainPen
        var estimates: [Int: Int] = [:]
        var last: Sample?
        var touch: UITouch?

        init?(touch: UITouch, surface: Surface, displayScale: CGFloat) {
            let zoom = surface.zoom / unitsPerPoint
            guard zoom.isFinite, zoom > 0, surface.origin.x.isFinite, surface.origin.y.isFinite else { return nil }
            self.touch = touch
            self.surface = surface
            self.displayScale = displayScale
            pen = FountainPen(zoom: zoom, pencil: touch.type == .pencil)
        }

        func applyLastSample() {
            guard let sample = last else { return }
            pen.input(id: sample.id, point: sample.point, time: sample.time,
                      force: sample.force, maximumForce: sample.maximumForce)
        }

        func path(finishing: Bool) -> CGPath {
            let path = pen.path(finishing: finishing, displayScale: displayScale)
            let inverse = 1 / unitsPerPoint
            var transform = CGAffineTransform(a: inverse, b: 0, c: 0, d: surface.yDown ? inverse : -inverse,
                                              tx: surface.origin.x, ty: surface.origin.y)
            return path.copy(using: &transform) ?? CGMutablePath()
        }

        func updatePreview() { surface.preview(path(finishing: false)) }
    }

    private let surfaceAt: (CGPoint) -> Surface?
    private var stroke: Stroke?

    convenience init(pdfView: PDFView, preview: @escaping (PDFPage, CGPath?) -> Void,
                     commit: @escaping (PDFPage, CGPath) -> Void) {
        self.init(view: pdfView) { [weak pdfView] location in
            guard let view = pdfView, let page = view.page(for: location, nearest: false) else { return nil }
            let bounds = page.bounds(for: view.displayBox)
            let origin = view.convert(bounds.origin, from: page)
            let unitX = view.convert(CGPoint(x: bounds.minX + 1, y: bounds.minY), from: page)
            return Surface(origin: CGPoint(x: bounds.minX, y: bounds.maxY), yDown: false,
                           zoom: hypot(unitX.x - origin.x, unitX.y - origin.y),
                           convert: { [weak view] in view?.convert($0, to: page) },
                           preview: { preview(page, $0) }, commit: { commit(page, $0) })
        }
        reservePencil(in: pdfView)
    }

    /// Board Y increases downward. Zoom is measured in view points per board point.
    convenience init(boardView: UIView, worldPoint: @escaping (CGPoint) -> CGPoint,
                     zoom: @escaping () -> CGFloat, preview: @escaping (CGPath?) -> Void,
                     commit: @escaping (CGPath) -> Void) {
        self.init(view: boardView) { location in
            Surface(origin: worldPoint(location), yDown: true, zoom: zoom(), convert: worldPoint,
                    preview: preview, commit: commit)
        }
    }

    private init(view: UIView, surfaceAt: @escaping (CGPoint) -> Surface?) {
        self.surfaceAt = surfaceAt
        super.init(target: nil, action: nil)
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        #if targetEnvironment(macCatalyst)
        allowedTouchTypes.append(NSNumber(value: UITouch.TouchType.indirectPointer.rawValue))
        cancelsTouchesInView = true
        #else
        cancelsTouchesInView = false
        #endif
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
        view.addGestureRecognizer(self)
    }

    // Let PDFKit navigate with fingers while the Pencil draws.
    private func reservePencil(in view: UIView) {
        let pencil = NSNumber(value: UITouch.TouchType.pencil.rawValue)
        for recognizer in view.gestureRecognizers ?? [] where recognizer !== self {
            if recognizer is UIPanGestureRecognizer || recognizer is UIPinchGestureRecognizer ||
                recognizer is UITapGestureRecognizer || recognizer is UILongPressGestureRecognizer {
                let allowed = recognizer.allowedTouchTypes
                if allowed.contains(pencil) && allowed.count > 1 {
                    recognizer.allowedTouchTypes = allowed.filter { $0 != pencil }
                }
            }
        }
        for child in view.subviews { reservePencil(in: child) }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // A primary-button drag on the page draws without also selecting text or panning.
        stroke?.touch?.type != .indirectPointer
    }

    #if targetEnvironment(macCatalyst)
    override func shouldReceive(_ event: UIEvent) -> Bool {
        guard event.type == .touches else { return false }
        if event.allTouches?.contains(where: { $0.type == .pencil }) == true { return true }
        return event.buttonMask == .primary && !event.modifierFlags.contains(.control)
    }
    #endif

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard let view, let touch = touches.first else { return }
        if let prior = stroke {
            guard prior.touch == nil else { return }
            complete(prior)
        }
        guard let surface = surfaceAt(touch.preciseLocation(in: view)),
              let current = Stroke(touch: touch, surface: surface, displayScale: max(1, view.traitCollection.displayScale)) else {
            state = .failed
            return
        }
        if let pdfView = view as? PDFView { reservePencil(in: pdfView) }
        stroke = current
        append(touch, to: current)
        state = .began
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let stroke, let touch = stroke.touch, touches.contains(touch) else { return }
        append(touch, to: stroke)
        state = .changed
    }

    private func append(_ touch: UITouch, to stroke: Stroke) {
        let surface = stroke.surface
        guard let view, let point = surface.convert(touch.preciseLocation(in: view)),
              point.x.isFinite, point.y.isFinite else { return }
        let y = surface.yDown ? point.y - surface.origin.y : surface.origin.y - point.y
        let sample = Sample(id: (stroke.last?.id ?? -1) + 1,
                            point: InkPoint((point.x - surface.origin.x) * Self.unitsPerPoint, y * Self.unitsPerPoint),
                            time: CACurrentMediaTime(), force: stroke.pen.pencil ? touch.force : 0,
                            maximumForce: stroke.pen.pencil ? touch.maximumPossibleForce : 0)
        if stroke.pen.pencil, touch.estimatedProperties.contains(.force), let index = touch.estimationUpdateIndex {
            stroke.estimates[index.intValue] = sample.id
        }
        stroke.last = sample
        stroke.applyLastSample()
        stroke.updatePreview()
    }

    override func touchesEstimatedPropertiesUpdated(_ touches: Set<UITouch>) {
        super.touchesEstimatedPropertiesUpdated(touches)
        guard let stroke else { return }
        var changed = false
        for touch in touches {
            guard let index = touch.estimationUpdateIndex?.intValue,
                  let id = stroke.estimates[index] else { continue }
            stroke.pen.correct(id: id, force: touch.force)
            if touch.estimatedPropertiesExpectingUpdates.isEmpty {
                stroke.estimates.removeValue(forKey: index)
            }
            changed = true
        }
        if changed { stroke.updatePreview() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let stroke, let touch = stroke.touch, touches.contains(touch) else { return }
        append(touch, to: stroke)
        stroke.touch = nil
        state = .ended
        if !stroke.pen.pencil {
            complete(stroke)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self, weak stroke] in
            guard let self, let stroke, self.stroke === stroke else { return }
            stroke.applyLastSample()
            stroke.updatePreview()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.050) { [weak self, weak stroke] in
            guard let self, let stroke, self.stroke === stroke else { return }
            self.complete(stroke)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        guard let stroke, let touch = stroke.touch, touches.contains(touch) else { return }
        self.stroke = nil
        stroke.surface.preview(nil)
        state = .cancelled
    }

    /// Flush live or pending geometry before saving or replacing the document.
    func finish() {
        guard let stroke else { return }
        complete(stroke)
        if state == .began || state == .changed { state = .ended }
    }

    private func complete(_ stroke: Stroke) {
        self.stroke = nil
        stroke.applyLastSample()
        let path = stroke.path(finishing: true)
        if !path.isEmpty { stroke.surface.commit(path) }
        stroke.surface.preview(nil)
    }

}
