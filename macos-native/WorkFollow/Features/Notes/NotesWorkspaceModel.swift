import Combine
import Foundation

enum NoteDirectoryFilter: String, CaseIterable {
    case all = "全部", starred = "星标", recent = "最近"
}

enum NoteWorkspaceCanvasMode: Equatable {
    case editor
    case activity
    case checklists

    var shortTitle: String {
        switch self {
        case .editor: "笔记"
        case .activity: "动态"
        case .checklists: "检查项"
        }
    }

    var fullTitle: String {
        switch self {
        case .editor: "笔记"
        case .activity: "笔记动态"
        case .checklists: "散落检查项"
        }
    }
}

enum NoteDirectoryOrder: String {
    case recentlyEdited, title
}

enum NoteDirectoryDensity: String {
    case tree, cards
}

struct NoteDirectoryOptions: Equatable {
    var filter: NoteDirectoryFilter = .all
    var tag: String?
    var order: NoteDirectoryOrder = .recentlyEdited
    var starsFirst = true
    var density = NoteDirectoryDensity.tree
    var isFiltered: Bool { filter != .all || tag != nil }
}

/// Notes are `Task(kind: .note)` now. This model is the Notes-page projection:
/// it keeps the folder and linked-task API used by the view, while every
/// read and write goes through the same task store and history as the task page.
@MainActor
final class NotesWorkspaceModel: ObservableObject {
    struct DirectoryNote: Equatable {
        let id: UUID
        let title: String
        let folder: String
        let icon: String?
        let favorite: Bool
        let tags: [String]
        let updatedAt: Date
        let deletedAt: Date?

        init?(_ task: Task?) {
            guard let task, task.isNoteTask else { return nil }
            id = task.id
            title = task.title
            folder = task.note?.folder ?? NoteFolderTree.unfiledName
            icon = task.note?.icon
            favorite = task.note?.isFavorite == true
            tags = task.tags
            updatedAt = task.updatedAt
            deletedAt = task.deletedAt
        }
    }

    private(set) var directoryRevision = 0
    private(set) var directoryNotes: [DirectoryNote] = []
    private(set) var noteTagCounts: [String: Int] = [:]
    @Published var directoryFilter = NoteDirectoryFilter.all
    @Published var directoryTag: String?
    @Published var canvasMode: NoteWorkspaceCanvasMode = .editor
    /// 从「笔记动态 / 散落检查项」点进具体笔记时记录来源画布，供顶栏一键返回与 ⌘[ 直达。
    @Published var returnHub: NoteWorkspaceCanvasMode?
    private var returnHubNoteID: UUID?
    private var directorySortUpdate: _Concurrency.Task<Void, Never>?
    private(set) var folderNodes: [NoteFolderNode] = []
    private(set) var trashCount = 0
    private var directoryOffsets: [UUID: Int] = [:]
    let checklistIndex = NoteChecklistIndex()
    private var checklistIndexReady = false
    private var checklistWarmupTask: _Concurrency.Task<Void, Never>?
    private var dirtyChecklistNoteIDs: Set<UUID> = []
    @Published private(set) var checklistIndexVersion = 0
    private var activityCache: [NoteActivityRange: (revision: Int, dayStart: Date, groups: [NoteActivityDayGroup])] = [:]
    let directoryRowChanges = PassthroughSubject<[DirectoryNote], Never>()
    let folderMetadataChanges = PassthroughSubject<Void, Never>()
    private var mostRecentlyDeletedID: UUID?
    private var pathsByFolderName: [String: [String]] = [:]

    @Published private(set) var revealRequest: UUID?
    /// 搜索面板打开笔记后的一次性定位请求；消费后清空。
    @Published private(set) var searchRevealRequest: SearchRevealRequest?
    let visitHistory = NoteVisitHistory()

    func openFromHub(_ hub: NoteWorkspaceCanvasMode, noteID: UUID, query: String? = nil, blockID: UUID? = nil) {
        guard hub != .editor else {
            reveal(noteID)
            return
        }
        visitHistory.selectHub(hub)
        returnHub = hub
        returnHubNoteID = noteID
        reveal(noteID)
        visitHistory.select(noteID)
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || blockID != nil {
            requestSearchReveal(noteID: noteID, query: query, blockID: blockID)
        } else if let blockID {
            requestSearchReveal(noteID: noteID, query: "", blockID: blockID)
        }
    }

    @discardableResult
    func returnToHub() -> Bool {
        guard let hub = returnHub, hub != .editor else { return false }
        returnHub = nil
        returnHubNoteID = nil
        if visitHistory.peek(by: -1, available: isNoteAvailable)?.hubMode == hub {
            _ = visitHistory.move(by: -1, available: isNoteAvailable)
        } else {
            visitHistory.selectHub(hub)
        }
        canvasMode = hub
        return true
    }

    func clearReturnHub() {
        if returnHub != nil { returnHub = nil }
        returnHubNoteID = nil
    }

    var shouldBackCommandReturnToHub: Bool {
        guard let hub = returnHub, hub != .editor, canvasMode == .editor else { return false }
        return returnHubNoteID == nil || selectedID == returnHubNoteID
    }

    func openHub(_ hub: NoteWorkspaceCanvasMode) {
        guard hub != .editor else {
            canvasMode = .editor
            return
        }
        clearReturnHub()
        visitHistory.selectHub(hub)
        canvasMode = hub
    }

    func reveal(_ id: UUID) {
        if let note = note(id), note.deletedAt == nil { expandAncestors(ofFolderNamed: note.folder) }
        folderFilter = nil
        selectedID = id
        canvasMode = .editor
        revealRequest = UUID()
    }

    func requestSearchReveal(noteID: UUID, query: String, blockID: UUID? = nil) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || blockID != nil else { return }
        if let note = note(noteID), note.deletedAt == nil { expandAncestors(ofFolderNamed: note.folder) }
        if selectedID == noteID, let blockID { visitHistory.locate(blockID, in: noteID) }
        canvasMode = .editor
        searchRevealRequest = SearchRevealRequest(targetID: noteID, query: trimmed, blockID: blockID)
    }

    func isNoteAvailable(_ id: UUID) -> Bool {
        guard let note = note(id) else { return false }
        return note.deletedAt == nil
    }

    func canStepVisit(by offset: Int) -> Bool {
        if offset == -1 && shouldBackCommandReturnToHub { return true }
        return visitHistory.peek(by: offset, available: isNoteAvailable) != nil
    }

    func visitTargetTitle(by offset: Int) -> String? {
        if offset == -1 && shouldBackCommandReturnToHub, let hub = returnHub {
            return hub.fullTitle
        }
        guard let visit = visitHistory.peek(by: offset, available: isNoteAvailable) else { return nil }
        switch visit.destination {
        case .activity: return NoteWorkspaceCanvasMode.activity.fullTitle
        case .checklists: return NoteWorkspaceCanvasMode.checklists.fullTitle
        case .note(let id, _):
            let title = note(id)?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return title.isEmpty ? "未命名笔记" : title
        }
    }

    func moveVisit(by offset: Int, openFloating: ((NoteVisitHistory.Visit) -> Bool)? = nil) {
        guard let visit = visitHistory.move(by: offset, available: isNoteAvailable) else { return }
        switch visit.destination {
        case .activity:
            clearReturnHub()
            searchRevealRequest = nil
            canvasMode = .activity
        case .checklists:
            clearReturnHub()
            searchRevealRequest = nil
            canvasMode = .checklists
        case .note(let noteID, let blockID):
            clearReturnHub()
            if openFloating?(visit) == true { return }
            reveal(noteID)
            searchRevealRequest = blockID.map { SearchRevealRequest(targetID: noteID, query: "", blockID: $0) }
        }
    }

    func consumeSearchReveal(for noteID: UUID) -> SearchRevealRequest? {
        guard let request = searchRevealRequest, request.targetID == noteID else { return nil }
        searchRevealRequest = nil
        return request
    }
    private let taskWorkspace: TaskWorkspaceModel
    private let clock: () -> Date
    private let layoutDefaults: UserDefaults?
    private static let aiPaneVisibleDefaultsKey = "notes.ai.paneVisible"
    private static let expandedFoldersDefaultsKey = "notes.expandedFolders"
    private var savedFolders: [String]
    private var folderRecords: [NoteFolderMeta]
    private var taskSubscription: AnyCancellable?

    /// 笔记页右侧 AI 栏的展开状态：纯界面状态，随布局偏好一起保存。
    @Published var aiPaneVisible = false {
        didSet {
            layoutDefaults?.set(aiPaneVisible, forKey: Self.aiPaneVisibleDefaultsKey)
        }
    }

    /// 树里展开的文件夹 ID 属于布局偏好，单独保存。
    @Published var expandedFolderIDs: Set<String> = [] {
        didSet {
            layoutDefaults?.set(Array(expandedFolderIDs).sorted(),
                                forKey: Self.expandedFoldersDefaultsKey)
        }
    }

    /// 目录栏宽度：用户拖动后的值单独持久化（2026-11-08 起与任务列表宽度解耦，
    /// 笔记树用不着 320 那么宽）。有效宽度 = max(用户值, 层级需要值)：层级变深
    /// 自动加宽、删掉深层文件夹自动缩回，不会一直撑大；上限见 notesTreeMaximum。
    @Published private(set) var treePaneWidth: CGFloat = WFMetrics.notesTreePreferred

    private static let treePaneWidthDefaultsKey = "notes.treePaneWidth"

    func setTreePaneWidth(_ width: CGFloat) {
        guard width.isFinite else { return }
        let clamped = min(max(width, WFMetrics.notesTreeMinimum), WFMetrics.notesTreeMaximum)
        guard clamped != treePaneWidth else { return }
        treePaneWidth = clamped
        layoutDefaults?.set(Double(clamped), forKey: Self.treePaneWidthDefaultsKey)
    }

    /// 目录树当前**可见**的最大层级：「未归档」/ 顶层文件夹 = 0，其下笔记 = 1，
    /// 子文件夹 = 1、孙笔记 = 2……折叠的子树不计入需要的宽度。
    var requiredTreePaneWidth: CGFloat {
        var hidden = Set<String>()
        var deepest = 0
        for node in folderNodes {
            if let parent = node.parentID, hidden.contains(parent) {
                hidden.insert(node.id)
                continue
            }
            deepest = max(deepest, node.depth)
            if !isFolderExpanded(node.id) { hidden.insert(node.id) }
        }
        // 文件夹下还挂着笔记，比最深的文件夹再深一级。
        let levels = deepest + 1
        return min(WFMetrics.notesTreeMinimum
            + CGFloat(max(0, levels - 1)) * WFMetrics.notesTreeDepthStep,
            WFMetrics.notesTreeMaximum)
    }

    /// 布局实际使用的宽度：拖窄的权利保留（层级浅时可以一直窄下去），
    /// 层级深了按需要放宽，但任何来源都不越过上限。
    var effectiveTreePaneWidth: CGFloat {
        min(max(treePaneWidth, requiredTreePaneWidth), WFMetrics.notesTreeMaximum)
    }

    private func loadTreePaneWidth() {
        guard let stored = layoutDefaults?.object(forKey: Self.treePaneWidthDefaultsKey) as? Double
        else { return }
        treePaneWidth = min(max(CGFloat(stored), WFMetrics.notesTreeMinimum),
                            WFMetrics.notesTreeMaximum)
    }

    var currentClock: Date { clock() }
    var calendar: Calendar { taskWorkspace.calendar }

    func isFolderExpanded(_ id: String) -> Bool { expandedFolderIDs.contains(id) }

    func setFolderExpanded(_ id: String, _ expanded: Bool) {
        guard isFolderExpanded(id) != expanded else { return }
        if expanded { expandedFolderIDs.insert(id) } else { expandedFolderIDs.remove(id) }
    }

    func collapseAllFolders() {
        guard !expandedFolderIDs.isEmpty else { return }
        expandedFolderIDs = []
    }

    func expandAllFolders() {
        var all = Set(folderNodes.map(\.id))
        all.insert(NoteFolderTree.unfiledNodeID)
        if all != expandedFolderIDs { expandedFolderIDs = all }
    }

    /// 仅展开指定文件夹及其祖先链，收起其余目录，避免左侧树越展越长。
    func collapseAllExceptFolder(named name: String?) {
        guard let name else {
            collapseAllFolders()
            return
        }
        if name == NoteFolderTree.unfiledName {
            let next: Set<String> = [NoteFolderTree.unfiledNodeID]
            if next != expandedFolderIDs { expandedFolderIDs = next }
            return
        }
        guard let record = folderRecords.first(where: { $0.name == name }) else {
            collapseAllFolders()
            return
        }
        var next: Set<String> = [record.id]
        var cursor = record.parentID
        while let current = cursor, next.insert(current).inserted {
            cursor = folderRecords.first(where: { $0.id == current })?.parentID
        }
        if next != expandedFolderIDs { expandedFolderIDs = next }
    }

    /// 打开某一篇笔记时，把它的父文件夹链全部展开（单击文件夹本身不改正文）。
    func expandAncestors(ofFolderNamed name: String) {
        if name == NoteFolderTree.unfiledName {
            setFolderExpanded(NoteFolderTree.unfiledNodeID, true)
            return
        }
        guard let record = folderRecords.first(where: { $0.name == name }) else { return }
        var next = expandedFolderIDs
        var seen: Set<String> = [record.id]
        var cursor = record.parentID
        while let current = cursor, seen.insert(current).inserted {
            next.insert(current)
            cursor = folderRecords.first(where: { $0.id == current })?.parentID
        }
        next.insert(record.id)
        if next != expandedFolderIDs { expandedFolderIDs = next }
    }

    /// Standalone initializer used by notes-only tests and previews. The app
    /// injects its shared `TaskWorkspaceModel` through the initializer below.
    init(initialNotes: [Note] = [], folders: [String] = [],
         folderMetadata: [NoteFolderMeta] = [], clock: @escaping () -> Date = Date.init,
         layoutDefaults: UserDefaults? = nil) {
        self.clock = clock
        self.layoutDefaults = layoutDefaults
        taskWorkspace = TaskWorkspaceModel(clock: clock, seedDemoData: false,
                                          initialTasks: initialNotes.map { $0.migratedTask() })
        savedFolders = folders
        folderRecords = folderMetadata
        bootstrapFolders(initialNotes: initialNotes)
        bindTaskWorkspace()
        aiPaneVisible = layoutDefaults?.object(forKey: Self.aiPaneVisibleDefaultsKey) as? Bool ?? false
        loadTreePaneWidth()
        if let stored = layoutDefaults?.stringArray(forKey: Self.expandedFoldersDefaultsKey) {
            expandedFolderIDs = Set(stored)
        } else {
            // 新笔记默认落在「未归档」，首次进入必须展开，否则刚建的笔记看不见。
            expandedFolderIDs = [NoteFolderTree.unfiledNodeID]
        }
    }

    init(taskWorkspace: TaskWorkspaceModel, folders: [String] = [],
         folderMetadata: [NoteFolderMeta] = [], clock: @escaping () -> Date = Date.init,
         layoutDefaults: UserDefaults? = nil) {
        self.clock = clock
        self.taskWorkspace = taskWorkspace
        self.layoutDefaults = layoutDefaults
        savedFolders = folders
        folderRecords = folderMetadata
        bootstrapFolders(initialNotes: taskWorkspace.noteTasks.map(Note.init(task:)))
        bindTaskWorkspace()
        aiPaneVisible = layoutDefaults?.object(forKey: Self.aiPaneVisibleDefaultsKey) as? Bool ?? false
        loadTreePaneWidth()
        if let stored = layoutDefaults?.stringArray(forKey: Self.expandedFoldersDefaultsKey) {
            expandedFolderIDs = Set(stored)
        } else {
            // 新笔记默认落在「未归档」，首次进入必须展开，否则刚建的笔记看不见。
            expandedFolderIDs = [NoteFolderTree.unfiledNodeID]
        }
    }

    private func bootstrapFolders(initialNotes: [Note]) {
        let allNames = savedFolders + folderRecords.map(\.name) + initialNotes.map(\.folder)
        var knownNames = Set(folderRecords.map(\.name))
        for name in allNames where name != "未归档" && knownNames.insert(name).inserted {
            folderRecords.append(NoteFolderMeta(id: UUID().uuidString, parentID: nil,
                                                name: name, sortOrder: folderRecords.count,
                                                createdAt: nil, updatedAt: nil))
        }
        // 迁移快照里的 parentId 可能悬空或成环；读档后统一清洗一次，
        // 后面所有树遍历与展开操作都能假定父链无环。
        folderRecords = NoteFolderTree.sanitized(folderRecords)
        refreshFolderDirectory()
    }

    private func bindTaskWorkspace() {
        refreshNoteDirectory()
        taskSubscription = taskWorkspace.taskChanges.sink { [weak self] changes in
            self?.applyTaskChanges(changes)
        }
    }

    private func applyTaskChanges(_ changes: TaskChangeSet) {
        let noteChanges = changes.entries.filter { $0.before?.isNoteTask == true || $0.after?.isNoteTask == true }
        let changedRows = noteChanges.compactMap { entry -> (before: DirectoryNote?, after: DirectoryNote?)? in
            let before = DirectoryNote(entry.before), after = DirectoryNote(entry.after)
            return before == after ? nil : (before, after)
        }
        let reordered = changes.order.map { ids in
            ids.filter { directoryOffsets[$0] != nil } != directoryNotes.map(\.id)
        } ?? false
        let structural = changedRows.contains {
            $0.before == nil || $0.after == nil || $0.before?.folder != $0.after?.folder
                || $0.before?.deletedAt != $0.after?.deletedAt
                || $0.before?.favorite != $0.after?.favorite || $0.before?.tags != $0.after?.tags
        }
        if reordered || structural {
            refreshNoteDirectory()
            if structural, changedRows.contains(where: {
                implicitFolder(of: $0.before) != implicitFolder(of: $0.after)
            }) {
                folderMetadataChanges.send(())
            }
        } else if !changedRows.isEmpty {
            let rows = changedRows.compactMap(\.after)
            for row in rows {
                if let index = directoryOffsets[row.id] { directoryNotes[index] = row }
            }
            directoryRowChanges.send(rows)
            if changedRows.contains(where: { $0.before?.updatedAt != $0.after?.updatedAt }) {
                scheduleDirectorySort()
            }
        }
        if reordered || !noteChanges.isEmpty {
            if checklistIndexReady {
                for entry in noteChanges {
                    if let after = entry.after, after.isNoteTask {
                        checklistIndex.update(note: Note(task: after))
                    } else if let before = entry.before, before.isNoteTask {
                        checklistIndex.remove(noteID: before.id)
                    }
                }
            } else if checklistWarmupTask != nil {
                for entry in noteChanges {
                    if let id = entry.after?.id ?? entry.before?.id {
                        dirtyChecklistNoteIDs.insert(id)
                    }
                }
            }
            activityCache.removeAll(keepingCapacity: true)
            revision += 1
        }
    }

    private func implicitFolder(of note: DirectoryNote?) -> String? {
        guard let note, note.deletedAt == nil, note.folder != NoteFolderTree.unfiledName,
              !savedFolders.contains(note.folder), !folderRecords.contains(where: { $0.name == note.folder }) else { return nil }
        return note.folder
    }

    private func refreshNoteDirectory() {
        directoryNotes = taskWorkspace.noteTasks.compactMap { DirectoryNote($0) }
        noteTagCounts = [:]
        for note in directoryNotes where note.deletedAt == nil {
            for tag in note.tags { noteTagCounts[tag, default: 0] += 1 }
        }
        if let directoryTag, noteTagCounts[directoryTag] == nil { self.directoryTag = nil }
        directoryOffsets = Dictionary(uniqueKeysWithValues: directoryNotes.enumerated().map { ($0.element.id, $0.offset) })
        let deleted = directoryNotes.compactMap { note in note.deletedAt.map { (note.id, $0) } }
        trashCount = deleted.count
        mostRecentlyDeletedID = deleted.max(by: { $0.1 < $1.1 })?.0
        directoryRevision += 1
    }

    private func scheduleDirectorySort() {
        directorySortUpdate?.cancel()
        directorySortUpdate = _Concurrency.Task { [weak self] in
            do { try await _Concurrency.Task.sleep(for: .milliseconds(500)) }
            catch { return }
            guard let self else { return }
            directoryRevision += 1
            objectWillChange.send()
        }
    }

    func matchingDirectoryRows(_ options: NoteDirectoryOptions) -> [DirectoryNote] {
        let since = clock().addingTimeInterval(-7 * 24 * 60 * 60)
        return directoryNotes.filter { row in
            row.deletedAt == nil &&
            (options.tag == nil || row.tags.contains(options.tag ?? "")) &&
            (options.filter != .starred || row.favorite) &&
            (options.filter != .recent || row.updatedAt >= since)
        }
    }

    func orderedDirectoryRows(_ options: NoteDirectoryOptions) -> [DirectoryNote] {
        matchingDirectoryRows(options).sorted { left, right in
            if options.starsFirst, left.favorite != right.favorite { return left.favorite }
            if options.order == .recentlyEdited, left.updatedAt != right.updatedAt {
                return left.updatedAt > right.updatedAt
            }
            let order = left.title.localizedStandardCompare(right.title)
            if order != .orderedSame { return order == .orderedAscending }
            return left.id.uuidString < right.id.uuidString
        }
    }

    private func refreshFolderDirectory() {
        folderNodes = NoteFolderTree.nodes(from: folderRecords)
        var pathsByID: [String: [String]] = [:]
        pathsByFolderName = [:]
        for folder in folderNodes {
            let path = (folder.parentID.flatMap { pathsByID[$0] } ?? []) + [folder.name]
            pathsByID[folder.id] = path
            pathsByFolderName[folder.name] = path
        }
        directoryRevision += 1
    }

    private func foldersDidChange() {
        refreshFolderDirectory()
        folderMetadataChanges.send(())
        revision += 1
    }

    @Published var selectedID: UUID? {
        didSet {
            if let selectedID, let note = note(selectedID), note.deletedAt == nil { visitHistory.select(selectedID) }
        }
    }
    @Published var folderFilter: String?
    var folders: [String] {
        let names = Array(Set(savedFolders + folderRecords.map(\.name)
                              + directoryNotes.filter { $0.deletedAt == nil }.map(\.folder)))
            .filter { $0 != "未归档" }
        let orderByName = Dictionary(folderRecords.map { ($0.name, $0.sortOrder) },
                                     uniquingKeysWith: { current, _ in current })
        return names.sorted { lhs, rhs in
            let left = orderByName[lhs] ?? Int.max
            let right = orderByName[rhs] ?? Int.max
            if left != right { return left < right }
            return lhs.localizedCompare(rhs) == .orderedAscending
        }
    }
    var folderMetadataForPersistence: [NoteFolderMeta] {
        let recordsByName = Dictionary(folderRecords.map { ($0.name, $0) },
                                       uniquingKeysWith: { current, _ in current })
        let ordered = folders.enumerated().map { index, name in
            var record = recordsByName[name]
                ?? NoteFolderMeta(id: UUID().uuidString, parentID: nil, name: name,
                                  sortOrder: index, createdAt: nil, updatedAt: nil)
            record.sortOrder = index
            return record
        }
        return NoteFolderTree.sanitized(ordered)
    }

    func folderID(named name: String) -> String? {
        folderRecords.first { $0.name == name }?.id
    }

    // MARK: - 文件夹层级

    var folderRecordsForTree: [NoteFolderMeta] { folderRecords }

    func folderName(forNodeID id: String) -> String? {
        folderRecords.first { $0.id == id }?.name
    }

    /// 正文面包屑：从根到当前文件夹的完整路径（含自己）。
    func folderPath(named name: String) -> [String] {
        pathsByFolderName[name] ?? [name]
    }

    /// 树里某个文件夹直属的笔记，按正文和标题搜索。
    func notes(inFolderNamed name: String, query: String) -> [Note] {
        rows(trash: false, query: query, folder: name)
    }

    /// 把文件夹挂到另一个文件夹下（nil = 根目录）。禁止挂到自己或自己的后代。
    @discardableResult
    func moveFolder(id: String, under parentID: String?) -> Bool {
        moveFolder(id: id, to: parentID.map(NoteFolderPlacement.inside) ?? .root)
    }

    @discardableResult
    func moveFolder(id: String, to placement: NoteFolderPlacement) -> Bool {
        let sorted = folderRecords.sorted(by: NoteFolderTree.orderedBefore)
        guard let oldIndex = sorted.firstIndex(where: { $0.id == id }) else { return false }
        var folder = sorted[oldIndex]
        var reordered = sorted
        reordered.remove(at: oldIndex)

        let newParent: String?
        let newIndex: Int
        switch placement {
        case .inside(let parent):
            guard reordered.contains(where: { $0.id == parent }) else { return false }
            newParent = parent
            newIndex = folder.parentID == parent ? oldIndex : reordered.count
        case .before(let sibling), .after(let sibling):
            guard let index = reordered.firstIndex(where: { $0.id == sibling }) else { return false }
            newParent = reordered[index].parentID
            newIndex = placement == .after(sibling) ? index + 1 : index
        case .root:
            newParent = nil
            newIndex = reordered.count
        }
        guard NoteFolderTree.canMove(folderID: id, under: newParent, in: folderRecords) else { return false }
        folder.parentID = newParent
        reordered.insert(folder, at: newIndex)
        if let newParent { expandedFolderIDs.insert(newParent) }
        guard reordered != sorted else { return true }
        for index in reordered.indices { reordered[index].sortOrder = index }
        folderRecords = reordered
        foldersDidChange()
        return true
    }

    func setFolderIcon(_ icon: String?, for id: String) {
        guard let index = folderRecords.firstIndex(where: { $0.id == id }),
              folderRecords[index].icon != icon else { return }
        folderRecords[index].icon = icon
        foldersDidChange()
    }

    /// 文件夹名称字体颜色（#rrggbb）；nil 恢复主题默认墨色。
    func setFolderNameColor(_ hex: String?, for id: String) {
        guard let index = folderRecords.firstIndex(where: { $0.id == id }),
              folderRecords[index].nameColorHex != hex else { return }
        folderRecords[index].nameColorHex = hex
        foldersDidChange()
    }

    func setNoteIcon(_ icon: String?, for id: UUID) {
        taskWorkspace.editNote(id) { task in
            var metadata = task.note ?? TaskNoteMetadata()
            metadata.icon = icon
            task.note = metadata
        }
    }

    func setNoteCover(_ cover: String?, position: Double? = nil, for id: UUID) {
        taskWorkspace.editNote(id) { task in
            var metadata = task.note ?? TaskNoteMetadata()
            metadata.cover = cover
            metadata.coverPosition = position.flatMap { $0.isFinite ? min(100, max(0, $0)) : nil }
            task.note = metadata
        }
    }

    func tagChip(_ name: String) -> [String: String] {
        let color = taskWorkspace.tag(named: name)?.colorARGB
        return ["name": name, "color": color.map { String(format: "#%06X", $0 & 0xFFFFFF) } ?? ""]
    }

    func directoryPreview(for id: UUID) -> String {
        taskWorkspace.task(for: id)?.document.firstLinePreview ?? ""
    }

    func createdAt(for id: UUID) -> Date? {
        taskWorkspace.task(for: id)?.createdAt
    }

    private func ensureChecklistIndex() {
        guard !checklistIndexReady else { return }
        checklistWarmupTask?.cancel()
        checklistWarmupTask = nil
        dirtyChecklistNoteIDs.removeAll()
        checklistIndex.rebuild(from: notes)
        checklistIndexReady = true
    }

    /// 首次切入笔记页时在后台异步构建检查项索引，避免启动首帧在主线程同步全库物化正文。
    func warmChecklistIndexIfNeeded() {
        guard !checklistIndexReady, checklistWarmupTask == nil else { return }
        let snapshot = notes
        dirtyChecklistNoteIDs.removeAll()
        checklistWarmupTask = _Concurrency.Task { [weak self] in
            let built = await _Concurrency.Task.detached(priority: .utility) {
                NoteChecklistIndex.buildEntries(from: snapshot)
            }.value
            guard let self, !_Concurrency.Task.isCancelled, !self.checklistIndexReady else { return }
            let dirty = self.dirtyChecklistNoteIDs
            self.dirtyChecklistNoteIDs.removeAll()
            self.checklistIndex.installBuiltEntries(built, dirtyIDs: dirty, resolveNote: { self.note($0) })
            self.checklistIndexReady = true
            self.checklistWarmupTask = nil
            self.checklistIndexVersion += 1
        }
    }

    func cachedChecklistCounts() -> (pending: Int, stale: Int) {
        _ = checklistIndexVersion
        guard checklistIndexReady else { return (0, 0) }
        return checklistIndex.counts(now: clock(), calendar: calendar)
    }

    func cachedActivityGroups(for range: NoteActivityRange) -> [NoteActivityDayGroup]? {
        let today = calendar.startOfDay(for: clock())
        guard let cached = activityCache[range],
              cached.revision == revision,
              cached.dayStart == today else { return nil }
        return cached.groups
    }

    func storeActivityGroups(_ groups: [NoteActivityDayGroup], for range: NoteActivityRange, revision expectedRevision: Int) {
        guard expectedRevision == revision else { return }
        activityCache[range] = (revision: expectedRevision, dayStart: calendar.startOfDay(for: clock()), groups: groups)
    }

    func checklistSnapshot() -> NoteChecklistSnapshot {
        ensureChecklistIndex()
        return checklistIndex.snapshot(
            folderPath: { self.folderPath(named: $0) },
            now: clock(),
            calendar: calendar
        )
    }

    func checklistCounts() -> (pending: Int, stale: Int) {
        ensureChecklistIndex()
        return checklistIndex.counts(now: clock(), calendar: calendar)
    }

    func matchingTagChips(_ query: String) -> [[String: String]] {
        let matches = taskWorkspace.orderedTags.lazy.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
        }
        return matches.prefix(12).map { tagChip($0.name) }
    }

    /// 在指定父节点下新建子文件夹，返回新 ID；名字仍要求全局唯一。
    @discardableResult func addFolder(_ rawName: String, parentID: String?) -> String? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != NoteFolderTree.unfiledName, !folders.contains(name) else { return nil }
        let resolved = folderRecords.contains { $0.id == parentID } ? parentID : nil
        let record = NoteFolderMeta(id: UUID().uuidString, parentID: resolved,
                                    name: name, sortOrder: folderRecords.count,
                                    createdAt: nil, updatedAt: nil)
        savedFolders = folders + [name]
        folderRecords.append(record)
        if let resolved { expandedFolderIDs.insert(resolved) }
        foldersDidChange()
        return record.id
    }

    @discardableResult func addFolder(_ rawName: String) -> Bool {
        addFolder(rawName, parentID: nil) != nil
    }

    @discardableResult func renameFolder(_ old: String, to rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != "未归档", name != old, !folders.contains(name) else { return false }
        let folderID = self.folderID(named: old)
        if let index = folderRecords.firstIndex(where: { $0.name == old }) {
            folderRecords[index].name = name
        }
        savedFolders = folders.map { $0 == old ? name : $0 }
        for note in notes where note.folder == old {
            taskWorkspace.editNote(note.id, allowDeleted: true) { task in
                var meta = task.note ?? TaskNoteMetadata()
                meta.folder = name
                meta.folderID = folderID
                task.note = meta
            }
        }
        if folderFilter == old { folderFilter = name }
        foldersDidChange()
        return true
    }

    func removeFolder(_ name: String) {
        let removedID = folderRecords.first { $0.name == name }?.id
        savedFolders = folders.filter { $0 != name }
        for note in notes where note.folder == name {
            taskWorkspace.editNote(note.id, allowDeleted: true) { task in
                var meta = task.note ?? TaskNoteMetadata()
                meta.folder = "未归档"
                meta.folderID = nil
                task.note = meta
            }
        }
        folderRecords.removeAll { $0.name == name }
        // 子文件夹提升为根：笔记仍留在子文件夹里，不跟着回落到未归档。
        if let removedID {
            for index in folderRecords.indices where folderRecords[index].parentID == removedID {
                folderRecords[index].parentID = nil
            }
        }
        if folderFilter == name { folderFilter = "未归档" }
        foldersDidChange()
    }

    @Published private(set) var revision = 0
    var notes: [Note] {
        _ = revision
        return taskWorkspace.noteTasks.map(Note.init(task:))
    }
    func note(_ id: UUID) -> Note? {
        guard let task = taskWorkspace.task(for: id), task.isNoteTask else { return nil }
        return Note(task: task)
    }

    var selected: Note? { selectedID.flatMap(note) }

    func resolveBodyForOpening(_ document: NativeDocument) async {
        await _Concurrency.Task.detached(priority: .userInitiated) {
            _ = try? document.materialized()
        }.value
        if !_Concurrency.Task.isCancelled { revision += 1 }
    }

    func visibleNote(trash: Bool) -> Note? {
        if let selected, (selected.deletedAt != nil) == trash { return selected }
        let fallback = trash ? mostRecentlyDeletedID : directoryNotes.first { $0.deletedAt == nil }?.id
        return fallback.flatMap(note)
    }

    func rows(trash: Bool, query: String, folder: String?) -> [Note] {
        let filtered = notes.filter {
            ($0.deletedAt != nil) == trash &&
            (trash || folder == nil || $0.folder == folder) &&
            (query.isEmpty || $0.document.matches(query, prefix: $0.title))
        }
        return trash ? filtered.sorted { $0.deletedAt! > $1.deletedAt! } : filtered
    }

    func sort(_ order: NoteListSort) {
        _ = taskWorkspace.sortNotes(byTitle: order == .title)
    }

    func toggleFavorite(_ id: UUID) {
        edit(id) { $0.favorite.toggle() }
    }

    func setTags(_ tags: [String], for id: UUID) {
        guard let note = note(id), note.deletedAt == nil else { return }
        taskWorkspace.setTags(id, tags)
    }

    func addTag(_ tag: String, to id: UUID) {
        guard let note = note(id) else { return }
        setTags(note.tags + [tag], for: id)
    }

    func removeTag(_ tag: String, from id: UUID) {
        guard let note = note(id) else { return }
        setTags(note.tags.filter { $0 != tag }, for: id)
    }

    @discardableResult
    func create(folder: String? = nil, title: String = "", document: NativeDocument = .empty,
                select: Bool = true) -> UUID {
        let name = folder ?? "未归档"
        let id = taskWorkspace.createNote(title: title, document: document,
                                          folder: name, folderID: folderID(named: name)) ?? UUID()
        if select { selectedID = id }
        return id
    }

    /// 悬浮窗关闭时只丢弃“本次浮窗新建且仍未写任何内容”的笔记，
    /// 不把已有空笔记或已进垃圾桶的笔记一起清掉。
    @discardableResult
    func discardEmptyNote(_ id: UUID) -> Bool {
        guard let note = notes.first(where: { $0.id == id }),
              note.deletedAt == nil,
              note.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              note.document.isEmpty else { return false }
        taskWorkspace.discardNoteForCompensation(id)
        if selectedID == id { selectedID = nil }
        return true
    }

    func moveNoteToFolder(_ id: UUID, named folder: String) {
        let folderID = self.folderID(named: folder)
        taskWorkspace.editNote(id) { task in
            var meta = task.note ?? TaskNoteMetadata()
            meta.folder = folder
            meta.folderID = folderID
            task.note = meta
        }
    }

    @discardableResult
    func createFromTask(_ task: Task, children: [Task], clock: () -> Date) -> UUID {
        var blocks = task.document.blocks
        if !children.isEmpty {
            blocks.append(contentsOf: children.map {
                DocumentBlock(kind: .checklist($0.isClosed),
                              runs: [DocumentRun(text: $0.title.isEmpty ? "无标题" : $0.title)])
            })
        }
        if !task.tags.isEmpty {
            blocks.append(DocumentBlock(kind: .paragraph,
                                        runs: [DocumentRun(text: task.tags.map { "#" + $0 }.joined(separator: " "))]))
        }
        let noteID = taskWorkspace.createNote(title: task.title,
                                              document: NativeDocument(blocks: blocks),
                                              folder: "未归档") ?? UUID()
        taskWorkspace.editNote(noteID) { noteTask in
            noteTask.attachments = task.attachments
            var meta = noteTask.note ?? TaskNoteMetadata()
            meta.linkedTaskIDs = [task.id]
            noteTask.note = meta
        }
        selectedID = noteID
        return noteID
    }

    func discardCreatedNoteForUndo(_ id: UUID) {
        taskWorkspace.discardNoteForCompensation(id)
        if selectedID == id { selectedID = nil }
    }

    func restoreCreatedNoteForRedo(_ note: Note) {
        guard !notes.contains(where: { $0.id == note.id }) else { return }
        taskWorkspace.restoreNoteForCompensation(note)
        selectedID = note.id
    }

    func edit(_ id: UUID, _ mutation: (inout Note) -> Void) {
        taskWorkspace.editNote(id) { task in
            var note = Note(task: task)
            mutation(&note)
            // A rename from the CLI updates the same heading shown in the editor.
            if note.title != task.title, let heading = note.titleHeading, heading == task.note?.titleHeading {
                let renamed = note.headingWithCurrentTitle(heading)
                note.titleHeading = renamed
                if note.document.blocks.first?.id == heading.id { note.document.blocks[0] = renamed }
            }
            Self.apply(note: note, to: &task)
        }
    }

    /// An existing first heading keeps its identity and formatting in the body.
    func adoptEditorTitle(_ id: UUID) {
        guard let task = taskWorkspace.task(for: id), task.isNoteTask, task.deletedAt == nil,
              task.note?.titleHeading == nil,
              let heading = try? task.document.materialized().blocks.first, heading.kind == .heading(1) else { return }
        taskWorkspace.updateNoteText(id, title: heading.plainText.trimmingCharacters(in: .whitespacesAndNewlines),
                                     titleHeading: heading, document: nil)
    }

    func updateEditorDocument(_ id: UUID, _ document: NativeDocument) {
        let rows = document.blocks
        guard let heading = rows.first, heading.kind == .heading(1),
              let note = note(id), note.deletedAt == nil else { return }
        let body: NativeDocument?
        if note.usesBodyHeadingAsTitle(note.document.blocks.first) {
            body = document
        } else if rows.count > 1 || !note.document.isEmpty {
            body = NativeDocument(blocks: Array(rows.dropFirst()))
        } else {
            body = nil
        }
        taskWorkspace.updateNoteText(id, title: heading.plainText.trimmingCharacters(in: .whitespacesAndNewlines),
                                     titleHeading: heading, document: body)
    }

    private(set) var isSavingTipTapNote = false

    func saveTipTapNote(_ id: UUID, title: String, heading: DocumentBlock, document: NativeDocument) {
        isSavingTipTapNote = true
        defer { isSavingTipTapNote = false }
        taskWorkspace.updateNoteText(id, title: title, titleHeading: heading, document: document)
    }

    func bodyLine(_ line: Int, forEditorOf id: UUID) -> Int? {
        guard line > 0, let task = taskWorkspace.task(for: id), task.isNoteTask else { return nil }
        let note = Note(task: task)
        return note.usesBodyHeadingAsTitle(note.document.blocks.first) ? line : line - 1
    }

    /// 笔记正文的检查项/行内日期提醒写入。笔记即任务实体，落盘与通知排程
    /// 复用任务存储的同一条事务路径（`TaskReminderPlan` 扫描正文里带提醒的
    /// 检查项与普通段落，笔记任务同样在扫描范围内）。
    @discardableResult
    func setChecklistItemReminder(_ id: UUID, line: Int, at date: Date?) -> TaskActionResult {
        taskWorkspace.setChecklistItemReminder(id, line: line, at: date)
    }

    /// 在「散落检查项」聚合画布中原地切换某条检查项的勾选状态，同时无损保留原笔记的全部富文本结构。
    @discardableResult
    func toggleChecklistItem(noteID: UUID, blockID: UUID) -> Bool {
        guard let task = taskWorkspace.task(for: noteID),
              task.isNoteTask, task.deletedAt == nil,
              let document = try? task.document.materialized() else { return false }
        var rows = document.blocks
        guard let index = rows.firstIndex(where: { $0.id == blockID }),
              case .checklist(let checked) = rows[index].kind else { return false }
        rows[index].kind = .checklist(!checked)
        let updated = document.updatingChecklistRows(rows)
        return taskWorkspace.setDocument(noteID, updated).taskID != nil
    }

    /// 行内日期提醒：除写入块元数据外，还同步创建/更新关联待办任务
    /// （双向同步 + 可见出口，见 `TaskWorkspaceModel.setInlineDateReminder`）。
    @discardableResult
    func setInlineDateReminder(_ id: UUID, line: Int, at date: Date?) -> TaskActionResult {
        taskWorkspace.setInlineDateReminder(id, line: line, at: date)
    }

    private static func apply(note: Note, to task: inout Task) {
        task.title = note.title
        task.document = note.document
        task.attachments = note.attachments
        task.deletedAt = note.deletedAt
        var meta = task.note ?? TaskNoteMetadata()
        meta.folder = note.folder.isEmpty ? "未归档" : note.folder
        meta.folderID = note.folderID
        meta.isFavorite = note.favorite
        meta.icon = note.icon
        meta.cover = note.cover
        meta.coverPosition = note.coverPosition
        meta.linkedTaskIDs = note.linkedTaskIDs
        meta.titleHeading = note.titleHeading
        let storedChanged = note.storedOriginalContentForMigration != meta.storedOriginalContentForMigration
        let referenceChanged = note.deferredOriginalReference !== meta.deferredOriginalReference
        if storedChanged || referenceChanged {
            if let stored = note.storedOriginalContentForMigration {
                meta.adoptStoredOriginalContent(stored)
            } else if let reference = note.deferredOriginalReference {
                meta.deferOriginalContent(reference)
            } else {
                meta.adoptStoredOriginalContent(nil)
            }
        }
        task.note = meta
    }

    /// Note → task keeps the same id and body; the task page projection picks
    /// the row up again in its original list (or the inbox for `.notes`).
    @discardableResult
    func convertToTask(_ id: UUID) -> TaskActionResult {
        guard taskWorkspace.task(for: id)?.isNoteTask == true else { return .failure(.missingTask) }
        let result = taskWorkspace.setKind(id, .text)
        if result.taskID != nil, selectedID == id { selectedID = nil }
        return result
    }

    func delete(_ id: UUID) { _ = taskWorkspace.deleteNote(id); selectedID = nil }
    func restore(_ id: UUID) { _ = taskWorkspace.restoreNote(id); selectedID = nil }
    func purge(_ id: UUID) { _ = taskWorkspace.purgeNote(id); selectedID = nil }
    func emptyTrash() { _ = taskWorkspace.emptyNoteTrash(); selectedID = nil }

    // MARK: - 关联任务

    /// 打开关联任务的回调；由主线接 `taskWorkspace.select(id)`（必要时切换 destination）。
    var openTask: ((UUID) -> Void)?

    /// Flutter tasksLinkedToNote 语义：sourceNoteID 指向本笔记的未删除任务。
    func tasksLinkedToNote(_ note: Note) -> [Task] {
        taskWorkspace.tasks(fromNote: note.id)
    }

    /// 导入/迁移侧写入原始富文本 JSON；写入后该笔记进入受保护状态
    /// （MigrationSnapshot 属禁改文件，未来接入时调用这里）。
    func preserveOriginalContent(_ id: UUID, json: String) {
        taskWorkspace.editNote(id) { task in
            var meta = task.note ?? TaskNoteMetadata()
            meta.originalContentJson = json
            task.note = meta
        }
    }

    /// Flutter convertNoteToPlainText：显式创建可独立编辑的纯文本副本。
    /// 原导入笔记与其富文本源保持不动，副本成为当前选中笔记。
    /// 仅受保护（hasPreservedRichContent）的笔记可转换。
    @discardableResult
    func createPlainTextCopy(_ id: UUID) -> UUID? {
        guard let source = notes.first(where: { $0.id == id }),
              source.hasPreservedRichContent, (try? source.document.materialized()) != nil else { return nil }
        guard let copyID = taskWorkspace.createNote(
            title: notePlainTextCopyTitle(source.title),
            document: NativeDocument(plainText: notePlainTextBody(source.document)),
            folder: source.folder, folderID: source.folderID) else { return nil }
        selectedID = copyID
        return copyID
    }

    func createAIRewrite(_ text: String, request: NoteRewriteRequest, select: Bool = true) throws -> UUID {
        guard let source = notes.first(where: { $0.id == request.noteID && $0.deletedAt == nil }) else {
            throw AITaskError.sourceMissing
        }
        let body = DocumentMarkdownImporter.document(from: text) ?? NativeDocument(plainText: text)
        let link = DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "来源："),
            DocumentRun(text: request.title, marks: [.link(NativeResourceLink.note(source.id).url.absoluteString)])])
        guard let id = taskWorkspace.createNote(title: request.title + "（\(request.action.suffix)）",
            document: NativeDocument(blocks: [link] + body.blocks), folder: source.folder, folderID: source.folderID) else {
            throw AITaskError.sourceMissing
        }
        if select { selectedID = id }
        return id
    }
}

/// 页脚字数统计（对齐 Flutter：去掉全部空白后按 Unicode 码点/rune 计数）。
func noteWordCount(_ text: String) -> Int {
    text.filter { !$0.isWhitespace }.unicodeScalars.count
}

/// 纯文本副本标题（Flutter：“标题（纯文本副本）”；无标题时即“（纯文本副本）”）。
func notePlainTextCopyTitle(_ title: String) -> String {
    title.isEmpty ? "（纯文本副本）" : title + "（纯文本副本）"
}

/// 纯文本副本正文：只保留文字与换行，剥离附件占位符（对象替换符 U+FFFC）。
func notePlainTextBody(_ document: NativeDocument) -> String {
    document.plainText.replacingOccurrences(of: "\u{FFFC}", with: "")
}
