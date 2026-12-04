import PDFKit
import UIKit

final class BoardEditor: DocumentEditor {
    private let document: BoardDocument
    private lazy var canvas = BoardCanvas(document: document)
    private var reader: PDFView?
    private var pageBeforeReading = 0

    init(document: BoardDocument) {
        self.document = document
        super.init(file: document)
    }

    required init?(coder: NSCoder) { fatalError("Use init(document:)") }

    override func loadView() { view = canvas }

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
        let menu = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"),
                                   menu: UIMenu(children: [jump, read, zoomIn, zoomOut]))
        menu.accessibilityLabel = "Book options"
        navigationItem.rightBarButtonItems = [undoButton, menu]
        canvas.onStrokeCommitted = { [weak self] in self?.updateControls() }
        document.onReload = { [weak self] in
            guard let self else { return }
            self.canvas.reload()
            self.reader?.document = self.document.pdf
            self.updateControls()
        }
        updateControls()
    }

    override var hasUndo: Bool { !document.strokes.isEmpty }
    override func setInkEnabled(_ enabled: Bool) { canvas.inkEnabled = enabled }
    override func finishStroke() { if isViewLoaded { canvas.finishStroke() } }
    override func removeLastStroke() {
        document.undoStroke()
        canvas.refreshInk()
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
    private func showReader() {
        guard let navigationController, reader == nil else { return }
        finishStroke()
        pageBeforeReading = canvas.currentPageIndex
        let controller = SourceReader(document: document.pdf, startPage: pageBeforeReading)
        reader = controller.pdfView
        navigationController.pushViewController(controller, animated: true)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let reader {
            if let page = reader.currentPage {
                let index = document.pdf.index(for: page)
                if index != pageBeforeReading && index < document.pdf.pageCount { canvas.goToPage(index) }
            }
            self.reader = nil
        }
    }
}


private final class SourceReader: UIViewController {
    let pdfView = PDFView()
    private let startPage: Int
    private var needsInitialPage = true

    init(document: PDFDocument, startPage: Int) {
        self.startPage = startPage
        super.init(nibName: nil, bundle: nil)
        title = "Source PDF"
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.document = document
    }

    required init?(coder: NSCoder) { fatalError("Use init(document:startPage:)") }
    override func loadView() { view = pdfView }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard needsInitialPage, let page = pdfView.document?.page(at: startPage) else { return }
        needsInitialPage = false
        pdfView.autoScales = true
        pdfView.layoutDocumentView()
        pdfView.go(to: page)
    }
}
