import AppKit
import XCTest
@testable import WorkFollow

/// P2：检查项行内铃铛/删除命中区、提醒落库与剪贴板口径。
@MainActor
final class ChecklistEditorInteractionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let reminder = Date(timeIntervalSince1970: 1_800_003_600)

    func testWorkspaceWritesAndClearsItemReminder() throws {
        let id = UUID()
        var task = Task(id: id, title: "清单", document: checklistDocument(), tags: [],
                        list: TaskList(name: "收件箱"), priority: .none,
                        schedule: TaskSchedule(), parentID: nil, childOrder: 0,
                        createdAt: now, updatedAt: now)
        task.kind = .checklist
        let workspace = TaskWorkspaceModel(clock: { self.now }, seedDemoData: false, initialTasks: [task])

        XCTAssertEqual(workspace.setChecklistItemReminder(id, line: 0, at: reminder).taskID, id)
        XCTAssertEqual(workspace.checklistItemMeta(id, line: 0)?.reminderAt, reminder)
        XCTAssertEqual(workspace.task(for: id)?.document.checklistSummary?.reminders.count, 1)

        XCTAssertEqual(workspace.setChecklistItemReminder(id, line: 0, at: nil).taskID, id)
        XCTAssertNil(workspace.checklistItemMeta(id, line: 0)?.reminderAt)
        XCTAssertEqual(workspace.task(for: id)?.document.checklistSummary?.reminders.count, 0)
    }

    func testRemovingAnItemDropsItsReminderFromTheSummary() throws {
        let id = UUID()
        var task = Task(id: id, title: "清单", document: checklistDocument(), tags: [],
                        list: TaskList(name: "收件箱"), priority: .none,
                        schedule: TaskSchedule(), parentID: nil, childOrder: 0,
                        createdAt: now, updatedAt: now)
        task.kind = .checklist
        let workspace = TaskWorkspaceModel(clock: { self.now }, seedDemoData: false, initialTasks: [task])
        _ = workspace.setChecklistItemReminder(id, line: 1, at: reminder)
        XCTAssertEqual(workspace.task(for: id)?.document.checklistSummary?.reminders.count, 1)

        var shortened = try XCTUnwrap(workspace.task(for: id)?.document)
        shortened.blocks.removeLast()
        _ = workspace.setDocument(id, shortened)

        XCTAssertEqual(workspace.task(for: id)?.document.checklistSummary?.reminders.count, 0)
        XCTAssertEqual(workspace.task(for: id)?.document.checklistSummary?.total, 1)
    }

    func testReminderPresetsAndCustomDefaultUseCalendarDays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let morning = calendar.date(from: DateComponents(year: 2026, month: 10, day: 25, hour: 8))!
        let morningPresets = ChecklistItemReminderPanel.presets(now: morning, calendar: calendar)
        XCTAssertEqual(morningPresets.map(\.title), ["今天 09:00", "今天 18:00", "明天 09:00"])
        XCTAssertEqual(morningPresets[0].date,
                       calendar.date(from: DateComponents(year: 2026, month: 10, day: 25, hour: 9)))
        XCTAssertEqual(morningPresets[1].date,
                       calendar.date(from: DateComponents(year: 2026, month: 10, day: 25, hour: 18)))
        XCTAssertEqual(morningPresets[2].date,
                       calendar.date(from: DateComponents(year: 2026, month: 10, day: 26, hour: 9)))
        XCTAssertEqual(ChecklistItemReminderPanel.defaultCustomDate(now: morning, calendar: calendar),
                       morningPresets[2].date)

        let evening = calendar.date(from: DateComponents(year: 2026, month: 10, day: 25, hour: 20))!
        let eveningPresets = ChecklistItemReminderPanel.presets(now: evening, calendar: calendar)
        XCTAssertEqual(eveningPresets.map(\.title), ["明天 09:00", "明天 18:00", "后天 09:00"])
        XCTAssertTrue(eveningPresets.allSatisfy { $0.date > evening },
                      "已过去的固定时刻不能再作为预设")
        XCTAssertEqual(ChecklistItemReminderPanel.dayText(
            eveningPresets[2].date, now: evening, calendar: calendar), "后天")
    }

    /// 翻页只在原位伸缩：锚点在上方时底边贴住不动向上长，在下方时顶边贴住向下长，
    /// 不再因日历页更高而翻到另一侧（表现为弹框消失后在别处重新出现）。
    func testReminderPanelResizeKeepsAnchorSidePinned() {
        let bounds = NSRect(x: 0, y: 0, width: 800, height: 1000)
        let safe = bounds.insetBy(dx: 8, dy: 8)
        let placed = NSRect(x: 400, y: 600, width: 252, height: 240)

        // 锚点在下方（面板悬于锚点上方）：变高时底边不动、向上扩。
        let grown = ChecklistItemReminderPanel.pinnedFrame(placed: placed,
            size: CGSize(width: 252, height: 330), side: .above, bounds: bounds)
        XCTAssertEqual(grown.minY, placed.minY)
        XCTAssertEqual(grown.maxY, placed.minY + 330)
        XCTAssertEqual(grown.width, placed.width)
        // 锚点在上方（面板挂于锚点下方）：变高时顶边不动、向下扩。
        let below = ChecklistItemReminderPanel.pinnedFrame(placed: placed,
            size: CGSize(width: 252, height: 330), side: .below, bounds: bounds)
        XCTAssertEqual(below.maxY, placed.maxY)
        XCTAssertEqual(below.minY, placed.maxY - 330)
        // 向上扩越出安全区：整体挤回可视范围，内容仍完整。
        let clamped = ChecklistItemReminderPanel.pinnedFrame(placed:
            NSRect(x: 400, y: safe.maxY - 240, width: 252, height: 240),
            size: CGSize(width: 252, height: 330), side: .above, bounds: bounds)
        XCTAssertTrue(safe.contains(clamped))
        XCTAssertEqual(clamped.height, 330)
    }

    func testCalendarSelectionCombinesDayWithHalfHourTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 25, hour: 20))!
        let options = ChecklistItemReminderPanel.halfHourOptions(day: now, calendar: calendar)
        XCTAssertEqual(options.count, 48)
        XCTAssertEqual(ChecklistItemReminderPanel.clockText(options[0], calendar: calendar), "00:00")
        XCTAssertEqual(ChecklistItemReminderPanel.clockText(options[47], calendar: calendar), "23:30")

        let available = ChecklistItemReminderPanel.availableHalfHourOptions(
            day: now, now: now, calendar: calendar)
        XCTAssertEqual(ChecklistItemReminderPanel.clockText(available.first!, calendar: calendar), "20:30")
        XCTAssertTrue(available.allSatisfy { $0 > now })
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!
        XCTAssertEqual(ChecklistItemReminderPanel.availableHalfHourOptions(
            day: tomorrow, now: now, calendar: calendar).count, 48)

        let day = calendar.date(from: DateComponents(year: 2026, month: 11, day: 3))!
        let merged = try XCTUnwrap(ChecklistItemReminderPanel.combined(day: day, time: options[37],
                                                                      calendar: calendar))
        XCTAssertEqual(calendar.dateComponents([.year, .month, .day, .hour, .minute], from: merged),
                       DateComponents(year: 2026, month: 11, day: 3, hour: 18, minute: 30))
        XCTAssertEqual(ChecklistItemReminderPanel.dayText(now, now: now, calendar: calendar), "今天")
        XCTAssertEqual(ChecklistItemReminderPanel.dayText(now.addingTimeInterval(86_400),
                                                          now: now, calendar: calendar), "明天")
    }

    func testPresentingAndDismissingTheReminderPanelTracksItsLifetime() throws {
        let window = InspectorPanelTestSupport.ownerWindow(for: NSView(), width: 420, height: 320)
        defer { window.close() }
        let anchor = window.convertToScreen(CGRect(x: 100, y: 100, width: 18, height: 18))
        let panel = ChecklistItemReminderPanel(anchor: anchor, owner: window, now: now, calendar: .current,
                                                current: nil, onSelect: { _ in })
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(panel.canBecomeKey, "面板需要键盘焦点才能响应 Return/Esc")
        XCTAssertEqual(panel.parent, window)
        panel.dismiss()
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(panel.parent)
    }

    func testChecklistRevealRequestIsConsumedOnlyForItsTask() throws {
        let workspace = TaskWorkspaceModel(clock: { self.now }, seedDemoData: false)
        let taskID = UUID()
        let blockID = UUID()
        workspace.requestChecklistReveal(taskID: taskID, blockID: blockID)
        XCTAssertNil(workspace.consumeChecklistReveal(for: UUID()), "别的任务不能消费这条定位请求")
        XCTAssertEqual(workspace.consumeChecklistReveal(for: taskID), blockID)
        XCTAssertNil(workspace.consumeChecklistReveal(for: taskID), "定位请求只消费一次")
    }

    // MARK: - Helpers

    private func checklistDocument() -> NativeDocument {
        NativeDocument(blocks: [
            DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "第一项")]),
            DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "第二项")])
        ])
    }

}
