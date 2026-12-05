import UIKit
import PDFKit

final class Editor: DocumentEditor, PDFPageOverlayViewProvider {
    let document: PadDocument
    var makeBoard: (() -> Void)?
    private let pdfView = PDFView()
    private lazy var input = InkInput(pdfView: pdfView, preview: { [weak self] page, path in
        self?.showPreview(path, on: page)
    }, commit: { [weak self] page, path in
        self?.addStroke(path, to: page)
    })
    private var overlays: [ObjectIdentifier: PageInkPreview] = [:]
    private var activePreview: (page: PDFPage, path: CGPath)?
    private var pendingPosition: PDFReadingPosition?
    private var appeared = false
    private var undoStack: [[(PDFPage, PDFAnnotation)]] = []
    private let widthButton = UIBarButtonItem(image: UIImage(systemName: "lineweight"), menu: nil)
    private lazy var highlightButton = UIBarButtonItem(title: "Highlight", style: .plain, target: self,
                                                       action: #selector(highlightSelection))
    init(document: PadDocument) {
        self.document = document
        super.init(file: document)
    }

    required init?(coder: NSCoder) { fatalError("Use init(document:)") }

    override func loadView() { view = pdfView }

    override func viewDidLoad() {
        super.viewDidLoad()
        highlightButton.accessibilityLabel = "Highlight"
        highlightButton.accessibilityHint = "Highlight the selected text"
        NotificationCenter.default.addObserver(self, selector: #selector(updateHighlightButton),
                                               name: .PDFViewSelectionChanged, object: pdfView)
        #if targetEnvironment(macCatalyst)
        navigationItem.rightBarButtonItems = [highlightButton, undoButton]
        #else
        let board = UIBarButtonItem(title: "Make Board…", primaryAction: UIAction { [weak self] _ in
            self?.makeBoard?()
        })
        widthButton.accessibilityLabel = "Pen width"
        highlightButton.title = nil
        highlightButton.image = UIImage(systemName: "highlighter")
        updateWidthMenu()
        navigationItem.rightBarButtonItems = [undoButton, highlightButton, widthButton, board]
        #endif
        pdfView.pageOverlayViewProvider = self
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.displayBox = .cropBox
        pdfView.autoScales = true
        document.onReload = { [weak self] in self?.displayDocument() }
        displayDocument()
    }

    private func showPreview(_ path: CGPath?, on page: PDFPage) {
        activePreview = path.map { (page, $0) }
        overlays[ObjectIdentifier(page)]?.outline = path
    }

    private func addStroke(_ path: CGPath, to page: PDFPage) {
        guard canEdit, page.document === document.pdf,
              let annotation = InkAnnotation.add(path: path, to: page) else { return }
        undoStack.append([(page, annotation)])
        document.updateChangeCount(.done)
        updateControls()
    }

    @objc private func updateHighlightButton() {
        highlightButton.isEnabled = canEdit && pdfView.currentSelection?.pages.isEmpty == false
    }

    @objc private func highlightSelection() {
        guard canEdit, let selected = pdfView.currentSelection else { return }
        let added = PDFHighlight.lines(in: selected, document: document.pdf).map { line in
            let annotation = PDFHighlight.annotation(for: line.bounds)
            line.page.addAnnotation(annotation)
            return (line.page, annotation)
        }
        guard !added.isEmpty else { return }
        undoStack.append(added)
        document.updateChangeCount(.done)
        pdfView.clearSelection()
        updateControls()
    }

    private func displayDocument() {
        input.finish()
        activePreview = nil
        undoStack.removeAll()
        pendingPosition = (appeared ? PDFReadingPosition(in: pdfView) : nil) ?? savedPDFPosition
        pdfView.document = document.pdf
        if appeared { restorePosition() }
        updateControls()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appeared = true
        restorePosition()
    }

    private func restorePosition() {
        guard let pendingPosition else { return }
        self.pendingPosition = nil
        pendingPosition.restore(in: pdfView)
    }

    override func checkpoint() {
        super.checkpoint()
        if appeared, let position = PDFReadingPosition(in: pdfView) { savedPDFPosition = position }
    }

    override var allowsEditing: Bool { super.allowsEditing && document.pdf.allowsCommenting && !document.pdf.isEncrypted }
    override var hasUndo: Bool { !undoStack.isEmpty }
    private func updateWidthMenu() {
        widthButton.accessibilityValue = PenWidth.selected.title
        widthButton.menu = PenWidth.menu { [weak self] in self?.updateWidthMenu() }
    }

    override func setInkEnabled(_ enabled: Bool) {
        updateHighlightButton()
        if let latest = undoStack.last?.first {
            undoButton.accessibilityLabel = latest.1 is InkAnnotation ? "Undo stroke" : "Undo highlight"
        }
        #if targetEnvironment(macCatalyst)
        input.setTool(enabled: false)
        #else
        input.setTool(enabled: enabled)
        widthButton.isEnabled = enabled
        #endif
    }
    override func finishStroke() { if isViewLoaded { input.finish() } }

    override func removeLastStroke() {
        guard let added = undoStack.popLast() else { return }
        // Invalidate the appearance while PDFKit still associates it with the page.
        for (page, annotation) in added {
            annotation.shouldDisplay = false
            page.removeAnnotation(annotation)
        }
        document.updateChangeCount(.undone)
    }

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
        let overlay = PageInkPreview(pdfView: view, page: page)
        overlays[ObjectIdentifier(page)] = overlay
        if let activePreview, activePreview.page === page { overlay.outline = activePreview.path }
        return overlay
    }

    func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: UIView, for page: PDFPage) {
        let key = ObjectIdentifier(page)
        if overlays[key] === overlayView { overlays.removeValue(forKey: key) }
    }
}

final class PageInkPreview: UIView {
    private weak var pdfView: PDFView?
    private let page: PDFPage
    var outline: CGPath? { didSet { updatePath() } }
    override class var layerClass: AnyClass { CAShapeLayer.self }

    init(pdfView: PDFView, page: PDFPage) {
        self.pdfView = pdfView
        self.page = page
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isOpaque = false
        clipsToBounds = true
        (layer as! CAShapeLayer).fillColor = UIColor.black.cgColor
    }
    required init?(coder: NSCoder) { fatalError("Use init(pdfView:page:)") }
    override func layoutSubviews() { super.layoutSubviews(); updatePath() }
    override func didMoveToWindow() { super.didMoveToWindow(); updatePath() }

    private func updatePath() {
        let shape = layer as! CAShapeLayer
        guard let pdfView, let outline, window != nil else { shape.path = nil; return }
        func local(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            convert(pdfView.convert(CGPoint(x: x, y: y), from: page), from: pdfView)
        }
        let o = local(0, 0), x = local(1, 0), y = local(0, 1)
        var t = CGAffineTransform(a: x.x-o.x, b: x.y-o.y, c: y.x-o.x, d: y.y-o.y, tx: o.x, ty: o.y)
        shape.path = outline.copy(using: &t)
    }
}
