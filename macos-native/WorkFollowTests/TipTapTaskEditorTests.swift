import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class TipTapTaskEditorTests: XCTestCase {
    func testTaskSlashAndCompletionsConsumeTheirQueries() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let id = try XCTUnwrap(workspace.createTask(title: "整理方案", in: .inbox).taskID)
        let related = try XCTUnwrap(workspace.createTask(title: "发布方案", in: .inbox).taskID)
        _ = workspace.saveList("交付计划")
        XCTAssertNotNil(workspace.createTag("重点"))
        var commands: [String] = []
        let actions = TaskEditorHostActions.forTask(id, workspace: workspace, environment: nil,
            createChild: { commands.append("子任务") }, openTags: { commands.append("标签") },
            openRelation: { commands.append("关联任务/笔记") })
        let handle = TipTapCompactHandle()
        let host = NSHostingView(rootView: ScrollView {
            TaskRelationTestEditor(workspace: workspace, id: id, handle: handle, floating: false, taskActions: actions)
        })
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 420, height: 420)
        defer { window.close() }
        let editor = try TipTapTaskTestSupport.editor(in: host, id: id)
        _ = try TipTapTaskTestSupport.inputClient(editor)
        try TipTapTaskTestSupport.command(editor, "insertText", ["text": "/"])
        try TipTapTaskTestSupport.wait("任务斜杠菜单未完整展开") {
            (try? TipTapTaskTestSupport.script(editor, """
                (() => {
                  const menu = document.querySelector('.slash-menu:not([hidden])');
                  if (!menu) return false;
                  const rows = [...menu.querySelectorAll('[data-format]')];
                  return rows[0]?.dataset.format === 'paragraph' &&
                    ['task.child','task.tags','task.relation'].every(id => rows.some(row => row.dataset.format === id)) &&
                    menu.getBoundingClientRect().bottom <= innerHeight + 1;
                })()
                """)) as? Bool == true
        }
        _ = try TipTapTaskTestSupport.script(editor, "document.querySelector('[data-format=\"task.child\"]').click()")
        try TipTapTaskTestSupport.wait("子任务动作未交给宿主") { commands == ["子任务"] }
        XCTAssertTrue(workspace.task(for: id)?.document.isEmpty == true)

        _ = try TipTapTaskTestSupport.inputClient(editor)
        try TipTapTaskTestSupport.wait("任务正文未获得焦点") {
            (try? TipTapTaskTestSupport.script(editor, "document.querySelector('.note-body').editor.view.hasFocus()")) as? Bool == true
        }
        try TipTapTaskTestSupport.command(editor, "insertText", ["text": "#重"])
        try chooseSuggestion("重点", editor: editor)
        try TipTapTaskTestSupport.wait("标签未写回任务") { workspace.task(for: id)?.tags == ["重点"] }
        XCTAssertTrue(workspace.task(for: id)?.document.isEmpty == true)

        try TipTapTaskTestSupport.command(editor, "insertText", ["text": "~交付"])
        try chooseSuggestion("交付计划", editor: editor)
        try TipTapTaskTestSupport.wait("任务未移动到新清单") { workspace.task(for: id)?.list.name == "交付计划" }
        XCTAssertTrue(workspace.task(for: id)?.document.isEmpty == true)

        try TipTapTaskTestSupport.command(editor, "insertText", ["text": "[[发布"])
        try chooseSuggestion("发布方案", editor: editor)
        let link = DocumentMark.link(NativeResourceLink.task(related).url.absoluteString)
        try TipTapTaskTestSupport.wait("关联任务没有写入正文") {
            let runs = workspace.task(for: id)?.document.blocks.flatMap(\.runs) ?? []
            return runs.contains { $0.text == "发布方案" && $0.marks.contains(link) }
        }
    }

    func testChecklistBellOpensNativePanelAndKeepsTheEditorSession() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let id = try XCTUnwrap(workspace.createTask(title: "清单提醒", in: .inbox).taskID)
        _ = workspace.setKind(id, .checklist)
        let first = DocumentBlock(kind: .checklist(false), runs: [.init(text: "发送稿件")])
        let second = DocumentBlock(kind: .checklist(false), runs: [.init(text: "核对时间")])
        _ = workspace.setDocument(id, NativeDocument(blocks: [first, second]))
        let handle = TipTapCompactHandle()
        let host = NSHostingView(rootView: TaskRelationTestEditor(workspace: workspace, id: id, handle: handle))
        let owner = InspectorPanelTestSupport.ownerWindow(for: host, width: 540, height: 480)
        defer { owner.close() }
        let editor = try TipTapTaskTestSupport.editor(in: host, id: id)
        let token = editor.activeToken
        _ = try TipTapTaskTestSupport.script(editor, "document.querySelector('.task-item-reminder').click()")
        let panel = try InspectorPanelTestSupport.panel(title: "检查事项提醒", below: owner)
        let preset = try XCTUnwrap(ChecklistItemReminderPanel.presets(now: workspace.clock(), calendar: workspace.calendar).first)
        let card = try XCTUnwrap(panel.contentView)
        InspectorPanelTestSupport.settle(panel)
        // The borderless panel hosts virtual SwiftUI buttons. Click the first preset row and the confirmation button.
        try InspectorPanelTestSupport.click(CGRect(x: 0, y: 4, width: card.bounds.width,
            height: ScheduleMetrics.optionRowHeight), in: card, window: panel)
        try InspectorPanelTestSupport.click(CGRect(x: card.bounds.midX, y: card.bounds.height - 40,
            width: card.bounds.width / 2, height: 26), in: card, window: panel)
        try TipTapTaskTestSupport.wait("提醒未写回当前检查项") {
            workspace.task(for: id)?.document.blocks.first?.checklist?.reminderAt == preset.date
        }
        XCTAssertEqual(editor.activeToken, token)
        XCTAssertEqual(workspace.task(for: id)?.document.blocks.last, second)
        XCTAssertEqual(try TipTapTaskTestSupport.script(editor,
            "document.querySelector('.task-item-reminder').dataset.reminded") as? String, "true")
        XCTAssertNotNil(workspace.task(for: id)?.document.noteBlocks)
    }

    func testEmptyChecklistItemAlignsWithPreviousItemsInTaskDetail() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let id = try XCTUnwrap(workspace.createTask(title: "检查项对齐", in: .inbox).taskID)
        _ = workspace.setKind(id, .checklist)
        _ = workspace.setDocument(id, NativeDocument(blocks: ["发送稿件", "核对时间"].map {
            DocumentBlock(kind: .checklist(false), runs: [.init(text: $0)])
        }))
        let host = NSHostingView(rootView: ScrollView {
            TaskRelationTestEditor(workspace: workspace, id: id, handle: TipTapCompactHandle(), floating: false)
        })
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 420, height: 420)
        defer { window.close() }
        let editor = try TipTapTaskTestSupport.editor(in: host, id: id)
        _ = try TipTapTaskTestSupport.inputClient(editor)
        _ = try TipTapTaskTestSupport.script(editor, "document.querySelector('.note-body').editor.commands.focus('end')")
        try TipTapTaskTestSupport.wait("光标尚未位于最后一项") {
            (try? TipTapTaskTestSupport.script(editor, """
                document.querySelector('.note-body').editor.state.selection.$from.parent.textContent === '核对时间'
                """)) as? Bool == true
        }
        try InspectorPanelTestSupport.sendReturn(to: window)
        try TipTapTaskTestSupport.wait("回车未新增空检查项") {
            (try? TipTapTaskTestSupport.script(editor, "document.querySelectorAll('li[data-type=taskItem]').length")) as? Int == 3
        }
        let offset = try TipTapTaskTestSupport.script(editor, """
            (() => {
              const boxes = document.querySelectorAll('li[data-type=taskItem] > label > input');
              return boxes[2].getBoundingClientRect().left - boxes[1].getBoundingClientRect().left;
            })()
            """) as? Double
        XCTAssertEqual(try XCTUnwrap(offset), 0, accuracy: 0.5)
    }

    func testPastedFileUsesTaskAttachmentsAndPreservesTheDocument() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let id = try XCTUnwrap(workspace.createTask(title: "文件粘贴", in: .inbox).taskID)
        _ = workspace.setDocument(id, NativeDocument(plainText: "原正文"))
        let handle = TipTapCompactHandle()
        let host = NSHostingView(rootView: TaskRelationTestEditor(workspace: workspace, id: id, handle: handle))
        let owner = InspectorPanelTestSupport.ownerWindow(for: host)
        defer { owner.close() }
        let editor = try TipTapTaskTestSupport.editor(in: host, id: id)
        try TipTapTaskTestSupport.run(editor, """
            const transfer = new DataTransfer();
            transfer.items.add(new File(['验收附件'], '材料.txt', { type: 'text/plain' }));
            document.querySelector('.note-body').dispatchEvent(new ClipboardEvent('paste', { bubbles: true, clipboardData: transfer }));
            return true;
            """)
        try TipTapTaskTestSupport.wait("粘贴文件未进入附件") { workspace.task(for: id)?.attachments.count == 1 }
        let attachment = try XCTUnwrap(workspace.task(for: id)?.attachments.first)
        let url = try XCTUnwrap(NativeAttachmentFiles.url(for: attachment))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(attachment.name, "材料.txt")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "验收附件")
        XCTAssertEqual(workspace.task(for: id)?.document.plainText, "原正文")
    }

    func testAISelectionWritesAndUndoesInTheFirstTaskParagraph() async throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let id = try XCTUnwrap(workspace.createTask(title: "生成答复", in: .inbox).taskID)
        _ = workspace.setDocument(id, NativeDocument(plainText: "准备好提交材料"))
        let handle = TipTapCompactHandle()
        let host = NSHostingView(rootView: TaskRelationTestEditor(workspace: workspace, id: id, handle: handle))
        let owner = InspectorPanelTestSupport.ownerWindow(for: host)
        defer { owner.close() }
        let editor = try await TipTapCompactTestSupport.editor(handle, id: id)
        _ = try await editor.evaluateJavaScript("document.querySelector('.note-body').editor.commands.setTextSelection({from:1,to:8})")
        let packet = try await editor.call("aiSelectionSnapshot")
        let target = try XCTUnwrap(AISelectionTarget(editor: editor, packet: try XCTUnwrap(packet as? [String: Any])))
        XCTAssertEqual(target.source.title, "生成答复")
        let applied = await target.applyAsync("确认并提交材料", inserting: false)
        XCTAssertTrue(applied)
        try await TipTapCompactTestSupport.wait("AI 没有回写任务正文") {
            workspace.task(for: id)?.document.plainText == "确认并提交材料"
        }
        let undone = await target.undoWriteAsync()
        XCTAssertTrue(undone)
        try await TipTapCompactTestSupport.wait("AI 回写没有撤销") {
            workspace.task(for: id)?.document.plainText == "准备好提交材料"
        }
    }

    private func chooseSuggestion(_ title: String, editor: TipTapCompactWebView) throws {
        let label = String(decoding: try JSONEncoder().encode(title), as: UTF8.self)
        let option = "[...document.querySelectorAll('.wiki-suggestions:not([hidden]) .wiki-option')].find(option => option.querySelector('.wiki-title')?.textContent === " + label + ")"
        try TipTapTaskTestSupport.wait("没有显示「\(title)」补全") {
            (try? TipTapTaskTestSupport.script(editor, "!!(" + option + ")")) as? Bool == true
        }
        let allowed = try TipTapTaskTestSupport.script(editor, """
            document.querySelector('.note-body').dispatchEvent(new KeyboardEvent('keydown', {
              key: 'Enter', bubbles: true, cancelable: true
            }))
            """) as? Bool
        XCTAssertEqual(allowed, false, "回车应交给当前补全候选")
    }
}
