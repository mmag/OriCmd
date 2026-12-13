import AppKit
import Quartz
import UniformTypeIdentifiers

/// F3 viewer modelled on Total Commander's Lister. Shows text, a hex dump,
/// or a Quick Look preview (images, PDF, media, documents).
///
/// Keys: 1 text, 3 hex, 7 preview, W word wrap, → / ← or N / P next / previous file,
/// F7 or ⌘F find, F3 / ⇧F3 find next / previous, Esc closes. Encodings: 8 UTF-8,
/// U UTF-16, A Windows-1251, S DOS (866), K KOI8-R; all of them in the text's
/// context menu, with Automatically. H turns syntax highlighting on and off (the
/// language follows the file's extension, see SyntaxHighlighter), F formatting of
/// JSON, XML, JavaScript, TypeScript, CSS and HTML. Excel 2003 XML, HTML pages
/// named as Excel files, CSV and TSV show as tables (7; 1 shows the text); HTML
/// and Markdown as pages (7; 1 shows the source); STL models in 3D, to be turned
/// with the mouse (7).
final class ListerWindowController: NSWindowController, NSWindowDelegate, NSTextViewDelegate, HandlesEscapeKey {
    enum Mode {
        case text, hex, preview, table, book, model
    }

    private nonisolated static let textLimit = 32 * 1024 * 1024
    private static let highlightingKey = "ListerSyntaxHighlighting"
    private static let formattingKey = "ListerFormatting"

    /// Syntax highlighting of program code (on unless turned off with H).
    private static var highlights: Bool {
        get { AppDefaults.store.object(forKey: highlightingKey) as? Bool ?? true }
        set { AppDefaults.store.set(newValue, forKey: highlightingKey) }
    }
    /// JSON, XML, program code shown laid out (off unless turned on with F).
    private static var formats: Bool {
        get { AppDefaults.store.bool(forKey: formattingKey) }
        set { AppDefaults.store.set(newValue, forKey: formattingKey) }
    }
    private nonisolated static let hexLimit = 256 * 1024
    private static var openControllers: [ListerWindowController] = []

    private var url: URL
    private let siblings: [URL]
    private var onClose: ((URL) -> Void)?
    /// The window title's name of the file (a server or archive path instead of the local one).
    private var shownPath: String
    private var mode = Mode.text
    /// Excel 2003 XML, an HTML page named as an Excel file, CSV or TSV: shown as a
    /// table (7), by default too.
    private var tableFormat: String?
    /// FB2, EPUB…: shown as a book to read (7), by default too.
    private var bookFormat: String?
    /// STL: shown as a 3D model (7), by default too.
    private var modelFormat: String?
    /// The model's size and triangles, for the title.
    private var modelTitle = ""
    /// The book's headings, for the Contents menu.
    private var bookContents: [(title: String, location: Int, level: Int)] = []
    private var bookTitle = ""
    /// A DjVu document shows its text layer (to search it) instead of its pages.
    private var djvuShowsText = false
    private lazy var plainInset = textView.textContainerInset
    /// Chosen by the user; kept for the next and previous files.
    private var encoding = TextEncoding.automatic
    /// The encoding the text is shown in (the one told, when automatic).
    private var encodingName: String?
    private var wrapsLines = true
    private let scrollView = NSTextView.scrollableTextView()
    private var textView: NSTextView { scrollView.documentView as! NSTextView }
    private var preview: QLPreviewView?
    private weak var displayedView: NSView?
    /// Only the latest requested text or hex view is shown.
    private var loadToken = 0
    /// The highlighting of the text shown, cancelled when another text comes.
    private var highlighting: Task<Void, Never>?
    /// The text shown is laid out by the formatting (F), not as in the file.
    private var isFormatted = false
    /// Shift+F7 or the search that found this file. F3 repeats it in this window.
    private var search: ContentSearch?
    private var isLoadingText = false
    private var pendingSearchForward: Bool?

    /// Shows `url`; → / ← and N / P step through `siblings` (the other files of its folder).
    /// `title` replaces the path in the window title (for files from servers and archives).
    static func show(_ url: URL, siblings: [URL] = [], title: String? = nil,
                     search: ContentSearch? = nil, encoding: TextEncoding = .automatic,
                     onClose: ((URL) -> Void)? = nil) {
        let controller = ListerWindowController(url: url, siblings: siblings, search: search, encoding: encoding)
        if let title {
            controller.shownPath = title
            controller.updateTitle()
        }
        controller.onClose = onClose
        openControllers.append(controller)
        controller.showWindow(nil)
    }

    private init(url: URL, siblings: [URL], search: ContentSearch?, encoding: TextEncoding) {
        self.search = search
        self.encoding = encoding
        self.url = url
        self.siblings = siblings
        shownPath = url.path
        tableFormat = Self.tableFormat(for: url)
        bookFormat = Self.bookFormat(for: url)
        modelFormat = Self.modelFormat(for: url)
        let window = ListerWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 650),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.center()
        window.rememberFrame(as: "Lister")
        super.init(window: window)
        window.delegate = self

        textView.isEditable = false
        textView.delegate = self
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.font = textFont
        if let search {
            show(search.isHex ? .hex : .text, useFormatting: false)
        } else {
            show(Self.defaultMode(for: url))
        }
        updateTitle()
        window.keyHandler = { [weak self] event in self?.handleKey(event) ?? false }
    }

    /// The path, and in text mode the encoding (and whether the text is formatted).
    private func updateTitle() {
        let formatted = mode == .text && isFormatted ? String(localized: "formatted") : nil
        let detail = mode == .book ? (bookTitle.isEmpty ? nil : bookTitle)
            : mode == .model ? (modelTitle.isEmpty ? nil : modelTitle)
            : mode == .text ? [encodingName, formatted].compactMap { $0 }.joined(separator: ", ")
            : mode == .table ? encodingName : nil
        window?.title = "Lister - [\(shownPath)]" + (detail.map { " \u{2014} \($0)" } ?? "")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func windowWillClose(_ notification: Notification) {
        highlighting?.cancel()
        loadToken += 1
        onClose?(url)
        Self.openControllers.removeAll { $0 === self }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .command, event.shortcutCharacters == "f" {
            find(.showFindInterface)
            return true
        }
        // ⌘P: what is shown, printed.
        if modifiers == .command, event.shortcutCharacters == "p", let window {
            if mode == .text || mode == .hex {
                Printing.print(textView.string, title: url.lastPathComponent, in: window)
            } else if let view = displayedView {
                Printing.print(view, title: url.lastPathComponent, in: window)
            }
            return true
        }
        switch (event.specialKey, modifiers) {
        case (.f7?, []): find(.showFindInterface)
        case (.f7?, [.shift]): findWithOptions()
        case (.f3?, []): search == nil ? find(.nextMatch) : findAgain(forward: true)
        case (.f3?, [.shift]): search == nil ? find(.previousMatch) : findAgain(forward: false)
        default:
            // Plain keys only when the find bar is not being typed into.
            guard modifiers.isEmpty || modifiers == .shift, !(window?.firstResponder is NSTextView
                  && window?.firstResponder !== textView) else { return false }
            if modifiers.isEmpty, siblings.count > 1, window?.attachedSheet == nil {
                switch event.specialKey {
                case .rightArrow?: step(1); return true
                case .leftArrow?: step(-1); return true
                default: break
                }
            }
            switch event.shortcutCharacters {
            case "\u{1b}": window?.close()
            case "1": show(.text)
            case "3": show(.hex)
            case "7":
                djvuShowsText = false
                show(bookFormat != nil ? .book : modelFormat != nil ? .model : tableFormat != nil ? .table : .preview)
            case "w": toggleWrapping()
            case "n": step(1)
            case "p": step(-1)
            // Syntax highlighting is for text; a book or a table keeps its look.
            case "h" where mode == .text: toggleHighlighting()
            case "f" where mode == .text: toggleFormatting()
            case let key? where TextEncoding.allCases.contains(where: { $0.key == key }):
                choose(TextEncoding.allCases.first { $0.key == key } ?? .automatic)
            default: return false
            }
        }
        return true
    }

    private func find(_ action: NSTextFinder.Action) {
        guard mode != .preview, mode != .model else { return }
        if action == .showFindInterface {
            if let search {
                let pasteboard = NSPasteboard(name: .find)
                pasteboard.clearContents()
                pasteboard.setString(search.text, forType: .string)
            }
            search = nil
        }
        // Tables are searched as text, DjVu pages in their text layer.
        if mode == .table { show(.text) }
        if mode == .book, bookFormat == "djvu", !djvuShowsText {
            djvuShowsText = true
            show(.book)
        }
        window?.makeFirstResponder(textView)
        let item = NSMenuItem()
        item.tag = action.rawValue
        textView.performTextFinderAction(item)
    }

    // MARK: - Find with options

    /// Shift+F7: a search with Total Commander's options — case, a regular
    /// expression, or bytes in hex (found in the hex dump).
    private func findWithOptions() {
        guard let window, mode != .preview, mode != .model else { return }
        let field = NSTextField(string: search?.text ?? "")
        field.widthAnchor.constraint(equalToConstant: 360).isActive = true
        let caseBox = NSButton(checkboxWithTitle: String(localized: "Case sensitive"), target: nil, action: nil)
        let regexBox = NSButton(checkboxWithTitle: String(localized: "Regular expression"), target: nil, action: nil)
        let wordsBox = NSButton(checkboxWithTitle: String(localized: "Whole words"), target: nil, action: nil)
        wordsBox.state = search?.wholeWords == true ? .on : .off
        let hexBox = NSButton(checkboxWithTitle: String(localized: "Hex (bytes)"), target: nil, action: nil)
        caseBox.state = search?.caseSensitive == true ? .on : .off
        regexBox.state = search?.isRegex == true ? .on : .off
        hexBox.state = search?.isHex == true ? .on : .off
        for (view, name) in [(field, "listerFind"), (caseBox, "listerFindCase"), (regexBox, "listerFindRegex"),
                             (hexBox, "listerFindHex")] as [(NSView, String)] {
            view.identifier = NSUserInterfaceItemIdentifier(name)
        }
        let options = NSStackView(views: [caseBox, wordsBox, regexBox, hexBox])
        let stack = NSStackView(views: [field, options])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
        let alert = NSAlert()
        alert.messageText = String(localized: "Find")
        alert.informativeText = String(localized: "Bytes in hex as 50 4B 03 04; F3 and Shift+F3 find again.")
        alert.accessoryView = stack
        alert.addButton(withTitle: String(localized: "Find"))
        alert.addCancelButton()
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
            search = ContentSearch(text: field.stringValue, caseSensitive: caseBox.state == .on,
                                   isRegex: regexBox.state == .on && hexBox.state != .on, isHex: hexBox.state == .on,
                                   wholeWords: wordsBox.state == .on && hexBox.state != .on)
            findAgain(forward: true)
        }
    }

    /// The next (or previous) match after the selection, from the other end when
    /// there is none further on; a beep when there is none at all.
    private func findAgain(forward: Bool) {
        guard let search else { return }
        if search.isHex && mode != .hex {
            show(.hex)
        } else if !search.isHex && (mode == .table || mode == .model || mode == .preview) {
            show(.text)
        }
        if isLoadingText {
            pendingSearchForward = forward
            return
        }
        if search.isHex {
            findBytes(search, forward: forward)
            return
        }
        let text = textView.string as NSString
        let selection = textView.selectedRange()
        let found: NSRange?
        if let pattern = search.regexPattern {
            guard let regex = try? NSRegularExpression(pattern: pattern,
                                                       options: search.caseSensitive ? [] : .caseInsensitive) else {
                NSSound.beep()
                return
            }
            let matches = regex.matches(in: textView.string, range: NSRange(location: 0, length: text.length)).map(\.range)
            // Nothing selected yet: a match right at the cursor counts.
            let skip = selection.length > 0 ? 1 : 0
            found = forward ? matches.first { $0.location >= selection.location + skip } ?? matches.first
                : matches.last { $0.location < selection.location } ?? matches.last
        } else {
            var options: NSString.CompareOptions = search.caseSensitive ? [] : .caseInsensitive
            if !forward { options.insert(.backwards) }
            let from = min(selection.location + (selection.length > 0 ? 1 : 0), text.length)
            let after = forward ? NSRange(location: from, length: text.length - from)
                : NSRange(location: 0, length: selection.location)
            let range = text.range(of: search.text, options: options, range: after)
            found = range.location != NSNotFound ? range
                : Optional(text.range(of: search.text, options: options)).flatMap { $0.location == NSNotFound ? nil : $0 }
        }
        guard let found, found.length > 0 else {
            NSSound.beep()
            return
        }
        select(found)
    }

    /// Bytes looked for in the file (as much of it as the hex dump shows) and
    /// selected in the dump: 16 bytes a line, each byte 3 characters after the offset.
    private func findBytes(_ search: ContentSearch, forward: Bool) {
        let digits = search.text.filter { !$0.isWhitespace }
        guard !digits.isEmpty, digits.count.isMultiple(of: 2) else {
            NSSound.beep()
            return
        }
        var needle = Data()
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else {
                NSSound.beep()
                return
            }
            needle.append(byte)
            index = next
        }
        let data = Self.head(of: url, limit: Self.hexLimit).data
        let lineLength = 76
        let selection = textView.selectedRange()
        let current = selection.location
        let currentByte = current / lineLength * 16 + max(0, (current % lineLength - 10) / 3)
        let skip = selection.length > 0 ? 1 : 0
        var offsets: [Int] = []
        var start = data.startIndex
        while let range = data.range(of: needle, in: start..<data.endIndex) {
            offsets.append(range.lowerBound - data.startIndex)
            start = range.lowerBound + 1
        }
        guard let offset = forward ? offsets.first(where: { $0 >= currentByte + skip }) ?? offsets.first
                : offsets.last(where: { $0 < currentByte }) ?? offsets.last else {
            NSSound.beep()
            return
        }
        let first = offset / 16 * lineLength + 10 + offset % 16 * 3
        let lastByte = offset + needle.count - 1
        let last = lastByte / 16 * lineLength + 10 + lastByte % 16 * 3 + 2
        select(NSRange(location: first, length: last - first))
    }

    private func select(_ range: NSRange) {
        window?.makeFirstResponder(textView)
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
        textView.showFindIndicator(for: range)
    }

    private func toggleWrapping() {
        guard mode == .text else { return }
        wrapsLines.toggle()
        setWrapping(wrapsLines)
    }

    /// Shows the next or previous file of the folder in this window.
    private func step(_ offset: Int) {
        guard let index = siblings.firstIndex(of: url), siblings.indices.contains(index + offset) else {
            NSSound.beep()
            return
        }
        url = siblings[index + offset]
        shownPath = url.path
        tableFormat = Self.tableFormat(for: url)
        bookFormat = Self.bookFormat(for: url)
        modelFormat = Self.modelFormat(for: url)
        djvuShowsText = false
        encodingName = nil
        show(Self.defaultMode(for: url))
    }

    /// Shows the file as text in `encoding` (from hex or the preview too), keeping
    /// the place in the text.
    private func choose(_ encoding: TextEncoding) {
        self.encoding = encoding
        if mode == .table {
            show(.table)
        } else {
            show(.text, keepingPlace: mode == .text)
        }
    }

    private func toggleHighlighting() {
        Self.highlights.toggle()
        if Self.highlights {
            highlight()
        } else {
            highlighting?.cancel()
            makePlain()
        }
    }

    /// F: JSON, XML and program code laid out for reading, or as in the file again.
    private func toggleFormatting() {
        guard Self.formatLanguage(for: url) != nil else {
            NSSound.beep()
            return
        }
        Self.formats.toggle()
        show(.text)
    }

    @objc private func formattingChosen(_ sender: NSMenuItem) {
        toggleFormatting()
    }

    /// What the formatting takes a file for, by its extension: "json", "xml", "js",
    /// "ts", "tsx", "css", "html"; nil for files it leaves as they are.
    nonisolated static func formatLanguage(for url: URL) -> String? {
        switch url.pathExtension.lowercased() {
        case "json", "jsonc", "json5", "geojson", "webmanifest", "ipynb", "har", "jsonl", "ndjson":
            // One object a line (JSON Lines) laid out would be one long document.
            return ["jsonl", "ndjson"].contains(url.pathExtension.lowercased()) ? nil : "json"
        case "xml", "plist", "svg", "xsd", "xsl", "xslt", "rss", "atom", "xaml", "csproj", "vcxproj", "props",
             "targets", "resx", "wsdl", "kml", "gpx", "xib", "storyboard", "entitlements", "nuspec", "wxs", "fb2",
             "opf", "ncx", "dae", "config", "manifest", "xlf", "xliff", "tmx", "sitemap":
            return "xml"
        case "js", "mjs", "cjs", "jsx":
            return "js"
        case "ts", "mts", "cts":
            return "ts"
        case "tsx":
            return "tsx"
        case "css", "scss", "less":
            return "css"
        case "html", "htm", "xhtml", "shtml", "vue", "svelte":
            return "html"
        default:
            return nil
        }
    }

    /// The text without colors (new text takes the attributes where the cursor was).
    private func makePlain() {
        let plain: [NSAttributedString.Key: Any] = [.font: textFont, .foregroundColor: NSColor.textColor]
        textView.typingAttributes = plain
        textView.textStorage?.setAttributes(plain, range: NSRange(location: 0, length: textView.textStorage?.length ?? 0))
    }

    @objc private func highlightingChosen(_ sender: NSMenuItem) {
        toggleHighlighting()
    }

    private var textFont: NSFont { .monospacedSystemFont(ofSize: 12, weight: .regular) }

    /// Colors the text shown when it is program code, in the background; the text
    /// stays plain if the highlighting fails or takes too long.
    private func highlight() {
        highlighting?.cancel()
        guard Self.highlights, mode == .text else { return }
        let text = textView.string
        let languages = SyntaxHighlighter.languages(for: url, start: text.prefix(4096))
        guard !languages.isEmpty else { return }
        let token = loadToken
        highlighting = Task {
            guard let ranges = await SyntaxHighlighter.highlight(text, languages: languages),
                  token == loadToken, mode == .text, Self.highlights, let storage = textView.textStorage,
                  storage.length == text.utf16.count else { return }
            // Each scope's attributes once (there are few scopes and many ranges); in
            // portions, so a long text never holds the window up.
            var attributesByScope: [String: [NSAttributedString.Key: Any]?] = [:]
            for start in stride(from: 0, to: ranges.count, by: 50_000) {
                if start > 0 {
                    await Task.yield()
                    guard token == loadToken, mode == .text, Self.highlights,
                          storage.length == text.utf16.count else { return }
                }
                storage.beginEditing()
                for (range, scope) in ranges[start..<min(start + 50_000, ranges.count)] {
                    if attributesByScope[scope] == nil {
                        attributesByScope[scope] = SyntaxTheme.attributes(for: scope, font: textFont)
                    }
                    if let attributes = attributesByScope[scope] ?? nil {
                        storage.addAttributes(attributes, range: range)
                    }
                }
                storage.endEditing()
            }
        }
    }

    @objc private func encodingChosen(_ sender: NSMenuItem) {
        guard let encoding = sender.representedObject as? TextEncoding else { return }
        choose(encoding)
    }

    /// The text's context menu starts with the encodings; a book's, with its contents.
    func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        if mode == .book {
            guard !bookContents.isEmpty else { return menu }
            let contents = NSMenu()
            for (index, entry) in bookContents.enumerated() {
                let item = contents.addItem(withTitle: entry.title, action: #selector(contentsChosen(_:)), keyEquivalent: "")
                item.target = self
                item.tag = index
                item.indentationLevel = entry.level - 1
            }
            let item = NSMenuItem(title: String(localized: "Contents"), action: nil, keyEquivalent: "")
            item.submenu = contents
            menu.insertItem(item, at: 0)
            menu.insertItem(.separator(), at: 1)
            return menu
        }
        let encodings = NSMenu()
        for encoding in TextEncoding.allCases {
            let item = encodings.addItem(withTitle: encoding.title, action: #selector(encodingChosen(_:)),
                                         keyEquivalent: encoding.key ?? "")
            item.keyEquivalentModifierMask = []
            item.target = self
            item.representedObject = encoding
            item.state = encoding == self.encoding ? .on : .off
            if encoding == .automatic {
                encodings.addItem(.separator())
            }
        }
        let item = NSMenuItem(title: String(localized: "Encoding"), action: nil, keyEquivalent: "")
        item.submenu = encodings
        menu.insertItem(item, at: 0)
        let highlighting = NSMenuItem(title: String(localized: "Syntax Highlighting"),
                                      action: #selector(highlightingChosen(_:)), keyEquivalent: "h")
        highlighting.keyEquivalentModifierMask = []
        highlighting.target = self
        highlighting.state = Self.highlights ? .on : .off
        menu.insertItem(highlighting, at: 1)
        var next = 2
        if Self.formatLanguage(for: url) != nil {
            let formatting = NSMenuItem(title: String(localized: "Format"), action: #selector(formattingChosen(_:)),
                                        keyEquivalent: "f")
            formatting.keyEquivalentModifierMask = []
            formatting.target = self
            formatting.state = Self.formats ? .on : .off
            menu.insertItem(formatting, at: next)
            next += 1
        }
        menu.insertItem(.separator(), at: next)
        return menu
    }

    // MARK: - Modes

    /// Keep Quick Look attached so it closes automatically with the window, even in another mode.
    private func display(_ view: NSView) {
        guard view !== displayedView, let container = window?.contentView else { return }
        if let preview, displayedView === preview {
            preview.isHidden = true
            preview.previewItem = nil
        } else {
            displayedView?.removeFromSuperview()
        }
        if view.superview == nil {
            view.frame = container.bounds
            view.autoresizingMask = [.width, .height]
            container.addSubview(view)
        }
        view.isHidden = false
        displayedView = view
    }

    /// `keepingPlace`: the text shown again (in another encoding) stays about where it was.
    private func show(_ mode: Mode, keepingPlace: Bool = false, useFormatting: Bool = true) {
        guard let window else { return }
        highlighting?.cancel()
        loadToken += 1
        self.mode = mode
        isLoadingText = mode == .hex || mode == .text
        pendingSearchForward = nil
        textView.textContainerInset = plainInset
        updateTitle()
        switch mode {
        case .text, .hex:
            // The share of the text above the view, to scroll to after reloading.
            let length = textView.string.utf16.count
            let place = keepingPlace && length > 0
                ? Double(textView.characterIndexForInsertion(at: textView.visibleRect.origin)) / Double(length) : nil
            // Up to 32 MB of text: read and decoded off the main thread.
            textView.string = ""
            setWrapping(mode == .text ? wrapsLines : false)
            display(scrollView)
            let token = loadToken
            let url = self.url
            let encoding = self.encoding
            isFormatted = false
            Task {
                let content = await Self.content(of: url, hex: mode == .hex, encoding: encoding)
                guard token == loadToken else { return }
                var text = content.text
                // Laid out in the helper service (F); as in the file when it cannot be.
                if mode == .text, useFormatting, Self.formats, let language = Self.formatLanguage(for: url),
                   let formatted = await SyntaxHighlighter.format(text, language: language) {
                    guard token == loadToken else { return }
                    text = formatted
                    isFormatted = true
                }
                textView.string = text
                makePlain()
                isLoadingText = false
                if let name = content.encoding {
                    encodingName = name
                }
                updateTitle()
                highlight()
                if let place {
                    // The same place at the top of the view again.
                    let range = NSRange(location: Int(place * Double(textView.string.utf16.count)), length: 0)
                    textView.scrollRangeToVisible(range)
                    if let window = textView.window {
                        let onScreen = textView.firstRect(forCharacterRange: range, actualRange: nil)
                        let rect = textView.convert(window.convertFromScreen(onScreen), from: nil)
                        textView.scroll(NSPoint(x: 0, y: rect.minY))
                    }
                }
                if let forward = pendingSearchForward {
                    pendingSearchForward = nil
                    findAgain(forward: forward)
                }
            }
        case .preview:
            if let format = Self.pageFormat(for: url) {
                showPage(format)
                return
            }
            if preview == nil {
                preview = QLPreviewView(frame: .zero, style: .normal)
            }
            guard let preview else { return }
            display(preview)
            preview.previewItem = url as NSURL
        case .table:
            showTable()
        case .book:
            showBook()
        case .model:
            showModel()
        }
        window.makeFirstResponder(displayedView)
    }

    /// An HTML file or Markdown made into a page, shown locked (see WebPreview);
    /// the text when it cannot be.
    private func showPage(_ format: String) {
        textView.string = ""
        display(scrollView)
        let token = loadToken
        let url = self.url, encoding = self.encoding
        Task {
            var page: String?
            if format == "markdown" {
                let content = await Self.content(of: url, hex: false, encoding: encoding)
                guard token == loadToken else { return }
                let body = await SyntaxHighlighter.markdown(content.text)
                guard token == loadToken else { return }
                guard let body else { return show(.text) }
                page = MarkdownPage.html(body: body, title: url.deletingPathExtension().lastPathComponent)
            }
            guard token == loadToken, mode == .preview else { return }
            let view = await WebPreview.make(showing: url, page: page, encoding: encoding)
            guard token == loadToken, mode == .preview, let window else { return }
            guard let view else { return show(.text) }
            display(view)
            window.makeFirstResponder(view.firstResponderView)
        }
    }

    /// Reads the book in the helper service (the file is a stranger's data) and
    /// shows it to read; the text or hex instead when it cannot be read.
    private func showBook() {
        textView.string = ""
        bookContents = []
        bookTitle = ""
        setWrapping(true)
        display(scrollView)
        let token = loadToken
        let url = self.url
        guard let format = bookFormat else { return show(.text) }
        Task {
            let data = await Self.wholeFile(url, limit: SyntaxHighlighter.bookSizeLimit(for: format))
            let book = await data.asyncMap { await SyntaxHighlighter.book($0, format: format) } ?? nil
            guard token == loadToken, mode == .book else { return }
            guard let book else { return show(Self.looksLikeText(url) ? .text : .hex) }
            // DjVu: its pages as pictures when DjVuLibre draws them.
            if format == "djvu", !djvuShowsText, !book.pages.isEmpty, DjVuPages.program != nil, let window {
                let pages = DjVuPagesView(file: url, pages: book.pages)
                // Weakly: the window holds the view, the view this closure.
                weak let controller = self
                pages.onFailure = {
                    guard let controller, token == controller.loadToken, controller.mode == .book else { return }
                    controller.djvuShowsText = true
                    controller.show(.book)
                }
                display(pages)
                window.makeFirstResponder(pages.firstResponderView)
                bookTitle = String(localized: "\(book.pages.count) pages")
                updateTitle()
                return
            }
            let typeset = await Task.detached { Typeset(book.typeset()) }.value
            guard token == loadToken, mode == .book else { return }
            bookTitle = [book.author, book.title].filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
            bookContents = typeset.contents
            updateTitle()
            fitBook()
            textView.textStorage?.setAttributedString(typeset.text)
            if format == "djvu", DjVuPages.program == nil {
                let hint = String(localized: "To see the pages themselves, install DjVuLibre (brew install djvulibre).")
                textView.textStorage?.insert(NSAttributedString(string: hint + "\n\n", attributes: [
                    .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor,
                ]), at: 0)
            }
            textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
        }
    }

    /// Reads the model in the helper service (the file is a stranger's data) and shows
    /// it in 3D; the text or hex when it cannot be read.
    private func showModel() {
        textView.string = ""
        display(scrollView)
        modelTitle = ""
        let token = loadToken
        let url = self.url
        guard let format = modelFormat else { return show(.text) }
        Task {
            let data = await Self.wholeFile(url, limit: SyntaxHighlighter.meshSizeLimit)
            let model = await data.asyncMap { await SyntaxHighlighter.mesh($0, format: format) } ?? nil
            guard token == loadToken, mode == .model, let window else { return }
            guard let model else { return show(Self.looksLikeText(url) ? .text : .hex) }
            let view = ModelView(model: model)
            display(view)
            window.makeFirstResponder(view.firstResponderView)
            // 12.5 × 40 × 3, or 6E38 for sizes no one would read in digits.
            let dimensions = [model.size.x, model.size.y, model.size.z].map { value in
                value >= 1e7 || (value > 0 && value < 1e-3)
                    ? value.formatted(.number.notation(.scientific).precision(.significantDigits(1...3)))
                    : value.formatted(.number.precision(.significantDigits(1...4)))
            }.joined(separator: " × ")
            modelTitle = dimensions + ", " + String(localized: "triangles: \(model.triangleCount)")
            updateTitle()
        }
    }

    /// A column of about 720 points in the middle of the window.
    private func fitBook() {
        guard mode == .book else { return }
        let margin = max(24, (scrollView.contentSize.width - 720) / 2)
        textView.textContainerInset = NSSize(width: margin, height: 24)
    }

    func windowDidResize(_ notification: Notification) {
        fitBook()
    }

    @objc private func contentsChosen(_ sender: NSMenuItem) {
        guard bookContents.indices.contains(sender.tag) else { return }
        let location = bookContents[sender.tag].location
        // The heading at the top (only the text up to it is laid out).
        let range = NSRange(location: location, length: 0)
        textView.scrollRangeToVisible(range)
        if let window = textView.window {
            let onScreen = textView.firstRect(forCharacterRange: range, actualRange: nil)
            let rect = textView.convert(window.convertFromScreen(onScreen), from: nil)
            textView.scroll(NSPoint(x: 0, y: max(rect.minY - 24, 0)))
        }
    }

    /// Reads the table in the helper service (the file is a stranger's data) and
    /// shows it; the text instead when the file is too big or holds no table.
    private func showTable() {
        textView.string = ""
        display(scrollView)
        let token = loadToken
        let url = self.url
        let encoding = self.encoding
        guard let format = tableFormat else { return show(.text) }
        Task {
            let loaded = await Self.tableText(of: url, encoding: encoding)
            guard token == loadToken else { return }
            guard let loaded else { return show(.text) }
            encodingName = loaded.encoding
            updateTitle()
            let table = await SyntaxHighlighter.tables(loaded.text, format: format)
            guard token == loadToken, mode == .table, let window else { return }
            guard let table else { return show(.text) }
            let grid = TableGridView(table: table)
            display(grid)
            window.makeFirstResponder(grid.firstResponderView)
        }
    }

    private func setWrapping(_ wraps: Bool) {
        scrollView.hasHorizontalScroller = !wraps
        textView.isHorizontallyResizable = !wraps
        textView.textContainer?.widthTracksTextView = wraps
        let width = wraps ? scrollView.contentSize.width : CGFloat.greatestFiniteMagnitude
        textView.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        textView.autoresizingMask = wraps ? [.width] : []
    }

    static func defaultMode(for url: URL) -> Mode {
        if bookFormat(for: url) != nil { return .book }
        if modelFormat(for: url) != nil { return .model }
        let type = UTType(filenameExtension: url.pathExtension.lowercased())
        if let type, [.image, .pdf, .rtf, .rtfd, .font].contains(where: type.conforms(to:)) {
            return .preview
        }
        let text = looksLikeText(url)
        // Video and sound by the contents too: TypeScript shares .ts with MPEG transport
        // streams (and .mts, .cts with camera video).
        if let type, !text, type.conforms(to: .audiovisualContent) {
            return .preview
        }
        if let type, !text, [.presentation, .spreadsheet].contains(where: type.conforms(to:))
            || officePrefixes.contains(where: type.identifier.hasPrefix) {
            return .preview
        }
        if text, tableFormat(for: url) != nil {
            return .table
        }
        if text, pageFormat(for: url) != nil {
            return .preview
        }
        return text ? .text : .hex
    }

    /// HTML and Markdown files are shown as pages (7, and at first): "html" or "markdown".
    static func pageFormat(for url: URL) -> String? {
        switch url.pathExtension.lowercased() {
        case "html", "htm", "xhtml", "shtml": "html"
        case "md", "markdown", "mdown", "mkd", "mkdn", "mdwn", "mdtext": "markdown"
        default: nil
        }
    }

    /// Excel 2003 XML by its start: the mso-application instruction before the root
    /// element, or a root Workbook in the spreadsheet namespace (not a mention of it
    /// somewhere in the text).
    private static func isSpreadsheetML(_ start: String) -> Bool {
        var rest = Substring(start)
        while let open = rest.firstIndex(of: "<") {
            let tag = rest[open...].prefix { $0 != ">" }
            if tag.hasPrefix("<?") {
                if tag.contains("progid=\"excel.sheet\"") { return true }
            } else if !tag.hasPrefix("<!") {
                let name = tag.dropFirst().prefix { !$0.isWhitespace && $0 != "/" }
                return (name == "workbook" || name.hasSuffix(":workbook"))
                    && tag.contains("urn:schemas-microsoft-com:office:spreadsheet")
            }
            rest = rest[tag.endIndex...]
        }
        return false
    }

    /// The 3D model format of `url` by its name, if it is one.
    static func modelFormat(for url: URL) -> String? {
        url.pathExtension.lowercased() == "stl" ? "stl" : nil
    }

    /// The book format of `url` by its name, if it is one.
    static func bookFormat(for url: URL) -> String? {
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".fb2.zip") { return "fb2.zip" }
        switch url.pathExtension.lowercased() {
        case "fb2": return "fb2"
        case "epub": return "epub"
        case "mobi", "azw", "azw3", "prc": return "mobi"
        case "djvu", "djv": return "djvu"
        case "pdb":
            // Palm databases share the name with Visual Studio's debug files: by the header.
            let type = String(decoding: head(of: url, limit: 68).data.dropFirst(60), as: UTF8.self)
            return type == "BOOKMOBI" || type == "TEXtREAd" ? "mobi" : nil
        default: return nil
        }
    }

    /// The table format of `url`, if it has one: CSV and TSV by the extension, Excel
    /// 2003 XML by its text whatever the name, an HTML page named as an Excel file
    /// (what many programs export).
    static func tableFormat(for url: URL) -> String? {
        let head = head(of: url, limit: 8192).data
        guard TextDecoding.looksLikeText(head) else { return nil }
        let ext = url.pathExtension.lowercased()
        if ext == "csv" { return "csv" }
        if ext == "tsv" || ext == "tab" { return "tsv" }
        let start = TextDecoding.string(from: head).lowercased()
        if isSpreadsheetML(start) { return "spreadsheetml" }
        if ["xls", "xlsx", "xlsm", "xlsb", "ods"].contains(ext),
           ["<table", "<html", "<!doctype html"].contains(where: start.contains) {
            return "html"
        }
        return nil
    }

    /// Office documents (Word, Excel, PowerPoint in all their variants, Pages, Numbers,
    /// Keynote, OpenDocument) are shown as Quick Look shows them: as text or hex only
    /// their insides would be seen. They are zip or OLE files; text files that share
    /// their extensions (.key PEM keys, .template, hunspell .dic) stay text.
    private static let officePrefixes = [
        "com.microsoft.word.", "com.microsoft.excel.", "com.microsoft.powerpoint.",
        "org.openxmlformats.", "com.apple.iwork.", "org.oasis-open.opendocument.",
    ]

    // MARK: - Content

    /// The text or hex dump, and for text the name of the encoding used.
    @concurrent
    private nonisolated static func content(of url: URL, hex: Bool, encoding: TextEncoding) async
        -> (text: String, encoding: String?) {
        hex ? (hexDump(of: url), nil) : text(of: url, encoding: encoding)
    }

    private nonisolated static func head(of url: URL, limit: Int) -> (data: Data, size: Int) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return (Data(), 0) }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()).map(Int.init) ?? 0
        try? handle.seek(toOffset: 0)
        return ((try? handle.read(upToCount: limit)) ?? Data(), size)
    }

    /// The whole file, if it is no larger than `limit`.
    @concurrent
    private nonisolated static func wholeFile(_ url: URL, limit: Int) async -> Data? {
        let (data, size) = head(of: url, limit: limit)
        return size <= data.count ? data : nil
    }

    /// The whole file as text for the table view (none past the text limit).
    @concurrent
    private nonisolated static func tableText(of url: URL, encoding: TextEncoding) async
        -> (text: String, encoding: String)? {
        let (data, size) = head(of: url, limit: textLimit)
        guard size <= data.count else { return nil }
        let (text, name) = TextDecoding.decode(data, as: encoding)
        return (text, name)
    }

    private static func looksLikeText(_ url: URL) -> Bool {
        TextDecoding.looksLikeText(head(of: url, limit: 8192).data)
    }

    private nonisolated static func text(of url: URL, encoding: TextEncoding) -> (text: String, encoding: String) {
        let (data, size) = head(of: url, limit: textLimit)
        var (result, name) = TextDecoding.decode(data, as: encoding, truncated: size > data.count)
        if size > data.count {
            result += "\n\n" + truncationNote(shown: data.count, of: size)
        }
        return (result, name)
    }

    private nonisolated static func truncationNote(shown: Int, of size: Int) -> String {
        let shownText = shown.formatted()
        let sizeText = size.formatted()
        return String(localized: "[… showing the first \(shownText) of \(sizeText) bytes]")
    }

    private nonisolated static func hexDump(of url: URL) -> String {
        let (data, size) = head(of: url, limit: hexLimit)
        var lines: [String] = []
        lines.reserveCapacity(data.count / 16 + 2)
        let bytes = [UInt8](data)
        for offset in stride(from: 0, to: bytes.count, by: 16) {
            let row = bytes[offset..<min(offset + 16, bytes.count)]
            let hex = row.map { String(format: "%02X", $0) }.joined(separator: " ")
            let padded = hex.padding(toLength: 16 * 3 - 1, withPad: " ", startingAt: 0)
            let ascii = String(row.map { (0x20..<0x7F).contains($0) ? Character(UnicodeScalar($0)) : "." })
            lines.append(String(format: "%08X", offset) + "  " + padded + "  " + ascii)
        }
        if size > data.count {
            lines.append("\n" + truncationNote(shown: data.count, of: size))
        }
        return lines.joined(separator: "\n")
    }
}

/// Lets the Lister handle its single-key commands before the text view sees them.
private final class ListerWindow: NSWindow {
    var keyHandler: ((NSEvent) -> Bool)?

    /// The app's Close Tab shortcut (⌘W by default) closes the frontmost Lister.
    @objc(cm_CloseCurrentTab:)
    func closeCurrentTab(_ sender: Any?) {
        performClose(sender)
    }

    /// Handle the viewer's Command shortcuts before AppKit offers them to text views or the main menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.contains(.command), attachedSheet == nil else {
            return super.performKeyEquivalent(with: event)
        }
        if keyHandler?(event) == true { return true }
        return super.performKeyEquivalent(with: event.latinized ?? event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, keyHandler?(event) == true { return }
        super.sendEvent(event)
    }
}
