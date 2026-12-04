import AppKit
import SwiftUI

/// 笔记目录的搜索、垃圾桶、右键菜单和文件夹对话框。
struct NotesFolderTreeListView: View {
    @ObservedObject var notes: NotesWorkspaceModel
    @Binding var query: String
    @Binding var detailOnly: Bool
    var trash: Bool
    var selectedNoteID: UUID?
    var selectedNoteFolder: String?
    var floatingNoteIDs: Set<UUID> = []
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.workfollowBackgroundTheme) private var backgroundTheme
    @Environment(\.workfollowMaterial) private var material
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private struct DirectoryContext {
        let target: NativeNotesOutline.ItemID
        let point: CGPoint
    }
    @State private var directoryContext: DirectoryContext?
    @StateObject private var menuController = BusinessMenuController()
    @State private var creationFolderID: String?
    @AppStorage("notes.directory.order") private var directoryOrder = NoteDirectoryOrder.recentlyEdited
    @AppStorage("notes.directory.starsFirst") private var starsFirst = true
    @AppStorage("notes.directory.density") private var directoryDensity = NoteDirectoryDensity.tree
    private struct SearchRequest: Equatable {
        let query: String
        let revision: Int
        let options: NoteDirectoryOptions
    }
    @State private var searchResults: (query: String, entries: [CommandPaletteEntry])?
    @State private var searchSelection = 0
    @State private var submittedQuery: String?
    @State private var showNoteTemplatePicker = false
    @State private var templateTargetFolder: String?
    /// 右键「编辑文件夹」的目标节点：非 nil 时弹出图标 + 名称颜色编辑弹窗。
    @State private var editingFolder: NoteFolderNode?

    // MARK: - 统一的非阻塞弹窗

    private struct DialogRequest {
        var title: String
        var message: String? = nil
        /// 非 nil 时带一个文本输入框。
        var placeholder: String? = nil
        var initialText: String = ""
        var confirm: String = "确定"
        var destructive: Bool = false
        var onConfirm: (String) -> Void
    }

    @State private var dialog: DialogRequest?
    @State private var dialogText = ""

    private var dialogPresented: Binding<Bool> {
        Binding(get: { dialog != nil }, set: { if !$0 { dialog = nil } })
    }

    private var dialogActions: [WorkfollowDialogAction] {
        let label = dialog?.confirm ?? "确定"
        return [.cancel(), dialog?.destructive == true
            ? .destructive(label) { confirmDialog() }
            : .primary(label) { confirmDialog() }]
    }

    private func present(_ request: DialogRequest) {
        dialogText = request.initialText
        dialog = request
    }

    private func confirmDialog() {
        let request = dialog
        let value = dialogText.trimmingCharacters(in: .whitespacesAndNewlines)
        dialog = nil
        request?.onConfirm(value)
    }

    /// 校验失败的提示要延后一拍：框架在按钮 handler 返回后才复位 isPresented，
    /// 同步弹第二个会把新请求一起清掉。
    private func presentNotice(_ title: String) {
        DispatchQueue.main.async {
            present(DialogRequest(title: title, confirm: "好", onConfirm: { _ in }))
        }
    }

    private var glassActive: Bool {
        WFGlassSupport.isActive(material,
                                reduceTransparency: reduceTransparency || WFGlassSupport.systemReduceTransparency)
    }
    private var searchQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var searching: Bool { !trash && !searchQuery.isEmpty }
    private var directoryOptions: NoteDirectoryOptions {
        NoteDirectoryOptions(filter: notes.directoryFilter, tag: notes.directoryTag,
                             order: directoryOrder, starsFirst: starsFirst, density: directoryDensity)
    }
    private var searchEntries: [CommandPaletteEntry] {
        searchResults?.query == searchQuery ? searchResults?.entries ?? [] : []
    }
    private var creationFolder: String {
        if creationFolderID == NoteFolderTree.unfiledNodeID { return NoteFolderTree.unfiledName }
        return creationFolderID.flatMap(notes.folderName(forNodeID:))
            ?? selectedNoteFolder ?? NoteFolderTree.unfiledName
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if trash {
                ScrollView {
                    LazyVStack(spacing: 0) { trashRows }
                        .frame(maxWidth: .infinity)
                }
                .compactScrollbars()
            } else {
                searchBar
                directoryFilters
                ZStack {
                    directory
                    if searching { searchResultList }
                }
                trashEntry
            }
        }
        .padding(.horizontal, 10).padding(.bottom, 16)
        .accessibilityIdentifier("note.folderTree")
        .task(id: SearchRequest(query: searching ? searchQuery : "", revision: searching ? notes.revision : 0,
                                options: directoryOptions)) {
            await updateSearchResults(for: searching ? searchQuery : "")
        }
        .onChange(of: searchQuery) { _, newQuery in
            searchSelection = 0
            if submittedQuery != newQuery { submittedQuery = nil }
        }
        .onChange(of: selectedNoteID) { _, _ in creationFolderID = nil }
        .workfollowAlert(
            dialog?.title ?? "",
            message: dialog?.message,
            isPresented: dialogPresented,
            textField: dialog?.placeholder.map {
                WorkfollowDialogTextField(placeholder: $0, text: $dialogText)
            },
            actions: dialogActions)
        .sheet(isPresented: $showNoteTemplatePicker) {
            TaskTemplateGalleryView(
                templateStore: TemplateStore.shared,
                apply: { self.applyNoteTemplate($0, folder: templateTargetFolder) },
                title: "笔记模板",
                kind: .note,
                builtIns: BuiltInNoteTemplates.all,
                onDismiss: { showNoteTemplatePicker = false; templateTargetFolder = nil },
                onApplied: { _ in detailOnly = true })
        }
        .sheet(item: $editingFolder) { node in
            NoteFolderEditSheet(
                folderName: node.name,
                initialIcon: node.icon,
                initialColorHex: node.nameColorHex,
                onSave: { icon, colorHex in
                    notes.setFolderIcon(icon, for: node.id)
                    notes.setFolderNameColor(colorHex, for: node.id)
                    editingFolder = nil
                },
                onCancel: { editingFolder = nil })
        }
    }

    // MARK: - 头部 / 搜索

    private var header: some View {
        HStack(spacing: 8) {
            if trash {
                Button {
                    environment.navigate(to: .notes)
                } label: {
                    Image(systemName: "chevron.left").frame(width: 24, height: 24)
                }
                .buttonStyle(.plain).hoverTip("返回笔记")
            }
            Text(trash ? "垃圾桶" : "笔记").font(WFType.pageTitle).fixedSize()
            Spacer(minLength: 0)
            if trash {
                Button("全部删除") {
                    present(DialogRequest(
                        title: "清空笔记垃圾桶",
                        message: "垃圾桶中的笔记将被永久删除，无法恢复。任务不受影响。",
                        confirm: "全部删除", destructive: true) { _ in notes.emptyTrash() })
                }
                .disabled(notes.trashCount == 0)
            } else {
                let target = creationFolder
                let path = notes.folderPath(named: target).joined(separator: " › ")
                Button {
                    presentNewSubfolder(under: nil, name: "")
                } label: {
                    Image(systemName: "folder.badge.plus").frame(width: 28, height: 28)
                }
                .buttonStyle(.plain).foregroundStyle(WFColors.accent)
                .hoverTip("新建文件夹")
                .accessibilityLabel("新建文件夹")
                Button {
                    templateTargetFolder = target
                    showNoteTemplatePicker = true
                } label: {
                    Image(systemName: "doc.badge.plus").frame(width: 28, height: 28)
                }
                .buttonStyle(.plain).foregroundStyle(WFColors.accent)
                .hoverTip("在「\(path)」中从模板新建")
                .accessibilityLabel("从模板新建")
                Button {
                    createNote(in: target)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus").font(.system(size: 12, weight: .semibold))
                        Text(target).font(WFType.caption).lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .frame(minWidth: 28, minHeight: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(WFColors.onAccent)
                .background(WFColors.accent, in: RoundedRectangle(cornerRadius: 6))
                .hoverTip("在「\(path)」中新建笔记")
                .accessibilityLabel("新建笔记")
                .accessibilityValue(path)
            }
        }
        .frame(height: 44)
    }

    private var searchBar: some View {
        HStack(spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WFColors.tertiaryText)
                TextField("搜索笔记", text: $query)
                    .textFieldStyle(.plain)
                    .font(WFType.body)
                    .padding(.leading, -1)
                    .frame(height: 28)
                    .onSubmit(submitSearch)
                    .onKeyPress(.upArrow) { moveSearchSelection(-1) }
                    .onKeyPress(.downArrow) { moveSearchSelection(1) }
                    .onKeyPress(.escape) {
                        guard !query.isEmpty else { return .ignored }
                        query = ""
                        return .handled
                    }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").font(WFType.caption) }
                        .buttonStyle(.plain)
                        .foregroundStyle(WFColors.tertiaryText)
                        .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background {
                if backgroundTheme.isThemed || glassActive {
                    WFGlassSurface(shape: RoundedRectangle(cornerRadius: 6),
                                   fallback: backgroundTheme.inputFill)
                } else {
                    RoundedRectangle(cornerRadius: 6).fill(backgroundTheme.inputFill)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6).strokeBorder(WFColors.border, lineWidth: 1)
            }
            WFGlassControlGroup(spacing: 0) {
                BusinessMenu {
                    BusinessMenuOption("按最近更新排序", selected: directoryOrder == .recentlyEdited) {
                        directoryOrder = .recentlyEdited
                    }
                    BusinessMenuOption("按标题排序", selected: directoryOrder == .title) { directoryOrder = .title }
                    Divider()
                    BusinessMenuOption("星标置顶", selected: starsFirst) { starsFirst.toggle() }
                    Divider()
                    BusinessMenuOption("紧凑树", selected: directoryDensity == .tree) { directoryDensity = .tree }
                    BusinessMenuOption("摘要卡片", selected: directoryDensity == .cards) { directoryDensity = .cards }
                } label: { Image(systemName: "arrow.up.arrow.down") }
                    .fixedSize().hoverTip("笔记排序与视图")
            }
        }
        .frame(height: 34)
    }

    private var directoryFilters: some View {
        HStack(spacing: 8) {
            Picker("笔记筛选", selection: $notes.directoryFilter) {
                ForEach(NoteDirectoryFilter.allCases, id: \.self) { filter in
                    Text(filter.rawValue).tag(filter)
                }
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            Spacer(minLength: 4)
            BusinessMenu {
                BusinessMenuOption("全部标签", selected: notes.directoryTag == nil) { notes.directoryTag = nil }
                ForEach(notes.noteTagCounts.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) { tag in
                    BusinessMenuOption("\(tag)（\(notes.noteTagCounts[tag, default: 0])）",
                                       selected: notes.directoryTag == tag) { notes.directoryTag = tag }
                }
            } label: {
                Image(systemName: notes.directoryTag == nil ? "tag" : "tag.fill")
                    .foregroundStyle(notes.directoryTag == nil ? WFColors.secondaryText : WFColors.accent)
                    .frame(width: 24, height: 24)
            }
            .fixedSize()
            .hoverTip(notes.directoryTag ?? "按标签筛选")
            .accessibilityLabel("按标签筛选")
        }
    }

    private func updateSearchResults(for text: String) async {
        guard !text.isEmpty else {
            searchResults = nil
            return
        }
        try? await _Concurrency.Task.sleep(for: .milliseconds(120))
        guard !_Concurrency.Task.isCancelled else { return }
        let index = environment.knowledgeIndex
        let hits = await _Concurrency.Task.detached(priority: .userInitiated) {
            index.search([text], literal: text, includeLiteralMatches: true)
        }.value
        guard !_Concurrency.Task.isCancelled, searchQuery == text else { return }
        let eligible = Set(notes.matchingDirectoryRows(directoryOptions).map(\.id))
        let entries = CommandPaletteProjection.entries(
            query: text, tasks: [], notes: notes.notes.filter { eligible.contains($0.id) }, creationList: TaskList.inbox.name,
            schedulesForToday: false, taskLimit: 0, noteLimit: .max, indexedHits: hits)
            .filter { $0.kind == .note }
        searchResults = (text, entries)
        searchSelection = min(searchSelection, max(0, entries.count - 1))
        if submittedQuery == text {
            submittedQuery = nil
            submitSearch()
        }
    }

    private var searchResultList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if searchResults?.query != searchQuery {
                        ProgressView().controlSize(.small).padding(10)
                    } else if searchEntries.isEmpty {
                        Text("没有找到笔记").font(WFType.supporting)
                            .foregroundStyle(WFColors.secondaryText).padding(10)
                    }
                    ForEach(Array(searchEntries.enumerated()), id: \.element.id) { offset, entry in
                        if case .openNote(let id) = entry.action, let note = notes.note(id) {
                            Button { openSearchResult(entry) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.title).font(WFType.navigation).lineLimit(1)
                                    Text(notes.folderPath(named: note.folder).joined(separator: " › "))
                                        .font(WFType.caption).foregroundStyle(WFColors.secondaryText)
                                        .lineLimit(1).truncationMode(.middle)
                                    if let snippet = entry.snippet {
                                        Text(snippet).font(WFType.supporting)
                                            .foregroundStyle(WFColors.secondaryText).lineLimit(2)
                                    }
                                }
                                .padding(WFSpace.sm)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .rowHoverBackground(selected: offset == searchSelection, cornerRadius: 6)
                            .id(entry.id)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .compactScrollbars()
            .onChange(of: searchSelection) { _, offset in
                if searchEntries.indices.contains(offset) { proxy.scrollTo(searchEntries[offset].id) }
            }
        }
    }

    private func moveSearchSelection(_ offset: Int) -> KeyPress.Result {
        guard !searchEntries.isEmpty else { return .ignored }
        searchSelection = min(max(0, searchSelection + offset), searchEntries.count - 1)
        return .handled
    }

    private func submitSearch() {
        guard searching else { return }
        if searchEntries.indices.contains(searchSelection) {
            openSearchResult(searchEntries[searchSelection])
        } else if searchResults?.query != searchQuery {
            submittedQuery = searchQuery
        }
    }

    private func openSearchResult(_ entry: CommandPaletteEntry) {
        guard case .openNote(let id) = entry.action, let note = notes.note(id), note.deletedAt == nil else { return }
        let match = entry.revealQuery ?? searchQuery
        query = ""
        if environment.revealFloatingNote(id, query: match, blockID: entry.blockID) { return }
        openNote(id)
        notes.requestSearchReveal(noteID: id, query: match, blockID: entry.blockID)
    }

    // MARK: - 树

    private var directory: some View {
        NativeNotesOutline(notes: notes, isVisible: !searching, options: directoryOptions, selectedNoteID: selectedNoteID,
                           floatingNoteIDs: floatingNoteIDs, onOpenNote: openNote,
                           onNewSubfolder: { presentNewSubfolder(under: $0, name: $1) },
                           onVisitFolder: { creationFolderID = $0 }) { target, point in
            if let id = target.noteID, notes.selectedID != id { notes.selectedID = id }
            menuController.reset()
            directoryContext = DirectoryContext(target: target, point: point)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(!searching)
        .accessibilityHidden(searching)
        .overlay(alignment: .topLeading) {
            if let context = directoryContext {
                AnchoredPropertyPanel(
                    isPresented: Binding(get: { directoryContext != nil },
                                         set: { if !$0 { directoryContext = nil } }),
                    width: PopupMetrics.menuWidthCompact, placement: .cursor, title: "操作菜单") {
                        BusinessMenuContent(controller: menuController, close: { directoryContext = nil },
                                            dismissAll: { directoryContext = nil }) {
                            directoryMenu(for: context.target)
                        }
                    }
                    .frame(width: 1, height: 1)
                    .offset(x: context.point.x, y: context.point.y)
                    .allowsHitTesting(false)
            }
        }
        .onDisappear { directoryContext = nil }
    }

    @ViewBuilder
    private func directoryMenu(for target: NativeNotesOutline.ItemID) -> some View {
        switch target {
        case .folder(NoteFolderTree.unfiledNodeID):
            Button("新建文件夹…") { presentNewSubfolder(under: nil, name: NoteFolderTree.unfiledName) }
        case .folder(let id):
            if let folder = notes.folderNodes.first(where: { $0.id == id }) {
                folderMenu(folder)
            }
        case .note(let id):
            if let note = notes.note(id) {
                noteRowMenu(note)
            }
        }
    }

    @ViewBuilder
    private func folderMenu(_ folder: NoteFolderNode) -> some View {
        Button("新建文件") { createNote(in: folder.name) }
        Button("从模板新建…") {
            templateTargetFolder = folder.name
            showNoteTemplatePicker = true
        }
        Divider()
        Button("新建子文件夹…") { presentNewSubfolder(under: folder.id, name: folder.name) }
        if folder.depth > 0 {
            Button("移到根目录") { notes.moveFolder(id: folder.id, under: nil) }
        }
        Button("编辑文件夹…") { editingFolder = folder }
        Button("重命名文件夹…") {
            present(DialogRequest(title: "重命名文件夹", placeholder: "文件夹名称",
                                  initialText: folder.name, confirm: "保存") { value in
                guard !value.isEmpty, value != folder.name else { return }
                if !notes.renameFolder(folder.name, to: value) {
                    presentNotice("名称为空或已存在")
                }
            })
        }
        Button("删除文件夹…") {
            present(DialogRequest(
                title: "删除文件夹“\(folder.name)”？",
                message: "其中的笔记会移到“未归档”，子文件夹会移到根目录。",
                confirm: "删除", destructive: true) { _ in notes.removeFolder(folder.name) })
        }
    }

    /// 垃圾桶入口：固定在侧栏底部（分隔线 + 单行），与树滚动区分离。
    private var trashEntry: some View {
        VStack(spacing: 0) {
            Divider().padding(.bottom, 6)
            Button {
                environment.navigate(to: .notesTrash)
            } label: {
                HStack(spacing: WFSpace.sm) {
                    Image(systemName: "trash").font(.system(size: 12)).frame(width: 15)
                    Text("垃圾桶").font(WFType.navigation)
                    Spacer()
                    countBadge(notes.trashCount)
                }
                .padding(.horizontal, WFSpace.sm)
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(WFColors.secondaryText)
            .rowHoverBackground(selected: false, cornerRadius: 6)
            .accessibilityLabel("垃圾桶")
        }
    }

    private func countBadge(_ count: Int) -> some View {
        Text("\(count)")
            .font(WFType.sidebarBadge)
            .monospacedDigit()
            .foregroundStyle(WFColors.secondaryText)
            .padding(.horizontal, 7)
            .frame(minWidth: 20, minHeight: 16)
            .background(WFColors.quickAddIdleFill, in: Capsule())
    }

    // MARK: - 垃圾桶

    @ViewBuilder private var trashRows: some View {
        let rows = notes.rows(trash: true, query: "", folder: nil)
        if rows.isEmpty {
            Text("笔记垃圾桶是空的").foregroundStyle(.secondary).padding()
        }
        ForEach(rows) { note in
            HStack(spacing: 6) {
                Text(note.title.isEmpty ? "未命名笔记" : note.title)
                    .font(WFType.navigation).lineLimit(1)
                Spacer()
                Button { notes.restore(note.id) } label: {
                    Image(systemName: "arrow.uturn.backward").frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).hoverTip("恢复笔记：\(note.title)")
                Button {
                    let id = note.id
                    present(DialogRequest(title: "永久删除笔记？", confirm: "删除",
                                          destructive: true) { _ in self.notes.purge(id) })
                } label: {
                    Image(systemName: "trash.slash").frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).hoverTip("永久删除笔记：\(note.title)")
            }
            .padding(.horizontal, WFSpace.sm)
            .frame(height: 30)
            .rowHoverBackground(selected: false, cornerRadius: 6)
        }
    }

    // MARK: - 动作

    private func openNote(_ id: UUID) {
        creationFolderID = nil
        if notes.selectedID != id { notes.selectedID = id }
        if !detailOnly { detailOnly = true }
    }

    /// 在指定文件夹里新建笔记并选中（头部「+」与文件夹右键菜单共用）。
    private func createNote(in folder: String) {
        query = ""
        notes.create(folder: folder)
        notes.expandAncestors(ofFolderNamed: folder)
        detailOnly = true
    }

    /// 套用笔记模板：正文与标题原样写进新笔记，落在当前选中的文件夹并选中。
    @discardableResult
    private func applyNoteTemplate(_ template: TaskTemplate, folder: String? = nil) -> UUID? {
        query = ""
        let folder = folder ?? creationFolder
        let title = template.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = notes.create(folder: folder, title: title, document: template.document)
        notes.expandAncestors(ofFolderNamed: folder)
        detailOnly = true
        return id
    }

    private func presentNewSubfolder(under parentID: String?, name: String) {
        let title = parentID == nil ? "新建文件夹" : "在「\(name)」下新建子文件夹"
        present(DialogRequest(title: title, placeholder: "文件夹名称", confirm: "创建") { value in
            guard self.notes.addFolder(value, parentID: parentID) != nil else {
                self.presentNotice("名称为空或已存在")
                return
            }
        })
    }

    @ViewBuilder
    private func noteRowMenu(_ note: Note) -> some View {
        Button("打开笔记") { openNote(note.id) }
        Divider()
        BusinessMenu("移动到") {
            Button(NoteFolderTree.unfiledName) { moveNote(note.id, to: NoteFolderTree.unfiledName) }
            ForEach(notes.folderNodes) { folder in
                Button {
                    moveNote(note.id, to: folder.name)
                } label: {
                    Text(folder.name).lineLimit(1).padding(.leading, CGFloat(min(folder.depth, 6)) * 10)
                }
                .accessibilityLabel(notes.folderPath(named: folder.name).joined(separator: " › "))
            }
            Divider()
            Button("移到新文件夹…") {
                let id = note.id
                present(DialogRequest(title: "新建文件夹", placeholder: "文件夹名称",
                                      confirm: "创建") { value in
                    guard self.notes.addFolder(value, parentID: nil) != nil else {
                        self.presentNotice("名称为空或已存在")
                        return
                    }
                    self.moveNote(id, to: value)
                })
            }
        }
        NoteDirectoryIconMenu(icon: note.icon) { notes.setNoteIcon($0, for: note.id) }
        Divider()
        Button("复制笔记正文") { copyPlainText(note) }
        Button("导出 Markdown…") { environment.exportTipTapNote(note) }
        if note.hasPreservedRichContent {
            Button("创建纯文本副本") { _ = notes.createPlainTextCopy(note.id) }
        }
        Divider()
        Button("移到垃圾桶", role: .destructive) { environment.trashTipTapNote(note.id) }
    }

    private func moveNote(_ id: UUID, to folder: String) {
        notes.moveNoteToFolder(id, named: folder)
        notes.expandAncestors(ofFolderNamed: folder)
    }

    private func copyPlainText(_ note: Note) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(notePlainTextBody(note.document), forType: .string)
    }
}
