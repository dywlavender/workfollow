import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import WorkFollow

/// 选中文字建任务（滴答笔记编辑器行为）：多行拆分、任务侧 sourceNoteID 回链、
/// 整批一个事务（一次撤销全部消失）。覆盖 TipTap 宿主的创建命令。
@MainActor
final class NoteSelectionCreateTaskTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 28_800)!
        return value
    }
    private var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 11, day: 5, hour: 12))!
    }

    private func workspace() -> TaskWorkspaceModel {
        TaskWorkspaceModel(clock: { self.now }, calendar: calendar, seedDemoData: false)
    }

    func testMultiLineSelectionCreatesOneTaskPerLineWithSourceBacklink() throws {
        let tasks = workspace()
        let noteID = try XCTUnwrap(tasks.createNote(title: "风控评审agent问题"))
        let ids = tasks.createTasksFromSelection(" 1、表述风格不一致 \n\n2、误判语义相反\n", noteID: noteID)
        XCTAssertEqual(ids.count, 2, "空行丢弃、首尾空白裁掉，每行一条")
        XCTAssertEqual(tasks.allTasks.filter { $0.sourceNoteID == noteID }.count, 2)
        XCTAssertEqual(tasks.allTasks.first { $0.id == ids[0] }?.title, "1、表述风格不一致")
        XCTAssertEqual(tasks.allTasks.first { $0.id == ids[1] }?.title, "2、误判语义相反")
        for id in ids {
            let task = try XCTUnwrap(tasks.task(for: id))
            XCTAssertEqual(task.list, .inbox)
            XCTAssertTrue(task.document.blocks.flatMap(\.runs).contains {
                $0.marks.contains(.link(NativeResourceLink.note(noteID).url.absoluteString))
            }, "任务正文要带可点回笔记的来源链接（与 AI 提取待办同款惯例）")
        }
    }

    func testSelectionBatchIsOneUndoStep() throws {
        let tasks = workspace()
        let noteID = try XCTUnwrap(tasks.createNote(title: "笔记"))
        _ = tasks.createTasksFromSelection("甲\n乙\n丙", noteID: noteID)
        XCTAssertEqual(tasks.allTasks.filter { !$0.isNoteTask && $0.deletedAt == nil }.count, 3)
        tasks.undo()
        XCTAssertTrue(tasks.allTasks.filter { !$0.isNoteTask && $0.deletedAt == nil }.isEmpty,
                      "整批一个撤销帧，一次撤销全部消失")
        XCTAssertNotNil(tasks.task(for: noteID), "撤销只回退任务批，不动笔记本体")
    }

    func testBlankSelectionCreatesNothing() throws {
        let tasks = workspace()
        let noteID = try XCTUnwrap(tasks.createNote(title: "笔记"))
        XCTAssertTrue(tasks.createTasksFromSelection("  \n \n", noteID: noteID).isEmpty)
        XCTAssertEqual(tasks.allTasks.filter { !$0.isNoteTask }.count, 0)
    }

    private func prefilledComposer(_ title: String) -> NSWindow {
        let composer = TaskQuickComposer(workspace: workspace(), fallbackSchedule: TaskSchedule(),
                                         presetSchedule: nil, presetPriority: .none,
                                         initialTitle: title, requestClose: {})
        return InspectorPanelTestSupport.ownerWindow(for: NSHostingView(rootView: composer),
            width: WFPlanningOverlayMetrics.composerWidth, height: WFPlanningOverlayMetrics.composerHeight)
    }

    func testLateFocusSelectAllIsCollapsedButCommandAIsPreserved() async throws {
        let original = "准备评审📌"
        let window = prefilledComposer(original)
        defer { window.close() }
        try await TipTapCompactTestSupport.wait("预填标题未聚焦") {
            (window.firstResponder as? NSTextView)?.string == original
        }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let end = NSRange(location: original.utf16.count, length: 0)
        try await TipTapCompactTestSupport.wait("初始光标应在末尾") { editor.selectedRange() == end }

        // 模拟焦点同步晚到，随后又有一次已排队的回调与用户的 ⌘A 相遇。
        editor.selectAll(nil)
        NotificationCenter.default.post(name: NSText.didBeginEditingNotification, object: editor)
        try await TipTapCompactTestSupport.wait("晚到的自动全选未被收起") { editor.selectedRange() == end }

        let originalMenu = NSApp.mainMenu
        let menu = NSMenu()
        let edit = menu.addItem(withTitle: "编辑", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.submenu = submenu
        NSApp.mainMenu = menu
        defer { NSApp.mainMenu = originalMenu }
        NotificationCenter.default.post(name: NSText.didBeginEditingNotification, object: editor)
        try TipTapCompactTestSupport.key("a", code: 0, modifiers: .command, in: window)
        try await _Concurrency.Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: original.utf16.count))
    }

    func testMouseSelectionSurvivesPendingFocusCallback() async throws {
        let original = "Review the plan"
        let window = prefilledComposer(original)
        defer { window.close() }
        try await TipTapCompactTestSupport.wait("初始光标应在末尾") {
            (window.firstResponder as? NSTextView)?.selectedRange() == NSRange(location: original.utf16.count, length: 0)
        }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        NotificationCenter.default.post(name: NSText.didBeginEditingNotification, object: editor)
        try InspectorPanelTestSupport.doubleClick(CGRect(x: 14, y: 7, width: 3, height: 3), in: editor, window: window)
        try await _Concurrency.Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 6))
    }

    func testNoteHostActionRoutesThroughWorkspace() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("note-selection-task-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        let tasks = environment.taskWorkspace
        let notes = environment.notesWorkspace
        let original = "准备评审\n通知同事📌"
        let noteID = notes.create(title: "笔记", document: NativeDocument(plainText: original))
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor)
        defer { window.close() }
        editor.display(try XCTUnwrap(notes.note(noteID)), dark: false, outline: false)
        try await TipTapCompactTestSupport.wait("笔记未打开") { editor.presentedNoteID == noteID }
        try TipTapTaskTestSupport.run(editor, """
            const e = document.querySelector('.note-body').editor;
            e.commands.setTextSelection({from:e.state.doc.firstChild.nodeSize + 1, to:e.state.doc.content.size - 1});
            return true;
            """)
        editor.performEditorCommand("createTasks")
        try await TipTapCompactTestSupport.wait("划词后应打开新建待办") {
            window.childWindows?.contains { $0.isVisible && $0.title == "新建待办" } == true
        }
        let panel = try InspectorPanelTestSupport.panel(title: "新建待办", below: window)
        try await TipTapCompactTestSupport.wait("标题应自动获得焦点") {
            (panel.firstResponder as? NSTextView)?.string == original
        }
        let title = try XCTUnwrap(panel.firstResponder as? NSTextView)
        try await _Concurrency.Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(title.selectedRange(), NSRange(location: original.utf16.count, length: 0))
        XCTAssertFalse(tasks.allTasks.contains { $0.sourceNoteID == noteID })
        title.insertText("确认", replacementRange: title.selectedRange())
        XCTAssertEqual(title.string, original + "确认")
        try InspectorPanelTestSupport.sendReturn(to: panel)
        try await TipTapCompactTestSupport.wait("没有创建两条关联任务") {
            tasks.allTasks.filter { $0.sourceNoteID == noteID }.count == 2
        }
        XCTAssertEqual(Set(tasks.allTasks.filter { $0.sourceNoteID == noteID }.map(\.title)), ["准备评审", "通知同事📌确认"])
        XCTAssertTrue(try XCTUnwrap(notes.note(noteID)).linkedTaskIDs.isEmpty)
    }
}
