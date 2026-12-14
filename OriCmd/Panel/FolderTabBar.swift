import AppKit

/// Folder tabs above a panel's path bar.
/// Click selects a tab, double click or a click of the middle button (the mouse wheel)
/// closes it; a tab dragged to another place of the bar, or to the other panel's, goes there.
final class FolderTabBar: NSView, NSDraggingSource, NSTabViewDelegate {
    /// A tab being dragged: its identifier (tabs are only dragged inside OriCmd).
    static let pasteboardType = NSPasteboard.PasteboardType("ru.themmag.OriCmd.tab")

    static let height: CGFloat = 32

    // Only the native tab strip is visible. The panel owns the shared list, path
    // and terminal and switches their state when a different tab is selected.
    private let tabs = NSTabView()
    private var preferredWidth: CGFloat = 0
    private let insertionMark = NSBox()
    struct Item: Equatable {
        let id: UUID
        let title: String
        let lock: FilePanelController.Tab.Lock
    }

    private(set) var items: [Item] = []
    private var locks: [Int: NSImageView] = [:]

    func update(_ items: [Item], selected: Int) {
        guard items.indices.contains(selected) else { return }
        guard self.items != items || tabs.selectedTabViewItem !== tabs.tabViewItem(at: selected) else { return }
        tabs.delegate = nil
        if self.items.map(\.id) != items.map(\.id) {
            tabs.tabViewItems = items.map { NSTabViewItem(identifier: $0.id) }
        }
        self.items = items
        for index in Array(locks.keys) where !items.indices.contains(index) || items[index].lock == .none {
            locks.removeValue(forKey: index)?.removeFromSuperview()
        }
        for (index, item) in items.enumerated() {
            let tab = tabs.tabViewItem(at: index)
            // Top tabs ignore NSTabViewItem.image. The open shackle needs
            // an extra quarter em so the symbol keeps its natural height.
            let prefix: String = switch item.lock {
            case .none: ""
            case .locked: "\u{2003}"
            case .allowsChanges: "\u{2003}\u{2005}"
            }
            let label = prefix + item.title
            if tab.label != label { tab.label = label }
            guard item.lock != .none else { continue }
            let icon = locks[index] ?? NSImageView()
            if locks[index] == nil {
                icon.imageScaling = .scaleNone
                icon.contentTintColor = .labelColor
                icon.setAccessibilityElement(false)
                addSubview(icon, positioned: .below, relativeTo: insertionMark)
                locks[index] = icon
            }
            let allowsChanges = item.lock == .allowsChanges
            icon.symbolConfiguration = .init(pointSize: 9, weight: allowsChanges ? .medium : .regular)
            let symbol = allowsChanges ? "lock.open.fill" : "lock.fill"
            let description = allowsChanges ? Command.toggleLockDcaCurrentTab.title : Command.toggleLockCurrentTab.title
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        }
        // AppKit centers the labels inside NSTabView. Fit its frame to the
        // untruncated strip and leave the rest of the bar free for new tabs.
        tabs.allowsTruncatedLabels = false
        preferredWidth = ceil(tabs.minimumSize.width)
        tabs.allowsTruncatedLabels = true
        tabs.selectTabViewItem(at: selected)
        tabs.delegate = self
        needsLayout = true
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard let tabViewItem, let id = tabViewItem.identifier as? UUID,
              let index = items.firstIndex(where: { $0.id == id }) else { return }
        needsLayout = true
        onSelect?(index)
    }

    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    /// Right click on a tab.
    var onContextMenu: ((Int) -> NSMenu?)?
    /// A double click on the empty part of the bar: a new tab, as ⌘T.
    var onNewTab: (() -> Void)?
    /// A tab (from this bar or the other panel's) dropped before the tab at the index
    /// (the count: at the end); whether it went there.
    var onDropTab: ((UUID, Int) -> Bool)?

    /// Where a press on a tab started, until it becomes a drag.
    private var pressed: (point: NSPoint, id: UUID)?
    /// The tab the middle button was pressed on: it closes when the button is let go
    /// over it (as in browsers), not when the press leaves it.
    private var middlePressed: UUID?
    /// Where a dragged tab would go (a line is drawn there).
    private var dropIndex: Int? {
        didSet { updateInsertionMark() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        tabs.drawsBackground = false
        tabs.allowsTruncatedLabels = true
        addSubview(tabs)
        insertionMark.boxType = .custom
        insertionMark.borderWidth = 0
        insertionMark.fillColor = .controlAccentColor
        insertionMark.isHidden = true
        addSubview(insertionMark)
        registerForDraggedTypes([Self.pasteboardType])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    nonisolated override var isFlipped: Bool { true }

    // Keep mouse gestures on the strip, including clicks on the empty ends.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, !isHidden else { return }
        let width = max(min(preferredWidth, bounds.width), ceil(tabs.minimumSize.width))
        let origin = min(0, max(bounds.width - width, tabs.frame.minX))
        tabs.frame = NSRect(x: origin, y: 2, width: width, height: max(48, tabs.minimumSize.height))
        tabs.layoutSubtreeIfNeeded()
        if width > bounds.width, let selected = tabs.selectedTabViewItem,
           let rect = tabRect(at: tabs.indexOfTabViewItem(selected)) {
            if rect.minX < Theme.controlInset {
                scroll(by: Theme.controlInset - rect.minX)
            } else if rect.maxX > bounds.maxX - Theme.controlInset {
                scroll(by: bounds.maxX - rect.maxX - Theme.controlInset)
            }
        }
        for (index, icon) in locks {
            guard let rect = tabRect(at: index) else { continue }
            let width: CGFloat = items[index].lock == .allowsChanges ? 14 : 10
            icon.frame = NSRect(x: rect.minX + 10, y: rect.midY - 5, width: width, height: 12)
        }
        updateInsertionMark()
    }

    private func scroll(by delta: CGFloat) {
        let x = min(0, max(bounds.width - tabs.frame.width, tabs.frame.minX + delta))
        let movement = x - tabs.frame.minX
        tabs.setFrameOrigin(NSPoint(x: x, y: tabs.frame.minY))
        for icon in locks.values { icon.frame = icon.frame.offsetBy(dx: movement, dy: 0) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard tabs.frame.width > bounds.width else { return super.scrollWheel(with: event) }
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        scroll(by: delta * (event.hasPreciseScrollingDeltas ? 1 : 24))
    }

    private func tabIndex(at point: NSPoint) -> Int? {
        guard let item = tabs.tabViewItem(at: tabs.convert(point, from: self)) else { return nil }
        return tabs.indexOfTabViewItem(item)
    }

    // NSTabView exposes hit testing but no tab frames. Locate each boundary
    // using the native layout, including truncated labels and end caps.
    private func tabRect(at index: Int) -> NSRect? {
        guard items.indices.contains(index) else { return nil }
        func boundary(_ target: Int) -> CGFloat {
            var low = 0, high = Int(tabs.bounds.width)
            while low < high {
                let x = (low + high) / 2
                let item = tabs.tabViewItem(at: NSPoint(x: x, y: 14))
                let position = item.map { tabs.indexOfTabViewItem($0) } ?? (CGFloat(x) < tabs.bounds.midX ? -1 : items.count)
                if position < target { low = x + 1 } else { high = x }
            }
            return CGFloat(low)
        }
        let left = boundary(index), right = boundary(index + 1)
        guard right > left else { return nil }
        return convert(NSRect(x: left, y: 0, width: right - left, height: Self.height - 4), from: tabs)
    }

    private func updateInsertionMark() {
        guard let dropIndex else { insertionMark.isHidden = true; return }
        let x = tabRect(at: dropIndex)?.minX ?? tabRect(at: dropIndex - 1)?.maxX ?? bounds.midX
        insertionMark.frame = NSRect(x: x - 1, y: 3, width: 2, height: bounds.height - 6)
        insertionMark.isHidden = false
    }

    private func tabIndex(at event: NSEvent) -> Int? {
        tabIndex(at: convert(event.locationInWindow, from: nil))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let index = tabIndex(at: event) else { return nil }
        return onContextMenu?(index)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pressed = nil
        guard let index = tabIndex(at: event) else {
            if event.clickCount == 2 { onNewTab?() }
            return
        }
        if event.clickCount == 2 {
            onClose?(index)
        } else {
            pressed = (point, items[index].id)
            tabs.selectTabViewItem(at: index)
        }
    }

    /// A tab pressed and moved a few points is dragged.
    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let start = pressed, hypot(point.x - start.point.x, point.y - start.point.y) > 4,
              let index = items.firstIndex(where: { $0.id == start.id }), let rect = tabRect(at: index) else { return }
        pressed = nil
        let item = NSPasteboardItem()
        item.setString(start.id.uuidString, forType: Self.pasteboardType)
        let dragging = NSDraggingItem(pasteboardWriter: item)
        dragging.setDraggingFrame(rect, contents: picture(of: rect))
        beginDraggingSession(with: [dragging], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        pressed = nil
    }

    /// The middle button (the mouse wheel pressed) closes a tab; other extra buttons
    /// (back, forward) go on up the responder chain.
    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
        middlePressed = tabIndex(at: event).map { items[$0].id }
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseUp(with: event) }
        defer { middlePressed = nil }
        guard let index = tabIndex(at: event), items[index].id == middlePressed else { return }
        onClose?(index)
    }

    private func picture(of rect: NSRect) -> NSImage? {
        guard let rep = bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        cacheDisplay(in: rect, to: rep)
        let image = NSImage(size: rect.size)
        image.addRepresentation(rep)
        return image
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
        -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    // MARK: - Dropping

    /// The gap nearest to `point`: before the tab whose middle is past it.
    private func insertionIndex(at point: NSPoint) -> Int {
        let center = NSPoint(x: point.x, y: bounds.midY)
        guard let index = tabIndex(at: center), let rect = tabRect(at: index) else {
            return point.x < tabs.frame.midX ? 0 : items.count
        }
        return point.x < rect.midX ? index : index + 1
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.string(forType: Self.pasteboardType) != nil else { return [] }
        let point = convert(sender.draggingLocation, from: nil)
        if point.x < 12 { scroll(by: 6) }
        if point.x > bounds.maxX - 12 { scroll(by: -6) }
        dropIndex = insertionIndex(at: point)
        return .move
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        dropIndex = nil
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let index = dropIndex ?? insertionIndex(at: convert(sender.draggingLocation, from: nil))
        dropIndex = nil
        guard let text = sender.draggingPasteboard.string(forType: Self.pasteboardType),
              let id = UUID(uuidString: text) else { return false }
        return onDropTab?(id, index) ?? false
    }

    /// Drops a tab as if it were dragged there (for the tests).
    func drop(_ id: UUID, at index: Int) -> Bool {
        onDropTab?(id, index) ?? false
    }

    /// The middle of the tab at the index (for the tests).
    func center(ofTab index: Int) -> NSPoint? {
        guard let rect = tabRect(at: index) else { return nil }
        return NSPoint(x: rect.midX, y: rect.midY)
    }
}
