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
        let open = UIKeyCommand(title: "Open…", action: #selector(choosePDF), input: "o", modifierFlags: .command)
        builder.replaceChildren(ofMenu: .open) { _ in [open] }
        builder.remove(menu: .document)
        builder.remove(menu: .undoRedo)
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
        if let url = options.urlContexts.first?.url { browser.openExternalURL(url) }
        window.makeKeyAndVisible()
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url { browser.openExternalURL(url) }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        if browser.editor == nil { browser.refreshLibrary() }
        #if targetEnvironment(macCatalyst)
        (UIApplication.shared.delegate as? AppDelegate)?.windowBecameActive(browser)
        #endif
    }

    func sceneWillResignActive(_ scene: UIScene) {
        guard let editor = browser.editor else { return }
        editor.checkpoint()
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
    private var awaitingFirstAppearance = true
    private let lastDocumentKey = "LastOpenDocumentBookmark"
    private let lastLocalDocumentKey = "LastOpenDocumentRelativePath"
    private let returnedToLibraryKey = "ReturnedToLibrary"
    private let library = UIStackView()
    private let scroll = UIScrollView()
    private var libraryChanges: DispatchSourceFileSystemObject?
    private var requestedShelf: String?
    private weak var activePicker: UIDocumentPickerViewController?
    private var exportFolder: URL?
    private var pickingBoardSource = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let heading = UILabel()
        heading.text = "OpenPad"
        heading.font = .preferredFont(forTextStyle: .largeTitle)
        heading.adjustsFontForContentSizeCategory = true
        heading.accessibilityTraits.insert(.header)
        library.axis = .vertical
        library.spacing = 8
        let actions = UIStackView()
        actions.axis = .vertical
        actions.spacing = 10
        let open = UIButton(configuration: .bordered(), primaryAction: UIAction(title: "Open PDF or Board…") { [weak self] _ in self?.choosePDF() })
        actions.addArrangedSubview(open)
        #if !targetEnvironment(macCatalyst)
        let board = UIButton(configuration: .bordered(), primaryAction: UIAction(title: "Board from PDF…") { [weak self] _ in self?.chooseBoardSource() })
        let new = UIButton(configuration: .bordered(), primaryAction: UIAction(title: "New PDF…") { [weak self] _ in self?.newPDF() })
        actions.addArrangedSubview(board)
        actions.addArrangedSubview(new)
        #endif
        for action in actions.arrangedSubviews { action.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true }
        let stack = UIStackView(arrangedSubviews: [heading, library, actions])
        stack.axis = .vertical
        stack.spacing = 24
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(stack)
        let area = view.safeAreaLayoutGuide
        let width = stack.widthAnchor.constraint(equalToConstant: 480)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: area.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: area.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: area.topAnchor), scroll.bottomAnchor.constraint(equalTo: area.bottomAnchor),
            scroll.contentLayoutGuide.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 40),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.centerXAnchor.constraint(equalTo: scroll.contentLayoutGuide.centerXAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -40), width
        ])
        #if !targetEnvironment(macCatalyst)
        watchForPapers()
        #endif
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshLibrary()
    }

    func refreshLibrary() {
        guard isViewLoaded, let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        library.arrangedSubviews.forEach { $0.removeFromSuperview() }
        func documents(in directory: URL) -> [URL] {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                      options: .skipsHiddenFiles)) ?? []
            return files.filter { ["pdf", "openpad"].contains($0.pathExtension.lowercased()) }
        }
        func byTitle(_ lhs: URL, _ rhs: URL) -> Bool {
            lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
        }
        var books = (documents(in: folder) + documents(in: folder.appendingPathComponent("Books"))).sorted(by: byTitle)
        let papers = documents(in: folder.appendingPathComponent("Papers")).sorted(by: byTitle)
        if let recent = lastDocumentURL(), !(books + papers).contains(where: {
            $0.resolvingSymlinksInPath().standardizedFileURL.path == recent.resolvingSymlinksInPath().standardizedFileURL.path
        }) {
            books.insert(recent, at: 0)
        }
        addShelf("Books", documents: books, icon: "book")
        if let last = library.arrangedSubviews.last { library.setCustomSpacing(24, after: last) }
        addShelf("Papers", documents: papers, icon: "doc.text")
    }

    private func addShelf(_ title: String, documents: [URL], icon: String) {
        let heading = UILabel()
        heading.text = title
        heading.font = .preferredFont(forTextStyle: .title2)
        heading.adjustsFontForContentSizeCategory = true
        heading.accessibilityTraits.insert(.header)
        library.addArrangedSubview(heading)
        if documents.isEmpty {
            let empty = UILabel()
            empty.text = "No \(title.lowercased()) yet"
            empty.font = .preferredFont(forTextStyle: .body)
            empty.adjustsFontForContentSizeCategory = true
            empty.textColor = .secondaryLabel
            library.addArrangedSubview(empty)
        }
        for url in documents {
            var style = UIButton.Configuration.tinted()
            style.title = url.deletingPathExtension().lastPathComponent
            style.image = UIImage(systemName: icon)
            style.imagePadding = 12
            style.buttonSize = .large
            let button = UIButton(configuration: style, primaryAction: UIAction { [weak self] _ in self?.openDocument(url) })
            button.contentHorizontalAlignment = .leading
            library.addArrangedSubview(button)
        }
    }

    private func revealShelf(_ title: String) {
        guard let heading = library.arrangedSubviews.compactMap({ $0 as? UILabel }).first(where: { $0.text == title }) else { return }
        view.layoutIfNeeded()
        let top = -scroll.adjustedContentInset.top
        let bottom = max(top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        let y = heading.convert(heading.bounds, to: scroll).minY + top - 8
        scroll.setContentOffset(CGPoint(x: 0, y: min(bottom, max(top, y))), animated: false)
        UIAccessibility.post(notification: .layoutChanged, argument: heading)
    }

    // The Mac helper sends each PDF into a private transfer folder, then creates a ready marker.
    // Publishing the board on-device keeps incomplete transfers out of Files and the library.
    private func watchForPapers() {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let queue = DispatchQueue(label: "OpenPad.paper-imports", qos: .utility)
        let changes = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: queue)
        let refresh = { [weak self] in
            PaperImport.receive(in: folder)
            DispatchQueue.main.async { [weak self] in self?.refreshLibrary() }
        }
        changes.setEventHandler(handler: refresh)
        changes.setCancelHandler { close(descriptor) }
        libraryChanges = changes
        changes.activate()
        queue.async(execute: refresh)
    }

    deinit { libraryChanges?.cancel() }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard awaitingFirstAppearance else { return }
        awaitingFirstAppearance = false
        if requestedURL != nil {
            openRequestedDocument()
        } else if !UserDefaults.standard.bool(forKey: returnedToLibraryKey) {
            requestedURL = lastDocumentURL()
            openRequestedDocument(restoring: true)
        }
    }

    private func lastDocumentURL() -> URL? {
        let defaults = UserDefaults.standard
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .resolvingSymlinksInPath().standardizedFileURL
        if let relative = defaults.string(forKey: lastLocalDocumentKey) {
            let local = documents.appendingPathComponent(relative).resolvingSymlinksInPath().standardizedFileURL
            if local.path.hasPrefix(documents.path + "/"), FileManager.default.fileExists(atPath: local.path) { return local }
        }
        guard let bookmark = defaults.data(forKey: lastDocumentKey) else { return nil }
        var stale = false
        #if targetEnvironment(macCatalyst)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        return try? URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    private func rememberOpenDocument(_ url: URL) {
        let defaults = UserDefaults.standard
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let relative = path.hasPrefix(documents) ? String(path.dropFirst(documents.count)) : nil
        defaults.set(relative, forKey: lastLocalDocumentKey)
        #if targetEnvironment(macCatalyst)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = []
        #endif
        let bookmark = try? url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(bookmark, forKey: lastDocumentKey)
        defaults.set(false, forKey: returnedToLibraryKey)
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
        if awaitingFirstAppearance {
            requestedURL = url
            return
        }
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

    private func openRequestedDocument(restoring: Bool = false) {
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
                else if !restoring {
                    if isBoard { showError("Couldn’t open the board", message: "Check that the OpenPad board and its book are available in Files.") }
                    else { showError("Couldn’t open the PDF", message: "OpenPad needs an unlocked PDF with at least one page.") }
                }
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
                let boardEditor = BoardEditor(document: board)
                boardEditor.onOpenShelf = { [weak self, weak boardEditor] shelf in
                    guard let self, let boardEditor, !boardEditor.closing else { return }
                    self.requestedShelf = shelf
                    boardEditor.returnToLibrary()
                }
                editor = boardEditor
            } else {
                let pdf = Editor(document: doc as! PadDocument)
                pdf.makeBoard = { [weak self, weak pdf] in
                    if let pdf { self?.makeBoard(from: pdf) }
                }
                editor = pdf
            }
            self.editor = editor
            self.rememberOpenDocument(url)
            editor.onDone = { [weak self] in
                guard let self else { return }
                UserDefaults.standard.set(true, forKey: self.returnedToLibraryKey)
            }
            editor.onClosed = { [weak self, weak editor] in
                guard let self, self.editor === editor else { return }
                self.editor = nil
                if let shelf = self.requestedShelf, self.requestedURL == nil { self.revealShelf(shelf) }
                self.requestedShelf = nil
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

private enum PaperImport {
    static func receive(in documents: URL) {
        let files = FileManager.default
        let prefix = ".openpad-paper-"
        let items = (try? files.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil)) ?? []
        for marker in items where marker.pathExtension == "ready" {
            let name = marker.deletingPathExtension().lastPathComponent
            guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else { continue }
            let transfer = documents.appendingPathComponent(name, isDirectory: true)
            if !files.fileExists(atPath: transfer.path) {
                try? files.removeItem(at: marker)
                continue
            }
            guard let entries = try? files.contentsOfDirectory(at: transfer, includingPropertiesForKeys: nil),
                  entries.count == 1, let pdf = entries.first, pdf.pathExtension.lowercased() == "pdf" else { continue }
            let shelf = documents.appendingPathComponent("Papers", isDirectory: true)
            let board = shelf.appendingPathComponent(pdf.deletingPathExtension().lastPathComponent).appendingPathExtension("openpad")
            do {
                try files.createDirectory(at: shelf, withIntermediateDirectories: true)
                if !files.fileExists(atPath: board.path) { try BoardDocument.create(fromPDF: pdf, at: board) }
                try files.removeItem(at: transfer)
                try files.removeItem(at: marker)
            } catch {
                // Retain the completed transfer for another attempt after a transient file or space error.
                NSLog("OpenPad could not import a transferred paper: %@", error.localizedDescription)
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
