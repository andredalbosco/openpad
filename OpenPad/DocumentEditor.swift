import UIKit
import PDFKit

class DocumentEditor: UIViewController {
    let file: UIDocument
    var onClosed: (() -> Void)?
    var onDone: (() -> Void)?
    private(set) var closing = false
    lazy var undoButton = UIBarButtonItem(image: UIImage(systemName: "arrow.uturn.backward"),
                                          style: .plain, target: self, action: #selector(undoStroke(_:)))

    init(file: UIDocument) {
        self.file = file
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("Use init(file:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self,
                                                           action: #selector(done))
        undoButton.accessibilityLabel = "Undo stroke"
        navigationItem.rightBarButtonItem = undoButton
        NotificationCenter.default.addObserver(self, selector: #selector(updateControls),
                                               name: UIDocument.stateChangedNotification, object: file)
    }

    var allowsEditing: Bool {
        #if targetEnvironment(macCatalyst)
        FileManager.default.isWritableFile(atPath: file.fileURL.path)
        #else
        true
        #endif
    }
    var hasUndo: Bool { false }
    func setInkEnabled(_ enabled: Bool) {}
    func finishStroke() {}
    func removeLastStroke() {}

    func checkpoint() { finishStroke() }

    private(set) lazy var positionKey: String = {
        let url = file.fileURL.standardizedFileURL
        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let prefix = documents.standardizedFileURL.path + "/"
            if url.path.hasPrefix(prefix) { return "ReadingPosition.Documents/" + url.path.dropFirst(prefix.count) }
        }
        let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .documentIdentifierKey])
        if let volume = values?.volumeUUIDString, let id = values?.documentIdentifier, id > 0 {
            return "ReadingPosition.\(volume).\(id)"
        }
        return "ReadingPosition.\(url.path)"
    }()

    // Keep reading state local even when the file is read-only or shared through Files.
    var savedPDFPosition: PDFReadingPosition? {
        get {
            guard let data = UserDefaults.standard.data(forKey: positionKey) else { return nil }
            return try? PropertyListDecoder().decode(PDFReadingPosition.self, from: data)
        }
        set {
            let data = newValue.flatMap { try? PropertyListEncoder().encode($0) }
            UserDefaults.standard.set(data, forKey: positionKey)
        }
    }

    var canEdit: Bool {
        let state = file.documentState
        return allowsEditing && !closing && !state.contains(.editingDisabled) && !state.contains(.inConflict)
    }

    @objc func updateControls() {
        setInkEnabled(canEdit)
        title = allowsEditing ? file.localizedName : "\(file.localizedName) (Read Only)"
        undoButton.isEnabled = canEdit && hasUndo
        navigationItem.leftBarButtonItem?.isEnabled = !closing
        #if targetEnvironment(macCatalyst)
        UIMenuSystem.main.setNeedsRevalidate()
        #endif
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(undoStroke(_:)) { return undoButton.isEnabled }
        if action == #selector(saveDocument(_:)) { return isViewLoaded && canEdit }
        return super.canPerformAction(action, withSender: sender)
    }

    @objc func saveDocument(_ sender: Any?) {
        guard canEdit else { return }
        finishStroke()
        file.save(to: file.fileURL, for: .forOverwriting) { [weak self] success in
            if !success { self?.showSaveError() }
        }
    }

    func showSaveError() {
        showError("Couldn’t save the document", message: "Your changes are still open. Check that the file is writable and try again.")
    }

    @objc func undoStroke(_ sender: Any?) {
        guard canEdit else { return }
        finishStroke()
        removeLastStroke()
        updateControls()
    }

    @objc private func done() { returnToLibrary() }
    func returnToLibrary() { close(userFinished: true) }
    func close() { close(userFinished: false) }

    private func close(userFinished: Bool) {
        guard !closing else { return }
        checkpoint()
        closing = true
        updateControls()
        file.close { [weak self] success in
            guard let self else { return }
            if success {
                if userFinished { onDone?() }
                dismiss(animated: true, completion: onClosed)
            } else {
                closing = false
                updateControls()
                showSaveError()
            }
        }
    }
}

struct PDFReadingPosition: Codable {
    let pageIndex: Int
    private let anchor: CGPoint
    private let zoom: CGFloat

    @MainActor init?(in view: PDFView) {
        guard view.window != nil, !view.bounds.isEmpty, let document = view.document else { return nil }
        let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        guard let page = view.page(for: center, nearest: true) else { return nil }
        pageIndex = document.index(for: page)
        anchor = view.convert(center, to: page)
        zoom = view.scaleFactor
        guard pageIndex < document.pageCount, anchor.x.isFinite, anchor.y.isFinite, zoom.isFinite, zoom > 0 else { return nil }
    }

    @MainActor func restore(in view: PDFView) {
        guard let document = view.document, (0..<document.pageCount).contains(pageIndex),
              anchor.x.isFinite, anchor.y.isFinite, zoom.isFinite, zoom > 0,
              let page = document.page(at: pageIndex) else { return }
        view.layoutDocumentView()
        view.scaleFactor = zoom
        view.go(to: PDFDestination(page: page, at: anchor))
        view.layoutIfNeeded()
        // PDFKit aligns destinations to a viewport edge. Move the saved page point back to its center.
        var ancestor = view.documentView?.superview
        while let current = ancestor, current !== view {
            if let scroll = current as? UIScrollView {
                let point = view.convert(anchor, from: page)
                let insets = scroll.adjustedContentInset
                let maxX = scroll.contentSize.width - scroll.bounds.width + insets.right
                let maxY = scroll.contentSize.height - scroll.bounds.height + insets.bottom
                let x = scroll.contentOffset.x + point.x - view.bounds.midX
                let y = scroll.contentOffset.y + point.y - view.bounds.midY
                scroll.setContentOffset(CGPoint(x: max(-insets.left, min(x, maxX)),
                                               y: max(-insets.top, min(y, maxY))), animated: false)
                break
            }
            ancestor = current.superview
        }
    }
}
