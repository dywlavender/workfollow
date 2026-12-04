import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class TaskRelationUndoBoundaryTests: XCTestCase {
    @MainActor private final class Fixture {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let handle = TipTapCompactHandle()
        let editor: TipTapCompactWebView
        let host: NSHostingView<TaskRelationTestEditor>
        let window: NSWindow
        let source: UUID

        init(document: NativeDocument = .empty, sourceNoteID: UUID? = nil) throws {
            source = try XCTUnwrap(workspace.createTask(title: "来源", in: .inbox).taskID)
            _ = workspace.setDocument(source, document)
            if let sourceNoteID { workspace.setSourceNote(source, sourceNoteID) }
            workspace.select(source)
            host = NSHostingView(rootView: TaskRelationTestEditor(workspace: workspace, id: source, handle: handle))
            window = InspectorPanelTestSupport.ownerWindow(for: host, width: 420, height: 220)
            editor = try TipTapTaskTestSupport.editor(in: host, id: source)
            try TipTapTaskTestSupport.command(editor, "focusEnd")
        }

        func apply(_ note: Note) throws -> Bool {
            let accepted = TaskRelationSelection.apply(.note(note), sourceTaskID: source,
                workspace: workspace, notes: [note], handle: handle)
            if accepted { try TipTapTaskTestSupport.wait("未提交关联") { self.task.sourceNoteID == note.id } }
            return accepted
        }
        func write(_ string: String) throws {
            try TipTapTaskTestSupport.command(editor, "insertText", ["text": string])
            try TipTapTaskTestSupport.wait("未提交后续输入") { self.task.document.plainText.hasSuffix(string) }
        }
        func history(_ name: String, until check: () -> Bool) throws {
            try TipTapTaskTestSupport.command(editor, name)
            try TipTapTaskTestSupport.wait("编辑器历史未写回", check)
        }
        var task: Task { workspace.task(for: source)! }
    }

    private func note(_ title: String) -> Note {
        Note(id: UUID(), title: title, document: .empty, folder: "资料", updatedAt: Date())
    }

    func testReferenceUndoRedoRestoresSelectedTextAndPreviousSourceInOneCommit() throws {
        let original = NativeDocument(plainText: "前文 被替换 后文")
        let previous = UUID()
        let fixture = try Fixture(document: original, sourceNoteID: previous)
        defer { fixture.window.close() }
        let selection = (original.plainText as NSString).range(of: "被替换")
        try TipTapTaskTestSupport.select(fixture.editor, selection)
        let target = note("新笔记")
        let revision = fixture.workspace.revision
        XCTAssertTrue(try fixture.apply(target))
        XCTAssertEqual(fixture.workspace.revision, revision + 1)
        let inserted = fixture.task.document
        XCTAssertFalse(inserted.plainText.contains("被替换"))
        try fixture.history("undo") { fixture.task.sourceNoteID == previous }
        XCTAssertEqual(fixture.workspace.revision, revision + 2)
        XCTAssertEqual(fixture.task.document.blocks, original.blocks)
        XCTAssertEqual(try TipTapTaskTestSupport.range(fixture.editor), selection)
        try fixture.history("redo") { fixture.task.sourceNoteID == target.id }
        XCTAssertEqual(fixture.workspace.revision, revision + 3)
        XCTAssertEqual(fixture.task.document, inserted)
    }

    func testLaterTypingUndoThenReferenceUndoAndRedoDoNotMerge() throws {
        let fixture = try Fixture()
        defer { fixture.window.close() }
        let target = note("笔记")
        try fixture.write("前文 ")
        let before = fixture.task.document
        XCTAssertTrue(try fixture.apply(target))
        let linked = fixture.task.document
        try fixture.write(" 后续输入")
        let afterTyping = fixture.task.document
        try fixture.history("undo") { fixture.task.document == linked }
        XCTAssertEqual(fixture.task.sourceNoteID, target.id)
        try fixture.history("undo") { fixture.task.document == before && fixture.task.sourceNoteID == nil }
        try fixture.history("undo") { fixture.task.document.isEmpty }
        try fixture.history("redo") { fixture.task.document == before }
        try fixture.history("redo") { fixture.task.document == linked && fixture.task.sourceNoteID == target.id }
        try fixture.history("redo") { fixture.task.document == afterTyping }
        XCTAssertEqual(fixture.task.sourceNoteID, target.id)
    }

    func testConsecutiveReferencesAndBusinessUndoKeepSourceInSync() throws {
        let fixture = try Fixture(document: NativeDocument(plainText: "正文 "))
        defer { fixture.window.close() }
        let original = fixture.task.document
        let a = note("A"), b = note("B")
        _ = fixture.workspace.setPriority(fixture.source, .medium)
        XCTAssertTrue(try fixture.apply(a))
        let afterA = fixture.task.document
        XCTAssertTrue(try fixture.apply(b))
        let afterB = fixture.task.document
        try fixture.history("undo") { fixture.task.sourceNoteID == a.id }
        XCTAssertEqual(fixture.task.document, afterA)
        fixture.workspace.undo()
        XCTAssertEqual(fixture.task.priority, .none)
        XCTAssertEqual(fixture.task.document, afterA)
        XCTAssertEqual(fixture.task.sourceNoteID, a.id)
        try fixture.history("undo") { fixture.task.sourceNoteID == nil }
        XCTAssertEqual(fixture.task.document.blocks, original.blocks)
        try fixture.history("redo") { fixture.task.sourceNoteID == a.id }
        XCTAssertEqual(fixture.task.document, afterA)
        try fixture.history("redo") { fixture.task.sourceNoteID == b.id }
        XCTAssertEqual(fixture.task.document, afterB)
    }

    func testTaskReferencePreservesSourceAndRejectedInsertionCannotChangeIt() throws {
        let previous = UUID()
        let fixture = try Fixture(sourceNoteID: previous)
        defer { fixture.window.close() }
        let targetID = try XCTUnwrap(fixture.workspace.createTask(title: "目标", in: .inbox).taskID)
        let target = try XCTUnwrap(fixture.workspace.task(for: targetID))
        XCTAssertTrue(TaskRelationSelection.apply(.task(target), sourceTaskID: fixture.source,
            workspace: fixture.workspace, notes: [], handle: fixture.handle))
        try TipTapTaskTestSupport.wait("任务引用未写入") { !fixture.task.document.isEmpty }
        XCTAssertEqual(fixture.task.sourceNoteID, previous)
        XCTAssertNil(fixture.task.parentID)
        try fixture.history("undo") { fixture.task.document.isEmpty }
        XCTAssertEqual(fixture.task.sourceNoteID, previous)
        try fixture.history("redo") { !fixture.task.document.isEmpty }
        let before = fixture.task
        fixture.host.rootView = TaskRelationTestEditor(workspace: fixture.workspace, id: fixture.source, handle: fixture.handle, readOnly: true)
        _ = try TipTapTaskTestSupport.editor(in: fixture.host, id: fixture.source, readOnly: true)
        XCTAssertFalse(try fixture.apply(note("拒绝")))
        XCTAssertEqual(fixture.task, before)
    }

    func testDeletionAfterReferenceHasItsOwnUndoAndKeepsSourceUntilReferenceUndo() throws {
        let fixture = try Fixture()
        defer { fixture.window.close() }
        let target = note("笔记")
        XCTAssertTrue(try fixture.apply(target))
        let linked = fixture.task.document
        try TipTapTaskTestSupport.run(fixture.editor, """
            const e = document.querySelector('.note-body').editor;
            const pos = e.state.selection.from;
            e.view.dispatch(e.state.tr.delete(pos - 1, pos));
            return true;
            """)
        try TipTapTaskTestSupport.wait("删除引用未写入") { fixture.task.document != linked }
        XCTAssertEqual(fixture.task.sourceNoteID, target.id)
        try fixture.history("undo") { fixture.task.document == linked }
        XCTAssertEqual(fixture.task.sourceNoteID, target.id)
        try fixture.history("undo") { fixture.task.document.isEmpty && fixture.task.sourceNoteID == nil }
    }
}
