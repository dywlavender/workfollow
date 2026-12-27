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
    var workspaceWidth: CGFloat? = nil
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
    @FocusState private var searchFocused: Bool
    @Namespace private var filterTabNamespace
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
    /// ⌘/⇧ 多选的笔记 ID 集合（仅在选中 2 篇及以上时非空）。
    @State private var multiSelectedNoteIDs: Set<UUID> = []
    @State private var trashQuery = ""
    @State private var selectedTrashIDs: Set<UUID> = []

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
    private var activeMultiSelection: Set<UUID> {
        guard !trash, !searching else { return [] }
        let valid = multiSelectedNoteIDs.filter { notes.note($0)?.deletedAt == nil }
        return valid.count > 1 ? valid : []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if trash {
                trashHeader
                trashSearchBar
                ScrollView {
                    LazyVStack(spacing: 0) { trashRows }
                        .frame(maxWidth: .infinity)
                }
                .compactScrollbars()
                if !activeTrashSelection.isEmpty {
                    trashBatchBar(activeTrashSelection)
                }
            } else {
                VStack(spacing: 0) {
                    searchBar
                    directoryFilters
                }
                ZStack {
                    directory
                    if searching { searchResultList }
                }
                if !activeMultiSelection.isEmpty {
                    multiSelectionBar(activeMultiSelection)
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
        .onAppear { notes.warmChecklistIndexIfNeeded() }
        .workfollowAlert(
            dialog?.title ?? "",
            message: dialog?.message,
            isPresented: dialogPresented,
            textField: dialog?.placeholder.map {
                WorkfollowDialogTextField(placeholder: $0, text: $dialogText)
            },
            width: dialog?.placeholder == nil && (dialog?.message?.count ?? 0) <= 24 ? 316 : nil,
            actions: dialogActions)
        .sheet(isPresented: $showNoteTemplatePicker) {
            TaskTemplateGalleryView(
                templateStore: TemplateStore.shared,
                apply: { self.applyNoteTemplate($0, folder: templateTargetFolder) },
                title: "笔记模板",
                kind: .note,
                builtIns: BuiltInNoteTemplates.all,
                availableWidth: workspaceWidth,
                onDismiss: { showNoteTemplatePicker = false; templateTargetFolder = nil },
                onApplied: { _ in detailOnly = true })
        }
        .sheet(item: $editingFolder) { node in
            NoteFolderEditSheet(
                folderName: node.name,
                initialIcon: node.icon,
                initialColorHex: node.nameColorHex,
                onSave: { name, icon, colorHex in
                    if name != node.name, !notes.renameFolder(node.name, to: name) {
                        return false
                    }
                    notes.setFolderIcon(icon, for: node.id)
                    notes.setFolderNameColor(colorHex, for: node.id)
                    editingFolder = nil
                    return true
                },
                onCancel: { editingFolder = nil })
        }
    }

    // MARK: - 头部 / 搜索

    private var filteredTrashRows: [Note] {
        notes.rows(trash: true, query: trashQuery.trimmingCharacters(in: .whitespacesAndNewlines), folder: nil)
    }
    private var activeTrashSelection: Set<UUID> {
        let valid = Set(filteredTrashRows.map(\.id))
        return selectedTrashIDs.intersection(valid)
    }

    private var trashHeader: some View {
        let rows = filteredTrashRows
        let allSelected = !rows.isEmpty && rows.allSatisfy { selectedTrashIDs.contains($0.id) }
        return HStack(spacing: 8) {
            Button {
                selectedTrashIDs = []
                trashQuery = ""
                environment.navigate(to: .notes)
            } label: {
                Image(systemName: "chevron.left").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain).hoverTip("返回笔记")
            Text("垃圾桶").font(WFType.pageTitle).fixedSize()
            Spacer(minLength: 0)
            if !rows.isEmpty {
                Button(allSelected ? "取消全选" : "全选") {
                    selectedTrashIDs = allSelected ? [] : Set(rows.map(\.id))
                }
                .buttonStyle(.plain)
                .font(WFType.supporting)
                .foregroundStyle(WFColors.accent)
            }
            Button("清空") {
                present(DialogRequest(
                    title: "清空笔记垃圾桶",
                    message: "垃圾桶中的笔记将被永久删除，无法恢复。任务不受影响。",
                    confirm: "全部删除", destructive: true) {
                        _ in
                        selectedTrashIDs = []
                        notes.emptyTrash()
                    })
            }
            .disabled(notes.trashCount == 0)
        }
        .frame(height: 44)
    }

    private var trashSearchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(WFColors.tertiaryText)
            TextField("搜索垃圾桶笔记", text: $trashQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .frame(height: 26)
            if !trashQuery.isEmpty {
                Button { trashQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 11.5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(WFColors.tertiaryText)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(WFColors.quickAddIdleFill, in: RoundedRectangle(cornerRadius: 8))
    }

    private func trashBatchBar(_ ids: Set<UUID>) -> some View {
        HStack(spacing: 6) {
            Text("已选 \(ids.count) 篇")
                .font(WFType.captionStrong)
                .foregroundStyle(WFColors.accent)
                .monospacedDigit()
            Spacer(minLength: 4)
            Button("恢复") {
                for id in ids { notes.restore(id) }
                selectedTrashIDs.subtract(ids)
                environment.feedback.show(FeedbackEvent(kind: .success, message: "已恢复 \(ids.count) 篇笔记"))
            }
            .buttonStyle(.plain)
            .font(WFType.supporting)
            .foregroundStyle(WFColors.accent)
            Button("永久删除") {
                present(DialogRequest(
                    title: "永久删除选中的 \(ids.count) 篇笔记？",
                    message: "永久删除后无法恢复。",
                    confirm: "删除", destructive: true) { _ in
                        for id in ids { notes.purge(id) }
                        selectedTrashIDs.subtract(ids)
                    })
            }
            .buttonStyle(.plain)
            .font(WFType.supporting)
            .foregroundStyle(WFColors.danger)
            Button { selectedTrashIDs = [] } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(WFColors.tertiaryText)
                    .frame(width: 22, height: 24)
            }
            .buttonStyle(.plain)
            .hoverTip("取消选择")
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .background(WFColors.selection, in: RoundedRectangle(cornerRadius: 8))
    }

    private var searchBar: some View {
        let customViewActive = directoryOrder != .recentlyEdited || directoryDensity != .tree
        let todayStart = notes.calendar.startOfDay(for: notes.currentClock)
        let todayCount = notes.directoryNotes.reduce(into: 0) { count, row in
            if row.deletedAt == nil, row.updatedAt >= todayStart { count += 1 }
        }
        let activityActive = notes.canvasMode == .activity
        let checklistActive = notes.canvasMode == .checklists
        let checklistBadge = notes.cachedChecklistCounts()
        let activityTip = todayCount > 0 ? "笔记动态（今日 \(todayCount) 篇改动）" : "笔记动态"
        let checklistTip: String = {
            if checklistBadge.stale > 0 {
                return "散落检查项（\(checklistBadge.pending) 项待完成，\(checklistBadge.stale) 项沉淀 >7 天）"
            }
            if checklistBadge.pending > 0 {
                return "散落检查项（\(checklistBadge.pending) 项待完成）"
            }
            return "散落检查项"
        }()

        return HStack(spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(searchFocused ? WFColors.accent : WFColors.tertiaryText)
                TextField("搜索笔记", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($searchFocused)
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
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(WFColors.tertiaryText)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 8)
            .frame(minWidth: 92, maxWidth: .infinity)
            .frame(height: 28)
            .background {
                if backgroundTheme.isThemed || glassActive {
                    WFGlassSurface(shape: RoundedRectangle(cornerRadius: 8),
                                   fallback: WFColors.quickAddIdleFill)
                } else {
                    RoundedRectangle(cornerRadius: 8).fill(WFColors.quickAddIdleFill)
                }
            }
            .overlay {
                if searchFocused {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(WFColors.accent.opacity(0.45), lineWidth: 1)
                }
            }

            HStack(spacing: 1) {
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        if activityActive {
                            notes.clearReturnHub()
                            notes.canvasMode = .editor
                        } else {
                            notes.openHub(.activity)
                        }
                        detailOnly = notes.canvasMode != .editor
                    }
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 12.5, weight: activityActive ? .medium : .regular))
                        .foregroundStyle(activityActive ? WFColors.accent : WFColors.secondaryText)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                        .rowHoverBackground(selected: activityActive, cornerRadius: 6)
                }
                .buttonStyle(.plain)
                .hidesSystemFocusEffect()
                .hoverTip(activityTip)
                .accessibilityLabel(activityTip)
                .accessibilityIdentifier("note.nav.activity")
                .accessibilityAddTraits(activityActive ? .isSelected : [])

                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        if checklistActive {
                            notes.clearReturnHub()
                            notes.canvasMode = .editor
                        } else {
                            notes.openHub(.checklists)
                        }
                        detailOnly = notes.canvasMode != .editor
                    }
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "checklist")
                            .font(.system(size: 12.5, weight: checklistActive ? .medium : .regular))
                            .foregroundStyle(checklistActive ? WFColors.accent : WFColors.secondaryText)
                            .frame(width: 26, height: 26)
                        if checklistBadge.stale > 0 {
                            Circle()
                                .fill(Color(nsColor: .systemOrange))
                                .frame(width: 5, height: 5)
                                .offset(x: -3.5, y: 4)
                        }
                    }
                    .contentShape(Rectangle())
                    .rowHoverBackground(selected: checklistActive, cornerRadius: 6)
                }
                .buttonStyle(.plain)
                .hidesSystemFocusEffect()
                .hoverTip(checklistTip)
                .accessibilityLabel(checklistTip)
                .accessibilityIdentifier("note.nav.checklists")
                .accessibilityAddTraits(checklistActive ? .isSelected : [])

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
                    if notes.directoryFilter == .all && notes.directoryTag == nil {
                        Divider()
                        BusinessMenuOption("仅展开当前文件夹", symbol: "scope") {
                            notes.collapseAllExceptFolder(named: selectedNoteFolder)
                        }
                        BusinessMenuOption("折叠全部文件夹", symbol: "rectangle.compress.vertical") {
                            notes.collapseAllFolders()
                        }
                        BusinessMenuOption("展开全部文件夹", symbol: "rectangle.expand.vertical") {
                            notes.expandAllFolders()
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(customViewActive ? WFColors.accent : WFColors.secondaryText)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                        .rowHoverBackground(selected: false, cornerRadius: 6)
                }
                .fixedSize()
                .hoverTip("笔记排序与视图")
                .accessibilityLabel("笔记排序与视图")
            }
            .fixedSize()
        }
        .frame(height: 43)
    }

    private var directoryFilters: some View {
        HStack(spacing: 4) {
            HStack(spacing: 16) {
                ForEach(NoteDirectoryFilter.allCases, id: \.self) { filter in
                    let active = notes.directoryFilter == filter
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            notes.directoryFilter = filter
                        }
                    } label: {
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            Text(filter.rawValue)
                                .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                                .foregroundStyle(active ? WFColors.text : WFColors.secondaryText)
                            Spacer(minLength: 0)
                            ZStack {
                                Color.clear.frame(height: 2)
                                if active {
                                    Capsule()
                                        .fill(WFColors.accent)
                                        .frame(width: 18, height: 2)
                                        .matchedGeometryEffect(id: "notesFilterIndicator", in: filterTabNamespace)
                                }
                            }
                        }
                        .frame(height: 30)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(filter.rawValue)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(.leading, 4)

            Spacer(minLength: 4)

            HStack(spacing: 0) {
                BusinessMenu {
                    BusinessMenuOption("全部标签", selected: notes.directoryTag == nil) { notes.directoryTag = nil }
                    ForEach(notes.noteTagCounts.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) { tag in
                        BusinessMenuOption("\(tag)（\(notes.noteTagCounts[tag, default: 0])）",
                                           selected: notes.directoryTag == tag) { notes.directoryTag = tag }
                    }
                } label: {
                    Group {
                        if let activeTag = notes.directoryTag {
                            HStack(spacing: 3) {
                                Image(systemName: "tag.fill")
                                    .font(.system(size: 10.5, weight: .medium))
                                Text(activeTag)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1)
                                    .frame(maxWidth: 64, alignment: .leading)
                            }
                            .foregroundStyle(WFColors.accent)
                            .padding(.leading, 7)
                            .padding(.trailing, 3)
                            .frame(height: 22)
                        } else {
                            Image(systemName: "tag")
                                .font(.system(size: 12, weight: .regular))
                                .foregroundStyle(WFColors.secondaryText)
                                .frame(width: 26, height: 26)
                                .contentShape(Rectangle())
                                .rowHoverBackground(selected: false, cornerRadius: 6)
                        }
                    }
                }
                .fixedSize()
                .hoverTip(notes.directoryTag ?? "按标签筛选")
                .accessibilityLabel("按标签筛选")

                if notes.directoryTag != nil {
                    Button { notes.directoryTag = nil } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(WFColors.accent.opacity(0.8))
                            .frame(width: 18, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 3)
                    .hoverTip("清除标签筛选")
                    .accessibilityLabel("清除标签筛选")
                }
            }
            .background {
                if notes.directoryTag != nil {
                    Capsule().fill(WFColors.selection)
                }
            }
        }
        .frame(height: 30)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(WFColors.border.opacity(0.75))
                .frame(height: 0.5)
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
        let eligibleNotes = notes.notes.filter { eligible.contains($0.id) }
        var entries = CommandPaletteProjection.entries(
            query: text, tasks: [], notes: eligibleNotes, creationList: TaskList.inbox.name,
            schedulesForToday: false, taskLimit: 0, noteLimit: .max, indexedHits: hits)
            .filter { $0.kind == .note }
        let existingIDs = Set(entries.compactMap { entry -> UUID? in
            if case .openNote(let id) = entry.action { return id }
            return nil
        })
        let folderMatches = eligibleNotes.filter { note in
            !existingIDs.contains(note.id) &&
            notes.folderPath(named: note.folder).joined(separator: " ").localizedCaseInsensitiveContains(text)
        }.sorted { $0.updatedAt > $1.updatedAt }
        for note in folderMatches {
            let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未命名笔记" : note.title
            entries.append(CommandPaletteEntry(
                id: "note-folder-\(note.id.uuidString)",
                kind: .note,
                title: title,
                subtitle: notes.folderPath(named: note.folder).joined(separator: " › "),
                symbol: "doc.text",
                action: .openNote(note.id),
                snippet: note.document.firstLinePreview
            ))
        }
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
                        let hasActiveFilter = notes.directoryFilter != .all || notes.directoryTag != nil
                        VStack(alignment: .leading, spacing: 6) {
                            Text(hasActiveFilter ? "当前筛选下没有找到笔记" : "没有找到笔记")
                                .font(WFType.supporting)
                                .foregroundStyle(WFColors.secondaryText)
                            if hasActiveFilter {
                                Button("在全部笔记中搜索") {
                                    notes.directoryFilter = .all
                                    notes.directoryTag = nil
                                }
                                .buttonStyle(.plain)
                                .font(WFType.caption)
                                .foregroundStyle(WFColors.accent)
                            }
                        }
                        .padding(10)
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
        NativeNotesOutline(notes: notes, isVisible: !searching, options: directoryOptions,
                           selectedNoteID: selectedNoteID, selectedNoteIDs: activeMultiSelection,
                           floatingNoteIDs: floatingNoteIDs, onOpenNote: openNote,
                           onSelectionChange: { multiSelectedNoteIDs = $0 },
                           onTrashSelected: { trashNotes($0) },
                           onFocusEditor: { environment.tipTapNoteEditor.focusEditor() },
                           onNewSubfolder: { presentNewSubfolder(under: $0, name: $1) },
                           onVisitFolder: { creationFolderID = $0 }) { target, point in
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
        .onDisappear {
            directoryContext = nil
            multiSelectedNoteIDs = []
        }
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
        case .section:
            EmptyView()
        case .note(let id):
            let batch = activeMultiSelection
            if batch.count > 1, batch.contains(id) {
                batchNoteMenu(batch)
            } else if let note = notes.note(id) {
                noteRowMenu(note)
            }
        }
    }

    @ViewBuilder
    private func quickTemplateMenu(in folder: String) -> some View {
        BusinessMenu("从模板新建", systemImage: "doc.text") {
            BusinessMenuOption("每周工作（本周）", symbol: "calendar") {
                _ = applyNoteTemplate(BuiltInNoteTemplates.weeklyWork(), folder: folder)
            }
            BusinessMenuOption("每周工作（下周）", symbol: "calendar.badge.plus") {
                _ = applyNoteTemplate(BuiltInNoteTemplates.nextWeeklyWork(), folder: folder)
            }
            Divider()
            BusinessMenuOption("更多模板…", symbol: "square.grid.2x2") {
                templateTargetFolder = folder
                showNoteTemplatePicker = true
            }
        }
    }

    @ViewBuilder
    private func folderMenu(_ folder: NoteFolderNode) -> some View {
        Button("新建文件") { createNote(in: folder.name) }
        quickTemplateMenu(in: folder.name)
        Divider()
        Button("新建子文件夹…") { presentNewSubfolder(under: folder.id, name: folder.name) }
        if folder.depth > 0 {
            Button("移到根目录") { notes.moveFolder(id: folder.id, under: nil) }
        }
        Button("编辑文件夹…") { editingFolder = folder }
        Button("删除文件夹…") {
            present(DialogRequest(
                title: "删除文件夹“\(folder.name)”？",
                message: "其中的笔记会移到“未归档”，子文件夹会移到根目录。",
                confirm: "删除", destructive: true) { _ in notes.removeFolder(folder.name) })
        }
    }

    /// 垃圾桶入口：固定在侧栏底部（分隔线 + 单行），与树滚动区分离。
    private var trashEntry: some View {
        let target = creationFolder
        return VStack(spacing: 0) {
            Divider().padding(.bottom, 6)
            HStack(spacing: 4) {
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

                BusinessMenu(title: "新建") {
                    BusinessMenuOption("新建笔记", symbol: "doc.badge.plus") { createNote(in: target) }
                    quickTemplateMenu(in: target)
                    Divider()
                    BusinessMenuOption("新建文件夹", symbol: "folder.badge.plus") {
                        presentNewSubfolder(under: nil, name: "")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(WFColors.secondaryText)
                        .frame(width: 28, height: 30)
                        .contentShape(Rectangle())
                        .rowHoverBackground(selected: false, cornerRadius: 6)
                }
                .fixedSize()
                .hoverTip("新建笔记或文件夹")
                .accessibilityLabel("新建笔记或文件夹")
            }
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
        let rows = filteredTrashRows
        if rows.isEmpty {
            Text(trashQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "笔记垃圾桶是空的" : "没有匹配的已删除笔记")
                .foregroundStyle(.secondary).padding()
        }
        ForEach(rows) { note in
            let selected = selectedTrashIDs.contains(note.id)
            HStack(spacing: 6) {
                Button {
                    if selected { selectedTrashIDs.remove(note.id) }
                    else { selectedTrashIDs.insert(note.id) }
                } label: {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 13))
                        .foregroundStyle(selected ? WFColors.accent : WFColors.tertiaryText)
                        .frame(width: 20, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(selected ? "取消选择" : "选择笔记")
                Text(note.title.isEmpty ? "未命名笔记" : note.title)
                    .font(WFType.navigation).lineLimit(1)
                Spacer()
                Button {
                    selectedTrashIDs.remove(note.id)
                    notes.restore(note.id)
                } label: {
                    Image(systemName: "arrow.uturn.backward").frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).hoverTip("恢复笔记：\(note.title)")
                Button {
                    let id = note.id
                    present(DialogRequest(title: "永久删除笔记？", confirm: "删除",
                                          destructive: true) { _ in
                        selectedTrashIDs.remove(id)
                        self.notes.purge(id)
                    })
                } label: {
                    Image(systemName: "trash.slash").frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).hoverTip("永久删除笔记：\(note.title)")
            }
            .padding(.horizontal, WFSpace.sm)
            .frame(height: 30)
            .rowHoverBackground(selected: selected, cornerRadius: 6)
        }
    }

    // MARK: - 动作

    private func openNote(_ id: UUID) {
        creationFolderID = nil
        notes.clearReturnHub()
        if notes.canvasMode != .editor { notes.canvasMode = .editor }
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
        let resolved = BuiltInNoteTemplates.resolve(template)
        let folder = folder ?? creationFolder
        let title = resolved.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = notes.create(folder: folder, title: title, document: resolved.document)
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

    private func multiSelectionBar(_ ids: Set<UUID>) -> some View {
        let selectedNotes = ids.compactMap { notes.note($0) }.filter { $0.deletedAt == nil }
        let allStarred = !selectedNotes.isEmpty && selectedNotes.allSatisfy(\.favorite)
        let allTags = environment.taskWorkspace.orderedTags.map(\.name)
        return HStack(spacing: 4) {
            Text("已选 \(ids.count) 篇")
                .font(WFType.captionStrong)
                .foregroundStyle(WFColors.accent)
                .monospacedDigit()
                .lineLimit(1)
            Spacer(minLength: 4)
            BusinessMenu(title: "移动到文件夹") {
                moveFolderMenuOptions(for: ids, currentFolder: nil)
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WFColors.secondaryText)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                    .rowHoverBackground(selected: false, cornerRadius: 5)
            }
            .fixedSize()
            .hoverTip("移动到文件夹")
            .accessibilityLabel("批量移动到文件夹")

            Button { setStarred(!allStarred, for: ids) } label: {
                Image(systemName: allStarred ? "star.fill" : "star")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(allStarred ? Color.orange : WFColors.secondaryText)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                    .rowHoverBackground(selected: false, cornerRadius: 5)
            }
            .buttonStyle(.plain)
            .hoverTip(allStarred ? "取消全部收藏" : "全部收藏")
            .accessibilityLabel(allStarred ? "取消全部收藏" : "全部收藏")

            if !allTags.isEmpty {
                BusinessMenu(title: "批量标签") {
                    batchTagMenuOptions(for: ids, selectedNotes: selectedNotes, allTags: allTags)
                } label: {
                    Image(systemName: "tag")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(WFColors.secondaryText)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                        .rowHoverBackground(selected: false, cornerRadius: 5)
                }
                .fixedSize()
                .hoverTip("批量添加或移除标签")
                .accessibilityLabel("批量添加或移除标签")
            }

            Button {
                trashNotes(ids)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WFColors.danger)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                    .rowHoverBackground(selected: false, cornerRadius: 5)
            }
            .buttonStyle(.plain)
            .hoverTip("批量移到垃圾桶")
            .accessibilityLabel("批量移到垃圾桶")

            Button { multiSelectedNoteIDs = [] } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(WFColors.tertiaryText)
                    .frame(width: 22, height: 24)
                    .contentShape(Rectangle())
                    .rowHoverBackground(selected: false, cornerRadius: 5)
            }
            .buttonStyle(.plain)
            .hoverTip("取消多选（Esc）")
            .accessibilityLabel("取消多选")
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .background(WFColors.selection, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func moveFolderMenuOptions(for ids: Set<UUID>, currentFolder: String?) -> some View {
        BusinessMenuOption(NoteFolderTree.unfiledName,
                           selected: currentFolder == NoteFolderTree.unfiledName,
                           symbol: "tray") {
            moveNotes(ids, to: NoteFolderTree.unfiledName)
        }
        if !notes.folderNodes.isEmpty { Divider() }
        ForEach(notes.folderNodes) { folder in
            BusinessMenuOption(folder.name,
                               selected: currentFolder == folder.name,
                               symbol: "folder",
                               indent: folder.depth) {
                moveNotes(ids, to: folder.name)
            }
        }
        Divider()
        BusinessMenuOption("移到新文件夹…", symbol: "folder.badge.plus") {
            present(DialogRequest(title: "新建文件夹", placeholder: "文件夹名称",
                                  confirm: "创建") { value in
                guard self.notes.addFolder(value, parentID: nil) != nil else {
                    self.presentNotice("名称为空或已存在")
                    return
                }
                self.moveNotes(ids, to: value)
            })
        }
    }

    @ViewBuilder
    private func batchTagMenuOptions(for ids: Set<UUID>, selectedNotes: [Note], allTags: [String]) -> some View {
        ForEach(allTags, id: \.self) { tag in
            let allHave = !selectedNotes.isEmpty && selectedNotes.allSatisfy { $0.tags.contains(tag) }
            BusinessMenuOption(tag, selected: allHave, symbol: "tag") {
                toggleTag(tag, presentOnAll: allHave, for: ids)
            }
        }
    }

    @ViewBuilder
    private func batchNoteMenu(_ ids: Set<UUID>) -> some View {
        let selectedNotes = ids.compactMap { notes.note($0) }.filter { $0.deletedAt == nil }
        let allStarred = !selectedNotes.isEmpty && selectedNotes.allSatisfy(\.favorite)
        let allTags = environment.taskWorkspace.orderedTags.map(\.name)
        BusinessMenu("移动到（已选 \(ids.count) 篇）", systemImage: "folder") {
            moveFolderMenuOptions(for: ids, currentFolder: nil)
        }
        BusinessMenuOption(allStarred ? "取消全部收藏" : "全部收藏",
                           symbol: allStarred ? "star.slash" : "star") {
            setStarred(!allStarred, for: ids)
        }
        if !allTags.isEmpty {
            BusinessMenu("标签", systemImage: "tag") {
                batchTagMenuOptions(for: ids, selectedNotes: selectedNotes, allTags: allTags)
            }
        }
        NoteDirectoryIconMenu(icon: nil) { icon in
            for id in ids { notes.setNoteIcon(icon, for: id) }
            environment.feedback.show(FeedbackEvent(kind: .success, message: "已更新 \(ids.count) 篇笔记图标"))
        }
        Divider()
        BusinessMenuOption("取消多选", symbol: "xmark.circle") { multiSelectedNoteIDs = [] }
        Divider()
        BusinessMenuOption("移到垃圾桶（\(ids.count) 篇）", symbol: "trash", destructive: true) {
            trashNotes(ids)
        }
    }

    @ViewBuilder
    private func noteRowMenu(_ note: Note) -> some View {
        let isFloating = floatingNoteIDs.contains(note.id)
        BusinessMenuOption("打开笔记", symbol: "doc.text") { openNote(note.id) }
        BusinessMenuOption(isFloating ? "切到独立浮窗" : "打开独立浮窗", symbol: "rectangle.on.rectangle") {
            if isFloating { FloatingNoteWindowController.shared.bringToFront(noteID: note.id) }
            else { FloatingNoteWindowController.shared.open(noteID: note.id) }
        }
        BusinessMenuOption(note.favorite ? "取消收藏" : "收藏", symbol: note.favorite ? "star.slash" : "star") {
            notes.toggleFavorite(note.id)
        }
        Divider()
        BusinessMenu("移动到", systemImage: "folder") {
            moveFolderMenuOptions(for: [note.id], currentFolder: note.folder)
        }
        NoteDirectoryIconMenu(icon: note.icon) { notes.setNoteIcon($0, for: note.id) }
        Divider()
        BusinessMenuOption("复制笔记正文", symbol: "doc.on.doc") { environment.copyTipTapNoteBody(note) }
        BusinessMenu("导出笔记", systemImage: "square.and.arrow.up") {
            ForEach(TipTapNoteExportFormat.allCases, id: \.self) { format in
                BusinessMenuOption(format.menuTitle) { environment.exportTipTapNote(note, as: format) }
            }
        }
        if note.hasPreservedRichContent {
            BusinessMenuOption("创建纯文本副本", symbol: "doc.plaintext") { _ = notes.createPlainTextCopy(note.id) }
        }
        Divider()
        BusinessMenuOption("移到垃圾桶", symbol: "trash", destructive: true) { environment.trashTipTapNote(note.id) }
    }

    private func moveNotes(_ ids: Set<UUID>, to folder: String) {
        for id in ids { notes.moveNoteToFolder(id, named: folder) }
        notes.expandAncestors(ofFolderNamed: folder)
        if ids.count > 1 {
            environment.feedback.show(FeedbackEvent(kind: .success, message: "已将 \(ids.count) 篇笔记移到「\(folder)」"))
        }
    }

    private func setStarred(_ starred: Bool, for ids: Set<UUID>) {
        for id in ids {
            guard let note = notes.note(id), note.deletedAt == nil, note.favorite != starred else { continue }
            notes.toggleFavorite(id)
        }
        if ids.count > 1 {
            environment.feedback.show(FeedbackEvent(kind: .success, message: starred ? "已收藏 \(ids.count) 篇笔记" : "已取消收藏 \(ids.count) 篇笔记"))
        }
    }

    private func toggleTag(_ tag: String, presentOnAll: Bool, for ids: Set<UUID>) {
        for id in ids {
            guard let note = notes.note(id), note.deletedAt == nil else { continue }
            if presentOnAll {
                if note.tags.contains(tag) { notes.removeTag(tag, from: id) }
            } else {
                if !note.tags.contains(tag) { notes.addTag(tag, to: id) }
            }
        }
        if ids.count > 1 {
            environment.feedback.show(FeedbackEvent(kind: .success, message: presentOnAll ? "已从 \(ids.count) 篇笔记移除标签「\(tag)」" : "已为 \(ids.count) 篇笔记添加标签「\(tag)」"))
        }
    }

    private func trashNotes(_ ids: Set<UUID>) {
        multiSelectedNoteIDs = []
        environment.trashTipTapNotes(ids)
    }
}
