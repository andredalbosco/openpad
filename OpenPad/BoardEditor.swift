import PDFKit
import SwiftUI
import UIKit

final class BoardEditor: DocumentEditor {
    private let document: BoardDocument
    private lazy var canvas = BoardCanvas(document: document, cameraKey: positionKey + ".camera")
    private let bookOptions = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"), menu: nil)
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
        view = MacBoardViewport(canvas: canvas)
        #else
        let surface = UIView()
        surface.backgroundColor = .systemBackground
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        canvas.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(canvas)
        surface.addSubview(sidebar)
        let safe = surface.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            sidebar.rightAnchor.constraint(equalTo: safe.rightAnchor),
            sidebar.topAnchor.constraint(equalTo: safe.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 66),
            canvas.leftAnchor.constraint(equalTo: surface.leftAnchor),
            canvas.rightAnchor.constraint(equalTo: sidebar.leftAnchor),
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
        let read = UIAction(title: "Read & Highlight", image: UIImage(systemName: "book")) { [weak self] _ in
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
        let settings = UIAction(title: "Board Settings…", image: UIImage(systemName: "slider.horizontal.3")) { [weak self] _ in
            self?.showBoardSettings()
        }
        #if targetEnvironment(macCatalyst)
        let bookActions = [jump, fitWidth, zoomIn, zoomOut, settings]
        #else
        let bookActions = [jump, read, fitWidth, zoomIn, zoomOut, settings]
        #endif
        bookOptions.menu = UIMenu(children: bookActions)
        bookOptions.accessibilityLabel = "Book options"
        let contents = UIBarButtonItem(image: UIImage(systemName: "list.bullet"), primaryAction: UIAction { [weak self] _ in
            self?.showContents()
        })
        contents.accessibilityLabel = "Contents and exercises"
        #if targetEnvironment(macCatalyst)
        let readButton = UIBarButtonItem(title: "Read & Highlight", primaryAction: read)
        navigationItem.rightBarButtonItems = [bookOptions, contents, readButton]
        #else
        navigationItem.rightBarButtonItems = [bookOptions, contents]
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

    override var hasUndo: Bool {
        #if targetEnvironment(macCatalyst)
        document.canUndoHighlight
        #else
        document.canUndoStroke
        #endif
    }
    override func setInkEnabled(_ enabled: Bool) {
        reader?.updateControls()
        #if targetEnvironment(macCatalyst)
        canvas.inkEnabled = false
        #else
        canvas.inkEnabled = enabled
        sidebar.update(erasing: canvas.isErasing, enabled: enabled, canUndo: enabled && hasUndo, dots: canvas.showsDots)
        #endif
    }
    override func finishStroke() { if isViewLoaded { canvas.finishStroke() } }
    override func removeLastStroke() {
        #if targetEnvironment(macCatalyst)
        document.undoHighlight()
        canvas.refreshHighlights()
        #else
        document.undoStroke()
        canvas.refreshInk()
        #endif
    }

    private func showBoardSettings() {
        finishStroke()
        let settings = BoardSettingsView(preferences: canvas.preferences, onChange: { [weak self] preferences in
            self?.canvas.preferences = preferences
            self?.updateControls()
        }, onDone: { [weak self] in self?.dismiss(animated: true) })
        let panel = UIHostingController(rootView: settings)
        panel.preferredContentSize = CGSize(width: 350, height: 385)
        #if targetEnvironment(macCatalyst)
        panel.modalPresentationStyle = .formSheet
        #else
        panel.modalPresentationStyle = .popover
        panel.popoverPresentationController?.sourceItem = bookOptions
        #endif
        present(panel, animated: true)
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
        let controller = SourceReader(board: document, startPage: pageBeforeReading, position: position)
        controller.canHighlight = { [weak self] in self?.canEdit == true }
        controller.onHighlightChanged = { [weak self] in
            self?.canvas.refreshHighlights()
            self?.updateControls()
        }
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

private struct BoardSettingsView: View {
    @State var preferences: BoardPreferences
    let onChange: (BoardPreferences) -> Void
    let onDone: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Board Settings").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Done", action: onDone)
                }
                Toggle("Show dots", isOn: $preferences.showsDots)
                VStack(spacing: 12) {
                    slider("Dot spacing", value: $preferences.spacingMM, range: 2...10, step: 0.5,
                           displayValue: "\(preferences.spacingMM.formatted(.number.precision(.fractionLength(0...1)))) mm")
                    slider("Dot darkness", value: $preferences.dotOpacity, range: 0.1...0.9, step: 0.05,
                           displayValue: preferences.dotOpacity.formatted(.percent.precision(.fractionLength(0))))
                }
                .disabled(!preferences.showsDots)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Scroll guidance").accessibilityHidden(true)
                    Picker("Scroll guidance", selection: $preferences.scrollGuidance) {
                        Text("Off").tag(BoardScrollGuidance.off)
                        Text("Standard").tag(BoardScrollGuidance.standard)
                        Text("Strong").tag(BoardScrollGuidance.strong)
                    }
                    .pickerStyle(.segmented)
                }
                Button("Restore Defaults") { preferences = BoardPreferences() }
                    .disabled(preferences == BoardPreferences())
            }
            .padding(20)
        }
        .onChange(of: preferences, perform: onChange)
    }

    private func slider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double,
                        displayValue: String) -> some View {
        VStack(spacing: 3) {
            HStack {
                Text(label)
                Spacer()
                Text(displayValue).foregroundStyle(.secondary).monospacedDigit()
            }
            .accessibilityHidden(true)
            Slider(value: value, in: range, step: step) { Text(label) }
                .labelsHidden()
                .accessibilityValue(Text(displayValue))
        }
    }
}

private final class SourceReader: UIViewController {
    let pdfView = PDFView()
    private let board: BoardDocument
    var canHighlight: () -> Bool = { false }
    var onHighlightChanged: (() -> Void)?
    private lazy var highlightButton = UIBarButtonItem(title: "Highlight", style: .plain, target: self,
                                                     action: #selector(highlightSelection))
    private lazy var undoButton = UIBarButtonItem(image: UIImage(systemName: "arrow.uturn.backward"),
                                                 style: .plain, target: self, action: #selector(undoHighlight))
    private let startPage: Int
    private var pendingPosition: PDFReadingPosition?
    private var appeared = false

    var position: PDFReadingPosition? { appeared ? PDFReadingPosition(in: pdfView) : pendingPosition }

    init(board: BoardDocument, startPage: Int, position: PDFReadingPosition?) {
        self.board = board
        self.startPage = startPage
        self.pendingPosition = position
        super.init(nibName: nil, bundle: nil)
        title = "Source PDF"
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.document = board.pdf
    }

    required init?(coder: NSCoder) { fatalError("Use init(document:startPage:)") }
    override func loadView() { view = pdfView }

    override func viewDidLoad() {
        super.viewDidLoad()
        highlightButton.accessibilityHint = "Highlight the selected text"
        undoButton.accessibilityLabel = "Undo highlight"
        navigationItem.rightBarButtonItems = [highlightButton, undoButton]
        NotificationCenter.default.addObserver(self, selector: #selector(updateControls),
                                               name: .PDFViewSelectionChanged, object: pdfView)
        updateControls()
    }

    @objc func updateControls() {
        highlightButton.isEnabled = canHighlight() && pdfView.currentSelection?.pages.isEmpty == false
        undoButton.isEnabled = canHighlight() && board.canUndoHighlight
    }

    @objc private func highlightSelection() {
        guard canHighlight(), let selection = pdfView.currentSelection else { return }
        board.highlight(selection)
        pdfView.clearSelection()
        onHighlightChanged?()
    }

    @objc private func undoHighlight() {
        guard canHighlight() else { return }
        board.undoHighlight()
        onHighlightChanged?()
    }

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
