import PDFKit
import UIKit

struct BookExercise: Codable {
    let title: String
    let page: Int
}

final class BookNavigation: UITableViewController {
    enum Tab: Int { case contents, exercises }

    private struct Row {
        let title: String
        let page: Int?
        let depth: Int
    }

    private let pdf: PDFDocument
    private let contents: [Row]
    private let exercises: [Row]
    private let onSelect: (Int) -> Void
    private let tabs = UISegmentedControl(items: ["Contents", "Exercises"])
    private var rows: [Row] { tabs.selectedSegmentIndex == Tab.contents.rawValue ? contents : exercises }

    init(pdf: PDFDocument, exercises: [BookExercise], initialTab: Tab = .contents, onSelect: @escaping (Int) -> Void) {
        self.pdf = pdf
        self.contents = Self.outlineRows(in: pdf)
        self.exercises = exercises.compactMap { exercise in
            let title = exercise.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, exercise.page > 0, exercise.page <= pdf.pageCount else { return nil }
            return Row(title: title, page: exercise.page - 1, depth: 0)
        }
        self.onSelect = onSelect
        super.init(style: .plain)
        tabs.selectedSegmentIndex = initialTab.rawValue
    }

    required init?(coder: NSCoder) { fatalError("Use init(pdf:exercises:initialTab:onSelect:)") }

    private static func outlineRows(in pdf: PDFDocument) -> [Row] {
        guard let root = pdf.outlineRoot else { return [] }
        var result: [Row] = []
        func visitChildren(of parent: PDFOutline, depth: Int) {
            for index in 0..<parent.numberOfChildren {
                guard let item = parent.child(at: index) else { continue }
                let title = item.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !title.isEmpty {
                    let destination = item.destination ?? (item.action as? PDFActionGoTo)?.destination
                    let page = destination?.page.flatMap { page in
                        let index = pdf.index(for: page)
                        return (0..<pdf.pageCount).contains(index) ? index : nil
                    }
                    result.append(Row(title: title, page: page, depth: depth))
                }
                visitChildren(of: item, depth: title.isEmpty ? depth : depth + 1)
            }
        }
        visitChildren(of: root, depth: 0)
        return result
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.titleView = tabs
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(close))
        tabs.addTarget(self, action: #selector(changeTab), for: .valueChanged)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Entry")
        updateEmptyState()
    }

    @objc private func close() { dismiss(animated: true) }

    @objc private func changeTab() {
        tableView.reloadData()
        updateEmptyState()
        if !rows.isEmpty { tableView.scrollToRow(at: IndexPath(row: 0, section: 0), at: .top, animated: false) }
    }

    private func updateEmptyState() {
        guard rows.isEmpty else { tableView.backgroundView = nil; return }
        let message = UILabel()
        message.text = tabs.selectedSegmentIndex == Tab.contents.rawValue ? "This PDF has no table of contents." : "This board has no exercise index."
        message.font = .preferredFont(forTextStyle: .body)
        message.adjustsFontForContentSizeCategory = true
        message.numberOfLines = 0
        message.textAlignment = .center
        message.textColor = .secondaryLabel
        tableView.backgroundView = message
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = rows[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "Entry", for: indexPath)
        var content = UIListContentConfiguration.valueCell()
        content.text = row.title
        content.textProperties.numberOfLines = 0
        if let page = row.page {
            let label = pdf.page(at: page)?.label ?? String(page + 1)
            content.secondaryText = label
            cell.accessibilityValue = "Page \(label)"
        } else {
            cell.accessibilityValue = nil
        }
        cell.contentConfiguration = content
        cell.indentationLevel = min(row.depth, 6)
        cell.indentationWidth = 12
        cell.selectionStyle = row.page == nil ? .none : .default
        cell.accessibilityTraits = row.page == nil ? .header : .button
        return cell
    }

    override func tableView(_ tableView: UITableView, willSelectRowAt indexPath: IndexPath) -> IndexPath? {
        rows[indexPath.row].page == nil ? nil : indexPath
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let page = rows[indexPath.row].page else { return }
        dismiss(animated: true) { [onSelect] in onSelect(page) }
    }
}
