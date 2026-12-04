import UIKit
import PDFKit
import UniformTypeIdentifiers

extension UTType {
    static let openPadBoard = UTType(exportedAs: "local.andredalbosco.openpad.board", conformingTo: .package)
}

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    #if targetEnvironment(macCatalyst)
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }
        let new = UIKeyCommand(title: "New PDF…", action: #selector(newPDF), input: "n", modifierFlags: .command)
        let board = UIKeyCommand(title: "Board from PDF…", action: #selector(boardFromPDF), input: "n", modifierFlags: [.command, .shift])
        let open = UIKeyCommand(title: "Open…", action: #selector(choosePDF), input: "o", modifierFlags: .command)
        let save = UIKeyCommand(title: "Save", action: #selector(DocumentEditor.saveDocument(_:)), input: "s", modifierFlags: .command)
        let undo = UIKeyCommand(title: "Undo Stroke", action: #selector(DocumentEditor.undoStroke(_:)), input: "z", modifierFlags: .command)
        builder.replaceChildren(ofMenu: .open) { _ in [new, board, open] }
        builder.replaceChildren(ofMenu: .document) { _ in [save] }
        builder.replaceChildren(ofMenu: .undoRedo) { _ in [undo] }
    }

    private var waitingForWindow: ((Browser) -> Void)?

    private func useBrowser(_ action: @escaping (Browser) -> Void) {
        let app = UIApplication.shared
        if let scene = app.connectedScenes.first?.delegate as? SceneDelegate {
            action(scene.browser)
        } else {
            // Catalyst can keep the process and menu bar alive after the last window closes.
            waitingForWindow = action
            app.requestSceneSessionActivation(nil, userActivity: nil, options: nil, errorHandler: nil)
        }
    }

    func windowBecameActive(_ browser: Browser) {
        let action = waitingForWindow
        waitingForWindow = nil
        action?(browser)
    }

    @objc private func boardFromPDF() { useBrowser { $0.chooseBoardSource() } }
    @objc private func newPDF() { useBrowser { $0.newPDF() } }
    @objc private func choosePDF() { useBrowser { $0.choosePDF() } }
    #endif
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    let browser = Browser()

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = browser
        self.window = window
        window.makeKeyAndVisible()
        if let url = options.urlContexts.first?.url { browser.openExternalURL(url) }
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url { browser.openExternalURL(url) }
    }

    #if targetEnvironment(macCatalyst)
    func sceneDidBecomeActive(_ scene: UIScene) {
        (UIApplication.shared.delegate as? AppDelegate)?.windowBecameActive(browser)
    }
    #endif

    func sceneWillResignActive(_ scene: UIScene) {
        guard let editor = browser.editor else { return }
        editor.finishStroke()
        if editor.file.hasUnsavedChanges { editor.file.autosave(completionHandler: nil) }
    }

    func sceneDidDisconnect(_ scene: UIScene) { browser.editor?.close() }
}

final class PadDocument: UIDocument {
    private(set) var pdf = PDFDocument()
    var onReload: (() -> Void)?

    override func load(fromContents contents: Any, ofType typeName: String?) throws {
        guard let data = contents as? Data, let loaded = PDFDocument(data: data), !loaded.isLocked,
              loaded.pageCount > 0 else { throw CocoaError(.fileReadCorruptFile) }
        pdf = loaded
        onReload?()
    }

    override func contents(forType typeName: String) throws -> Any {
        guard let data = InkAnnotation.dataRepresentation(of: pdf) else { throw CocoaError(.fileWriteUnknown) }
        return data
    }
}

final class Browser: UIViewController {
    private(set) weak var editor: DocumentEditor?
    private var opening = false
    private var requestedURL: URL?
    private weak var activePicker: UIDocumentPickerViewController?
    private var exportFolder: URL?
    private var pickingBoardSource = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let board = UIButton(configuration: .borderedProminent(), primaryAction: UIAction(title: "Board from PDF…") { [weak self] _ in self?.chooseBoardSource() })
        let new = UIButton(configuration: .bordered(), primaryAction: UIAction(title: "New PDF…") { [weak self] _ in self?.newPDF() })
        let open = UIButton(configuration: .bordered(), primaryAction: UIAction(title: "Open PDF or Board…") { [weak self] _ in self?.choosePDF() })
        let actions = UIStackView(arrangedSubviews: [board, open, new])
        actions.axis = .vertical
        actions.distribution = .fillEqually
        actions.spacing = 12
        actions.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(actions)
        NSLayoutConstraint.activate([actions.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                     actions.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                                     new.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
                                     open.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)])
    }

    private func blankPDF() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Untitled.pdf")
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 595.276, height: 841.89))
        try renderer.writePDF(to: url) { $0.beginPage() }
        return url
    }

    func openExternalURL(_ url: URL) {
        // Files, Finder, and the open panel supply an accessible URL; UIDocument manages its security scope.
        if let picker = activePicker {
            requestedURL = url
            dismissPicker(picker)
        } else {
            openDocument(url)
        }
    }

    private func openDocument(_ url: URL) {
        requestedURL = url
        openRequestedDocument()
    }

    private func openRequestedDocument() {
        guard !opening, let url = requestedURL else { return }
        if let editor {
            if !editor.closing && editor.file.fileURL.standardizedFileURL == url.standardizedFileURL {
                requestedURL = nil
            } else {
                editor.close()
            }
            return
        }
        requestedURL = nil
        opening = true
        let isBoard = url.pathExtension.lowercased() == "openpad"
        let doc: UIDocument = isBoard ? BoardDocument(fileURL: url) : PadDocument(fileURL: url)
        doc.open { [weak self] ok in
            guard let self else { return }
            if !ok {
                opening = false
                if requestedURL != nil { openRequestedDocument() }
                else if isBoard { showError("Couldn’t open the board", message: "Check that the OpenPad board and its book are available in Files.") }
                else { showError("Couldn’t open the PDF", message: "OpenPad needs an unlocked PDF with at least one page.") }
                return
            }
            if let next = requestedURL, next.standardizedFileURL != url.standardizedFileURL {
                doc.close { [weak self] _ in
                    self?.opening = false
                    self?.openRequestedDocument()
                }
                return
            }
            requestedURL = nil
            let editor: DocumentEditor
            if let board = doc as? BoardDocument {
                editor = BoardEditor(document: board)
            } else {
                let pdf = Editor(document: doc as! PadDocument)
                pdf.makeBoard = { [weak self, weak pdf] in
                    if let pdf { self?.makeBoard(from: pdf) }
                }
                editor = pdf
            }
            self.editor = editor
            editor.onClosed = { [weak self, weak editor] in
                guard let self, self.editor === editor else { return }
                self.editor = nil
                self.openRequestedDocument()
            }
            let nav = UINavigationController(rootViewController: editor)
            nav.modalPresentationStyle = .fullScreen
            present(nav, animated: true) { [weak self] in
                self?.opening = false
                self?.openRequestedDocument()
            }
        }
    }
}

extension Browser: UIDocumentPickerDelegate {
    private var pickerPresenter: UIViewController? {
        guard activePicker == nil, !opening else { return nil }
        let presenter: UIViewController = editor?.navigationController?.topViewController ?? self
        return presenter.presentedViewController == nil ? presenter : nil
    }

    func choosePDF() {
        guard let presenter = pickerPresenter else { return }
        presentPicker(UIDocumentPickerViewController(forOpeningContentTypes: [.pdf, .openPadBoard], asCopy: false), from: presenter)
    }

    func chooseBoardSource() {
        guard let presenter = pickerPresenter else { return }
        pickingBoardSource = true
        presentPicker(UIDocumentPickerViewController(forOpeningContentTypes: [.pdf], asCopy: false), from: presenter)
    }

    private func makeBoard(from editor: Editor) {
        guard pickerPresenter != nil else { return }
        editor.finishStroke()
        let document = editor.document
        guard document.hasUnsavedChanges else { importBoard(from: document.fileURL); return }
        opening = true
        document.save(to: document.fileURL, for: .forOverwriting) { [weak self, weak editor] saved in
            guard let self else { return }
            self.opening = false
            if self.requestedURL != nil { self.openRequestedDocument() }
            else if saved { self.importBoard(from: document.fileURL) }
            else { editor?.showSaveError() }
        }
    }

    private func importBoard(from source: URL) {
        guard let presenter = pickerPresenter else { return }
        opening = true
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent(source.deletingPathExtension().lastPathComponent)
            .appendingPathExtension("openpad")
        let activity = UIActivityIndicatorView(style: .large)
        activity.center = CGPoint(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY)
        activity.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        presenter.view.addSubview(activity)
        activity.startAnimating()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try BoardDocument.create(fromPDF: source, at: url)
            }
            DispatchQueue.main.async { [weak self] in
                activity.removeFromSuperview()
                guard let self else { try? FileManager.default.removeItem(at: folder); return }
                self.opening = false
                guard self.requestedURL == nil, let presenter = self.pickerPresenter else {
                    try? FileManager.default.removeItem(at: folder)
                    self.openRequestedDocument()
                    return
                }
                switch result {
                case .success:
                    self.exportFolder = folder
                    self.presentPicker(UIDocumentPickerViewController(forExporting: [url], asCopy: false), from: presenter)
                case .failure(let error):
                    try? FileManager.default.removeItem(at: folder)
                    presenter.showError("Couldn’t create the board", message: error.localizedDescription)
                }
            }
        }
    }

    func newPDF() {
        guard let presenter = pickerPresenter else { return }
        do {
            let url = try blankPDF()
            exportFolder = url.deletingLastPathComponent()
            presentPicker(UIDocumentPickerViewController(forExporting: [url], asCopy: false), from: presenter)
        } catch { presenter.showError("Couldn’t create the PDF", message: error.localizedDescription) }
    }

    private func presentPicker(_ picker: UIDocumentPickerViewController, from presenter: UIViewController) {
        activePicker = picker
        picker.delegate = self
        presenter.present(picker, animated: true)
    }

    private func dismissPicker(_ picker: UIDocumentPickerViewController, then completion: (() -> Void)? = nil) {
        guard activePicker === picker else { return }
        activePicker = nil
        pickingBoardSource = false
        if let exportFolder {
            try? FileManager.default.removeItem(at: exportFolder)
            self.exportFolder = nil
        }
        opening = true
        let finished = { [weak self] in
            guard let self else { return }
            self.opening = false
            if self.requestedURL != nil { self.openRequestedDocument() }
            else { completion?() }
        }
        if picker.presentingViewController != nil { picker.dismiss(animated: false, completion: finished) }
        else { finished() }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard activePicker === controller else { return }
        if pickingBoardSource, let source = urls.first {
            dismissPicker(controller) { [weak self] in self?.importBoard(from: source) }
        } else {
            requestedURL = urls.first
            dismissPicker(controller)
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { dismissPicker(controller) }
}

extension UIViewController {
    func showError(_ title: String, message: String?) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}
