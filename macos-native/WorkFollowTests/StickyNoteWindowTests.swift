import AppKit
import XCTest
@testable import WorkFollow

/// Real native editor input exercises the task transaction and undo path.
@MainActor
final class StickyNoteWindowTests: XCTestCase {
    private let controller = StickyNoteWindowController.shared
    private let windows = FloatingEditorWindowController.shared

    override func setUp() { super.setUp(); windows.closeAll() }
    override func tearDown() { windows.closeAll(); super.tearDown() }

    private func create(_ title: String, in workspace: TaskWorkspaceModel,
                        document: NativeDocument = .empty) throws -> UUID {
        let id = try XCTUnwrap(workspace.createTask(title: title, in: .inbox).taskID)
        _ = workspace.setDocument(id, document)
        return id
    }

    private func open(_ id: UUID, in workspace: TaskWorkspaceModel) throws -> (FloatingEditorPanel, TipTapCompactWebView) {
        controller.attach(workspace: workspace)
        controller.open(taskID: id)
        let panel = try XCTUnwrap(windows.panel(for: .task(id)))
        return (panel, try TipTapTaskTestSupport.editor(in: try XCTUnwrap(panel.contentView), id: id))
    }

    func testOpenRegistersSingleInstancePerTask() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let id = try create("便签", in: workspace)
        let (panel, _) = try open(id, in: workspace)
        controller.open(taskID: id)
        XCTAssertEqual(controller.openTaskIDs, [id])
        XCTAssertTrue(windows.panel(for: .task(id)) === panel)
        XCTAssertEqual(panel.level, .floating)
        XCTAssertFalse(panel.hidesOnDeactivate)
    }

    func testEditorWritesBackToStore() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let id = try create("便签", in: workspace)
        let (_, editor) = try open(id, in: workspace)
        try TipTapTaskTestSupport.command(editor, "insertText", ["text": "便签里改的内容"])
        try TipTapTaskTestSupport.wait("浮窗正文没有写回任务") {
            workspace.task(for: id)?.document.plainText == "便签里改的内容"
        }
    }

    func testStoreChangeFeedsBackToPanel() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let id = try create("便签", in: workspace)
        let (panel, editor) = try open(id, in: workspace)
        _ = workspace.setDocument(id, NativeDocument(plainText: "主窗口改的"))
        InspectorPanelTestSupport.settle(panel)
        try TipTapTaskTestSupport.wait("外部正文未同步到浮窗") { editor.document.plainText == "主窗口改的" }
        XCTAssertEqual(editor.documentIdentity, id)
    }

    func testNativeEditingKeepsRichStructureAndSupportsUndo() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let document = NativeDocument(blocks: [
            DocumentBlock(kind: .heading(1), runs: [DocumentRun(text: "标题", marks: [.bold])]),
            DocumentBlock(kind: .bullet, runs: [DocumentRun(text: "父项")]),
            DocumentBlock(kind: .bullet, runs: [DocumentRun(text: "子项")], indentLevel: 1)
        ])
        let id = try create("富文本", in: workspace, document: document)
        let (panel, editor) = try open(id, in: workspace)
        try TipTapTaskTestSupport.command(editor, "focusEnd")
        try TipTapTaskTestSupport.command(editor, "insertText", ["text": "追加"])
        InspectorPanelTestSupport.settle(panel)
        let updated = try XCTUnwrap(workspace.task(for: id)?.document)
        XCTAssertEqual(updated.blocks[0].kind, .heading(1))
        XCTAssertTrue(updated.blocks[0].runs[0].marks.contains(.bold))
        XCTAssertEqual(updated.blocks[2].indentLevel, 1)
        XCTAssertTrue(updated.plainText.hasSuffix("子项追加"))
        XCTAssertTrue(editor.canUndo)
        try TipTapTaskTestSupport.command(editor, "undo")
        try TipTapTaskTestSupport.wait("撤销内容没有写回任务") {
            workspace.task(for: id)?.document.plainText == document.plainText
        }
    }

    func testCloseCommitsMarkedTextWithoutWaiting() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let id = try create("关闭保存", in: workspace, document: NativeDocument(plainText: "甲"))
        let (_, editor) = try open(id, in: workspace)
        try TipTapTaskTestSupport.select(editor, NSRange(location: 1, length: 0))
        let client = try TipTapTaskTestSupport.inputClient(editor)
        client.setMarkedText("组合输入", selectedRange: NSRange(location: 4, length: 0), replacementRange: client.selectedRange())
        controller.close(taskID: id)
        try TipTapTaskTestSupport.wait("关闭浮窗未提交正文") { workspace.task(for: id)?.document.plainText == "甲组合输入" }
        XCTAssertFalse(controller.isOpen(id))
    }

    func testTaskDeleteClosesStickyNote() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let id = try create("删除", in: workspace)
        _ = try open(id, in: workspace)
        _ = workspace.delete(id)
        try TipTapTaskTestSupport.wait("任务删除后浮窗仍然打开") {
            !controller.isOpen(id) && windows.panel(for: .task(id)) == nil
        }
    }

    func testMultipleEditorsStayBoundWhenMainSelectionChanges() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let a = try create("A", in: workspace), b = try create("B", in: workspace)
        let (_, first) = try open(a, in: workspace)
        controller.open(taskID: b)
        workspace.select(b)
        try TipTapTaskTestSupport.command(first, "insertText", ["text": "只写入 A"])
        XCTAssertEqual(first.documentIdentity, a)
        try TipTapTaskTestSupport.wait("正文没有写回原任务") {
            workspace.task(for: a)?.document.plainText == "只写入 A"
        }
        XCTAssertEqual(workspace.task(for: b)?.document.plainText, "")
        XCTAssertEqual(Set(controller.openTaskIDs), [a, b])
    }
}
