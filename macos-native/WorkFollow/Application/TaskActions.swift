import Foundation

enum TaskDropPlacement: Equatable {
    case before(UUID), after(UUID), childOf(UUID), rootBefore(UUID), rootAfter(UUID)

    var targetID: UUID {
        switch self {
        case let .before(id), let .after(id), let .childOf(id), let .rootBefore(id), let .rootAfter(id): id
        }
    }
}

/// 文本/笔记切到清单时需要提醒的结构数量：标题、引用、代码、分割线会保留，
/// 但不会变成检查事项，也不计入清单进度。纯段落与列表不算“受影响”。
struct ChecklistConversionImpact: Equatable {
    var affectedBlocks = 0
    var richTextBlocks = 0
    var requiresConfirmation: Bool { affectedBlocks > 0 }
}

final class TaskActions {
    private let store: WorkspaceStore
    private let clock: () -> Date
    private let calendar: Calendar
    private var knownListIDs: [String: UUID] = [:]
    private var knownTagIDs: [String: UUID] = [:]

    init(store: WorkspaceStore, clock: @escaping () -> Date = Date.init, calendar: Calendar = .current) {
        self.store = store
        self.clock = clock
        self.calendar = calendar
    }

    @discardableResult
    func create(title: String, list: TaskList = .inbox,
                schedule: TaskSchedule = TaskSchedule(),
                priority: TaskPriority = .none) -> TaskActionResult {
        guard !list.name.isEmpty, !store.archivedListNames.contains(list.name) else { return .failure(.invalidList) }
        let now = clock()
        var task = Task(id: UUID(), title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                        list: list, priority: priority, schedule: schedule,
                        parentID: nil, childOrder: 0, createdAt: now, updatedAt: now)
        task.listID = listReferenceID(list.name)
        store.commit(store.tasks + [task])
        return .success(task.id)
    }

    /// Notes share the task entity; they only differ by kind and note metadata.
    func createNote(title: String = "", document: NativeDocument = .empty,
                    folder: String = "未归档", folderID: String? = nil) -> TaskActionResult {
        let now = clock()
        var task = Task(id: UUID(), title: title, document: document,
                        list: .notes, priority: .none, schedule: TaskSchedule(),
                        parentID: nil, childOrder: 0, createdAt: now, updatedAt: now)
        task.kind = .note
        task.note = TaskNoteMetadata(folder: folder, folderID: folderID)
        if document.isLoaded, let tags = document.noteBlocks?.inlineTagNames, !tags.isEmpty {
            task.tagReferences = tagReferences(tags.sorted())
            task.tags = task.tagReferences?.map(\.name) ?? []
        }
        store.commit([task] + store.tasks)
        return .success(task.id)
    }

    func createCaptures(_ drafts: [QuickCaptureDraft]) -> [UUID] {
        var ids: [UUID] = []
        store.transaction {
            for draft in drafts {
                let result = createDraft(title: draft.title, list: draft.list, plan: draft.plan,
                    priority: draft.priority, tags: draft.tags, document: draft.document)
                if let id = result.taskID { ids.append(id) }
            }
        }
        return ids
    }

    func createAITasks(_ drafts: [AITaskDraft], request: AITaskRequest, list: String, sectionID: String?) -> [UUID] {
        var ids: [UUID] = []
        store.transaction {
            for draft in drafts {
                let result: TaskActionResult
                if case let .task(parentID) = request.source {
                    result = createChild(parentID, title: draft.title)
                    if let id = result.taskID {
                        _ = updateAttributes(id, priority: draft.priority)
                        _ = saveSchedule(draft.plan, to: .task(id))
                        _ = setDocument(id, draft.document(for: request))
                    }
                } else {
                    result = createDraft(title: draft.title, list: list, plan: draft.plan,
                        priority: draft.priority, tags: [], document: draft.document(for: request))
                    if let id = result.taskID, let sectionID { _ = setTaskSection(id, sectionID: sectionID) }
                }
                guard let id = result.taskID else { continue }
                switch request.source {
                case let .note(noteID): _ = setSourceNote(id, noteID)
                case let .meeting(meetingID): _ = edit(id) { $0.sourceMeetingID = meetingID }
                case .task: break
                }
                ids.append(id)
            }
        }
        return ids
    }

    /// 笔记选中文字建任务：与 createAITasks 同一事务/回链/正文惯例（来源段落
    /// 带可点回笔记的链接），但不去重——用户重复点击就重复创建，反馈与撤销
    /// 由工作区层统一处理。
    func createSelectionTasks(titles: [String], noteID: UUID, blockID: UUID? = nil) -> [UUID] {
        let noteTitle = store.task(noteID)?.title ?? ""
        let link = blockID.map { NativeResourceLink.noteSectionURL(noteID: noteID, headingID: $0) }
            ?? NativeResourceLink.note(noteID).url
        let source = NativeDocument(blocks: [DocumentBlock(kind: .paragraph, runs: [
            DocumentRun(text: "来源："),
            DocumentRun(text: noteTitle.isEmpty ? "笔记" : noteTitle,
                        marks: [.link(link.absoluteString)])])])
        var ids: [UUID] = []
        store.transaction {
            for title in titles {
                let result = createDocumentedTask(title: title, document: source)
                guard let id = result.taskID else { continue }
                _ = setSourceNote(id, noteID)
                ids.append(id)
            }
        }
        return ids
    }

    /// create 的带正文变体：选中建任务需要携带来源段落。
    private func createDocumentedTask(title: String, document: NativeDocument) -> TaskActionResult {
        guard !store.archivedListNames.contains(TaskList.inbox.name) else { return .failure(.invalidList) }
        let now = clock()
        var task = Task(id: UUID(), title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                        document: document, list: .inbox, priority: .none, schedule: TaskSchedule(),
                        parentID: nil, childOrder: 0, createdAt: now, updatedAt: now)
        task.listID = listReferenceID(TaskList.inbox.name)
        store.commit(store.tasks + [task])
        return .success(task.id)
    }

    @discardableResult
    func createChild(_ parentID: UUID, title: String = "") -> TaskActionResult {
        guard let parent = store.task(parentID) else { return .failure(.missingTask) }
        guard parent.deletedAt == nil else { return .failure(.deletedTask) }
        let now = clock()
        let order = (store.children(of: parentID, includingDeleted: true).map(\.childOrder).max() ?? -1) + 1
        var child = Task(id: UUID(), title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                         list: parent.list, priority: .none, schedule: TaskSchedule(),
                         parentID: parentID, childOrder: order, createdAt: now, updatedAt: now)
        child.listID = parent.listID
        store.commit(store.tasks + [child])
        return .success(child.id)
    }

    @discardableResult
    func setParent(_ id: UUID, parentID: UUID) -> TaskActionResult {
        guard let task = store.task(id), let parent = store.task(parentID) else {
            return .failure(.missingTask)
        }
        if let rejection = TaskParentPolicy.rejection(task: task, parent: parent, tasks: store.tasks) {
            return .failure(rejection)
        }
        guard task.parentID != parentID else { return .success(id) }

        let lastSiblingOrder = store.tasks.filter { $0.parentID == parentID }
            .map(\.childOrder).max() ?? -1
        let childOrder = lastSiblingOrder + 1
        var replacement = task
        replacement.parentID = parentID
        replacement.childOrder = childOrder
        replacement.list = parent.list
        replacement.listID = parent.listID
        replacement.updatedAt = clock()
        store.commit(store.tasks.map { $0.id == id ? replacement : $0 })
        return .success(id)
    }

    @discardableResult
    func createWeeklyTask(title: String, list: String, weekOf: Date) -> TaskActionResult {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return .failure(.missingTask) }
        var result: TaskActionResult = .failure(.missingTask)
        store.transaction {
            result = create(title: clean, list: TaskList(name: list))
            if let id = result.taskID { _ = planTasks([id], weekOf: weekOf) }
        }
        return result
    }

    @discardableResult
    func planTasks(_ ids: Set<UUID>, weekOf: Date) -> Int {
        let start = SummaryReviewBuilder.weekStart(of: weekOf, calendar: calendar)
        let key = TaskWeeklyPlanning.key(for: start, calendar: calendar)
        let selected = store.tasks.filter { ids.contains($0.id) && !$0.isClosed && !$0.isConverted
            && $0.deletedAt == nil && $0.skippedAt == nil && !store.archivedListNames.contains($0.list.name) }
        let roots = selected.filter { $0.parentID.map { !ids.contains($0) } ?? true }
        guard !roots.isEmpty else { return 0 }
        var snapshot = store.tasks
        let now = clock()
        var changedRoots = 0
        for root in roots {
            let oldWeek = root.weeklyPlanning?.currentWeek ?? root.schedule.dueAt.map { TaskWeeklyPlanning.key(for: $0, calendar: calendar) }
            guard oldWeek != key else { continue }
            var members: Set<UUID> = [root.id]
            var expanded = true
            while expanded {
                let previous = members
                for task in snapshot where task.parentID.map({ members.contains($0) }) == true && !task.isClosed {
                    let childWeek = task.weeklyPlanning?.currentWeek ?? task.schedule.dueAt.map { TaskWeeklyPlanning.key(for: $0, calendar: calendar) }
                    if childWeek == nil || childWeek == oldWeek { members.insert(task.id) }
                }
                expanded = members != previous
            }
            for index in snapshot.indices where members.contains(snapshot[index].id)
                && snapshot[index].deletedAt == nil && snapshot[index].skippedAt == nil {
                let original = snapshot[index]
                var planning = original.weeklyPlanning ?? TaskWeeklyPlanning()
                if planning.history.isEmpty, let due = original.schedule.dueAt {
                    planning.enter(TaskWeeklyPlanning.key(for: due, calendar: calendar), task: original, at: now)
                }
                planning.enter(key, task: original, at: now)
                snapshot[index].weeklyPlanning = planning
                if let due = original.schedule.dueAt {
                    let from = SummaryReviewBuilder.weekStart(of: due, calendar: calendar)
                    let days = calendar.dateComponents([.day], from: from, to: start).day ?? 0
                    snapshot[index].schedule.dueAt = ScheduleSemantics.shifted(due, byDays: days, calendar: calendar)
                    snapshot[index].schedule.dueEndAt = ScheduleSemantics.shifted(original.schedule.dueEndAt, byDays: days, calendar: calendar)
                    // Carrying a plan changes when to work, not the separately
                    // agreed delivery deadline.
                    snapshot[index].reminderAt = ScheduleSemantics.shifted(original.reminderAt, byDays: days, calendar: calendar)
                    if let occurrence = original.occurrenceKey {
                        snapshot[index].occurrenceOverride = .init(occurrence: occurrence,
                            actualSchedule: snapshot[index].schedule, outcome: .active)
                    }
                }
                snapshot[index].updatedAt = now
            }
            changedRoots += 1
        }
        if changedRoots > 0 { store.commit(snapshot) }
        return changedRoots
    }

    /// A weekly capture and its membership are one undo operation. Explicit
    /// dates stay explicit; only undated entries join the selected week.
    func createWeeklyCaptures(_ drafts: [QuickCaptureDraft], weekOf: Date) -> [UUID] {
        var ids: [UUID] = []
        store.transaction {
            ids = createCaptures(drafts)
            let undated = Set(ids.filter { store.task($0)?.schedule.dueAt == nil })
            _ = planTasks(undated, weekOf: weekOf)
        }
        return ids
    }

    /// Each task retains its own time, duration and reminder offsets. Moving
    /// a batch is one transaction, including its weekly history.
    func arrangeWeeklyTasks(_ ids: Set<UUID>, on day: Date?, weekOf: Date) -> Int {
        let candidates = store.tasks.filter { ids.contains($0.id) && !$0.isClosed && !$0.isConverted
            && $0.deletedAt == nil && $0.skippedAt == nil && !store.archivedListNames.contains($0.list.name) }
        var changed = 0
        store.transaction {
            for task in candidates {
                var schedule = task.schedule
                var reminder = task.reminderAt
                if let day {
                    let start = task.schedule.dueAt ?? calendar.startOfDay(for: day)
                    let distance = calendar.dateComponents([.day], from: calendar.startOfDay(for: start),
                        to: calendar.startOfDay(for: day)).day ?? 0
                    schedule.dueAt = TaskDateDraft.movingDay(start, to: day, calendar: calendar)
                    schedule.dueEndAt = ScheduleSemantics.shifted(task.schedule.dueEndAt, byDays: distance, calendar: calendar)
                    reminder = ScheduleSemantics.shifted(reminder, byDays: distance, calendar: calendar)
                } else {
                    schedule.dueAt = nil; schedule.dueEndAt = nil; schedule.hasTime = false
                }
                if schedule != task.schedule || reminder != task.reminderAt {
                    _ = saveTiming(task.id, schedule: schedule, reminder: reminder, frequency: task.recurrence,
                                   recurrenceRule: task.recurrenceRule, reminderOffsets: task.reminderOffsets)
                    changed += 1
                }
            }
            let planned = planTasks(Set(candidates.map(\.id)), weekOf: weekOf)
            changed = max(changed, planned)
        }
        return changed
    }

    @discardableResult
    func captureWeekPlan(weekOf: Date) -> Bool {
        let projection = WeeklyPlanProjection(weekStart: SummaryReviewBuilder.weekStart(of: weekOf, calendar: calendar), calendar: calendar)
        var snapshot = store.tasks
        var changed = false
        for index in snapshot.indices where projection.includes(snapshot[index]) {
            let task = snapshot[index]
            guard task.weeklyPlanning == nil else { continue }
            var planning = TaskWeeklyPlanning()
            let week = task.schedule.dueAt.map { TaskWeeklyPlanning.key(for: $0, calendar: calendar) } ?? projection.weekKey
            planning.enter(week, task: task, at: clock())
            snapshot[index].weeklyPlanning = planning
            changed = true
        }
        if changed { store.commit(snapshot, undoPolicy: .skip) }
        return changed
    }

    @discardableResult
    func complete(_ id: UUID, completedAt: Date? = nil) -> TaskActionResult {
        guard let task = store.task(id) else { return .failure(.missingTask) }
        guard task.deletedAt == nil else { return .failure(.deletedTask) }
        guard !task.isClosed else { return .failure(.alreadyCompleted) }
        if task.kind == .checklist,
           let summary = task.document.checklistSummary,
           summary.total > 0,
           summary.done < summary.total {
            return .failure(.checklistItemsIncomplete)
        }
        let now = completedAt ?? clock()
        let recordedAt = clock()
        var snapshot = store.tasks.map { original -> Task in
            var value = original
            if (value.id == id || value.parentID == id), value.deletedAt == nil,
               !value.isClosed && value.skippedAt == nil {
                if value.id == id, value.recurrence != .never, value.series == nil {
                    value.series = TaskSeries(task: value, calendar: calendar, now: now)
                    value.occurrenceKey = value.series?.initialKey
                }
                value.status = .completed
                if let key = value.occurrenceKey {
                    value.occurrenceOverride = OccurrenceOverride(occurrence: key,
                        actualSchedule: value.occurrenceOverride?.actualSchedule, outcome: .completed)
                }
                value.completedAt = now
                value.updatedAt = recordedAt
            }
            return value
        }
        // Only the directly completed recurrence starts a new occurrence.
        // Children carried by parent completion must not spawn separate chains.
        var resultID = id
        if task.recurrence != .never,
           let occurrence = makeNextOccurrence(of: task, completedAt: now) {
            if !snapshot.contains(where: { $0.id == occurrence.spawn.id }) { snapshot.append(occurrence.spawn) }
            snapshot += occurrence.children
            resultID = occurrence.spawn.id
        }
        // 子任务完成后父清单可能满足派生完成条件；与本次完成合成一步撤销。
        store.transaction {
            store.commit(snapshot)
            completeChecklistParent(of: id)
        }
        // The returned id points at the spawned occurrence so callers can move
        // the selection onto the next instance of the chain.
        return .success(resultID)
    }

    /// 最后一个未完成子任务完成后，父清单任务重新计算派生状态（P5-A4）。
    private func completeChecklistParent(of childID: UUID) {
        guard let child = store.task(childID), let parentID = child.parentID,
              let parent = store.task(parentID), parent.kind == .checklist,
              parent.deletedAt == nil, parent.skippedAt == nil, !parent.isClosed,
              let summary = parent.document.checklistSummary,
              summary.total > 0, summary.done == summary.total else { return }
        let hasOpenChild = store.children(of: parentID).contains {
            $0.deletedAt == nil && $0.skippedAt == nil && !$0.isClosed
        }
        guard !hasOpenChild else { return }
        _ = complete(parentID)
    }

    /// Builds the next occurrence for a completing or skipped recurring task
    /// (Flutter's _spawnNextRecurrence): due, deadline and reminder ride the
    /// recurrence delta, the count boundary is consumed, and the children come
    /// along as a fresh incomplete checklist whose own repeat rules are cleared.
    private func makeNextOccurrence(of task: Task, completedAt: Date) -> (spawn: Task, children: [Task])? {
        let series = task.series ?? TaskSeries(task: task, calendar: calendar, now: completedAt)
        let key = task.occurrenceKey ?? series.initialKey
        let dueBase = key.nominalDate
        var rule = task.recurrenceRule ?? series.rule
        let base = rule.base == .completionDate
            ? TaskDateDraft.movingDay(task.schedule.dueAt ?? dueBase, to: completedAt, calendar: calendar)
            : dueBase
        rule.monthDay = rule.monthDay ?? calendar.component(.day, from: base)
        guard var next = rule.nextOccurrence(after: base, frequency: task.recurrence, calendar: calendar) else { return nil }
        var nextOrdinal = key.ordinal + 1
        let excludedOrdinals = Set(series.excludedOrdinals ?? []).union(store.tasks.compactMap { value -> Int? in
            guard let occurrence = value.occurrenceKey, occurrence.seriesID == series.id,
                  !value.isActiveSeriesOccurrence else { return nil }
            return occurrence.ordinal
        })
        while excludedOrdinals.contains(nextOrdinal) {
            rule = rule.following
            if task.recurrence == .ebbinghaus {
                rule.ebbinghausStep = (rule.ebbinghausStep ?? max(0, rule.interval - 1)) + 1
                rule.interval += 1
            }
            guard let following = rule.nextOccurrence(after: next, frequency: task.recurrence, calendar: calendar) else { return nil }
            next = following
            nextOrdinal += 1
        }
        guard series.endBeforeOrdinal.map({ nextOrdinal < $0 }) ?? true else { return nil }
        let nextKey = OccurrenceKey(seriesID: series.id, nominalDate: next, ordinal: nextOrdinal)
        if let existing = store.tasks.first(where: { $0.occurrenceKey == nextKey && $0.isActiveSeriesOccurrence }) {
            return (existing, [])
        }
        let days = calendar.dateComponents([.day], from: base, to: next).day ?? 0
        // 平移规则只有一处实现（`ScheduleSemantics.shifted`）：due / dueEnd / deadline /
        // reminder 用同一条，避免新实例的截止与提醒落到不同天。
        func shifted(_ date: Date?) -> Date? {
            ScheduleSemantics.shifted(date, byDays: days, calendar: calendar)
        }
        let now = clock()
        var spawn = Task(id: UUID(), title: task.title, document: task.document,
                         tags: task.tags, recurrence: task.recurrence, list: task.list,
                         priority: task.priority, schedule: task.schedule,
                         parentID: task.parentID, childOrder: task.childOrder,
                         createdAt: now, updatedAt: now)
        spawn.kind = task.kind
        if task.kind == .checklist {
            // 下一周期从全新清单开始：勾选清空，项提醒随日期平移（D7）。
            spawn.document = Self.resetChecklistItems(task.document, shiftingRemindersBy: days,
                                                     now: now, calendar: calendar)
        }
        spawn.schedule.dueAt = next
        spawn.schedule.dueEndAt = shifted(task.schedule.dueEndAt)
        spawn.schedule.deadlineAt = shifted(task.schedule.deadlineAt)
        spawn.reminderAt = shifted(task.reminderAt)
        spawn.reminderOffsets = task.reminderOffsets
        spawn.attachments = task.attachments
        spawn.recurrenceRule = rule.following
        // 艾宾浩斯：interval 承载"已完成次数",spawn 带着递增后的值,引擎据此
        // 取记忆曲线的下一段间隔（RecurrenceRule.nextOccurrence .ebbinghaus）。
        if task.recurrence == .ebbinghaus {
            var ebbingRule = spawn.recurrenceRule ?? RecurrenceRule()
            ebbingRule.ebbinghausStep = (ebbingRule.ebbinghausStep ?? max(0, ebbingRule.interval - 1)) + 1
            // Keep the legacy interval value readable for older archives.
            ebbingRule.interval = max(1, ebbingRule.interval) + 1
            spawn.recurrenceRule = ebbingRule
        }
        spawn.series = series
        spawn.occurrenceKey = nextKey
        if task.occurrenceOverride?.actualSchedule != nil, rule.base != .completionDate {
            let nominal = series.template.task(id: spawn.id, at: next, series: series, key: nextKey)
            spawn.schedule = nominal.schedule
            spawn.reminderAt = nominal.reminderAt
        }
        spawn.listID = task.listID
        spawn.tagReferences = task.tagReferences
        spawn.sectionID = task.sectionID
        spawn.focusEstimate = task.focusEstimate
        spawn.sourceNoteID = task.sourceNoteID
        spawn.sourceMeetingID = task.sourceMeetingID
        let children = store.children(of: task.id).enumerated().map { order, child -> Task in
            var value = Task(id: UUID(), title: child.title, document: child.document,
                             tags: child.tags, list: child.list, priority: child.priority,
                             schedule: child.schedule, parentID: spawn.id, childOrder: order,
                             createdAt: now, updatedAt: now)
            value.kind = child.kind
            if child.kind == .checklist {
                value.document = Self.resetChecklistItems(child.document, shiftingRemindersBy: days,
                                                         now: now, calendar: calendar)
            }
            value.listID = child.listID
            value.tagReferences = child.tagReferences
            value.schedule.dueAt = shifted(child.schedule.dueAt)
            value.schedule.dueEndAt = shifted(child.schedule.dueEndAt)
            value.schedule.deadlineAt = shifted(child.schedule.deadlineAt)
            value.reminderAt = shifted(child.reminderAt)
            value.reminderOffsets = child.reminderOffsets
            value.attachments = child.attachments
            value.convertedNoteID = child.convertedNoteID
            value.sourceNoteID = child.sourceNoteID
            value.sourceMeetingID = child.sourceMeetingID
            // Fresh defaults: status .active, recurrence .never, rule nil —
            // only the parent drives the chain of occurrences.
            return value
        }
        return (spawn, children)
    }

    /// Reopen a completed task, not a trash restore. Does not reopen descendants.
    @discardableResult
    func restore(_ id: UUID) -> TaskActionResult {
        guard let task = store.task(id) else { return .failure(.missingTask) }
        guard task.isClosed else { return .failure(.alreadyActive) }
        if task.kind == .checklist,
           let summary = task.document.checklistSummary,
           summary.total > 0,
           summary.done == summary.total {
            return .failure(.checklistItemsCompleted)
        }
        return edit(id) { task in
            task.status = .active
            task.completedAt = nil
            task.abandonedAt = nil
        }
    }

    @discardableResult
    func abandon(_ id: UUID) -> TaskActionResult {
        guard let task = store.task(id) else { return .failure(.missingTask) }
        guard task.deletedAt == nil else { return .failure(.deletedTask) }
        guard !task.isClosed else { return .failure(.alreadyCompleted) }
        return edit(id) { $0.abandonedAt = clock() }
    }

    @discardableResult
    func delete(_ id: UUID) -> TaskActionResult {
        guard let task = store.task(id) else { return .failure(.missingTask) }
        guard task.deletedAt == nil else { return .failure(.deletedTask) }
        let now = clock()
        store.commit(store.tasks.map { original in
            var value = original
            if (value.id == id || value.parentID == id), value.deletedAt == nil {
                value.deletedAt = now
                value.updatedAt = now
            }
            return value
        })
        return .success(id)
    }

    @discardableResult
    func restoreDeleted(_ id: UUID) -> TaskActionResult {
        guard let task = store.task(id) else { return .failure(.missingTask) }
        guard let stamp = task.deletedAt else { return .failure(.notDeleted) }
        if let parentID = task.parentID, store.task(parentID)?.deletedAt != nil {
            return .failure(.deletedTask)
        }
        let now = clock()
        store.commit(store.tasks.map { original in
            var value = original
            if value.id == id || (value.parentID == id && value.deletedAt == stamp) {
                value.deletedAt = nil
                value.updatedAt = now
            }
            return value
        })
        return .success(id)
    }

    /// 换清单。清单变了就**清掉 `sectionID`**。
    ///
    /// ⚠️ 这是 2026-10-08 实测出来的缺陷，不是洁癖：分组只在自己清单里有意义，
    /// 而 `TaskListProjection.groups` 把「sectionID 不在本清单分组表里」的任务
    /// 归进「未分组」——所以移走之后界面上看不出任何异常，可一旦把任务移回原清单，
    /// 它会**突然回到旧分组**。用户找不到任何线索，只会觉得分组乱了。
    @discardableResult
    func moveToList(_ id: UUID, _ list: TaskList) -> TaskActionResult {
        moveTask(id, to: list, section: .clearIfListChanged)
    }

    /// 换清单并**同时**指定分组。
    ///
    /// ⚠️ 必须一次提交。调用方若写成 `moveToList` + `setTaskSection` 两次提交，
    /// 撤销栈上就是两步（`WorkspaceStore.undo` 每次 `commit` 压一份快照），
    /// 用户按一次 ⌘Z 只退回一半：清单回来了、分组还留在新值。
    @discardableResult
    func moveToList(_ id: UUID, _ list: TaskList, sectionID: String?) -> TaskActionResult {
        moveTask(id, to: list, section: .assign(sectionID))
    }

    /// `moveToList` 两个入口的共同实现。
    private func moveTask(_ id: UUID, to list: TaskList,
                          section: SectionAssignment) -> TaskActionResult {
        guard !list.name.isEmpty, !store.archivedListNames.contains(list.name) else { return .failure(.invalidList) }
        guard let task = store.task(id) else { return .failure(.missingTask) }
        guard task.deletedAt == nil else { return .failure(.deletedTask) }
        guard task.parentID == nil else { return .failure(.childListMoveNotSupported) }
        let now = clock()
        let listChanged = task.list.name != list.name
        store.commit(store.tasks.map { original in
            var value = original
            guard (value.id == id || value.parentID == id), value.deletedAt == nil else { return value }
            value.list = list
            value.listID = listReferenceID(list.name)
            value.series?.template.list = list
            value.series?.template.listID = value.listID
            if value.id == id {
                switch section {
                case .clearIfListChanged: if listChanged { value.sectionID = nil }
                case .assign(let sectionID): value.sectionID = sectionID
                }
            } else if listChanged {
                // 子任务跟着父任务换清单，但**分组不跟随**——留着就是跨清单的孤儿分组。
                value.sectionID = nil
            }
            value.series?.template.sectionID = value.sectionID
            value.updatedAt = now
            return value
        })
        return .success(id)
    }

    /// 换清单时怎么处置分组。
    private enum SectionAssignment {
        /// 清单真的变了才清（没变则原样保留）。
        case clearIfListChanged
        /// 直接写成给定值（nil = 不分组）。
        case assign(String?)
    }

    @discardableResult
    func setTitle(_ id: UUID, _ title: String) -> TaskActionResult {
        editText(id, title: title.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @discardableResult
    func setDocument(_ id: UUID, _ document: NativeDocument) -> TaskActionResult {
        guard let task = store.task(id) else { return .failure(.missingTask) }
        guard task.deletedAt == nil else { return .failure(.deletedTask) }
        guard let previous = try? task.document.materialized() else {
            return editText(id, document: document)
        }
        // Only checklist tasks own item metadata. Inline checklists inside a
        // note/text body are plain content and must not grow completion dates.
        guard task.kind == .checklist else {
            guard document != previous else { return .unchanged(id) }
            return editText(id, document: document)
        }
        let reconciled = Self.reconcilingChecklistMetadata(in: document, previous: previous, now: clock())
        guard reconciled != previous else { return .unchanged(id) }
        var result: TaskActionResult = .success(id)
        store.transaction {
            result = editText(id, document: reconciled)
            guard result.taskID != nil else { return }
            if let derived = deriveChecklistStatus(id, before: previous, after: reconciled) {
                result = derived
            }
        }
        return result
    }

    /// Notes use the task history, but may be edited while sitting in the
    /// trash (folder moves and restore). Callers opt into that explicitly.
    @discardableResult
    func editNote(_ id: UUID, allowDeleted: Bool = false,
                  mutation: (inout Task) -> Void) -> TaskActionResult {
        var snapshot = store.tasks
        guard let index = snapshot.firstIndex(where: { $0.id == id }) else {
            return .failure(.missingTask)
        }
        guard snapshot[index].isNoteTask else { return .failure(.missingTask) }
        guard allowDeleted || snapshot[index].deletedAt == nil else {
            return .failure(.deletedTask)
        }
        var after = snapshot[index]
        mutation(&after)
        guard after != snapshot[index] else { return .success(id) }
        after.updatedAt = clock()
        snapshot[index] = after
        store.commit(snapshot)
        return .success(id)
    }

    func updateNoteText(_ id: UUID, title: String, titleHeading: DocumentBlock,
                        document: NativeDocument?) -> TaskActionResult {
        guard let task = store.task(id), task.isNoteTask else { return .failure(.missingTask) }
        guard task.deletedAt == nil else { return .failure(.deletedTask) }
        let date = clock()
        var changed = false
        let tags = document?.noteBlocks?.inlineTagNames
        let previous = tags == nil ? [] : task.document.noteBlocks?.inlineTagNames ?? []
        if let tags, tags != previous {
            let removed = previous.subtracting(tags)
            let added = tags.subtracting(previous)
            let next = task.tags.filter { !removed.contains($0) } + added.subtracting(task.tags).sorted()
            store.transaction {
                changed = store.commitText(id, title: title, document: document, titleHeading: titleHeading, updatedAt: date)
                if changed, next != task.tags { _ = setTags(id, next) }
            }
        } else {
            changed = store.commitText(id, title: title, document: document, titleHeading: titleHeading, updatedAt: date)
        }
        return changed ? .success(id) : .unchanged(id)
    }

    @discardableResult
    func purgeNote(_ id: UUID) -> TaskActionResult {
        guard let task = store.task(id), task.isNoteTask, task.deletedAt != nil else {
            return .failure(.notDeleted)
        }
        store.commit(store.tasks.filter { $0.id != id })
        store.clearUndo()
        return .success(id)
    }

    @discardableResult
    func emptyNoteTrash() -> Int {
        let removed = store.tasks.filter { $0.isNoteTask && $0.deletedAt != nil }
        guard !removed.isEmpty else { return 0 }
        store.commit(store.tasks.filter { !($0.isNoteTask && $0.deletedAt != nil) })
        store.clearUndo()
        return removed.count
    }

    /// Undo/redo compensations for note creation must not add another history
    /// frame of their own.
    func discardNoteForCompensation(_ id: UUID) {
        guard store.task(id)?.isNoteTask == true else { return }
        store.commit(store.tasks.filter { $0.id != id }, undoPolicy: .skip)
    }

    func insertNoteForCompensation(_ task: Task) {
        guard task.isNoteTask, store.task(task.id) == nil else { return }
        store.commit([task] + store.tasks, undoPolicy: .skip)
    }

    /// Reorders note slots only; task slots keep their relative order, so the
    /// task page cannot jump when the Notes page is sorted.
    @discardableResult
    func sortNotes(byTitle: Bool) -> Bool {
        let noteSlots = store.tasks.indices.filter { store.tasks[$0].isNoteTask }
        guard noteSlots.count > 1 else { return false }
        let notes = noteSlots.map { store.tasks[$0] }
        let sorted = notes.enumerated().sorted { lhs, rhs in
            if byTitle {
                if lhs.element.title != rhs.element.title { return lhs.element.title < rhs.element.title }
            } else if lhs.element.updatedAt != rhs.element.updatedAt {
                return lhs.element.updatedAt > rhs.element.updatedAt
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
        guard sorted != notes else { return false }
        var reordered = store.tasks
        var iterator = sorted.makeIterator()
        for index in noteSlots {
            if let next = iterator.next() { reordered[index] = next }
        }
        store.commit(reordered)
        return true
    }

    /// A note is another task kind. Changing between text and note preserves
    /// its rich body, inline checklists and attachments without remapping them.
    @discardableResult
    func setKind(_ id: UUID, _ kind: TaskKind) -> TaskActionResult {
        guard let current = store.task(id) else { return .failure(.missingTask) }
        guard current.kind != kind else { return .success(id) }
        guard let before = try? current.document.materialized() else {
            return edit(id) { task in
                task.kind = kind
                Self.applyKindTransition(to: &task, from: current.kind, to: kind,
                                         currentList: current.list)
                if kind == .checklist || (current.kind == .checklist && kind == .text) {
                    task.document = Self.document(task.document, convertingTo: kind)
                }
            }
        }
        var converted = before
        var result: TaskActionResult = .success(id)
        store.transaction {
            result = edit(id) { task in
                task.kind = kind
                Self.applyKindTransition(to: &task, from: current.kind, to: kind,
                                         currentList: current.list)
                if kind == .checklist || (current.kind == .checklist && kind == .text) {
                    converted = Self.document(before, convertingTo: kind)
                    if kind == .checklist {
                        // Pre-checked inline items get their completion stamp
                        // only when the body actually becomes a checklist.
                        converted = Self.reconcilingChecklistMetadata(
                            in: converted, previous: before, now: clock())
                    }
                    task.document = converted
                }
            }
            guard result.taskID != nil else { return }
            if let derived = deriveChecklistStatus(id, before: before, after: converted) {
                result = derived
            }
        }
        return result
    }

    /// `TaskKind.note` is the in-place note form. Leaving that form must put a
    /// note back into a visible task list; entering it keeps the original list
    /// so switching back is lossless.
    private static func applyKindTransition(to task: inout Task, from old: TaskKind,
                                            to kind: TaskKind, currentList: TaskList) {
        if kind == .note, task.note == nil {
            let folder = currentList == .notes ? "未归档" : currentList.name
            task.note = TaskNoteMetadata(folder: folder)
        }
        if old == .note, kind != .note, task.list == .notes {
            task.list = .inbox
            task.listID = nil
        }
    }

    /// The complete selection changes kind in one undo step; parent/child
    /// identity and relations stay in the task collection.
    @discardableResult
    func setKinds(_ ids: Set<UUID>, _ kind: TaskKind) -> [UUID] {
        let selected = store.tasks.filter {
            ids.contains($0.id) && $0.deletedAt == nil && $0.skippedAt == nil
                && !$0.isConverted && $0.kind != kind
        }.map(\.id)
        store.transaction {
            for id in selected { _ = setKind(id, kind) }
        }
        return selected
    }

    /// 形态切换的内容映射（纯函数，测试直接调）。
    static func document(_ document: NativeDocument, convertingTo kind: TaskKind) -> NativeDocument {
        var document = document
        document.blocks = document.blocks.map { block in
            var copy = block
            switch (kind, block.kind) {
            case (.checklist, .paragraph), (.checklist, .bullet), (.checklist, .ordered):
                // 切回清单时按上次的完成时间恢复勾选；首次转换没有元数据 → 未勾选。
                // 标题/引用/代码/分割线保持原样，只提示它们不计入清单进度。
                copy.kind = .checklist(copy.checklist?.completedAt != nil)
            case (.text, .checklist(let checked)):
                copy.kind = .paragraph
                if checked {
                    copy.runs = copy.runs.map { run in
                        var run = run
                        run.marks.insert(.strikethrough)
                        return run
                    }
                }
            default:
                break
            }
            return copy
        }
        return document
    }

    /// 切到清单前的影响面：哪些块保留但不会计入清单进度，多少块保留富文本。
    /// 只有这些结构才值得打断用户确认；纯段落/列表直接切换。
    static func checklistConversionImpact(in document: NativeDocument) -> ChecklistConversionImpact {
        var impact = ChecklistConversionImpact()
        for block in document.blocks {
            if block.runs.contains(where: { !$0.marks.isEmpty || $0.attachment != nil || $0.diagram != nil
                || $0.table != nil || $0.formula != nil }) {
                impact.richTextBlocks += 1
            }
            switch block.kind {
            case .heading, .quote, .code, .divider:
                impact.affectedBlocks += 1
            default:
                break
            }
        }
        return impact
    }

    /// 文档提交时统一维护检查项元数据：勾选写入完成时间，取消勾选清除；
    /// 编辑器往返只保证块身份，不把时间戳塞进 attributed string。
    static func reconcilingChecklistMetadata(in document: NativeDocument,
                                             previous: NativeDocument,
                                             now: Date) -> NativeDocument {
        let previousByID = Dictionary(previous.blocks.map { ($0.id, $0) },
                                      uniquingKeysWith: { first, _ in first })
        let rows = document.blocks.map { block in
            var block = block
            var meta = block.checklist
            if case .checklist(let checked) = block.kind {
                if checked {
                    if meta?.completedAt == nil {
                        if let old = previousByID[block.id],
                           case .checklist(true) = old.kind,
                           let completedAt = old.checklist?.completedAt {
                            if meta == nil { meta = old.checklist }
                            else { meta?.completedAt = completedAt }
                        } else {
                            if meta == nil { meta = ChecklistItemMeta() }
                            meta?.completedAt = now
                        }
                    }
                } else {
                    meta?.completedAt = nil
                }
            }
            block.checklist = meta?.isEmpty == true ? nil : meta
            return block
        }
        return document.updatingChecklistRows(rows)
    }

    /// 新实例/副本的检查项起点：全部未勾选、完成时间清空。
    /// 重复任务传平移天数（D7：项提醒随任务日期平移，落点在过去则清空）；
    /// 复制与模板传 nil，提醒一并清空。
    static func resetChecklistItems(_ document: NativeDocument, shiftingRemindersBy days: Int?,
                                    now: Date, calendar: Calendar) -> NativeDocument {
        let rows = document.blocks.map { block in
            guard case .checklist = block.kind else { return block }
            var copy = block
            copy.kind = .checklist(false)
            var meta = copy.checklist
            meta?.completedAt = nil
            if let reminder = meta?.reminderAt {
                meta?.reminderAt = days
                    .flatMap { ScheduleSemantics.shifted(reminder, byDays: $0, calendar: calendar) }
                    .flatMap { $0 > now ? $0 : nil }
            }
            copy.checklist = meta?.isEmpty == true ? nil : meta
            return copy
        }
        return document.updatingChecklistRows(rows)
    }

    /// 手动改期（拖日历 / 日期面板 / 顺延）时，项提醒跟着到期日平移同一时间差；
    /// 落点已在过去的提醒清空。复制/模板仍走 `resetChecklistItems` 全清。
    static func shiftChecklistReminders(_ document: NativeDocument,
                                        by seconds: TimeInterval, now: Date) -> NativeDocument {
        guard seconds != 0 else { return document }
        let rows = document.blocks.map { block in
            guard case .checklist = block.kind, var meta = block.checklist,
                  let reminder = meta.reminderAt else { return block }
            let shifted = reminder.addingTimeInterval(seconds)
            meta.reminderAt = shifted > now ? shifted : nil
            var copy = block
            copy.checklist = meta.isEmpty ? nil : meta
            return copy
        }
        return document.updatingChecklistRows(rows)
    }

    /// 清单任务的完成状态派生。返回 nil 表示本次文档变更不需要改任务状态。
    private func deriveChecklistStatus(_ id: UUID, before: NativeDocument,
                                       after: NativeDocument) -> TaskActionResult? {
        guard let task = store.task(id), task.kind == .checklist,
              let afterSummary = after.checklistSummary,
              afterSummary.total > 0 else { return nil }
        let beforeSummary = before.checklistSummary
        let hasOpenChild = store.children(of: id).contains {
            $0.deletedAt == nil && $0.skippedAt == nil && !$0.isClosed
        }
        if !task.isClosed, !hasOpenChild, afterSummary.done == afterSummary.total {
            return complete(id)
        }
        if task.isClosed,
           let beforeSummary,
           beforeSummary.total == afterSummary.total,
           beforeSummary.total > 0,
           beforeSummary.done == beforeSummary.total,
           afterSummary.done == afterSummary.total - 1 {
            return restore(id)
        }
        return nil
    }

    private func editText(_ id: UUID, title: String? = nil,
                          document: NativeDocument? = nil) -> TaskActionResult {
        guard let task = store.task(id) else { return .failure(.missingTask) }
        guard task.deletedAt == nil else { return .failure(.deletedTask) }
        let changed = store.commitText(id, title: title, document: document, updatedAt: clock())
        return changed ? .success(id) : .unchanged(id)
    }

    @discardableResult
    func commitEditorReference(_ id: UUID, document: NativeDocument, sourceNoteID: UUID?) -> TaskActionResult {
        guard let task = store.task(id) else { return .failure(.missingTask) }
        guard task.deletedAt == nil else { return .failure(.deletedTask) }
        guard task.document != document || task.sourceNoteID != sourceNoteID else { return .success(id) }
        store.commitEditorReference(id, document: document, sourceNoteID: sourceNoteID, updatedAt: clock())
        return .success(id)
    }

    func setSourceNote(_ id: UUID, _ noteID: UUID) -> TaskActionResult {
        edit(id) { $0.sourceNoteID = noteID }
    }

    @discardableResult
    func setPriority(_ id: UUID, _ priority: TaskPriority) -> TaskActionResult {
        edit(id) { task in
            task.priority = priority
            task.series?.template.priority = priority
        }
    }

    @discardableResult
    func setPinned(_ id: UUID, _ isPinned: Bool) -> TaskActionResult {
        edit(id) { $0.isPinned = isPinned }
    }

    @discardableResult
    func convertToNote(_ id: UUID, noteID: UUID, undoNote: @escaping () -> Void) -> TaskActionResult {
        convertToNote(id, noteID: noteID, undoNote: undoNote, redoNote: nil)
    }

    func convertToNote(_ id: UUID, noteID: UUID,
                       undoNote: @escaping () -> Void, redoNote: (() -> Void)?) -> TaskActionResult {
        guard let task = store.task(id) else { return .failure(.missingTask) }
        guard task.deletedAt == nil else { return .failure(.deletedTask) }
        guard !task.isConverted else { return .failure(.alreadyConverted) }
        commitNoteConversions([id: noteID], undoNotes: undoNote, redoNotes: redoNote)
        return .success(id)
    }

    /// All prepared notes and their task relations share one history frame.
    /// A generic transaction would discard the external note compensations.
    func convertToNotes(_ noteIDs: [UUID: UUID], undoNotes: @escaping () -> Void,
                        redoNotes: @escaping () -> Void) -> [UUID] {
        let targets = store.tasks.filter { noteIDs[$0.id] != nil && $0.deletedAt == nil && !$0.isConverted }
        guard !targets.isEmpty, targets.count == noteIDs.count else { return [] }
        commitNoteConversions(noteIDs, undoNotes: undoNotes, redoNotes: redoNotes)
        return targets.map(\.id)
    }

    private func commitNoteConversions(_ noteIDs: [UUID: UUID], undoNotes: @escaping () -> Void,
                                       redoNotes: (() -> Void)?) {
        let now = clock()
        var snapshot = store.tasks
        for index in snapshot.indices {
            if let noteID = noteIDs[snapshot[index].id] {
                snapshot[index].convertedNoteID = noteID
                snapshot[index].updatedAt = now
            }
            if let parentID = snapshot[index].parentID,
               noteIDs[parentID] != nil, snapshot[index].deletedAt == nil {
                snapshot[index].deletedAt = now
                snapshot[index].updatedAt = now
            }
        }
        store.commit(snapshot, undoCompensation: undoNotes, redoCompensation: redoNotes)
    }

    @discardableResult
    func setTags(_ id: UUID, _ tags: [String]) -> TaskActionResult {
        var seen = Set<String>()
        let values = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "#")) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        return edit(id) { task in
            task.tagReferences = tagReferences(values)
            task.tags = task.tagReferences?.map(\.name) ?? values
            task.series?.template.tags = task.tags
            task.series?.template.tagReferences = task.tagReferences
        }
    }

    @discardableResult
    func setRepeat(_ id: UUID, _ recurrence: TaskRepeat) -> TaskActionResult {
        setRecurrence(id, frequency: recurrence, rule: nil)
    }

    @discardableResult
    func setRecurrence(_ id: UUID, frequency: TaskRepeat, rule: RecurrenceRule?) -> TaskActionResult {
        edit(id) { task in
            task.recurrence = frequency
            // Normalization drops out-of-range calendar fields and zero counts
            // (never-ending), mirroring Flutter's RecurrenceDraft.normalized.
            task.recurrenceRule = frequency == .never ? nil : rule?.normalized(calendar: calendar)
            if frequency == .never {
                task.series = nil
                task.occurrenceKey = nil
                task.occurrenceOverride = nil
            } else {
                var series = task.series ?? TaskSeries(task: task, calendar: calendar, now: clock())
                series.frequency = frequency
                series.rule = task.recurrenceRule ?? RecurrenceRule()
                series.template = TaskSeriesTemplate(task)
                task.series = series
                task.occurrenceKey = task.occurrenceKey ?? series.initialKey
            }
        }
    }

    @discardableResult
    func setReminder(_ id: UUID, _ date: Date?) -> TaskActionResult {
        edit(id) { $0.reminderAt = date }
    }

    @discardableResult
    func setAttachments(_ id: UUID, _ values: [NativeAttachment]) -> TaskActionResult {
        edit(id) { $0.attachments = values }
    }

    func undo() { store.undo() }
    func redo() { store.redo() }

    /// External reminder edits are one undoable command. Completion still uses
    /// the domain action so child completion and recurrence advancement agree.
    @discardableResult
    func applyRemindersEdit(_ occurrence: TaskOccurrence, fields: ReminderTaskFields) -> TaskActionResult {
        var result: TaskActionResult = .failure(.missingTask)
        store.transaction {
            result = occurrence.isVirtual ? materializeOccurrence(occurrence) : .success(occurrence.task.id)
            guard let id = result.taskID, let task = store.task(id) else { return }
            let schedule = ReminderTaskMapping.schedule(fields, original: task.schedule, calendar: calendar)
            let reminder = ReminderTaskMapping.reminderValues(fields, calendar: calendar)
            result = edit(id) { value in
                value.title = fields.title.trimmingCharacters(in: .whitespacesAndNewlines)
                value.schedule = schedule; value.priority = fields.priority
                if store.mutedListNames.contains(task.list.name) {
                    // Muting changes delivery, not the task's saved reminder settings.
                    if let old = task.schedule.dueAt, let new = schedule.dueAt {
                        value.reminderAt = task.reminderAt?.addingTimeInterval(new.timeIntervalSince(old))
                    }
                } else {
                    value.reminderAt = reminder.absolute; value.reminderOffsets = reminder.offsets
                }
                if let key = value.occurrenceKey, schedule != task.schedule {
                    value.occurrenceOverride = .init(occurrence: key, actualSchedule: schedule,
                        outcome: value.occurrenceOverride?.outcome ?? .active)
                }
            }
            if fields.completed, task.status != .completed { result = complete(id, completedAt: fields.completedAt) }
            else if !fields.completed, task.status == .completed { result = restore(id) }
        }
        return result
    }

    /// One user action updates all attributes, including descendant list membership.
    @discardableResult
    func updateAttributes(_ id: UUID, priority: TaskPriority? = nil,
                          schedule: TaskSchedule? = nil, list: TaskList? = nil,
                          tags: [String]? = nil) -> TaskActionResult {
        guard let current = store.task(id) else { return .failure(.missingTask) }
        guard current.deletedAt == nil else { return .failure(.deletedTask) }
        if let list {
            guard !list.name.isEmpty else { return .failure(.invalidList) }
            guard current.parentID == nil || list == current.list else {
                return .failure(.childListMoveNotSupported)
            }
        }
        let now = clock()
        var snapshot = store.tasks
        for index in snapshot.indices {
            if snapshot[index].id == id {
                if let priority {
                    snapshot[index].priority = priority
                    snapshot[index].series?.template.priority = priority
                }
                if let schedule {
                    if let key = current.occurrenceKey, schedule != current.schedule {
                        snapshot[index].occurrenceOverride = OccurrenceOverride(occurrence: key,
                            actualSchedule: schedule, outcome: current.occurrenceOverride?.outcome ?? .active)
                    }
                    if let oldStart = current.schedule.dueAt, let newStart = schedule.dueAt,
                       let reminder = current.reminderAt {
                        snapshot[index].reminderAt = reminder.addingTimeInterval(newStart.timeIntervalSince(oldStart))
                    }
                    snapshot[index].schedule = schedule
                }
                if let tags {
                    let names = Array(NSOrderedSet(array: tags)) as? [String] ?? tags
                    let references = tagReferences(names)
                    let resolvedNames = references.map(\.name)
                    snapshot[index].tagReferences = references
                    snapshot[index].tags = resolvedNames
                    snapshot[index].series?.template.tags = resolvedNames
                    snapshot[index].series?.template.tagReferences = references
                }
            }
            if let list, snapshot[index].id == id || snapshot[index].parentID == id {
                snapshot[index].list = list
                snapshot[index].listID = listReferenceID(list.name)
                if list != current.list { snapshot[index].sectionID = nil }
                let listID = snapshot[index].listID, sectionID = snapshot[index].sectionID
                snapshot[index].series?.template.list = list
                snapshot[index].series?.template.listID = listID
                snapshot[index].series?.template.sectionID = sectionID
            }
            if snapshot[index] != store.tasks[index] { snapshot[index].updatedAt = now }
        }
        store.commit(snapshot)
        return .success(id)
    }

    @discardableResult
    func setFocusEstimate(_ id: UUID, _ estimate: TaskFocusEstimate?) -> TaskActionResult {
        edit(id) { $0.focusEstimate = estimate?.normalized; $0.series?.template.focusEstimate = estimate?.normalized }
    }

    @discardableResult
    func saveTiming(_ id: UUID, schedule: TaskSchedule, reminder: Date?, frequency: TaskRepeat,
                    recurrenceRule: RecurrenceRule? = nil, reminderOffsets: [Int]? = nil) -> TaskActionResult {
        guard let current = store.task(id) else { return .failure(.missingTask) }
        guard current.deletedAt == nil else { return .failure(.deletedTask) }
        store.transaction {
            _ = setSchedule(id, schedule)
            _ = setReminder(id, reminder)
            // nil leaves the stored offsets untouched; an explicit list (even
            // empty) replaces them.
            if let reminderOffsets { _ = setReminderOffsets(id, reminderOffsets) }
            if current.recurrence != frequency {
                _ = setRecurrence(id, frequency: frequency, rule: recurrenceRule)
            } else if let recurrenceRule, current.recurrenceRule != recurrenceRule {
                _ = setRecurrence(id, frequency: frequency, rule: recurrenceRule)
            }
        }
        return .success(id)
    }

    /// 日程写入的**唯一入口**：所有宿主（面板直写 / 批量 / 将来的创建通道）都构造同一个
    /// `SchedulePlan`，plan → 字段的映射只在这里发生一次。
    ///
    /// `.tasks` 表示同一份 plan 应用到每个任务：字段全带（含 `dueEndAt` / offsets / rule），
    /// 整批算一步撤销；个别任务缺失/已删除则跳过，其余照常写入。
    @discardableResult
    func saveSchedule(_ plan: SchedulePlan, to target: ScheduleTarget) -> TaskActionResult {
        switch target {
        case .task(let id):
            return applySchedule(plan, to: id)
        case .tasks(let ids):
            guard let first = ids.first else { return .failure(.missingTask) }
            var firstFailure: TaskActionResult?
            store.transaction {
                for id in ids {
                    let result = applySchedule(plan, to: id)
                    if case .failure = result, firstFailure == nil { firstFailure = result }
                }
            }
            return firstFailure ?? .success(first)
        }
    }

    /// plan → 一条任务的字段映射，只此一份。语义与 `saveTiming` 完全一致
    /// （offsets 为空数组 = 清除多级提醒，旧式 `reminderAt` 重新生效）。
    private func applySchedule(_ plan: SchedulePlan, to id: UUID) -> TaskActionResult {
        guard let current = store.task(id) else { return .failure(.missingTask) }
        guard current.deletedAt == nil else { return .failure(.deletedTask) }
        return saveTiming(id, schedule: plan.schedule, reminder: plan.reminder,
                          frequency: plan.frequency, recurrenceRule: plan.recurrenceRule,
                          reminderOffsets: plan.reminderOffsets)
    }

    func listReferenceID(_ name: String) -> UUID {
        if let id = store.listMeta(for: name)?.referenceID ?? store.tasks.first(where: { $0.list.name == name })?.listID {
            knownListIDs[name] = id; return id
        }
        if let id = knownListIDs[name] { return id }
        let id = UUID(); knownListIDs[name] = id; return id
    }

    func tagReferences(_ names: [String]) -> [TaskTagReference] {
        let references = store.tasks.flatMap { ($0.tagReferences ?? []) + ($0.series?.template.tagReferences ?? []) }
        return names.map { raw in
            let name = TaskTag.normalizedName(raw) ?? raw
            let previous = references.first { $0.name == name }
            if let tag = store.tag(named: name) ?? previous.flatMap({ store.tag($0.id) }) {
                knownTagIDs[tag.name] = tag.id
                return TaskTagReference(id: tag.id, name: tag.name)
            }
            let cached = knownTagIDs[name].flatMap { id in
                store.tag(id) == nil ? id : nil
            }
            let id = previous?.id ?? cached ?? UUID()
            knownTagIDs[name] = id
            return TaskTagReference(id: id, name: name)
        }
    }

    func hydrateOrganization() {
        var metas = store.listMetas
        for index in metas.indices { metas[index].referenceID = metas[index].referenceID ?? listReferenceID(metas[index].name) }
        let values = store.tasks.map { task -> Task in
            var value = task
            value.listID = task.listID ?? listReferenceID(task.list.name)
            value.tagReferences = tagReferences(task.tags)
            value.tags = value.tagReferences?.map(\.name) ?? task.tags
            if var series = value.series {
                series.template.tagReferences = tagReferences(series.template.tags)
                series.template.tags = series.template.tagReferences?.map(\.name) ?? series.template.tags
                value.series = series
            }
            return value
        }
        store.commit(values, undoPolicy: .skip, listMetas: metas)
    }

    /// Additive migration keeps the current UUID and leaves old completed
    /// history ungrouped; similar titles never establish a series relationship.
    func hydrateSeries() {
        let values = store.tasks.map { task -> Task in
            guard task.recurrence != .never, task.isActiveSeriesOccurrence,
                  task.series == nil else { return task }
            var value = task
            if value.recurrence == .ebbinghaus {
                var rule = value.recurrenceRule ?? RecurrenceRule()
                rule.ebbinghausStep = rule.ebbinghausStep ?? max(0, rule.interval - 1)
                value.recurrenceRule = rule
            }
            let series = TaskSeries(task: value, calendar: calendar, now: clock())
            value.series = series
            value.occurrenceKey = series.initialKey
            return value
        }
        store.commit(values, undoPolicy: .skip)
    }

    @discardableResult
    func materializeOccurrence(_ occurrence: TaskOccurrence) -> TaskActionResult {
        if let existing = store.tasks.first(where: { $0.occurrenceKey == occurrence.key && $0.deletedAt == nil }) {
            return .success(existing.id)
        }
        if !occurrence.isVirtual, store.task(occurrence.task.id) != nil { return .success(occurrence.task.id) }
        guard occurrence.task.series != nil else { return .failure(.missingTask) }
        var value = occurrence.task
        value = cloneOccurrence(value, id: occurrence.task.id)
        value.updatedAt = clock()
        let delta = (value.schedule.dueAt ?? occurrence.key.nominalDate).timeIntervalSince(
            store.task(occurrence.sourceTaskID)?.schedule.dueAt ?? occurrence.key.nominalDate)
        let children = store.children(of: occurrence.sourceTaskID).map { child -> Task in
            var next = cloneOccurrence(child, id: UUID())
            next.parentID = value.id; next.list = value.list; next.listID = value.listID
            next.recurrence = .never; next.recurrenceRule = nil
            next.series = nil; next.occurrenceKey = nil; next.occurrenceOverride = nil
            next.schedule.dueAt = child.schedule.dueAt?.addingTimeInterval(delta)
            next.schedule.dueEndAt = child.schedule.dueEndAt?.addingTimeInterval(delta)
            next.schedule.deadlineAt = child.schedule.deadlineAt?.addingTimeInterval(delta)
            next.reminderAt = child.reminderAt?.addingTimeInterval(delta)
            return next
        }
        store.commit(store.tasks + [value] + children)
        return .success(value.id)
    }

    @discardableResult
    func completeOccurrence(_ occurrence: TaskOccurrence) -> TaskActionResult {
        var result: TaskActionResult = .failure(.missingTask)
        store.transaction {
            result = materializeOccurrence(occurrence)
            if let id = result.taskID { result = complete(id) }
        }
        return result
    }

    @discardableResult
    func saveOccurrenceSchedule(_ plan: SchedulePlan, occurrence: TaskOccurrence,
                                scope: RecurrenceEditScope) -> TaskActionResult {
        guard let originalSeries = occurrence.task.series else {
            return saveSchedule(plan, to: .task(occurrence.task.id))
        }
        var result: TaskActionResult = .failure(.missingTask)
        store.transaction {
            result = materializeOccurrence(occurrence)
            guard let id = result.taskID, let current = store.task(id) else { return }
            let key = current.occurrenceKey ?? occurrence.key
            var values = store.tasks
            guard let targetIndex = values.firstIndex(where: { $0.id == id }) else { return }
            func apply(_ plan: SchedulePlan, to value: inout Task) {
                value.schedule = plan.schedule
                value.reminderAt = plan.reminder
                value.reminderOffsets = Self.normalizedOffsets(plan.reminderOffsets)
                value.recurrence = plan.frequency
                value.recurrenceRule = plan.recurrenceRule?.normalized(calendar: calendar)
                value.updatedAt = clock()
            }
            if scope == .onlyThis {
                apply(plan, to: &values[targetIndex])
                values[targetIndex].occurrenceOverride = OccurrenceOverride(occurrence: key,
                    actualSchedule: plan.schedule, outcome: .active)
                // A single exception preserves the shared repeat rule, even if
                // its date panel clears the repeat UI for this one instance.
                values[targetIndex].series = originalSeries
                values[targetIndex].recurrence = originalSeries.frequency
                values[targetIndex].recurrenceRule = current.recurrenceRule ?? originalSeries.rule
            } else {
                let delta = (plan.schedule.dueAt ?? key.nominalDate).timeIntervalSince(key.nominalDate)
                let sourceTemplate = values.filter {
                    $0.series?.id == originalSeries.id && $0.parentID == nil &&
                        $0.recurrence != .never && $0.isActiveSeriesOccurrence
                }.min {
                    ($0.occurrenceKey?.ordinal ?? 0) < ($1.occurrenceKey?.ordinal ?? 0)
                }?.series?.template ?? originalSeries.template
                var templateTask = sourceTemplate.task(id: current.id, at: key.nominalDate,
                    series: originalSeries, key: key, createdAt: current.createdAt)
                apply(plan, to: &templateTask)
                func detach(_ value: inout Task) {
                    value.recurrence = .never
                    value.recurrenceRule = nil
                    value.series = nil
                    value.occurrenceKey = nil
                    value.occurrenceOverride = nil
                    value.updatedAt = clock()
                }
                var changed = originalSeries
                let excludedOrdinals = Set(originalSeries.excludedOrdinals ?? []).union(values.compactMap { value -> Int? in
                    guard value.series?.id == originalSeries.id, !value.isActiveSeriesOccurrence else { return nil }
                    return value.occurrenceKey?.ordinal
                })
                if scope == .thisAndFuture {
                    changed = TaskSeries(task: templateTask, calendar: calendar, now: clock(), id: UUID())
                    changed.excludedOrdinals = excludedOrdinals.filter { $0 >= key.ordinal }.map { $0 - key.ordinal }.sorted()
                    for index in values.indices where values[index].series?.id == originalSeries.id && values[index].isActiveSeriesOccurrence {
                        if values[index].occurrenceKey?.ordinal ?? 0 < key.ordinal {
                            values[index].series?.endBeforeOrdinal = key.ordinal
                        }
                    }
                } else {
                    changed.excludedOrdinals = excludedOrdinals.sorted()
                    changed.frequency = plan.frequency
                    changed.rule = plan.recurrenceRule?.normalized(calendar: calendar) ?? RecurrenceRule()
                    if let remaining = changed.rule.remainingCount { changed.rule.remainingCount = remaining + key.ordinal }
                    changed.anchorDate = originalSeries.anchorDate.addingTimeInterval(delta)
                    let templateDate = changed.anchorDate
                    let shift = templateDate.timeIntervalSince(plan.schedule.dueAt ?? templateDate)
                    templateTask.schedule.dueAt = templateDate
                    templateTask.schedule.dueEndAt = plan.schedule.dueEndAt?.addingTimeInterval(shift)
                    templateTask.schedule.deadlineAt = plan.schedule.deadlineAt?.addingTimeInterval(shift)
                    templateTask.reminderAt = plan.reminder?.addingTimeInterval(shift)
                    changed.template = TaskSeriesTemplate(templateTask)
                }
                for index in values.indices where values[index].series?.id == originalSeries.id && values[index].isActiveSeriesOccurrence {
                    guard let oldKey = values[index].occurrenceKey,
                          scope != .thisAndFuture || oldKey.ordinal >= key.ordinal else { continue }
                    if plan.frequency == .never {
                        if index == targetIndex { apply(plan, to: &values[index]) }
                        detach(&values[index])
                        continue
                    }
                    let ordinal = scope == .thisAndFuture ? oldKey.ordinal - key.ordinal : oldKey.ordinal
                    guard let cursor = changed.nominalDate(for: ordinal, calendar: calendar) else {
                        // An already stored task survives a shorter rule at its
                        // existing date, as an independent non-repeating task.
                        detach(&values[index])
                        continue
                    }
                    let nextKey = OccurrenceKey(seriesID: changed.id, nominalDate: cursor, ordinal: ordinal)
                    let timing = changed.template.task(id: values[index].id, at: cursor, series: changed, key: nextKey)
                    // A range date edit replaces timing, not each occurrence's
                    // independent content, organization or other attributes.
                    var next = values[index]
                    next.schedule = timing.schedule
                    next.reminderAt = timing.reminderAt
                    next.reminderOffsets = timing.reminderOffsets
                    next.recurrence = timing.recurrence
                    next.recurrenceRule = timing.recurrenceRule
                    next.series = changed
                    next.occurrenceKey = nextKey
                    next.occurrenceOverride = nil
                    next.updatedAt = clock()
                    values[index] = next
                }
            }
            store.commit(values)
            result = .success(id)
        }
        return result
    }

    private func cloneOccurrence(_ source: Task, id: UUID) -> Task {
        var value = Task(id: id, title: source.title, document: source.document, tags: source.tags,
            recurrence: source.recurrence, recurrenceRule: source.recurrenceRule,
            reminderAt: source.reminderAt, reminderOffsets: source.reminderOffsets,
            attachments: source.attachments, list: source.list, priority: source.priority,
            schedule: source.schedule, parentID: source.parentID, childOrder: source.childOrder,
            createdAt: clock(), updatedAt: clock())
        value.listID = source.listID; value.tagReferences = source.tagReferences
        value.sectionID = source.sectionID; value.focusEstimate = source.focusEstimate
        value.sourceNoteID = source.sourceNoteID; value.sourceMeetingID = source.sourceMeetingID; value.series = source.series
        value.occurrenceKey = source.occurrenceKey; value.occurrenceOverride = source.occurrenceOverride
        return value
    }

    /// 创建通道的 plan 版：宿主产出 `SchedulePlan`，不再逐字段拆参。
    /// （新建对话框此前自己拼 `TaskSchedule`，既没有时间段也传不了多级提醒。）
    func createDraft(title: String, list: String, plan: SchedulePlan, priority: TaskPriority,
                     tags: [String], document: NativeDocument = .empty) -> TaskActionResult {
        createDraft(title: title, list: list, schedule: plan.schedule, priority: priority,
                    tags: tags, reminder: plan.reminder,
                    reminderOffsets: plan.reminderOffsets,
                    frequency: plan.frequency, recurrenceRule: plan.recurrenceRule,
                    document: document)
    }

    @discardableResult
    func setSchedule(_ id: UUID, _ schedule: TaskSchedule) -> TaskActionResult {
        edit(id) { task in
            if task.kind == .checklist,
               let oldDue = task.schedule.dueAt, let newDue = schedule.dueAt,
               oldDue != newDue,
               let document = try? task.document.materialized() {
                let shifted = Self.shiftChecklistReminders(
                    document, by: newDue.timeIntervalSince(oldDue), now: clock())
                if shifted != task.document { task.document = shifted }
            }
            if let key = task.occurrenceKey, schedule != task.schedule {
                task.occurrenceOverride = OccurrenceOverride(occurrence: key,
                    actualSchedule: schedule, outcome: task.occurrenceOverride?.outcome ?? .active)
            }
            task.schedule = schedule
        }
    }

    /// Move an overdue group to today while preserving each task's timed/all-day
    /// meaning and keeping the entire group move as one undoable operation.
    func postponeOverdue(_ ids: Set<UUID>, to day: Date) {
        let targetDay = calendar.startOfDay(for: day)
        store.transaction {
            for task in store.tasks where ids.contains(task.id) &&
                task.deletedAt == nil && task.skippedAt == nil && !task.isClosed {
                guard let dueAt = task.schedule.dueAt else { continue }
                let movedDate: Date
                if task.schedule.hasTime {
                    let time = calendar.dateComponents([.hour, .minute], from: dueAt)
                    movedDate = calendar.date(bySettingHour: time.hour ?? 0,
                                              minute: time.minute ?? 0,
                                              second: 0, of: targetDay) ?? targetDay
                } else {
                    movedDate = targetDay
                }
                var schedule = task.schedule
                schedule.dueAt = movedDate
                _ = setSchedule(task.id, schedule)
            }
        }
    }

    private func edit(_ id: UUID, undoPolicy: WorkspaceStore.UndoPolicy = .record, mutation: (inout Task) -> Void) -> TaskActionResult {
        var snapshot = store.tasks
        guard let index = snapshot.firstIndex(where: { $0.id == id }) else {
            return .failure(.missingTask)
        }
        guard snapshot[index].deletedAt == nil else { return .failure(.deletedTask) }
        guard !store.archivedListNames.contains(snapshot[index].list.name) else { return .failure(.invalidList) }
        mutation(&snapshot[index])
        guard snapshot[index] != store.tasks[index] else { return .success(id) }
        snapshot[index].updatedAt = clock()
        store.commit(snapshot, undoPolicy: undoPolicy)
        return .success(id)
    }

    @discardableResult
    func permanentlyDelete(_ id: UUID) -> TaskActionResult {
        guard let task = store.task(id) else { return .failure(.missingTask) }
        guard task.deletedAt != nil else { return .failure(.notDeleted) }
        store.commit(store.tasks.filter { $0.id != id && $0.parentID != id })
        store.clearUndo()
        return .success(id)
    }

    func emptyTrash() {
        // The task trash and the notes trash are separate views over one store.
        store.commit(store.tasks.filter { $0.deletedAt == nil || $0.isNoteTask })
        store.clearUndo()
    }

    /// 批量合并（滴答对齐,用户实机验证:所选任务全部变成子任务,父任务是
    /// 新建的）。新父任务落在第一条所选任务的清单里,标题"合并任务";
    /// 已关闭/已转换的任务被 setParent 策略自然跳过。单事务,一步撤销。
    func mergeTasks(_ ids: Set<UUID>) -> TaskActionResult {
        let ordered = store.tasks.filter { ids.contains($0.id) && $0.deletedAt == nil && $0.skippedAt == nil }
        guard ordered.count >= 2 else { return .failure(.missingTask) }
        var parentResult: TaskActionResult = .failure(.missingTask)
        store.transaction {
            parentResult = create(title: "合并任务", list: ordered[0].list,
                                  schedule: TaskSchedule(), priority: .none)
            guard let parentID = parentResult.taskID else { return }
            for task in ordered {
                _ = setParent(task.id, parentID: parentID)
            }
        }
        return parentResult
    }

    /// 合并子任务到正文（滴答详情底栏 mergeButton 语义）：把子任务标题逐行拼入
    /// 父任务正文，随后软删这些子任务。单事务一步撤销。正文为空时直接写子任务
    /// 标题，否则按行追加到现有正文之后。
    ///
    /// 不走 `setDocument`（其 `commitText` 在正文 deferred 且 resolve 失败时静默
    /// 返回——空正文任务在 `task_documents` 里没有记录，正是这种状态）；这里用
    /// `commit` 直接落快照，把缺失正文按空正文处理。
    func mergeChildrenIntoDocument(_ id: UUID) -> TaskActionResult {
        guard let task = store.task(id), task.deletedAt == nil else { return .failure(.missingTask) }
        let children = store.children(of: id)
        guard !children.isEmpty else { return .failure(.missingTask) }
        let existing = (try? task.document.materialized())?.plainText ?? ""
        let lines = children.map(\.title)
        let mergedText = existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? lines.joined(separator: "\n")
            : existing + "\n" + lines.joined(separator: "\n")
        let now = clock()
        store.transaction {
            store.commit(store.tasks.map { original in
                var value = original
                if value.id == id {
                    value.document = NativeDocument(plainText: mergedText)
                    value.updatedAt = now
                } else if value.parentID == id, value.deletedAt == nil {
                    value.deletedAt = now
                    value.updatedAt = now
                }
                return value
            })
        }
        return .success(id)
    }

    func renameList(_ old: String?, to name: String) {
        var lists = store.lists.filter { $0 != old }
        if !lists.contains(name) { lists.append(name) }
        let referenceID = listReferenceID(old ?? name)
        knownListIDs[name] = referenceID
        var metas = store.listMetas.filter { $0.name != old && $0.name != name }
        var meta = old.flatMap { store.listMeta(for: $0) } ?? store.listMeta(for: name) ?? TaskListMeta(name: name)
        meta.name = name; meta.referenceID = referenceID
        metas.append(meta)
        store.commit(store.tasks.map { task in
            var value = task
            if task.list.name == old { value.list = TaskList(name: name); value.listID = referenceID; value.updatedAt = clock() }
            if value.series?.template.list.name == old {
                value.series?.template.list = TaskList(name: name)
                value.series?.template.listID = referenceID
            }
            return value
        }, lists: lists, listMetas: metas, listSections: store.listSections.map { section in
            var value = section
            if value.listName == old { value.listName = name }
            return value
        })
    }

    func removeList(_ name: String) {
        guard name != TaskList.inbox.name else { return }
        store.commit(store.tasks.map { task in
            var value = task
            if task.list.name == name {
                value.list = .inbox
                value.listID = listReferenceID(TaskList.inbox.name)
                value.sectionID = nil
                value.series?.template.list = .inbox
                value.series?.template.listID = value.listID
                value.series?.template.sectionID = nil
                value.updatedAt = clock()
            }
            return value
        }, lists: store.lists.filter { $0 != name },
           listSections: store.listSections.filter { $0.listName != name })
    }

    @discardableResult
    func createTag(_ raw: String, colorARGB: UInt32? = nil, parentID: UUID? = nil) -> UUID? {
        guard let name = availableTagName(raw, excluding: nil), canParentTag(nil, parentID: parentID) else { return nil }
        let id = tagReferences([name])[0].id
        let order = (store.tags.filter { $0.parentID == parentID }.map(\.sortOrder).max() ?? -1) + 1
        store.commit(store.tasks, tags: store.tags + [TaskTag(id: id, name: name, colorARGB: colorARGB,
                                                           sortOrder: order, parentID: parentID)])
        return id
    }

    /// Validate the complete editor draft before reusing the individual actions.
    @discardableResult
    func saveTag(_ id: UUID? = nil, name raw: String, colorARGB: UInt32?, parentID: UUID?) -> UUID? {
        guard let name = availableTagName(raw, excluding: id), canParentTag(id, parentID: parentID) else { return nil }
        if let id, store.tag(id) == nil { return nil }
        var savedID = id
        store.transaction {
            if let id {
                _ = renameTag(id, to: name)
                _ = setTagColor(id, colorARGB: colorARGB)
                _ = reparentTag(id, parentID: parentID)
            } else {
                savedID = createTag(name, colorARGB: colorARGB, parentID: parentID)
            }
        }
        return savedID
    }

    @discardableResult
    func renameTag(_ id: UUID, to raw: String) -> Bool {
        guard let tag = store.tag(id), let name = availableTagName(raw, excluding: id), name != tag.name else { return false }
        var directory = store.tags
        directory[directory.firstIndex(where: { $0.id == id })!].name = name
        func renamed(_ references: [TaskTagReference]) -> [TaskTagReference] {
            references.map { reference in
                reference.id == id || reference.name == tag.name
                    ? TaskTagReference(id: id, name: name) : reference
            }
        }
        let values = store.tasks.map { task -> Task in
            var value = task
            if task.tags.contains(tag.name) || task.tagReferences?.contains(where: { $0.id == id }) == true {
                value.tags = task.tags.map { $0 == tag.name ? name : $0 }
                value.tagReferences = renamed(task.tagReferences ?? tagReferences(task.tags))
            }
            if var series = value.series,
               series.template.tags.contains(tag.name) || series.template.tagReferences?.contains(where: { $0.id == id }) == true {
                series.template.tagReferences = renamed(series.template.tagReferences ?? tagReferences(series.template.tags))
                series.template.tags = series.template.tags.map { $0 == tag.name ? name : $0 }
                value.series = series
            }
            if value != task { value.updatedAt = clock() }
            return value
        }
        knownTagIDs.removeValue(forKey: tag.name)
        knownTagIDs[name] = id
        store.commit(values, tags: directory)
        return true
    }

    @discardableResult
    func renameTag(_ old: String, to raw: String?) -> Bool {
        guard let tag = store.tag(named: TaskTag.normalizedName(old) ?? old) else { return false }
        if let raw { return renameTag(tag.id, to: raw) }
        return removeTag(tag.id)
    }

    @discardableResult
    func setTagColor(_ id: UUID, colorARGB: UInt32?) -> Bool {
        guard let index = store.tags.firstIndex(where: { $0.id == id }),
              store.tags[index].colorARGB != colorARGB else { return false }
        var directory = store.tags
        directory[index].colorARGB = colorARGB
        store.commit(store.tasks, tags: directory)
        return true
    }

    @discardableResult
    func reparentTag(_ id: UUID, parentID: UUID?) -> Bool {
        guard let tag = store.tag(id), tag.parentID != parentID, canParentTag(id, parentID: parentID) else { return false }
        let previousSiblings = tagSiblingIDs(parentID: tag.parentID).filter { $0 != id }
        let nextSiblings = tagSiblingIDs(parentID: parentID) + [id]
        var directory = store.tags
        directory[directory.firstIndex(where: { $0.id == id })!].parentID = parentID
        directory = assigningTagOrder(directory, siblingIDs: previousSiblings)
        directory = assigningTagOrder(directory, siblingIDs: nextSiblings)
        store.commit(store.tasks, tags: directory)
        return true
    }

    @discardableResult
    func reorderTag(_ id: UUID, before targetID: UUID?) -> Bool {
        guard let tag = store.tag(id), targetID != id else { return false }
        if let targetID {
            guard let target = store.tag(targetID), target.parentID == tag.parentID else { return false }
        }
        let previous = tagSiblingIDs(parentID: tag.parentID)
        var siblings = previous.filter { $0 != id }
        if let targetID, let index = siblings.firstIndex(of: targetID) { siblings.insert(id, at: index) }
        else { siblings.append(id) }
        guard siblings != previous else { return false }
        store.commit(store.tasks, tags: assigningTagOrder(store.tags, siblingIDs: siblings))
        return true
    }

    /// Direct children take the deleted tag's place under its own parent.
    @discardableResult
    func removeTag(_ id: UUID) -> Bool {
        guard let tag = store.tag(id) else { return false }
        let children = tagSiblingIDs(parentID: id)
        let siblings = tagSiblingIDs(parentID: tag.parentID).flatMap { $0 == id ? children : [$0] }
        var directory = store.tags.filter { $0.id != id }
        for index in directory.indices where directory[index].parentID == id {
            directory[index].parentID = tag.parentID
        }
        directory = assigningTagOrder(directory, siblingIDs: siblings)
        let values = store.tasks.map { task -> Task in
            var value = task
            value.tags.removeAll { $0 == tag.name }
            value.tagReferences?.removeAll { $0.id == id || $0.name == tag.name }
            if var series = value.series {
                series.template.tags.removeAll { $0 == tag.name }
                series.template.tagReferences?.removeAll { $0.id == id || $0.name == tag.name }
                value.series = series
            }
            if value != task { value.updatedAt = clock() }
            return value
        }
        knownTagIDs.removeValue(forKey: tag.name)
        store.commit(values, tags: directory)
        return true
    }

    private func availableTagName(_ raw: String, excluding id: UUID?) -> String? {
        guard let name = TaskTag.normalizedName(raw),
              !store.tags.contains(where: { $0.id != id && $0.name == name }) else { return nil }
        return name
    }

    private func canParentTag(_ id: UUID?, parentID: UUID?) -> Bool {
        var ancestor = parentID
        var visited = Set<UUID>()
        while let current = ancestor {
            guard current != id, visited.insert(current).inserted, let parent = store.tag(current) else { return false }
            ancestor = parent.parentID
        }
        return true
    }

    private func tagSiblingIDs(parentID: UUID?) -> [UUID] {
        TaskTag.ordered(store.tags).filter { $0.parentID == parentID }.map(\.id)
    }

    private func assigningTagOrder(_ tags: [TaskTag], siblingIDs: [UUID]) -> [TaskTag] {
        let positions = Dictionary(uniqueKeysWithValues: siblingIDs.enumerated().map { ($0.element, $0.offset) })
        return tags.map { tag in
            var value = tag
            if let position = positions[tag.id] { value.sortOrder = position }
            return value
        }
    }

    func batch(_ ids: Set<UUID>, operation: TaskBatchOperation) {
        // Parent commands already carry children: never spawn a child recurrence twice.
        let targets = store.tasks.filter { ids.contains($0.id) && $0.deletedAt == nil && $0.skippedAt == nil }
        store.transaction {
            for task in targets {
                switch operation {
                case .complete:
                    if !ids.contains(task.parentID ?? task.id) || task.parentID == nil { _ = complete(task.id) }
                case .delete:
                    if !ids.contains(task.parentID ?? task.id) || task.parentID == nil { _ = delete(task.id) }
                case .pin(let isPinned):
                    _ = setPinned(task.id, isPinned)
                case .duplicate:
                    if !ids.contains(task.parentID ?? task.id) || task.parentID == nil { _ = duplicate(task.id) }
                case .abandon:
                    if !task.isClosed { _ = abandon(task.id) }
                case .tags(let picked):
                    // 追加去重:保留任务已有标签,只并入选中的新标签。
                    var merged = task.tags
                    for tag in picked where !merged.contains(tag) { merged.append(tag) }
                    if merged != task.tags { _ = setTags(task.id, merged) }
                case .linkParent(let parentID):
                    if task.id != parentID { _ = setParent(task.id, parentID: parentID) }
                case .move(let list):
                    if task.parentID == nil { _ = moveToList(task.id, TaskList(name: list)) }
                case .schedule(let schedule):
                    // 面板可能是「时间段」模式提交的，`dueEndAt` 必须一起落地；
                    // `deadlineAt` 不走批量通道，保留任务原值。
                    _ = setSchedule(task.id, TaskSchedule(dueAt: schedule.dueAt, hasTime: schedule.hasTime,
                                                          dueEndAt: schedule.dueEndAt,
                                                          deadlineAt: task.schedule.deadlineAt))
                case .priority(let priority): _ = setPriority(task.id, priority)
                case .reminderOffsets(let offsets): _ = setReminderOffsets(task.id, offsets)
                }
            }
        }
    }

    func createDraft(title: String, list: String, schedule: TaskSchedule, priority: TaskPriority,
                     tags: [String], reminder: Date?, reminderOffsets: [Int]? = nil,
                     frequency: TaskRepeat,
                     recurrenceRule: RecurrenceRule? = nil,
                     document: NativeDocument = .empty) -> TaskActionResult {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.invalidList) }
        var result: TaskActionResult = .failure(.missingTask)
        store.transaction {
            result = create(title: title, list: TaskList(name: list), schedule: schedule, priority: priority)
            if let id = result.taskID {
                _ = setTags(id, tags)
                _ = setReminder(id, reminder)
                // 多级提醒（面板里勾的「准时 / 提前…」）与旧式单点 `reminderAt` 是两个字段：
                // 创建路径必须一起写，否则面板里设的提醒只活在草稿里。
                _ = setReminderOffsets(id, reminderOffsets)
                _ = setRecurrence(id, frequency: frequency, rule: recurrenceRule)
                // 正文与其它属性同处一个事务：快速添加的 Tab 描述要么整条任务都建好，
                // 要么一点都不留下。空正文跳过，避免写一个空段落。
                if !document.isEmpty { _ = setDocument(id, document) }
            }
        }
        return result
    }

    /// Construct the complete template snapshot before publishing it. One commit,
    /// one undo step, and no intermediate parent lacking its document/children.
    func createFromTemplate(_ template: TaskTemplate, list: TaskList) -> TaskActionResult {
        let title = template.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !store.archivedListNames.contains(list.name) else { return .failure(.invalidList) }
        let now = clock()
        var parent = Task(id: UUID(), title: title,
                          document: Self.resetChecklistItems(template.document, shiftingRemindersBy: nil,
                                                             now: now, calendar: calendar),
                          tags: template.tags, list: list, priority: template.priority ?? .none,
                          schedule: TaskSchedule(dueAt: template.schedule?.date(from: now, calendar: calendar)),
                          parentID: nil, childOrder: 0, createdAt: now, updatedAt: now)
        parent.tagReferences = tagReferences(parent.tags)
        parent.tags = parent.tagReferences?.map(\.name) ?? parent.tags
        let children = template.childTitles.enumerated().map { index, title in
            Task(id: UUID(), title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                 list: list, priority: .none, schedule: TaskSchedule(),
                 parentID: parent.id, childOrder: index, createdAt: now, updatedAt: now)
        }
        store.commit(store.tasks + [parent] + children)
        return .success(parent.id)
    }

    func duplicate(_ id: UUID) -> TaskActionResult {
        guard let task = store.task(id), task.deletedAt == nil else { return .failure(.missingTask) }
        guard !task.isConverted else { return .failure(.alreadyConverted) }
        if let parentID = task.parentID {
            guard let parent = store.task(parentID) else { return .failure(.missingTask) }
            guard parent.deletedAt == nil else { return .failure(.deletedTask) }
            guard !parent.isConverted else { return .failure(.alreadyConverted) }
        }

        let now = clock()
        func copy(_ source: Task, parent: UUID?, childOrder: Int) -> Task {
            var value = Task(id: UUID(), title: source.title, document: source.document,
                 tags: source.tags, recurrence: source.recurrence,
                 recurrenceRule: source.recurrenceRule, reminderAt: source.reminderAt,
                 reminderOffsets: source.reminderOffsets, attachments: source.attachments,
                 list: source.list, priority: source.priority, schedule: source.schedule,
                 status: .active, parentID: parent, childOrder: childOrder,
                 createdAt: now, updatedAt: now, completedAt: nil, deletedAt: nil,
                 isPinned: false, abandonedAt: nil, skippedAt: nil,
                 convertedNoteID: nil, sourceNoteID: source.sourceNoteID, sourceMeetingID: source.sourceMeetingID)
            value.tagReferences = source.tagReferences
            value.kind = source.kind
            if source.kind == .checklist {
                // 复制是全新任务：不带检查项的完成时间与项提醒。
                value.document = Self.resetChecklistItems(source.document, shiftingRemindersBy: nil,
                                                         now: now, calendar: calendar)
            }
            return value
        }

        let childOrder: Int
        if let parentID = task.parentID {
            childOrder = (store.tasks.filter { $0.parentID == parentID }
                .map(\.childOrder).max() ?? -1) + 1
        } else {
            childOrder = task.childOrder
        }
        let value = copy(task, parent: task.parentID, childOrder: childOrder)
        let copiedChildren = task.parentID == nil
            ? store.children(of: id).filter { !$0.isConverted }
                .map { copy($0, parent: value.id, childOrder: $0.childOrder) }
            : []
        store.commit(store.tasks + [value] + copiedChildren)
        return .success(value.id)
    }

    /// Skips the current occurrence of a recurring task (Flutter parity): the
    /// next occurrence is spawned exactly as completion would, and the current
    /// instance stays in storage stamped `skippedAt` — persisted, but excluded
    /// from active projections. Undo restores the pre-skip snapshot, which
    /// removes the spawned occurrence and clears the skip stamp.
    @discardableResult
    func skipOccurrence(_ id: UUID) -> TaskActionResult {
        guard let task = store.task(id), task.deletedAt == nil, task.skippedAt == nil,
              !task.isClosed, task.recurrence != .never else { return .failure(.missingTask) }
        let now = clock()
        guard let occurrence = makeNextOccurrence(of: task, completedAt: now) else { return .failure(.missingTask) }
        var snapshot = store.tasks
        guard let index = snapshot.firstIndex(where: { $0.id == id }) else { return .failure(.missingTask) }
        if snapshot[index].series == nil {
            snapshot[index].series = TaskSeries(task: task, calendar: calendar, now: now)
            snapshot[index].occurrenceKey = snapshot[index].series?.initialKey
        }
        if let key = snapshot[index].occurrenceKey {
            snapshot[index].occurrenceOverride = OccurrenceOverride(occurrence: key,
                actualSchedule: snapshot[index].occurrenceOverride?.actualSchedule, outcome: .skipped)
        }
        snapshot[index].skippedAt = now
        snapshot[index].updatedAt = now
        if !snapshot.contains(where: { $0.id == occurrence.spawn.id }) { snapshot.append(occurrence.spawn) }
        snapshot += occurrence.children
        store.commit(snapshot)
        return .success(occurrence.spawn.id)
    }

    /// Reminder offsets in minutes relative to the schedule anchor: 0 = on
    /// time, negative = early. An empty list clears the offsets so the legacy
    /// absolute `reminderAt` applies again.
    @discardableResult
    func setReminderOffsets(_ id: UUID, _ offsets: [Int]?) -> TaskActionResult {
        edit(id) { $0.reminderOffsets = Self.normalizedOffsets(offsets) }
    }

    /// Deduplicates into ascending (earliest-first) on-time/early values;
    /// positive inputs are read as "early" magnitudes like the picker sends.
    static func normalizedOffsets(_ offsets: [Int]?) -> [Int]? {
        guard let offsets else { return nil }
        let values = Set(offsets.map { $0 > 0 ? -$0 : $0 }).filter { $0 <= 0 }.sorted()
        return values.isEmpty ? nil : values
    }

    func reorder(_ id: UUID, before targetID: UUID) {
        guard id != targetID, let source = store.task(id), let target = store.task(targetID),
              source.parentID == target.parentID else { return }
        var values = store.tasks.filter { $0.id != id }
        guard let index = values.firstIndex(where: { $0.id == targetID }) else { return }
        values.insert(source, at: index)
        if source.parentID != nil {
            var order = 0
            for i in values.indices where values[i].parentID == source.parentID {
                values[i].childOrder = order; order += 1
            }
        }
        store.commit(values)
    }

    /// 子任务拖拽落点：把 `id` 放到**同一父级**移除自己之后的第 `index` 个位置。
    /// 与 `reorder(_:before:)` 同一套 `childOrder` 重排规则，区别是支持"拖到末尾"
    /// （`index == 剩余兄弟数`）和任意落点。跨父级移动仍走 `move(_:to:)`。
    @discardableResult
    func reorder(_ id: UUID, toSiblingIndex index: Int) -> Bool {
        guard let source = store.task(id) else { return false }
        let parentID = source.parentID
        var values = store.tasks
        let siblings = values.filter { $0.parentID == parentID }
        guard let oldIndex = siblings.firstIndex(where: { $0.id == id }),
              let sourceIndex = values.firstIndex(where: { $0.id == id }) else { return false }
        let remaining = siblings.filter { $0.id != id }
        let clamped = max(0, min(index, remaining.count))
        guard clamped != oldIndex else { return false }
        values.remove(at: sourceIndex)
        let insertion: Int
        if clamped < remaining.count {
            let targetID = remaining[clamped].id
            insertion = values.firstIndex(where: { $0.id == targetID }) ?? values.count
        } else if let lastIndex = values.lastIndex(where: { $0.parentID == parentID }) {
            insertion = lastIndex + 1
        } else {
            insertion = values.count
        }
        values.insert(source, at: min(insertion, values.count))
        if parentID != nil {
            var order = 0
            for i in values.indices where values[i].parentID == parentID {
                values[i].childOrder = order; order += 1
            }
        }
        store.commit(values)
        return true
    }

    /// Reparenting and order changes form one operation, including one undo step.
    @discardableResult
    func move(_ id: UUID, to placement: TaskDropPlacement) -> TaskActionResult {
        guard let source = store.task(id), let target = store.task(placement.targetID) else {
            return .failure(.missingTask)
        }
        guard source.id != target.id else { return .failure(.cannotParentToSelf) }
        guard source.deletedAt == nil, target.deletedAt == nil else { return .failure(.deletedTask) }
        let parentID: UUID?
        switch placement {
        case .childOf: parentID = target.id
        case .rootBefore, .rootAfter: parentID = nil
        case .before, .after: parentID = target.parentID
        }
        if let parentID, let parent = store.task(parentID) {
            if let rejection = TaskParentPolicy.rejection(task: source, parent: parent, tasks: store.tasks) {
                return .failure(rejection)
            }
        }
        var moved = source
        moved.parentID = parentID
        if let parentID, let parent = store.task(parentID) { moved.list = parent.list }
        moved.updatedAt = clock()
        var values = store.tasks.filter { $0.id != id }
        guard let targetIndex = values.firstIndex(where: { $0.id == target.id }) else {
            return .failure(.missingTask)
        }
        let insertion: Int
        switch placement {
        case .childOf:
            insertion = (values.lastIndex { $0.parentID == parentID } ?? targetIndex) + 1
        case .before, .rootBefore:
            insertion = targetIndex
        case .after, .rootAfter:
            insertion = targetIndex + 1
        }
        values.insert(moved, at: insertion)
        // Child order, not array position alone, drives the tree projection.
        for parent in Set([source.parentID, parentID].compactMap { $0 }) {
            var order = 0
            for i in values.indices where values[i].parentID == parent {
                values[i].childOrder = order
                order += 1
            }
        }
        if parentID == nil, let i = values.firstIndex(where: { $0.id == id }) { values[i].childOrder = 0 }
        store.commit(values)
        return .success(id)
    }

    // MARK: - 清单元数据（Round B1 加法：颜色/置顶只走 store 的 meta 通道，不碰任务数据）

    /// 收集箱是固定的系统清单：不可改名、不可删除、也不可着色/置顶（对齐 Flutter）。
    private func canManageList(_ raw: String) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name != TaskList.inbox.name
    }

    /// 对一个清单的 meta 做变更并提交；隐式清单（快速添加里 @新清单 产生、尚未注册的）
    /// 首次从侧栏管理时注册进 store.lists，使颜色/置顶与清单本身一起持久化、可删除。
    private func commitListMeta(_ raw: String, ensureFolder: String? = nil,
                                mutation: (inout TaskListMeta) -> Void) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canManageList(name) else { return false }
        var metas = store.listMetas
        if let index = metas.firstIndex(where: { $0.name == name }) {
            mutation(&metas[index])
        } else {
            var fresh = TaskListMeta(name: name)
            mutation(&fresh)
            metas.append(fresh)
        }
        // 目标文件夹不存在就顺手建出来：与 meta 同一次提交 = 一步撤销。
        var folders: [TaskListFolder]? = nil
        if let ensureFolder, store.listFolder(named: ensureFolder) == nil {
            folders = store.listFolders + [TaskListFolder(
                name: ensureFolder,
                sortOrder: nextListFolderOrder(metas: metas, folders: store.listFolders))]
        }
        if store.lists.contains(name) {
            store.commit(store.tasks, listMetas: metas, listFolders: folders)
        } else {
            store.commit(store.tasks, lists: store.lists + [name], listMetas: metas, listFolders: folders)
        }
        return true
    }

    /// 设置清单颜色（WFListPalette 下标；nil 表示清除显式色，回到按名推导的稳定色）。
    @discardableResult
    func setListColor(_ name: String, _ colorIndex: Int?) -> Bool {
        commitListMeta(name) {
            $0.colorIndex = colorIndex.map { min(max($0, 0), WFListPalette.argb.count - 1) }
            $0.colorARGB = nil
        }
    }

    /// 置顶/取消置顶清单；侧栏置顶分组排在其余清单之前。
    @discardableResult
    func setListPinned(_ name: String, _ isPinned: Bool) -> Bool {
        commitListMeta(name) { $0.isPinned = isPinned }
    }

    @discardableResult
    func setListArchived(_ name: String, _ archived: Bool) -> Bool {
        guard canManageList(name),
              !archived || store.listMeta(for: name)?.isDefault != true,
              store.lists.contains(name) || store.tasks.contains(where: { $0.list.name == name }),
              (store.listMeta(for: name)?.isArchived ?? false) != archived else { return false }
        return commitListMeta(name) { $0.archivedAt = archived ? clock() : nil }
    }

    /// 设置清单图标（Emoji）。nil / 空串 = 清除图标，侧栏回落到色点。
    @discardableResult
    func setListIcon(_ name: String, _ icon: String?) -> Bool {
        let trimmed = icon?.trimmingCharacters(in: .whitespacesAndNewlines)
        return commitListMeta(name) {
            $0.icon = (trimmed?.isEmpty ?? true) ? nil : trimmed
        }
    }

    /// 新建文件夹（滴答「清单编辑页 → 更多设置 → 文件夹 → 添加文件夹」路径）：
    /// **允许空文件夹**，随后再往里放清单。空名或重名 → false。
    @discardableResult
    func saveListFolder(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, store.listFolder(named: trimmed) == nil else { return false }
        let folder = TaskListFolder(name: trimmed,
                                    sortOrder: nextListFolderOrder(metas: store.listMetas,
                                                                   folders: store.listFolders))
        var folders = store.listFolders
        folders.append(folder)
        store.commit(store.tasks, listFolders: folders)
        return true
    }

    /// 新文件夹排在**现有清单与文件夹之后**，避免与清单的 sortOrder 撞车（撞车就只能按名字比大小）。
    private func nextListFolderOrder(metas: [TaskListMeta], folders: [TaskListFolder]) -> Int {
        max(metas.map(\.sortOrder).max() ?? -1, folders.map(\.sortOrder).max() ?? -1) + 1
    }

    /// 把两个清单放进同一个文件夹（滴答拖拽路径：把一个清单拖到另一个上方）。
    /// 文件夹不存在则建；**一次提交 = 一步撤销**（拖拽是一个用户动作，不该产生两步历史）。
    @discardableResult
    func combineListsIntoFolder(_ first: String, _ second: String, folder: String) -> Bool {
        let target = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, first != second,
              canManageList(first), canManageList(second) else { return false }
        var metas = store.listMetas
        var folders = store.listFolders
        var changed = false
        for name in [first, second] {
            guard let index = metas.firstIndex(where: { $0.name == name }) else { continue }
            if metas[index].folderName != target {
                metas[index].folderName = target
                changed = true
            }
        }
        if !folders.contains(where: { $0.name == target }) {
            folders.append(TaskListFolder(name: target,
                                          sortOrder: nextListFolderOrder(metas: metas, folders: folders)))
            changed = true
        }
        guard changed else { return false }
        store.commit(store.tasks, listMetas: metas, listFolders: folders)
        return true
    }

    /// 把清单放进文件夹（nil / 空串 = 移出文件夹回到顶层）。收集箱不可归类。
    /// 目标文件夹不存在时顺手建出来（「移动到文件夹 → 新建文件夹…」这条路径）。
    @discardableResult
    func setListFolder(_ name: String, _ folder: String?) -> Bool {
        let trimmed = folder?.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (trimmed?.isEmpty ?? true) ? nil : trimmed
        return commitListMeta(name, ensureFolder: target) { $0.folderName = target }
    }

    /// 重命名文件夹：**文件夹记录与归属它的清单一起改**（一次提交、一步撤销）。
    @discardableResult
    func renameListFolder(from old: String, to new: String) -> Bool {
        let target = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, target != old else { return false }
        var metas = store.listMetas
        var folders = store.listFolders
        var changed = false
        for index in metas.indices where metas[index].folderName == old {
            metas[index].folderName = target
            changed = true
        }
        if let index = folders.firstIndex(where: { $0.name == old }) {
            folders[index].name = target
            changed = true
        }
        guard changed else { return false }
        store.commit(store.tasks, listMetas: metas, listFolders: folders)
        return true
    }

    /// 解散文件夹：清单**保留**并回到顶层（官方 MCP 语义 dissolve + ungroup，与笔记侧同口径）。
    @discardableResult
    func dissolveListFolder(_ folder: String) -> Bool {
        var metas = store.listMetas
        var changed = false
        for index in metas.indices where metas[index].folderName == folder {
            metas[index].folderName = nil
            changed = true
        }
        let folders = store.listFolders.filter { $0.name != folder }
        if folders != store.listFolders { changed = true }
        guard changed else { return false }
        store.commit(store.tasks, listMetas: metas, listFolders: folders)
        return true
    }


    /// 分组内排序（清单级设置；nil = 恢复默认，跟随视图排序）。
    /// 侧栏拖拽排序：把清单移到 `target` 之前（nil = 移到末尾）。
    /// 顺序本体是 `store.lists`（meta.sortOrder 由 store 归一化为下标），
    /// 一次提交 = 一步撤销；颜色/置顶随名字继承。
    ///
    /// `clearsFolder = true` 时**同时移出文件夹**（落点在顶层空档）。滴答的
    /// "清单 ↔ 文件夹"归属只有拖拽一条路径（其前端无 moveProject/移出 之类文案，
    /// 见提交记录），所以"拖到顶层 = 移出"是对它行为的推断实现——顺序与归属
    /// 在同一次提交里落定，撤销一次全复原。
    @discardableResult
    func moveList(_ name: String, before target: String?, clearsFolder: Bool = false) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let name_ = trimmed
        guard store.lists.contains(name_), canManageList(name_), target != name_ else { return false }
        var lists = store.lists.filter { $0 != name_ }
        if let target {
            guard let index = lists.firstIndex(of: target) else { return false }
            lists.insert(name_, at: index)
        } else {
            lists.append(name_)
        }
        var metas = store.listMetas
        var metaChanged = false
        if clearsFolder, let index = metas.firstIndex(where: { $0.name == name_ }),
           metas[index].folderName != nil {
            metas[index].folderName = nil
            metaChanged = true
        }
        guard lists != store.lists || metaChanged else { return false }
        store.commit(store.tasks, lists: lists, listMetas: metaChanged ? metas : nil)
        return true
    }

    // MARK: 清单内自定义分组（滴答第三级）

    /// 添加分组（排在清单末尾）。空名 / 同清单重名 → false。
    @discardableResult
    func addListSection(_ list: String, title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, canManageList(list) else { return false }
        guard !store.listSections.contains(where: { $0.listName == list && $0.title == trimmed }) else {
            return false
        }
        let order = (store.listSections.filter { $0.listName == list }.map(\.sortOrder).max() ?? -1) + 1
        var sections = store.listSections
        sections.append(TaskListSection(listName: list, title: trimmed, sortOrder: order))
        store.commit(store.tasks, listSections: sections)
        return true
    }

    /// 重命名分组：**id 不变**，任务归属不受影响。
    /// 在某个分组里新建任务（滴答分组标题的 `+`）。
    /// 建任务与归入分组放在**一个事务**里：对用户是一个动作，就该是一步撤销。
    @discardableResult
    func createTaskInSection(_ sectionID: String, list: String, title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, canManageList(list),
              store.listSection(sectionID) != nil else { return false }
        var created = false
        store.transaction {
            let result = createDraft(title: trimmed, list: list, schedule: TaskSchedule(),
                                     priority: .none, tags: [], reminder: nil,
                                     frequency: TaskRepeat.never)
            if let id = result.taskID {
                _ = setTaskSection(id, sectionID: sectionID)
                created = true
            }
        }
        return created
    }

    /// 在某个分组的**上方**插入新分组（`above == nil` 即追加到末尾）。
    /// 滴答分组标题菜单：「在上方添加分组 / 在下方添加分组」。
    @discardableResult
    func insertListSection(_ list: String, title: String, above id: String?) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, canManageList(list) else { return false }
        guard !store.listSections.contains(where: { $0.listName == list && $0.title == trimmed }) else {
            return false
        }
        var ordered = store.listSections.filter { $0.listName == list }
            .sorted { ($0.sortOrder, $0.title) < ($1.sortOrder, $1.title) }
        let index = id.flatMap { target in ordered.firstIndex { $0.id == target } } ?? ordered.count
        ordered.insert(TaskListSection(listName: list, title: trimmed), at: index)
        var merged = store.listSections.filter { $0.listName != list }
        for (offset, section) in ordered.enumerated() {
            var copy = section
            copy.sortOrder = offset
            merged.append(copy)
        }
        store.commit(store.tasks, listSections: merged)
        return true
    }

    /// 把分组**连同其中的任务**移动到另一个清单（滴答分组标题菜单：「移动到 ▸ 清单」）。
    /// 分组是任务的归属，只搬分组会把任务落在没有分组的清单里，所以两者一起搬、一次撤销。
    @discardableResult
    func moveListSection(_ id: String, to list: String) -> Bool {
        let target = list.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, canManageList(target),
              let section = store.listSection(id), section.listName != target else { return false }
        var sections = store.listSections
        guard let index = sections.firstIndex(where: { $0.id == id }) else { return false }
        sections[index].listName = target
        sections[index].sortOrder = (sections.filter { $0.listName == target && $0.id != id }
            .map(\.sortOrder).max() ?? -1) + 1
        var tasks = store.tasks
        let parents = Set(tasks.filter { $0.sectionID == id && $0.parentID == nil }.map(\.id))
        let targetList = TaskList(name: target)
        let listID = listReferenceID(target)
        let now = clock()
        for taskIndex in tasks.indices where tasks[taskIndex].sectionID == id || tasks[taskIndex].parentID.map(parents.contains) == true {
            tasks[taskIndex].list = targetList
            tasks[taskIndex].listID = listID
            if tasks[taskIndex].sectionID != id { tasks[taskIndex].sectionID = nil }
            let sectionID = tasks[taskIndex].sectionID
            tasks[taskIndex].series?.template.list = targetList
            tasks[taskIndex].series?.template.listID = listID
            tasks[taskIndex].series?.template.sectionID = sectionID
            tasks[taskIndex].updatedAt = now
        }
        store.commit(tasks, listSections: sections)
        return true
    }

    @discardableResult
    func renameListSection(_ id: String, title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var sections = store.listSections
        guard let index = sections.firstIndex(where: { $0.id == id }),
              sections[index].title != trimmed else { return false }
        // 同清单重名拒绝：添加时会查重，重命名漏了就能造出两个同名分组。
        guard !sections.contains(where: { $0.id != id
                                          && $0.listName == sections[index].listName
                                          && $0.title == trimmed }) else { return false }
        sections[index].title = trimmed
        store.commit(store.tasks, listSections: sections)
        return true
    }

    /// 删除分组：任务**保留**并回到"未分组"（与文件夹同口径；官方未写明）。
    @discardableResult
    func removeListSection(_ id: String) -> Bool {
        let sections = store.listSections.filter { $0.id != id }
        guard sections.count != store.listSections.count else { return false }
        var tasks = store.tasks
        for index in tasks.indices where tasks[index].sectionID == id {
            tasks[index].sectionID = nil
            tasks[index].series?.template.sectionID = nil
            tasks[index].updatedAt = clock()
        }
        store.commit(tasks, listSections: sections)
        return true
    }

    /// 任务改归属（nil = 移出分组）。一次提交 = 一步撤销。
    @discardableResult
    func setTaskSection(_ id: UUID, sectionID: String?) -> TaskActionResult {
        guard let index = store.tasks.firstIndex(where: { $0.id == id }) else { return .failure(.missingTask) }
        guard store.tasks[index].deletedAt == nil else { return .failure(.deletedTask) }
        if let sectionID {
            guard let section = store.listSection(sectionID), section.listName == store.tasks[index].list.name,
                  !store.archivedListNames.contains(section.listName) else { return .failure(.invalidList) }
        }
        guard store.tasks[index].sectionID != sectionID else { return .success(id) }
        var tasks = store.tasks
        tasks[index].sectionID = sectionID
        tasks[index].series?.template.sectionID = sectionID
        tasks[index].updatedAt = clock()
        store.commit(tasks)
        return .success(id)
    }
}

extension TaskActions {
    @discardableResult
    func saveListFolderDetails(_ raw: String, replacing old: String?, icon: String?) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name == old || !store.listFolders.contains(where: { $0.name == name }) else { return false }
        if let old, !store.listFolders.contains(where: { $0.name == old }) { return false }
        store.transaction {
            if let old, old != name { _ = renameListFolder(from: old, to: name) }
            else if old == nil { _ = saveListFolder(name) }
            var folders = store.listFolders
            if let index = folders.firstIndex(where: { $0.name == name }) { folders[index].icon = icon }
            store.commit(store.tasks, listFolders: folders)
        }
        return true
    }

    @discardableResult
    func saveListDetails(_ draft: TaskListEditingDraft, replacing old: String? = nil) -> Bool {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = Array(Set(store.lists + store.tasks.filter { $0.deletedAt == nil }.map { $0.list.name }))
        guard TaskListEditingDraft.nameError(name, existing: existing, replacing: old) == nil,
              old.map({ !store.archivedListNames.contains($0) }) ?? true else { return false }
        let folder = draft.folderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        store.transaction {
            if old != name { renameList(old, to: name) }
            var metas = store.listMetas
            if !metas.contains(where: { $0.name == name }) { metas.append(TaskListMeta(name: name)) }
            for i in metas.indices {
                if draft.isDefault { metas[i].isDefault = metas[i].name == name }
                guard metas[i].name == name else { continue }
                metas[i].referenceID = metas[i].referenceID ?? listReferenceID(name)
                metas[i].colorIndex = draft.colorIndex
                metas[i].colorARGB = draft.colorARGB
                let icon = draft.icon?.trimmingCharacters(in: .whitespacesAndNewlines)
                metas[i].icon = icon?.isEmpty == false ? icon : nil
                metas[i].folderName = folder?.isEmpty == false ? folder : nil
                metas[i].hidesFromSmartLists = !draft.showsInSmartLists
                metas[i].remindersMuted = !draft.remindersEnabled
                metas[i].isDefault = draft.isDefault
            }
            var folders = store.listFolders
            if let folder, !folder.isEmpty, !folders.contains(where: { $0.name == folder }) {
                folders.append(TaskListFolder(name: folder, sortOrder: nextListFolderOrder(metas: metas, folders: folders)))
            }
            store.commit(store.tasks, lists: store.lists.contains(name) ? store.lists : store.lists + [name],
                         listMetas: metas, listFolders: folders)
        }
        return true
    }

    @discardableResult
    func setDefaultList(_ name: String?) -> Bool {
        if let name, (!store.lists.contains(name) && !store.tasks.contains(where: { $0.list.name == name && $0.deletedAt == nil }))
            || store.archivedListNames.contains(name) { return false }
        var metas = store.listMetas
        if let name, !metas.contains(where: { $0.name == name }) {
            metas.append(TaskListMeta(name: name, referenceID: listReferenceID(name)))
        }
        metas = metas.map { original in
            var value = original; value.isDefault = value.name == name; return value
        }
        guard metas != store.listMetas else { return false }
        let lists = name.map { store.lists.contains($0) ? store.lists : store.lists + [$0] } ?? store.lists
        store.commit(store.tasks, lists: lists, listMetas: metas)
        return true
    }

    @discardableResult
    func copyList(_ source: String, to raw: String, scope: TaskListCopyScope) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = Array(Set(store.lists + store.tasks.filter { $0.deletedAt == nil }.map { $0.list.name }))
        guard canManageList(source), names.contains(source),
              TaskListEditingDraft.nameError(name, existing: names) == nil else { return false }
        let now = clock(), reference = UUID()
        let tasks = store.tasks.filter {
            $0.list.name == source && !$0.isNoteTask && !$0.isConverted && $0.deletedAt == nil
                && $0.skippedAt == nil && (scope != .incomplete || !$0.isClosed)
        }
        let ids = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, UUID()) })
        let originalSections = store.listSections.filter { $0.listName == source }
        let sectionIDs = Dictionary(uniqueKeysWithValues: originalSections.map { ($0.id, UUID().uuidString) })
        let seriesIDs = Dictionary(uniqueKeysWithValues: Set(tasks.compactMap { $0.series?.id }).map { ($0, UUID()) })
        let copies = tasks.map { original -> Task in
            var value = Task(id: ids[original.id]!, title: original.title, document: original.document,
                tags: original.tags, recurrence: original.recurrence, recurrenceRule: original.recurrenceRule,
                reminderAt: original.reminderAt, reminderOffsets: original.reminderOffsets,
                attachments: original.attachments, list: TaskList(name: name), priority: original.priority,
                schedule: original.schedule, status: original.status,
                parentID: original.parentID.flatMap { ids[$0] }, childOrder: original.childOrder,
                createdAt: now, updatedAt: now, completedAt: original.completedAt,
                isPinned: original.isPinned, abandonedAt: original.abandonedAt,
                sourceNoteID: original.sourceNoteID, sourceMeetingID: original.sourceMeetingID)
            value.listID = reference; value.tagReferences = original.tagReferences
            value.sectionID = original.sectionID.flatMap { sectionIDs[$0] }
            value.focusEstimate = original.focusEstimate; value.kind = original.kind
            if scope == .allResettingStatus {
                value.status = .active; value.completedAt = nil; value.abandonedAt = nil
                if value.kind == .checklist {
                    value.document = Self.resetChecklistItems(value.document, shiftingRemindersBy: nil, now: now, calendar: calendar)
                }
            }
            if var series = original.series, let id = seriesIDs[series.id] {
                series.id = id; series.template.list = value.list; series.template.listID = reference
                series.template.sectionID = series.template.sectionID.flatMap { sectionIDs[$0] }
                if scope == .allResettingStatus, value.kind == .checklist {
                    series.template.document = Self.resetChecklistItems(series.template.document, shiftingRemindersBy: nil, now: now, calendar: calendar)
                }
                value.series = series
                value.occurrenceKey = original.occurrenceKey.map {
                    OccurrenceKey(seriesID: id, nominalDate: $0.nominalDate, ordinal: $0.ordinal)
                }
                value.occurrenceOverride = original.occurrenceOverride.map {
                    var override = $0; override.occurrence.seriesID = id
                    if scope == .allResettingStatus { override.outcome = .active }
                    return override
                }
            }
            return value
        }
        var meta = store.listMeta(for: source) ?? TaskListMeta(name: source)
        meta.name = name; meta.referenceID = reference; meta.isPinned = false; meta.isDefault = false; meta.archivedAt = nil
        let sections = originalSections.map {
            TaskListSection(id: sectionIDs[$0.id]!, listName: name, title: $0.title, sortOrder: $0.sortOrder)
        }
        store.commit(store.tasks + copies, lists: store.lists + [name], listMetas: store.listMetas + [meta],
                     listSections: store.listSections + sections)
        return true
    }

    /// The UI delete command goes through Trash; removeList remains the existing
    /// dissolve-to-Inbox operation used by automation and older callers.
    @discardableResult
    func deleteList(_ name: String) -> Bool {
        guard canManageList(name), store.lists.contains(name) || store.tasks.contains(where: { $0.list.name == name && $0.deletedAt == nil }),
              store.listMeta(for: name)?.isDefault != true else { return false }
        let now = clock()
        let values = store.tasks.map { original in
            var value = original
            if value.list.name == name {
                if value.deletedAt == nil { value.deletedAt = now }
                value.list = .inbox; value.listID = listReferenceID(TaskList.inbox.name)
                value.sectionID = nil; value.updatedAt = now
                value.series?.template.list = .inbox; value.series?.template.listID = value.listID
                value.series?.template.sectionID = nil
            }
            return value
        }
        store.commit(values, lists: store.lists.filter { $0 != name },
                     listMetas: store.listMetas.filter { $0.name != name },
                     listSections: store.listSections.filter { $0.listName != name })
        return true
    }
}

enum TaskBatchOperation {
    case complete, delete, move(String), schedule(TaskSchedule), priority(TaskPriority)
    /// 置顶/取消置顶（阶段4）。子任务无置顶语义,跟随单任务右键菜单的口径:全部应用。
    case pin(Bool)
    /// 复制（阶段4）：父任务选中时子任务随父复制,批内子任务不再单独复制（避免双份）。
    case duplicate
    /// 放弃（阶段4）：已完成任务跳过（与单任务右键的禁用口径一致）。
    case abandon
    /// 批量添加标签（补齐轮）：picked 逐个并入所选任务的现有标签（去重），
    /// 空数组无意义，面板侧不提供。
    case tags([String])
    /// 批量关联主任务（补齐轮）：所选任务挂到同一父下，逐个走 TaskParentPolicy
    /// 校验（自环/已关闭/已是子任务等失败即跳过），父不得在批内由 UI 保证。
    case linkParent(UUID)
    /// Reminder offsets in minutes (0 = on time, negative = early); an empty
    /// list clears the stored offsets.
    case reminderOffsets([Int])
}
