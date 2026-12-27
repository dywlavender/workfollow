import AppKit
import Combine
import SwiftUI

/// AppKit owns the directory rows, disclosure buttons, selection and dragging.
/// The workspace still owns which note is open and which folders are expanded.
struct NativeNotesOutline: NSViewRepresentable {
    @ObservedObject var notes: NotesWorkspaceModel
    var isVisible = true
    var options = NoteDirectoryOptions()
    let selectedNoteID: UUID?
    var selectedNoteIDs: Set<UUID> = []
    let floatingNoteIDs: Set<UUID>
    let onOpenNote: (UUID) -> Void
    var onSelectionChange: (Set<UUID>) -> Void = { _ in }
    var onTrashSelected: (Set<UUID>) -> Void = { _ in }
    var onFocusEditor: () -> Void = {}
    let onNewSubfolder: (String, String) -> Void
    var onVisitFolder: (String) -> Void = { _ in }
    let onContextMenu: (ItemID, CGPoint) -> Void

    enum ItemID: Hashable {
        case folder(String)
        case section(String)
        case note(UUID)

        var folderID: String? {
            if case .folder(let id) = self { return id }
            return nil
        }

        var sectionID: String? {
            if case .section(let id) = self { return id }
            return nil
        }

        var realFolderID: String? { folderID == NoteFolderTree.unfiledNodeID ? nil : folderID }

        var noteID: UUID? {
            if case .note(let id) = self { return id }
            return nil
        }

        var accessibilityID: String {
            switch self {
            case .folder(NoteFolderTree.unfiledNodeID): return "note.folder.unfiled"
            case .folder(let id): return "note.folder.\(id)"
            case .section(let id): return "note.section.\(id)"
            case .note(let id): return "note.row.\(id.uuidString)"
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(notes: notes) }

    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(from: self)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    private struct Row: Equatable {
        struct Card: Equatable {
            let preview: String
            let updatedAt: Date
            let starred: Bool
            let tagColors: [String]
        }
        let title: String
        let icon: String?
        var nameColorHex: String?
        var noteCount: Int?
        var isFloating = false
        var card: Card?
    }

    private final class Item: NSObject {
        let id: ItemID
        var row: Row

        init(id: ItemID, row: Row) {
            self.id = id
            self.row = row
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        private static let folderDragType = NSPasteboard.PasteboardType("com.workfollow.native.note-folder")
        private static let cellID = NSUserInterfaceItemIdentifier("notes-directory-cell")

        let scroll = NSScrollView()
        let outline = OutlineView()
        private var contextRegistration: UUID?
        private weak var notes: NotesWorkspaceModel?
        private var rowSubscription: AnyCancellable?
        private var pendingRows: [UUID: NotesWorkspaceModel.DirectoryNote] = [:]
        private var revision: Int?
        private var revealToken: UUID?
        private var floatingNoteIDs: Set<UUID> = []
        private var options = NoteDirectoryOptions()
        private var expandedFolderIDs: Set<String> = []
        private var collapsedSectionIDs: Set<String> = []
        private var selectedNoteID: UUID?
        private var selectedNoteIDs: Set<UUID> = []
        private var items: [ItemID: Item] = [:]
        private var children: [ItemID?: [ItemID]] = [:]
        private var isUpdating = false
        private var collapsingItem: Item?
        private var onOpenNote: (UUID) -> Void = { _ in }
        private var onSelectionChange: (Set<UUID>) -> Void = { _ in }
        private var onTrashSelected: (Set<UUID>) -> Void = { _ in }
        private var onFocusEditor: () -> Void = {}
        private var onNewSubfolder: (String, String) -> Void = { _, _ in }
        private var onVisitFolder: (String) -> Void = { _ in }
        private var onContextMenu: (ItemID, CGPoint) -> Void = { _, _ in }

        init(notes: NotesWorkspaceModel) {
            self.notes = notes
            super.init()

            scroll.borderType = .noBorder
            scroll.drawsBackground = false
            scroll.contentView.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.scrollerStyle = .overlay
            scroll.autohidesScrollers = true
            scroll.automaticallyAdjustsContentInsets = false

            outline.style = .sourceList
            outline.headerView = nil
            outline.backgroundColor = .clear
            outline.autoresizingMask = [.width]
            outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
            outline.autoresizesOutlineColumn = false
            outline.rowSizeStyle = .custom
            outline.rowHeight = 24
            outline.intercellSpacing = NSSize(width: 0, height: 1)
            outline.indentationPerLevel = 15
            outline.allowsMultipleSelection = true
            outline.setAccessibilityLabel("笔记目录")
            outline.onCancelMultiSelection = { [weak self] in
                guard let self, self.outline.selectedRowIndexes.count > 1 else { return false }
                self.selectedNoteIDs = []
                self.onSelectionChange([])
                self.isUpdating = true
                self.synchronizeSelection(reveal: false)
                self.isUpdating = false
                return true
            }
            outline.onDeleteSelected = { [weak self] in
                guard let self else { return false }
                let ids = Set(self.outline.selectedRowIndexes.compactMap { (self.outline.item(atRow: $0) as? Item)?.id.noteID })
                guard !ids.isEmpty else { return false }
                self.onTrashSelected(ids)
                return true
            }
            outline.onFocusSelected = { [weak self] in
                guard let self, self.outline.selectedRowIndexes.count == 1,
                      let row = self.outline.selectedRowIndexes.first,
                      (self.outline.item(atRow: row) as? Item)?.id.noteID != nil else { return false }
                self.onFocusEditor()
                return true
            }

            let column = NSTableColumn(identifier: .init("note-name"))
            column.minWidth = 1
            column.width = WFMetrics.notesTreePreferred
            column.resizingMask = .autoresizingMask
            outline.addTableColumn(column)
            outline.outlineTableColumn = column
            outline.dataSource = self
            outline.delegate = self
            outline.target = self
            outline.action = #selector(rowClicked)
            outline.registerForDraggedTypes([Self.folderDragType, .string])
            outline.setDraggingSourceOperationMask(.move, forLocal: true)
            outline.setDraggingSourceOperationMask([], forLocal: false)
            scroll.documentView = outline

            contextRegistration = PopupInteractionRegistry.shared.registerContext(
                view: outline, contains: { [weak outline] point in
                    (outline?.row(at: point) ?? -1) >= 0
                }, show: { [weak self] point in self?.openContextMenu(at: point) })
        }

        func detach() {
            if let contextRegistration {
                PopupInteractionRegistry.shared.unregisterContext(contextRegistration)
            }
            outline.delegate = nil
            outline.dataSource = nil
        }

        func update(from view: NativeNotesOutline) {
            scroll.isHidden = !view.isVisible
            guard view.isVisible else { return }
            let notes = view.notes
            let densityChanged = options.density != view.options.density
            let renamedInTitleOrder = view.options.order == .title && pendingRows.values.contains { note in
                items[.note(note.id)]?.row.title != (note.title.isEmpty ? "未命名笔记" : note.title)
            }
            let needsRows = self.notes !== notes || revision != notes.directoryRevision ||
                floatingNoteIDs != view.floatingNoteIDs || options != view.options || renamedInTitleOrder
            let token = notes.searchRevealRequest?.token ?? notes.revealRequest
            let revealSelection = selectedNoteID != view.selectedNoteID || (token != nil && revealToken != token)
            let expansionChanged = expandedFolderIDs != notes.expandedFolderIDs
            if self.notes !== notes || rowSubscription == nil {
                rowSubscription = notes.directoryRowChanges.sink { [weak self] rows in
                    for row in rows { self?.pendingRows[row.id] = row }
                }
            }
            self.notes = notes
            revision = notes.directoryRevision
            revealToken = token
            floatingNoteIDs = view.floatingNoteIDs
            options = view.options
            expandedFolderIDs = notes.expandedFolderIDs
            selectedNoteID = view.selectedNoteID
            selectedNoteIDs = view.selectedNoteIDs
            onOpenNote = view.onOpenNote
            onSelectionChange = view.onSelectionChange
            onTrashSelected = view.onTrashSelected
            onFocusEditor = view.onFocusEditor
            onNewSubfolder = view.onNewSubfolder
            onVisitFolder = view.onVisitFolder
            onContextMenu = view.onContextMenu

            isUpdating = true
            defer { isUpdating = false }
            let structureChanged: Bool
            if needsRows { structureChanged = rebuildRows(from: notes) }
            else {
                reloadChangedRows()
                structureChanged = false
            }
            pendingRows.removeAll(keepingCapacity: true)
            if structureChanged || expansionChanged { restoreExpansion() }
            if densityChanged, !structureChanged {
                outline.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<outline.numberOfRows))
            }
            synchronizeSelection(reveal: revealSelection)
        }

        /// Reconcile only on directory changes, using metadata without document bodies.
        private func rebuildRows(from notes: NotesWorkspaceModel) -> Bool {
            let rows = notes.orderedDirectoryRows(options)
            let notesByFolder = options.isFiltered ? [:] : Dictionary(grouping: rows, by: \.folder)
            var subtreeCounts: [String: Int] = [:]
            if !options.isFiltered {
                var childrenByParent: [String: [NoteFolderNode]] = [:]
                for folder in notes.folderNodes {
                    if let parent = folder.parentID { childrenByParent[parent, default: []].append(folder) }
                }
                func totalCount(for folder: NoteFolderNode) -> Int {
                    if let cached = subtreeCounts[folder.id] { return cached }
                    let direct = notesByFolder[folder.name, default: []].count
                    let nested = childrenByParent[folder.id, default: []].reduce(0) { $0 + totalCount(for: $1) }
                    let total = direct + nested
                    subtreeCounts[folder.id] = total
                    return total
                }
                for folder in notes.folderNodes { _ = totalCount(for: folder) }
            }
            var nextItems: [ItemID: Item] = [:]
            var nextChildren: [ItemID?: [ItemID]] = [:]
            var changed: [Item] = []

            func append(_ id: ItemID, _ row: Row, to parent: ItemID?) {
                let item = items[id] ?? Item(id: id, row: row)
                if item.row != row {
                    item.row = row
                    changed.append(item)
                }
                nextItems[id] = item
                nextChildren[parent, default: []].append(id)
            }

            func appendFolder(id: String, name: String, parent: String?, icon: String?, color: String?, count: Int) {
                let folder = ItemID.folder(id)
                let entries = notesByFolder[name, default: []]
                append(folder, Row(title: name, icon: icon, nameColorHex: color, noteCount: count),
                       to: parent.map(ItemID.folder))
                for note in entries {
                    append(.note(note.id), row(for: note), to: folder)
                }
            }

            if options.filter == .recent {
                let calendar = notes.calendar
                let todayStart = calendar.startOfDay(for: notes.currentClock)
                let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
                var buckets: [(id: String, title: String, notes: [NotesWorkspaceModel.DirectoryNote])] = [
                    ("today", "今天", []),
                    ("yesterday", "昨天", []),
                    ("week", "近 7 天", [])
                ]
                for note in rows {
                    if note.updatedAt >= todayStart { buckets[0].notes.append(note) }
                    else if note.updatedAt >= yesterdayStart { buckets[1].notes.append(note) }
                    else { buckets[2].notes.append(note) }
                }
                for bucket in buckets where !bucket.notes.isEmpty {
                    let section = ItemID.section(bucket.id)
                    append(section, Row(title: bucket.title, icon: nil, noteCount: bucket.notes.count), to: nil)
                    for note in bucket.notes {
                        append(.note(note.id), row(for: note), to: section)
                    }
                }
            } else if options.isFiltered {
                for note in rows { append(.note(note.id), row(for: note), to: nil) }
            } else {
                appendFolder(id: NoteFolderTree.unfiledNodeID, name: NoteFolderTree.unfiledName,
                             parent: nil, icon: nil, color: nil,
                             count: notesByFolder[NoteFolderTree.unfiledName, default: []].count)
                for folder in notes.folderNodes {
                    appendFolder(id: folder.id, name: folder.name, parent: folder.parentID,
                                 icon: folder.icon, color: folder.nameColorHex,
                                 count: subtreeCounts[folder.id] ?? notesByFolder[folder.name, default: []].count)
                }
            }

            items = nextItems
            if children != nextChildren {
                children = nextChildren
                outline.reloadData()
                return true
            }
            reloadRows(changed)
            return false
        }

        private func row(for note: NotesWorkspaceModel.DirectoryNote) -> Row {
            let card = options.density == .cards ? Row.Card(preview: notes?.directoryPreview(for: note.id) ?? "",
                updatedAt: note.updatedAt, starred: note.favorite,
                tagColors: note.tags.prefix(2).map { notes?.tagChip($0)["color"] ?? "" }) : nil
            return Row(title: note.title.isEmpty ? "未命名笔记" : note.title, icon: note.icon,
                       isFloating: floatingNoteIDs.contains(note.id), card: card)
        }

        private func reloadChangedRows() {
            let changed = pendingRows.values.compactMap { note -> Item? in
                guard let item = items[.note(note.id)] else { return nil }
                let updated = row(for: note)
                guard item.row != updated else { return nil }
                item.row = updated
                return item
            }
            reloadRows(changed)
        }

        private func reloadRows(_ changed: [Item]) {
            let rowIndexes = IndexSet(changed.compactMap { item in
                let row = outline.row(forItem: item)
                return row >= 0 ? row : nil
            })
            if !rowIndexes.isEmpty {
                outline.reloadData(forRowIndexes: rowIndexes, columnIndexes: IndexSet(integer: 0))
            }
        }

        private func restoreExpansion() {
            var row = 0
            while row < outline.numberOfRows {
                if let item = outline.item(atRow: row) as? Item {
                    if let id = item.id.folderID {
                        let expanded = expandedFolderIDs.contains(id)
                        if expanded != outline.isItemExpanded(item) {
                            if expanded { outline.expandItem(item) }
                            else { outline.collapseItem(item) }
                        }
                    } else if let id = item.id.sectionID {
                        let expanded = !collapsedSectionIDs.contains(id)
                        if expanded != outline.isItemExpanded(item) {
                            if expanded { outline.expandItem(item) }
                            else { outline.collapseItem(item) }
                        }
                    }
                }
                row += 1
            }
        }

        private func synchronizeSelection(reveal: Bool) {
            if selectedNoteIDs.count > 1 {
                let indexes = IndexSet(selectedNoteIDs.compactMap { id -> Int? in
                    guard let item = items[.note(id)] else { return nil }
                    let row = outline.row(forItem: item)
                    return row >= 0 ? row : nil
                })
                if indexes != outline.selectedRowIndexes {
                    if indexes.isEmpty { outline.deselectAll(nil) }
                    else { outline.selectRowIndexes(indexes, byExtendingSelection: false) }
                }
                return
            }
            let row = selectedNoteID.flatMap { items[.note($0)] }.map { outline.row(forItem: $0) } ?? -1
            let target = row >= 0 ? IndexSet(integer: row) : IndexSet()
            if target != outline.selectedRowIndexes {
                if target.isEmpty { outline.deselectAll(nil) }
                else { outline.selectRowIndexes(target, byExtendingSelection: false) }
            }
            if reveal, row >= 0 { outline.scrollRowToVisible(row) }
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            children[(item as? Item)?.id]?.count ?? 0
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            let id = children[(item as? Item)?.id]![index]
            return items[id]!
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let item = item as? Item else { return false }
            return item.id.folderID != nil || item.id.sectionID != nil
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item value: Any) -> NSView? {
            guard let item = value as? Item else { return nil }
            let cell = outlineView.makeView(withIdentifier: Self.cellID, owner: self) as? DirectoryCell
                ?? DirectoryCell(identifier: Self.cellID)
            cell.configure(item)
            cell.onAdd = item.id.realFolderID.map { id in
                let title = item.row.title
                return { [weak self] in self?.onNewSubfolder(id, title) }
            }
            return cell
        }

        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            guard let item = item as? Item else { return 24 }
            if item.id.sectionID != nil { return 22 }
            return item.row.card == nil ? 24 : 58
        }

        func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
            (item as? Item)?.id.noteID != nil
        }

        @objc private func rowClicked() {
            guard outline.clickedRow >= 0,
                  let item = outline.item(atRow: outline.clickedRow) as? Item else { return }
            if let id = item.id.noteID {
                if outline.selectedRowIndexes.count <= 1 {
                    onOpenNote(id)
                }
            } else if let folderID = item.id.folderID {
                onVisitFolder(folderID)
                if outline.isItemExpanded(item) { outline.collapseItem(item) }
                else { outline.expandItem(item) }
            } else if item.id.sectionID != nil {
                if outline.isItemExpanded(item) { outline.collapseItem(item) }
                else { outline.expandItem(item) }
            }
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, collapsingItem == nil else { return }
            let ids = Set(outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? Item)?.id.noteID })
            selectedNoteIDs = ids.count > 1 ? ids : []
            onSelectionChange(selectedNoteIDs)
            if ids.count == 1, let id = ids.first {
                onOpenNote(id)
            }
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            updateExpansion(notification, expanded: true)
        }

        func outlineViewItemWillCollapse(_ notification: Notification) {
            guard !isUpdating, collapsingItem == nil else { return }
            collapsingItem = notification.userInfo?["NSObject"] as? Item
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            // AppKit also reports collapses for expanded children while hiding
            // a parent. Only the outer collapse changes the saved preference.
            guard let item = notification.userInfo?["NSObject"] as? Item, item === collapsingItem else { return }
            updateExpansion(notification, expanded: false)
            collapsingItem = nil
        }

        private func updateExpansion(_ notification: Notification, expanded: Bool) {
            guard !isUpdating, let item = notification.userInfo?["NSObject"] as? Item else { return }
            if let sectionID = item.id.sectionID {
                if expanded { collapsedSectionIDs.remove(sectionID) }
                else { collapsedSectionIDs.insert(sectionID) }
                return
            }
            guard let id = item.id.folderID else { return }
            notes?.setFolderExpanded(id, expanded)
            // Disclosure clicks may bypass the table's action. Ignore auto
            // expansion of descendants and folders hovered during dragging.
            let row = outline.row(forItem: item)
            if row >= 0, let event = NSApp.currentEvent, event.window === outline.window,
               event.type == .leftMouseDown || event.type == .leftMouseUp,
               outline.row(at: outline.convert(event.locationInWindow, from: nil)) == row {
                onVisitFolder(id)
            }
        }

        private func openContextMenu(at point: CGPoint) {
            let row = outline.row(at: point)
            guard row >= 0, let item = outline.item(atRow: row) as? Item, item.id.sectionID == nil else { return }
            let local = outline.convert(point, to: scroll)
            let y = scroll.isFlipped ? local.y - scroll.bounds.minY : scroll.bounds.maxY - local.y
            onContextMenu(item.id, CGPoint(x: local.x - scroll.bounds.minX, y: y))
        }

        // MARK: Drag and drop

        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
            guard let id = (item as? Item)?.id else { return nil }
            let writer = NSPasteboardItem()
            if let folder = id.realFolderID {
                writer.setString(folder, forType: Self.folderDragType)
            } else if let note = id.noteID {
                writer.setString(NoteDragPayload.encode(note), forType: .string)
            } else {
                return nil
            }
            return writer
        }

        private enum Drop {
            case folder(String, NoteFolderPlacement)
            case notes(ids: [UUID], folder: String)
        }

        private func drop(from info: NSDraggingInfo, onto item: Item?, index: Int) -> Drop? {
            let pasteboard = info.draggingPasteboard
            if let id = pasteboard.string(forType: Self.folderDragType) {
                guard id != NoteFolderTree.unfiledNodeID, let source = items[.folder(id)],
                      item == nil || item?.id.realFolderID != nil else { return nil }
                var ancestor = item
                while let current = ancestor {
                    guard current !== source else { return nil }
                    ancestor = outline.parent(forItem: current) as? Item
                }
                let siblings = children[item?.id] ?? []
                return .folder(id, Self.folderPlacement(moving: id, into: item?.id.realFolderID,
                                                        at: index, children: siblings))
            }
            guard index == NSOutlineViewDropOnItemIndex, let item, item.id.folderID != nil else { return nil }
            let noteIDs = (pasteboard.pasteboardItems ?? []).compactMap { NoteDragPayload.decode($0.string(forType: .string)) }
                .filter { items[.note($0)] != nil }
            guard !noteIDs.isEmpty else { return nil }
            return .notes(ids: noteIDs, folder: item.row.title)
        }

        /// AppKit indexes all children, including notes and the pinned unfiled folder.
        /// Translate the insertion point to a real sibling that the workspace can move around.
        private static func folderPlacement(moving id: String, into parent: String?, at index: Int,
                                            children: [ItemID]) -> NoteFolderPlacement {
            let append = parent.map(NoteFolderPlacement.inside) ?? .root
            guard index >= 0 else { return append }
            if let next = children.dropFirst(index).lazy.compactMap(\.realFolderID).first(where: { $0 != id }) {
                return .before(next)
            }
            if let prior = children.prefix(index).reversed().lazy.compactMap(\.realFolderID)
                .first(where: { $0 != id }) {
                return .after(prior)
            }
            return append
        }

        func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo,
                         proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
            guard drop(from: info, onto: item as? Item, index: index) != nil else { return [] }
            if item == nil, index <= 0 {
                // Root drops are below the fixed “未归档” row.
                let position = index == NSOutlineViewDropOnItemIndex ? children[nil, default: []].count : 1
                outlineView.setDropItem(nil, dropChildIndex: position)
            }
            return .move
        }

        func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo,
                         item: Any?, childIndex index: Int) -> Bool {
            guard let notes, let drop = drop(from: info, onto: item as? Item, index: index) else { return false }
            switch drop {
            case .folder(let id, let placement): return notes.moveFolder(id: id, to: placement)
            case .notes(let ids, let folder):
                let moved = NoteFolderDrop.move(ids: ids, to: folder, notes: notes)
                if moved { notes.expandAncestors(ofFolderNamed: folder) }
                return moved
            }
        }
    }

    final class OutlineView: NSOutlineView {
        var onCancelMultiSelection: (() -> Bool)?
        var onDeleteSelected: (() -> Bool)?
        var onFocusSelected: (() -> Bool)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func cancelOperation(_ sender: Any?) {
            if onCancelMultiSelection?() == true { return }
            super.cancelOperation(sender)
        }
        override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if modifiers == .command, event.keyCode == 51 || event.keyCode == 117 {
                if onDeleteSelected?() == true { return }
            }
            if modifiers.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
                if onFocusSelected?() == true { return }
            }
            super.keyDown(with: event)
        }
    }

    private final class DirectoryCell: NSTableCellView {
        private let glyph = NSImageView()
        private let title = NSTextField(labelWithString: "")
        private let count = NSTextField(labelWithString: "")
        private let floating = NSImageView()
        private let add = NSButton()
        private let preview = NSTextField(labelWithString: "")
        private let time = NSTextField(labelWithString: "")
        private let star = NSImageView()
        private let tagDots = [NSView(), NSView()]
        private let divider = NSBox()
        private var isCard = false
        private var isSection = false
        private var showsCount = false
        private var hovering = false
        var onAdd: (() -> Void)? { didSet { updateAccessory() } }

        init(identifier: NSUserInterfaceItemIdentifier) {
            super.init(frame: .zero)
            self.identifier = identifier
            textField = title
            imageView = glyph
            title.font = .systemFont(ofSize: 13)
            title.lineBreakMode = .byTruncatingTail
            preview.font = .systemFont(ofSize: 11.5)
            preview.textColor = .secondaryLabelColor
            preview.lineBreakMode = .byTruncatingTail
            time.font = .systemFont(ofSize: 10)
            time.textColor = .secondaryLabelColor
            time.alignment = .right
            star.image = Self.symbol("star.fill", size: 10)
            star.contentTintColor = .systemYellow
            divider.boxType = .separator
            for dot in tagDots {
                dot.wantsLayer = true
                dot.layer?.cornerRadius = 3
            }
            count.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
            count.alignment = .right
            count.textColor = .secondaryLabelColor
            floating.image = Self.symbol("rectangle.on.rectangle", size: 11)
            floating.contentTintColor = .controlAccentColor
            floating.toolTip = "笔记已在浮窗中打开"
            add.image = Self.symbol("plus", size: 11)
            add.isBordered = false
            add.target = self
            add.action = #selector(addSubfolder)
            add.toolTip = "新建子文件夹"
            add.setAccessibilityLabel("新建子文件夹")
            ([glyph, title, count, floating, add, preview, time, star, divider] + tagDots).forEach(addSubview)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited],
                                           owner: self, userInfo: nil))
        }

        required init?(coder: NSCoder) { nil }

        private static func symbol(_ name: String, size: CGFloat) -> NSImage? {
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
        }

        func configure(_ item: Item) {
            let row = item.row
            isSection = item.id.sectionID != nil
            if isSection {
                glyph.isHidden = true
                title.stringValue = row.title
                title.font = .systemFont(ofSize: 11, weight: .semibold)
                title.textColor = .secondaryLabelColor
                setAccessibilityIdentifier(item.id.accessibilityID)
                showsCount = row.noteCount != nil
                count.stringValue = row.noteCount.map(String.init) ?? ""
                count.isHidden = !showsCount
                floating.isHidden = true
                add.isHidden = true
                isCard = false
                preview.isHidden = true
                time.isHidden = true
                divider.isHidden = true
                star.isHidden = true
                for dot in tagDots { dot.isHidden = true }
                updateAccessory()
                needsLayout = true
                return
            }
            glyph.isHidden = false
            let configuredIcon = NoteDirectoryIcon.resolve(row.icon)
            let defaultSymbol = item.id.noteID != nil ? "doc.text" : item.id.realFolderID != nil ? "folder" : "tray"
            glyph.image = configuredIcon.flatMap { NSImage(named: $0.treeAssetName) }
                ?? Self.symbol(configuredIcon?.rawValue ?? defaultSymbol, size: 13.5)
            let customColor = row.nameColorHex.flatMap { NSColor(documentHex: $0) }
            glyph.contentTintColor = customColor ?? (item.id.realFolderID != nil ? .controlAccentColor : .secondaryLabelColor)
            title.textColor = customColor ?? .labelColor
            title.stringValue = row.title
            setAccessibilityIdentifier(item.id.accessibilityID)
            showsCount = row.noteCount != nil
            count.stringValue = row.noteCount.map(String.init) ?? ""
            floating.isHidden = !row.isFloating
            isCard = row.card != nil
            let isFolder = item.id.folderID != nil
            title.font = .systemFont(ofSize: 13, weight: isCard ? .semibold : (isFolder ? .medium : .regular))
            preview.stringValue = row.card?.preview ?? ""
            time.stringValue = row.card?.updatedAt.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)) ?? ""
            preview.isHidden = !isCard
            time.isHidden = !isCard
            divider.isHidden = !isCard
            star.isHidden = row.card?.starred != true
            for (index, dot) in tagDots.enumerated() {
                let color = row.card?.tagColors.dropFirst(index).first
                dot.isHidden = color == nil
                dot.layer?.backgroundColor = (color.flatMap { NSColor(documentHex: $0) } ?? .tertiaryLabelColor).cgColor
            }
            needsLayout = true
        }

        override func prepareForReuse() {
            super.prepareForReuse()
            hovering = false
            onAdd = nil
        }

        override func mouseEntered(with event: NSEvent) {
            hovering = true
            updateAccessory()
        }

        override func mouseExited(with event: NSEvent) {
            hovering = false
            updateAccessory()
        }

        private func updateAccessory() {
            add.isHidden = !hovering || onAdd == nil
            count.isHidden = !showsCount || !add.isHidden
        }

        @objc private func addSubfolder() { onAdd?() }

        override func layout() {
            super.layout()
            let end = bounds.width - 6
            let iconWidth: CGFloat = 16
            let titleStart = iconWidth + 6
            if isCard {
                let first = bounds.height - 25
                let timeWidth = min(80, time.intrinsicContentSize.width)
                let starWidth: CGFloat = star.isHidden ? 0 : 14
                let floatWidth: CGFloat = floating.isHidden ? 0 : 14
                let lastTitleX = end - timeWidth - starWidth - floatWidth - 6
                glyph.frame = NSRect(x: 2, y: first + 1, width: iconWidth, height: 16)
                title.frame = NSRect(x: titleStart, y: first, width: max(0, lastTitleX - titleStart), height: 17)
                time.frame = NSRect(x: end - timeWidth, y: first + 2, width: timeWidth, height: 14)
                star.frame = NSRect(x: end - timeWidth - starWidth - 2, y: first + 3, width: 11, height: 12)
                floating.frame = NSRect(x: end - timeWidth - starWidth - floatWidth - 2, y: first + 3, width: 12, height: 12)
                let visibleDots = tagDots.filter { !$0.isHidden }
                preview.frame = NSRect(x: titleStart, y: first - 18,
                    width: max(0, end - titleStart - CGFloat(visibleDots.count * 10)), height: 15)
                for (index, dot) in visibleDots.enumerated() {
                    dot.frame = NSRect(x: end - CGFloat((index + 1) * 10), y: first - 13, width: 6, height: 6)
                }
                divider.frame = NSRect(x: titleStart, y: 1, width: max(0, end - titleStart), height: 1)
                return
            }
            if isSection {
                let accessoryWidth = showsCount ? max(22, count.intrinsicContentSize.width) : 0
                let labelHeight = title.intrinsicContentSize.height
                title.frame = NSRect(x: 2, y: floor(bounds.midY - labelHeight / 2) - 1,
                                     width: max(0, end - 2 - accessoryWidth - 4), height: labelHeight)
                count.frame = NSRect(x: end - accessoryWidth, y: bounds.midY - 7, width: accessoryWidth, height: 14)
                return
            }
            let accessoryWidth = showsCount ? max(22, count.intrinsicContentSize.width) : floating.isHidden ? 0 : 16
            glyph.frame = NSRect(x: 2, y: bounds.midY - 8, width: iconWidth, height: 16)
            let labelHeight = title.intrinsicContentSize.height
            title.frame = NSRect(x: titleStart, y: floor(bounds.midY - labelHeight / 2),
                                 width: max(0, end - titleStart - accessoryWidth - 4), height: labelHeight)
            count.frame = NSRect(x: end - accessoryWidth, y: bounds.midY - 7, width: accessoryWidth, height: 14)
            floating.frame = NSRect(x: end - 14, y: bounds.midY - 7, width: 14, height: 14)
            add.frame = NSRect(x: end - 18, y: bounds.midY - 9, width: 18, height: 18)
        }
    }
}
