import XCTest
@testable import WorkFollow

final class TaskWorkspaceModelTests: XCTestCase {
    func testSourceNotePersistsAndCanUndo() async throws {
        try await MainActor.run {
            let model = TaskWorkspaceModel(seedDemoData: false)
            let id = model.createTask(title: "关联验收", in: .inbox).taskID!
            let noteID = UUID()
            model.setSourceNote(id, noteID)
            let restored = try JSONDecoder().decode(Task.self, from: JSONEncoder().encode(model.task(for: id)!))
            XCTAssertEqual(restored.sourceNoteID, noteID)
            model.undo()
            XCTAssertNil(model.task(for: id)?.sourceNoteID)
        }
    }

    // MARK: - 行内日期提醒 ↔ 关联待办任务（双向同步）

    /// 笔记行内日期设提醒 → 收集箱自动创建关联待办（标题取块文本、提醒同步、
    /// sourceNoteID 回链）；已链接的行不再由正文投影排程通知，避免双响。
    func testInlineDateReminderCreatesLinkedTaskWithSyncedReminder() async throws {
        try await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar, seedDemoData: false)
            let noteID = model.createTask(title: "提醒笔记", in: .inbox).taskID!
            model.setKind(noteID, .note)
            let reminder = self.calendar.date(from: DateComponents(year: 2026, month: 11, day: 8, hour: 9))!
            var row = DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "11月8日 交房租")])
            row.checklist = ChecklistItemMeta(reminderAt: reminder, allDay: false)
            _ = model.commitEditorReference(noteID, document: NativeDocument(blocks: [
                DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "普通清单项")]),
                row,
            ]), sourceNoteID: nil)
            // 旧笔记中的纯文档提醒还没有关联任务，应由正文投影排程。
            XCTAssertEqual(model.task(for: noteID)?.document.checklistSummary?.reminders.count, 1)

            _ = model.setInlineDateReminder(noteID, line: 1, at: reminder)

            let linkedID = try XCTUnwrap(
                model.task(for: noteID)?.document.materialized().blocks[1].checklist?.reminderTaskID,
                "设置行内提醒应创建关联待办并回写块元数据")
            let linked = try XCTUnwrap(model.task(for: linkedID))
            XCTAssertEqual(linked.title, "11月8日 交房租")
            XCTAssertEqual(linked.reminderAt, reminder)
            XCTAssertEqual(linked.sourceNoteID, noteID)
            XCTAssertEqual(linked.list, .inbox)
            // 已关联的行交给任务侧排程，正文投影跳过避免双响。
            XCTAssertTrue(model.task(for: noteID)?.document.checklistSummary?.reminders.isEmpty == true)
        }
    }

    /// 关联待办被移入垃圾桶：块解除链接、提醒保留（正文扫描的通知接管），
    /// 悬浮菜单随后出现「设置待办任务」，可重建一条带同一提醒时间的新待办。
    func testTrashingLinkedTaskUnlinksButKeepsReminder() async throws {
        try await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar, seedDemoData: false)
            let noteID = model.createTask(title: "提醒笔记", in: .inbox).taskID!
            model.setKind(noteID, .note)
            _ = model.commitEditorReference(noteID, document: NativeDocument(blocks: [
                DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "11月8日 交房租")])]), sourceNoteID: nil)
            let reminder = self.calendar.date(from: DateComponents(year: 2026, month: 11, day: 8, hour: 9))!
            _ = model.setInlineDateReminder(noteID, line: 0, at: reminder)
            let linkedID = try XCTUnwrap(
                model.task(for: noteID)?.document.materialized().blocks[0].checklist?.reminderTaskID)

            _ = model.delete(linkedID)

            let unlinked = try model.task(for: noteID)!.document.materialized()
            XCTAssertNil(unlinked.blocks[0].checklist?.reminderTaskID, "进垃圾桶即解除链接")
            XCTAssertEqual(unlinked.blocks[0].checklist?.reminderAt, reminder, "块提醒保留，正文扫描接管")

            // 「设置待办任务」：重建一条新待办，带同一提醒时间并回链笔记。
            _ = model.setInlineDateReminder(noteID, line: 0, at: unlinked.blocks[0].checklist?.reminderAt)
            let recreatedID = try XCTUnwrap(
                model.task(for: noteID)?.document.materialized().blocks[0].checklist?.reminderTaskID)
            XCTAssertNotEqual(recreatedID, linkedID)
            XCTAssertEqual(model.task(for: recreatedID)?.reminderAt, reminder)
            XCTAssertEqual(model.task(for: recreatedID)?.sourceNoteID, noteID)
        }
    }

    /// 任务侧改/清提醒回写正文块；笔记侧清提醒只清任务的提醒、任务保留。
    func testInlineDateReminderSyncsBothWays() async throws {
        try await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar, seedDemoData: false)
            let noteID = model.createTask(title: "提醒笔记", in: .inbox).taskID!
            model.setKind(noteID, .note)
            _ = model.commitEditorReference(noteID, document: NativeDocument(blocks: [
                DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "11月8日 交房租")])]), sourceNoteID: nil)
            let first = self.calendar.date(from: DateComponents(year: 2026, month: 11, day: 8, hour: 9))!
            _ = model.setInlineDateReminder(noteID, line: 0, at: first)
            let linkedID = try XCTUnwrap(
                model.task(for: noteID)?.document.materialized().blocks[0].checklist?.reminderTaskID)

            // 任务侧改提醒 → 回写正文块。
            let second = self.calendar.date(from: DateComponents(year: 2026, month: 11, day: 9, hour: 18))!
            model.setReminder(linkedID, second)
            XCTAssertEqual(model.task(for: linkedID)?.reminderAt, second)
            let mirrored = try model.task(for: noteID)!.document.materialized()
            XCTAssertEqual(mirrored.blocks[0].checklist?.reminderAt, second)

            // 笔记侧清空提醒 → 任务只清提醒，任务保留（不替用户做删除决定）。
            _ = model.setInlineDateReminder(noteID, line: 0, at: nil)
            XCTAssertNil(model.task(for: linkedID)?.reminderAt)
            XCTAssertNotNil(model.task(for: linkedID), "清提醒不删除关联待办")
            let cleared = try model.task(for: noteID)!.document.materialized()
            XCTAssertNil(cleared.blocks[0].checklist?.reminderAt)
        }
    }

    func testInlineReminderTaskTitleTruncatesBlockText() {
        let long = String(repeating: "房租", count: 30)
        XCTAssertEqual(TaskWorkspaceModel.inlineReminderTaskTitle(from: "  11月8日 交房租  "), "11月8日 交房租")
        XCTAssertEqual(TaskWorkspaceModel.inlineReminderTaskTitle(from: "   "), "来自笔记的提醒")
        let truncated = TaskWorkspaceModel.inlineReminderTaskTitle(from: long)
        XCTAssertEqual(truncated.count, 41)
        XCTAssertTrue(truncated.hasSuffix("…"))
    }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }

    func testCreateTodayAndInboxUseDistinctRealSchedulesAndCounts() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar, seedDemoData: false)
            let initial = model.count(for: TaskListScope.today)
            let today = model.createTask(title: "Today task", in: .today).taskID!
            XCTAssertEqual(model.count(for: TaskListScope.today), initial + 1)
            XCTAssertEqual(model.selectedTask?.id, nil)
            XCTAssertEqual(model.task(for: today)?.schedule.dueAt, self.calendar.startOfDay(for: self.now))
            XCTAssertEqual(model.task(for: today)?.list, .inbox)

            let inbox = model.createTask(title: "Inbox task", in: .inbox).taskID!
            XCTAssertNil(model.task(for: inbox)?.schedule.dueAt)
            XCTAssertEqual(model.count(for: TaskListScope.inbox), 2)
        }
    }

    func testDateRefreshInvalidatesTodayGroupingWithoutMutatingTasks() async {
        await MainActor.run {
            var current = self.now
            let model = TaskWorkspaceModel(clock: { current }, calendar: self.calendar, seedDemoData: false)
            let id = model.createTask(title: "跨日任务", in: .today).taskID!
            let taskRevision = model.revision
            let dateRevision = model.dateRevision
            XCTAssertTrue(model.groups(for: .today).contains { $0.kind == .today && $0.tasks.contains { $0.id == id } })

            current = self.calendar.date(byAdding: .day, value: 1, to: current)!
            model.refreshDates()

            XCTAssertEqual(model.revision, taskRevision, "时钟刷新不是任务写入，不应触发持久化变更")
            XCTAssertEqual(model.dateRevision, dateRevision + 1)
            XCTAssertTrue(model.groups(for: .today).contains { $0.kind == .overdue && $0.tasks.contains { $0.id == id } })
        }
    }

    func testTaskListPaneWidthIsSharedAndClampedToProductBounds() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(seedDemoData: false)
            XCTAssertEqual(model.taskListPaneWidth, WFMetrics.listPreferred)

            // 这里原来写死 360。360 是「窗口最小宽度」那个数，不是列表最小宽度——
            // 它当时只是「一个小于 listMinimum(380) 的值」。listMinimum 调到 300 之后，
            // 360 落进了合法区间，断言就悄悄变成了在测「没有夹取」，所以改成显式小于。
            model.setTaskListPaneWidth(WFMetrics.listMinimum - 40)
            XCTAssertEqual(model.taskListPaneWidth, WFMetrics.listMinimum)

            model.setTaskListPaneWidth(520)
            XCTAssertEqual(model.taskListPaneWidth, WFMetrics.listMaximum)
        }
    }

    func testCompleteAndRestoreUpdateOpenCountAndKeepTodayCompletedGroup() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar, seedDemoData: false)
            let id = model.createTask(title: "task", in: .today).taskID!
            XCTAssertEqual(model.count(for: TaskListScope.today), 1)
            _ = model.complete(id, in: .today)
            XCTAssertEqual(model.task(for: id)?.status, .completed)
            XCTAssertEqual(model.count(for: TaskListScope.today), 0)
            XCTAssertTrue(model.groups(for: .today).contains {
                $0.kind == .completed && $0.tasks.contains { $0.id == id }
            })
            XCTAssertEqual(model.count(for: TaskListScope.completed), 1)
            _ = model.restore(id, in: .today)
            XCTAssertEqual(model.task(for: id)?.status, .active)
            XCTAssertEqual(model.count(for: TaskListScope.today), 1)
            XCTAssertFalse(model.groups(for: .today).contains { $0.kind == .completed })
        }
    }

    func testCompletedInboxTaskStaysOnInboxAndInClosedGroup() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar, seedDemoData: false)
            let id = model.createTask(title: "inbox", in: .inbox).taskID!
            _ = model.complete(id, in: .inbox)
            XCTAssertEqual(model.count(for: TaskListScope.inbox), 0)
            XCTAssertTrue(model.groups(for: .inbox).contains {
                $0.kind == .completed && $0.tasks.contains { $0.id == id }
            })
        }
    }

    func testNewParentWithChildrenStartsExpandedAndCanBeCollapsed() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar, seedDemoData: false)
            let parent = model.createTask(title: "parent", in: .today).taskID!
            let child = model.createChild(parent, title: "child").taskID!
            // Parent's schedule is today; add today's schedule to the child through the model action path.
            _ = model.setSchedule(child, TaskSchedule(dueAt: self.calendar.startOfDay(for: self.now)))
            let group = model.groups(for: .today).first!
            let initiallyExpanded = model.nodes(for: group, scope: .today)
            XCTAssertEqual(initiallyExpanded.map(\.task.id), [parent, child])
            XCTAssertEqual(initiallyExpanded.map(\.depth), [0, 1])

            model.toggleExpanded(parent)
            XCTAssertEqual(model.nodes(for: group, scope: .today).map(\.task.id), [parent])
        }
    }

    func testAddChildMenuKeepsParentSelectedAndRequestsInlineTitleEditing() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar, seedDemoData: false)
            let parentID = model.createTask(title: "parent", in: .inbox).taskID!
            let childID = model.requestChildTitleEditor(for: parentID)

            XCTAssertNotNil(childID)
            XCTAssertEqual(model.task(for: childID!)?.parentID, parentID)
            XCTAssertEqual(model.task(for: childID!)?.title, "")
            XCTAssertEqual(model.selectedTaskID, parentID)
            XCTAssertEqual(model.pendingChildTitleEditorID, childID)
            XCTAssertEqual(model.consumePendingChildTitleEditor(), childID)
            XCTAssertNil(model.pendingChildTitleEditorID)
        }
    }

    func testTodayAndRecentMatchedParentCarryUnscheduledChildren() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar, seedDemoData: false)
            let parent = model.createTask(title: "dated parent", in: .today).taskID!
            let child = model.createChild(parent, title: "undated child").taskID!

            for scope in [TaskListScope.today, .nextSevenDays] {
                let group = model.groups(for: scope).first!
                let nodes = model.nodes(for: group, scope: scope)
                XCTAssertEqual(nodes.map(\.task.id), [parent, child])
                XCTAssertEqual(nodes.map(\.depth), [0, 1])
            }

            model.toggleExpanded(parent)
            for scope in [TaskListScope.today, .nextSevenDays] {
                let group = model.groups(for: scope).first!
                XCTAssertEqual(model.nodes(for: group, scope: scope).map(\.task.id), [parent])
            }
        }
    }

    func testDeadlineOnlyTaskAppearsInTodayAndMatchesBadgeCount() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar, seedDemoData: false)
            let id = model.createTask(title: "deadline only", in: .inbox).taskID!
            _ = model.setDeadline(id, self.calendar.startOfDay(for: self.now))

            XCTAssertNil(model.task(for: id)?.schedule.dueAt)
            XCTAssertEqual(model.count(for: TaskListScope.today), 1)
            XCTAssertEqual(model.groups(for: .today).flatMap(\.tasks).map(\.id), [id])
        }
    }

    func testBulkShiftRangeUsesMostRecentSelectionAnchorLikeFlutter() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar, seedDemoData: false)
            let ids = (0..<4).map { model.createTask(title: "task \($0)", in: .inbox).taskID! }

            model.select(ids[0])
            model.toggleBulkSelection(ids[1])
            model.extendBulkSelection(to: ids[3], in: ids)

            XCTAssertEqual(model.bulkSelection, Set(ids[1...3]))
            XCTAssertEqual(model.bulkAnchorTaskID, ids[1])
            XCTAssertEqual(model.selectedTaskID, ids[0], "Modifier selection does not replace the Inspector task")

            model.selectFromKeyboard(ids[2])
            XCTAssertTrue(model.bulkSelection.isEmpty)
            XCTAssertEqual(model.bulkAnchorTaskID, ids[2])
            XCTAssertEqual(model.selectedTaskID, ids[2])
        }
    }

    func testOnlyMatchingChildIsPromotedToRoot() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar, seedDemoData: false)
            let parent = model.createTask(title: "undated parent", in: .inbox).taskID!
            let child = model.createChild(parent, title: "today child").taskID!
            _ = model.setSchedule(child, TaskSchedule(dueAt: self.calendar.startOfDay(for: self.now)))
            let nodes = model.visibleNodes(for: .today)
            XCTAssertEqual(nodes.map(\.task.id), [child])
            XCTAssertEqual(nodes.first?.depth, 0)
        }
    }

    func testParentMoveCarriesChildAndIndependentChildMoveFailsWithoutMutation() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar, seedDemoData: false)
            let parent = model.createTask(title: "parent", in: .inbox).taskID!
            let child = model.createChild(parent, title: "child").taskID!
            let before = [model.task(for: parent)!, model.task(for: child)!]
            XCTAssertEqual(model.moveToList(child, TaskList(name: "个人")), .failure(.childListMoveNotSupported))
            XCTAssertEqual([model.task(for: parent)!, model.task(for: child)!], before)
            _ = model.moveToList(parent, TaskList(name: "工作"))
            XCTAssertEqual(model.task(for: child)?.list, TaskList(name: "工作"))
        }
    }

    func testSelectionAndCollapsedStateStayInPresentationModel() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar)
            let rows = model.visibleNodes(for: .today)
            XCTAssertFalse(rows.isEmpty)
            model.selectAdjacent(1, in: .today)
            XCTAssertEqual(model.selectedTaskID, rows[0].task.id)
            model.selectAdjacent(1, in: .today)
            XCTAssertEqual(model.selectedTaskID, rows[1].task.id)
            model.toggleExpanded(rows[0].task.id)
            XCTAssertTrue(model.collapsedTaskIDs.contains(rows[0].task.id))
        }
    }

    func testInspectorTitleAndPriorityActionsUpdateSelectedDomainTask() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar,
                                           seedDemoData: false)
            let id = model.createTask(title: "Before", in: .inbox).taskID!
            model.select(id)

            _ = model.setTitle(id, "Edited title")
            _ = model.setPriority(id, .high)

            XCTAssertEqual(model.selectedTask?.title, "Edited title")
            XCTAssertEqual(model.selectedTask?.priority, .high)
        }
    }

    func testInspectorDocumentActionUpdatesTheSelectedDomainTask() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar,
                                           seedDemoData: false)
            let id = model.createTask(title: "Document task", in: .inbox).taskID!
            model.select(id)
            let document = NativeDocument(plainText: "First paragraph\nSecond paragraph")

            _ = model.setDocument(id, document)

            XCTAssertEqual(model.selectedTask?.document, document)
            XCTAssertEqual(model.selectedTask?.document.plainText,
                           "First paragraph\nSecond paragraph")
        }
    }

    func testTaskDocumentsRemainIsolatedWhenSelectionSwitchesBetweenTasks() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar,
                                           seedDemoData: false)
            let firstID = model.createTask(title: "First", in: .inbox).taskID!
            let secondID = model.createTask(title: "Second", in: .inbox).taskID!
            let firstDocument = NativeDocument(plainText: "First task details")
            let secondDocument = NativeDocument(plainText: "Second task details")

            _ = model.setDocument(firstID, firstDocument)
            model.select(firstID)
            _ = model.setDocument(secondID, secondDocument)
            model.select(secondID)
            XCTAssertEqual(model.selectedTask?.document, secondDocument)
            model.select(firstID)
            XCTAssertEqual(model.selectedTask?.document, firstDocument)
            XCTAssertEqual(model.task(for: secondID)?.document, secondDocument)
        }
    }

    func testDueDateAndDeadlineActionsPreserveIndependentScheduleFields() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar,
                                           seedDemoData: false)
            let id = model.createTask(title: "Scheduled", in: .inbox).taskID!
            let due = model.dateFromToday(1)
            let deadline = model.dateFromToday(7)
            _ = model.setSchedule(id, TaskSchedule(dueAt: self.now, hasTime: true,
                                                   deadlineAt: deadline))

            _ = model.setDueDate(id, due)
            XCTAssertEqual(model.task(for: id)?.schedule.dueAt, due)
            XCTAssertFalse(model.task(for: id)?.schedule.hasTime ?? true)
            XCTAssertEqual(model.task(for: id)?.schedule.deadlineAt, deadline)

            _ = model.setDeadline(id, nil)
            XCTAssertEqual(model.task(for: id)?.schedule.dueAt, due)
            XCTAssertNil(model.task(for: id)?.schedule.deadlineAt)
        }
    }

    func testClearingDueDatePreservesReminderDeadlineAndRecurrenceAndUndoesTogether() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar,
                                           seedDemoData: false)
            let id = model.createTask(title: "Scheduled", in: .inbox).taskID!
            let due = model.dateFromToday(1)
            let deadline = model.dateFromToday(7)
            let reminder = due.addingTimeInterval(-1800)
            let rule = RecurrenceRule(interval: 2, weekday: 3)
            _ = model.setSchedule(id, TaskSchedule(dueAt: due, hasTime: true, deadlineAt: deadline))
            model.setReminder(id, reminder)
            model.setRecurrence(id, frequency: .weekly, rule: rule)

            _ = model.clearDueDate(id)
            XCTAssertNil(model.task(for: id)?.schedule.dueAt)
            XCTAssertFalse(model.task(for: id)?.schedule.hasTime ?? true)
            XCTAssertEqual(model.task(for: id)?.reminderAt, reminder)
            XCTAssertEqual(model.task(for: id)?.schedule.deadlineAt, deadline)
            XCTAssertEqual(model.task(for: id)?.recurrenceRule, rule)

            model.undo()
            XCTAssertEqual(model.task(for: id)?.schedule.dueAt, due)
            XCTAssertEqual(model.task(for: id)?.reminderAt, reminder)
            XCTAssertEqual(model.task(for: id)?.schedule.deadlineAt, deadline)
            XCTAssertEqual(model.task(for: id)?.recurrenceRule, rule)
        }
    }

    func testClearingDatePopoverScheduleAlsoClearsRepeatButKeepsDeadlineAndUndoesTogether() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar,
                                           seedDemoData: false)
            let id = model.createTask(title: "Scheduled", in: .inbox).taskID!
            let due = model.dateFromToday(1)
            let deadline = model.dateFromToday(7)
            let reminder = due.addingTimeInterval(-1800)
            let rule = RecurrenceRule(interval: 2, weekday: 3)
            _ = model.setSchedule(id, TaskSchedule(dueAt: due, hasTime: true, deadlineAt: deadline))
            model.setReminder(id, reminder)
            model.setRecurrence(id, frequency: .weekly, rule: rule)

            _ = model.clearScheduledProperties(id)
            XCTAssertNil(model.task(for: id)?.schedule.dueAt)
            XCTAssertFalse(model.task(for: id)?.schedule.hasTime ?? true)
            XCTAssertNil(model.task(for: id)?.reminderAt)
            XCTAssertEqual(model.task(for: id)?.schedule.deadlineAt, deadline)
            XCTAssertEqual(model.task(for: id)?.recurrence, .never)
            XCTAssertNil(model.task(for: id)?.recurrenceRule)

            model.undo()
            XCTAssertEqual(model.task(for: id)?.schedule.dueAt, due)
            XCTAssertEqual(model.task(for: id)?.reminderAt, reminder)
            XCTAssertEqual(model.task(for: id)?.schedule.deadlineAt, deadline)
            XCTAssertEqual(model.task(for: id)?.recurrenceRule, rule)
        }
    }

    func testSelectedInspectorTaskReflectsCompleteAndRestoreActions() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar,
                                           seedDemoData: false)
            let id = model.createTask(title: "Selected", in: .today).taskID!
            model.select(id)

            _ = model.changeStatus(model.selectedTask!)
            XCTAssertEqual(model.selectedTaskID, id)
            XCTAssertEqual(model.selectedTask?.status, .completed)
            _ = model.changeStatus(model.selectedTask!)
            XCTAssertEqual(model.selectedTask?.status, .active)
        }
    }

    func testOnlyParentTasksCanChangeListAndDeleteClearsSelectedInspector() async {
        await MainActor.run {
            let model = TaskWorkspaceModel(clock: { self.now }, calendar: self.calendar,
                                           seedDemoData: false)
            let parent = model.createTask(title: "Parent", in: .inbox).taskID!
            let child = model.createChild(parent, title: "Child").taskID!
            XCTAssertTrue(model.canMoveToList(parent))
            XCTAssertFalse(model.canMoveToList(child))

            model.select(parent)
            _ = model.delete(parent)
            XCTAssertNil(model.selectedTaskID)
            XCTAssertEqual(model.task(for: parent)?.deletedAt, self.now)
            XCTAssertEqual(model.task(for: child)?.deletedAt, self.now)
        }
    }
}
