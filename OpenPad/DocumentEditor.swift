import UIKit

class DocumentEditor: UIViewController {
    let file: UIDocument
    var onClosed: (() -> Void)?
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
                                                           action: #selector(close))
        undoButton.accessibilityLabel = "Undo stroke"
        navigationItem.rightBarButtonItem = undoButton
        NotificationCenter.default.addObserver(self, selector: #selector(updateControls),
                                               name: UIDocument.stateChangedNotification, object: file)
    }

    var allowsEditing: Bool { true }
    var hasUndo: Bool { false }
    func setInkEnabled(_ enabled: Bool) {}
    func finishStroke() {}
    func removeLastStroke() {}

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

    @objc func close() {
        guard !closing else { return }
        finishStroke()
        closing = true
        updateControls()
        file.close { [weak self] success in
            guard let self else { return }
            if success {
                dismiss(animated: true, completion: onClosed)
            } else {
                closing = false
                updateControls()
                showSaveError()
            }
        }
    }
}
