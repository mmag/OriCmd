import AppKit

/// Native controls keep keyboard focus, accessibility and glass feedback in AppKit.
final class FunctionKeyBar: NSStackView {
    static let height: CGFloat = 40

    struct Item {
        let key: String
        let title: String
        let command: Command
    }

    static let defaultItems: [Item] = [
        Item(key: "F3", title: String(localized: "fkey.view", defaultValue: "View"), command: .list),
        Item(key: "F4", title: String(localized: "fkey.edit", defaultValue: "Edit"), command: .edit),
        Item(key: "F5", title: String(localized: "fkey.copy", defaultValue: "Copy"), command: .copy),
        Item(key: "F6", title: String(localized: "fkey.move", defaultValue: "Move"), command: .renMov),
        Item(key: "F7", title: String(localized: "fkey.newFolder", defaultValue: "NewFolder"), command: .mkDir),
        Item(key: "F8", title: String(localized: "fkey.delete", defaultValue: "Delete"), command: .delete),
        Item(key: "⌘Q", title: String(localized: "fkey.exit", defaultValue: "Exit"), command: .exit),
    ]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .horizontal
        alignment = .centerY
        distribution = .fillEqually
        spacing = 6
        edgeInsets = NSEdgeInsets(top: 0, left: Theme.controlInset, bottom: 4, right: Theme.controlInset)
        for item in Self.defaultItems {
            let title = "\(item.key) \(item.title)"
            let button = NSButton(title: title, target: nil, action: item.command.selector)
            button.bezelStyle = Theme.actionBezel
            if #available(macOS 26.0, *) { button.controlSize = .large }
            button.font = Theme.controlFont
            button.lineBreakMode = .byTruncatingTail
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            button.toolTip = title
            addArrangedSubview(button)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}
