#if !targetEnvironment(macCatalyst)
import UIKit

final class BoardSidebar: UIScrollView {
    var onShelf: ((String) -> Void)?
    var onTool: ((Bool) -> Void)?
    var onUndo: (() -> Void)?
    var onDots: (() -> Void)?

    private let pen = BoardSidebar.button("Pen", icon: "pencil.tip", color: .systemIndigo)
    private let eraser = BoardSidebar.button("Eraser", icon: "eraser", color: .systemPink)
    private let undo = BoardSidebar.button("Undo", icon: "arrow.uturn.backward", color: .secondaryLabel)
    private let dots = BoardSidebar.button("Dots", icon: "circle.grid.3x3", color: .systemTeal)

    init() {
        super.init(frame: .zero)
        backgroundColor = .secondarySystemGroupedBackground
        showsVerticalScrollIndicator = false
        let books = Self.button("Books", icon: "books.vertical", color: .systemIndigo)
        let papers = Self.button("Papers", icon: "doc.on.doc", color: .systemGreen)
        books.addAction(UIAction { [weak self] _ in self?.onShelf?("Books") }, for: .touchUpInside)
        papers.addAction(UIAction { [weak self] _ in self?.onShelf?("Papers") }, for: .touchUpInside)
        pen.addAction(UIAction { [weak self] _ in self?.onTool?(false) }, for: .touchUpInside)
        eraser.addAction(UIAction { [weak self] _ in self?.onTool?(true) }, for: .touchUpInside)
        undo.addAction(UIAction { [weak self] _ in self?.onUndo?() }, for: .touchUpInside)
        dots.addAction(UIAction { [weak self] _ in self?.onDots?() }, for: .touchUpInside)
        let divider = UIView()
        divider.backgroundColor = .separator
        divider.heightAnchor.constraint(equalToConstant: 1 / max(1, traitCollection.displayScale)).isActive = true
        let stack = UIStackView(arrangedSubviews: [books, papers, divider, pen, eraser, undo, dots])
        stack.axis = .vertical
        stack.spacing = 4
        stack.setCustomSpacing(9, after: papers)
        stack.setCustomSpacing(9, after: divider)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            contentLayoutGuide.widthAnchor.constraint(equalTo: frameLayoutGuide.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: contentLayoutGuide.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: contentLayoutGuide.trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: contentLayoutGuide.bottomAnchor, constant: -8)
        ])
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }

    private static func button(_ title: String, icon: String, color: UIColor) -> UIButton {
        var style = UIButton.Configuration.plain()
        style.title = title
        style.image = UIImage(systemName: icon)
        style.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)
        style.imagePlacement = .top
        style.imagePadding = 3
        style.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 1, bottom: 5, trailing: 1)
        style.baseForegroundColor = color
        style.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var attributes = incoming
            attributes.font = .preferredFont(forTextStyle: .caption1)
            return attributes
        }
        let button = UIButton(configuration: style)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        button.accessibilityLabel = title
        button.configurationUpdateHandler = { button in
            var config = button.configuration
            config?.background.backgroundColor = button.isSelected ? color.withAlphaComponent(0.13) : .clear
            button.configuration = config
        }
        return button
    }

    func update(erasing: Bool, enabled: Bool, canUndo: Bool, dots visible: Bool) {
        pen.isEnabled = enabled
        eraser.isEnabled = enabled
        undo.isEnabled = canUndo
        pen.isSelected = !erasing
        eraser.isSelected = erasing
        dots.isSelected = visible
        dots.accessibilityValue = visible ? "On" : "Off"
        pen.showsMenuAsPrimaryAction = !erasing
        if erasing {
            pen.menu = nil
        } else if pen.menu == nil {
            refreshWidthMenu()
        }
    }

    private func refreshWidthMenu() {
        pen.accessibilityValue = PenWidth.selected.title
        pen.menu = PenWidth.menu { [weak self] in self?.refreshWidthMenu() }
    }
}
#endif
