import Cocoa

/// Lightweight popover for browsing, searching, creating, and deleting Gauss notes (`⌘L`).
final class NotesListPopoverController: NSViewController {

    var onSelectNote: ((NoteItem) -> Void)?
    var onCreateNote: (() -> Void)?
    var onDeleteNote: ((NoteItem) -> Void)?
    var onClose: (() -> Void)?

    private let documentController: DocumentController
    private var filteredNotes: [NoteItem] = []

    private let searchField = NSSearchField()
    private let newNoteButton = NSButton()
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    init(documentController: DocumentController) {
        self.documentController = documentController
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 310, height: 360))
        self.view = root

        // Top search bar + new note button
        searchField.placeholderString = "Search notes…"
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.sendsSearchStringImmediately = true
        searchField.setAccessibilityIdentifier("notesSearchField")

        if let img = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "New Note") {
            newNoteButton.image = img
        } else {
            newNoteButton.title = "+"
        }
        newNoteButton.bezelStyle = .texturedRounded
        newNoteButton.isBordered = false
        newNoteButton.target = self
        newNoteButton.action = #selector(createNoteClicked)
        newNoteButton.toolTip = "New Note (⌘N)"
        newNoteButton.translatesAutoresizingMaskIntoConstraints = false

        let topBar = NSStackView(views: [searchField, newNoteButton])
        topBar.orientation = .horizontal
        topBar.spacing = 6
        topBar.alignment = .centerY
        topBar.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        // Notes table view
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("NoteColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 52
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.delegate = self
        tableView.dataSource = self
        tableView.target = self
        tableView.action = #selector(rowClicked)
        tableView.doubleAction = #selector(rowClicked)
        tableView.setAccessibilityIdentifier("notesTableView")

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(topBar)
        root.addSubview(separator)
        root.addSubview(scrollView)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            newNoteButton.widthAnchor.constraint(equalToConstant: 24),
            newNoteButton.heightAnchor.constraint(equalToConstant: 24),

            separator.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 4),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 4),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -6),
        ])
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        searchField.stringValue = ""
        reloadNotes()
        view.window?.makeFirstResponder(searchField)
    }

    func reloadNotes() {
        let query = searchField.stringValue
        filteredNotes = documentController.searchNotes(query: query)
        tableView.reloadData()

        if let activeIdx = filteredNotes.firstIndex(where: { $0.id == documentController.activeNoteID }) {
            tableView.selectRowIndexes(IndexSet(integer: activeIdx), byExtendingSelection: false)
            tableView.scrollRowToVisible(activeIdx)
        } else if !filteredNotes.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
    }

    // MARK: - Actions

    @objc private func createNoteClicked() {
        onCreateNote?()
        onClose?()
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
        openNote(at: row)
    }

    @objc private func deleteButtonClicked(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0, row < filteredNotes.count else { return }
        let note = filteredNotes[row]
        onDeleteNote?(note)
        reloadNotes()
    }

    private func openNote(at row: Int) {
        guard row >= 0, row < filteredNotes.count else { return }
        let note = filteredNotes[row]
        onSelectNote?(note)
        onClose?()
    }

    private func moveSelection(by delta: Int) {
        guard !filteredNotes.isEmpty else { return }
        let current = tableView.selectedRow
        let next: Int
        if current < 0 {
            next = delta >= 0 ? 0 : filteredNotes.count - 1
        } else {
            next = max(0, min(filteredNotes.count - 1, current + delta))
        }
        tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        tableView.scrollRowToVisible(next)
    }
}

// MARK: - NSSearchFieldDelegate

extension NotesListPopoverController: NSSearchFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        reloadNotes()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            moveSelection(by: 1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            moveSelection(by: -1)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            openNote(at: tableView.selectedRow)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onClose?()
            return true
        }
        return false
    }
}

// MARK: - NSTableViewDataSource & NSTableViewDelegate

extension NotesListPopoverController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredNotes.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < filteredNotes.count else { return nil }
        let note = filteredNotes[row]
        let isActive = note.id == documentController.activeNoteID

        let cellID = NSUserInterfaceItemIdentifier("NoteCell")
        let cell = (tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView) ?? {
            let v = NSTableCellView()
            v.identifier = cellID
            return v
        }()

        cell.subviews.forEach { $0.removeFromSuperview() }

        let titleField = NSTextField(labelWithString: isActive ? "● \(note.title)" : note.title)
        titleField.font = NSFont.systemFont(ofSize: 13, weight: isActive ? .semibold : .medium)
        titleField.textColor = Theme.textPrimary
        titleField.lineBreakMode = .byTruncatingTail
        titleField.translatesAutoresizingMaskIntoConstraints = false

        let relativeDate = Self.relativeDateFormatter.localizedString(for: note.updatedAt, relativeTo: Date())
        let subtitleText = note.preview.isEmpty ? relativeDate : "\(relativeDate) · \(note.preview)"
        let subtitleField = NSTextField(labelWithString: subtitleText)
        subtitleField.font = NSFont.systemFont(ofSize: 11)
        subtitleField.textColor = Theme.textSecondary
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.translatesAutoresizingMaskIntoConstraints = false

        let deleteButton = NSButton()
        if let trashImg = NSImage(systemSymbolName: "trash", accessibilityDescription: "Delete Note") {
            deleteButton.image = trashImg
        } else {
            deleteButton.title = "×"
        }
        deleteButton.isBordered = false
        deleteButton.contentTintColor = .secondaryLabelColor
        deleteButton.target = self
        deleteButton.action = #selector(deleteButtonClicked(_:))
        deleteButton.tag = row
        deleteButton.toolTip = "Delete Note"
        deleteButton.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(titleField)
        cell.addSubview(subtitleField)
        cell.addSubview(deleteButton)

        NSLayoutConstraint.activate([
            titleField.topAnchor.constraint(equalTo: cell.topAnchor, constant: 7),
            titleField.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
            titleField.trailingAnchor.constraint(equalTo: deleteButton.leadingAnchor, constant: -6),

            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 2),
            subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitleField.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),

            deleteButton.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            deleteButton.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
            deleteButton.widthAnchor.constraint(equalToConstant: 20),
            deleteButton.heightAnchor.constraint(equalToConstant: 20),
        ])

        return cell
    }
}
