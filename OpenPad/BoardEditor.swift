import PDFKit
import UIKit

final class BoardEditor: DocumentEditor {
    private let document: BoardDocument
    private lazy var canvas = BoardCanvas(document: document, cameraKey: positionKey + ".camera")
    var onOpenShelf: ((String) -> Void)?
    #if !targetEnvironment(macCatalyst)
    private let sidebar = BoardSidebar()
    #endif
    private var reader: SourceReader?
    private var needsInitialMode = true
    private var pageBeforeReading = 0

    init(document: BoardDocument) {
        self.document = document
        super.init(file: document)
    }

    required init?(coder: NSCoder) { fatalError("Use init(document:)") }

    override func loadView() {
        #if targetEnvironment(macCatalyst)
        view = canvas
        #else
        let surface = UIView()
        surface.backgroundColor = .systemBackground
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        canvas.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(canvas)
        surface.addSubview(sidebar)
        let safe = surface.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: safe.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 66),
            canvas.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            canvas.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: surface.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: surface.bottomAnchor)
        ])
        view = surface
        #endif
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let jump = UIAction(title: "Go to Page…", image: UIImage(systemName: "number")) { [weak self] _ in
            self?.choosePage()
        }
        let read = UIAction(title: "Read Source PDF", image: UIImage(systemName: "book")) { [weak self] _ in
            self?.showReader()
        }
        let zoomIn = UIAction(title: "Zoom In", image: UIImage(systemName: "plus.magnifyingglass")) { [weak self] _ in
            self?.canvas.zoom(by: 1.5)
        }
        let zoomOut = UIAction(title: "Zoom Out", image: UIImage(systemName: "minus.magnifyingglass")) { [weak self] _ in
            self?.canvas.zoom(by: 1 / 1.5)
        }
        let fitWidth = UIAction(title: "Fit Page Width", image: UIImage(systemName: "arrow.left.and.right")) { [weak self] _ in
            self?.canvas.fitPageWidth()
        }
        let menu = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"),
                                   menu: UIMenu(children: [jump, read, fitWidth, zoomIn, zoomOut]))
        menu.accessibilityLabel = "Book options"
        let contents = UIBarButtonItem(image: UIImage(systemName: "list.bullet"), primaryAction: UIAction { [weak self] _ in
            self?.showContents()
        })
        contents.accessibilityLabel = "Contents and exercises"
        navigationItem.rightBarButtonItems = [menu, contents]
        #if !targetEnvironment(macCatalyst)
        sidebar.onShelf = { [weak self] name in self?.onOpenShelf?(name) }
        sidebar.onTool = { [weak self] erasing in
            guard let self else { return }
            canvas.isErasing = erasing
            updateControls()
        }
        sidebar.onUndo = { [weak self] in self?.undoStroke(nil) }
        sidebar.onDots = { [weak self] in
            guard let self else { return }
            canvas.showsDots.toggle()
            updateControls()
        }
        #endif
        canvas.onStrokeCommitted = { [weak self] in self?.updateControls() }
        document.onReload = { [weak self] in
            guard let self else { return }
            self.canvas.reload()
            self.reader?.reload(document: self.document.pdf)
            self.updateControls()
        }
        updateControls()
    }

    override var hasUndo: Bool { document.canUndoStroke }
    override func setInkEnabled(_ enabled: Bool) {
        canvas.inkEnabled = enabled
        #if !targetEnvironment(macCatalyst)
        sidebar.update(erasing: canvas.isErasing, enabled: enabled, canUndo: enabled && hasUndo, dots: canvas.showsDots)
        #endif
    }
    override func finishStroke() { if isViewLoaded { canvas.finishStroke() } }
    override func removeLastStroke() {
        document.undoStroke()
        canvas.refreshInk()
    }

    private func showContents() {
        finishStroke()
        let contents = BookNavigation(pdf: document.pdf, exercises: document.exercises) { [weak self] pageIndex in
            self?.canvas.goToPage(pageIndex)
        }
        let sheet = UINavigationController(rootViewController: contents)
        sheet.modalPresentationStyle = .formSheet
        present(sheet, animated: true)
    }

    private func choosePage() {
        finishStroke()
        let count = document.pdf.pageCount
        let alert = UIAlertController(title: "Go to Page", message: "Page \(canvas.currentPageIndex + 1) of \(count)", preferredStyle: .alert)
        alert.addTextField {
            $0.keyboardType = .numberPad
            $0.placeholder = "1–\(count)"
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        let go = UIAlertAction(title: "Go", style: .default) { [weak self, weak alert] _ in
            guard let number = Int(alert?.textFields?.first?.text ?? ""), (1...count).contains(number) else { return }
            self?.canvas.goToPage(number - 1)
        }
        go.isEnabled = false
        alert.addAction(go)
        alert.preferredAction = go
        alert.textFields?.first?.addAction(UIAction { [weak alert, weak go] _ in
            let number = Int(alert?.textFields?.first?.text ?? "") ?? 0
            go?.isEnabled = (1...count).contains(number)
        }, for: .editingChanged)
        present(alert, animated: true)
    }

    // PDFView supplies native text selection and links for the embedded source book.
    private func showReader(position: PDFReadingPosition? = nil, animated: Bool = true) {
        guard let navigationController, reader == nil else { return }
        finishStroke()
        pageBeforeReading = canvas.currentPageIndex
        let controller = SourceReader(document: document.pdf, startPage: pageBeforeReading, position: position)
        reader = controller
        navigationController.pushViewController(controller, animated: animated)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if needsInitialMode {
            needsInitialMode = false
            if let position = savedPDFPosition { showReader(position: position, animated: false) }
            return
        }
        // A dismissed picker can also make this controller appear; only handle an actual pop.
        if let reader, navigationController?.topViewController === self {
            if let page = reader.pdfView.currentPage {
                let index = document.pdf.index(for: page)
                if index != pageBeforeReading && index < document.pdf.pageCount { canvas.goToPage(index) }
            }
            self.reader = nil
            savedPDFPosition = nil
        }
    }

    override func checkpoint() {
        super.checkpoint()
        if let position = reader?.position { savedPDFPosition = position }
    }
}


private final class SourceReader: UIViewController {
    let pdfView = PDFView()
    private let startPage: Int
    private var pendingPosition: PDFReadingPosition?
    private var appeared = false

    var position: PDFReadingPosition? { appeared ? PDFReadingPosition(in: pdfView) : pendingPosition }

    init(document: PDFDocument, startPage: Int, position: PDFReadingPosition?) {
        self.startPage = startPage
        self.pendingPosition = position
        super.init(nibName: nil, bundle: nil)
        title = "Source PDF"
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.document = document
    }

    required init?(coder: NSCoder) { fatalError("Use init(document:startPage:)") }
    override func loadView() { view = pdfView }

    func reload(document: PDFDocument) {
        pendingPosition = position
        pdfView.document = document
        if appeared { restorePosition() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !appeared else { return }
        appeared = true
        restorePosition()
    }

    private func restorePosition() {
        pdfView.autoScales = true
        if let pendingPosition {
            pendingPosition.restore(in: pdfView)
            self.pendingPosition = nil
        } else if let page = pdfView.document?.page(at: startPage) {
            pdfView.layoutDocumentView()
            pdfView.go(to: page)
        }
    }
}
