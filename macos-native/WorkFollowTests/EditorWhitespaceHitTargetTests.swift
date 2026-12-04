import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class EditorWhitespaceHitTargetTests: XCTestCase {
    private func environment() -> AppEnvironment {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("editor-whitespace-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return AppEnvironment(directory: directory)
    }

    func testTaskWhitespaceReceivesClicksWithoutClaimingTitleSubtasksOrSidebar() throws {
        let environment = environment(), workspace = environment.taskWorkspace
        let id = try XCTUnwrap(workspace.createTask(title: "父任务", in: .inbox).taskID)
        _ = workspace.setDocument(id, NativeDocument(plainText: "第一行\n第二行文字\n最后一行")); _ = workspace.createChild(id, title: "子任务")
        environment.openTask(id)
        var frames: [InspectorRenderAnchor: CGRect] = [:]
        let host = NSHostingView(rootView: RootShellView(workspace: workspace, navigation: environment.navigation)
            .environmentObject(environment).coordinateSpace(name: "inspector-render").onPreferenceChange(InspectorFramesKey.self) { frames = $0 }.frame(width: 1200, height: 800))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1200, height: 800)
        defer { window.close() }
        let editor = try TipTapTaskTestSupport.editor(in: host, id: id)
        let bottom = try XCTUnwrap(TipTapTaskTestSupport.script(editor,
            "document.querySelector('.note-body p:last-child').getBoundingClientRect().bottom") as? CGFloat)
        try InspectorPanelTestSupport.click(CGRect(x: editor.bounds.midX, y: bottom + 1, width: 1, height: 2),
                                            in: editor, window: window)
        try TipTapTaskTestSupport.wait("任务空白点击未定位到正文末尾") {
            (try? TipTapTaskTestSupport.script(editor, """
                (() => {
                  const { selection } = document.querySelector('.note-body').editor.state;
                  return selection.empty && selection.$from.parent.textContent === '最后一行' && selection.$from.parentOffset === 4;
                })()
                """)) as? Bool == true
        }
        XCTAssertTrue(TipTapTaskTestSupport.isFocused(editor))
        let before = workspace.allTasks.filter { $0.parentID == id }.count
        try InspectorPanelTestSupport.click(try XCTUnwrap(frames[.addChild]), in: host, window: window)
        XCTAssertEqual(workspace.allTasks.filter { $0.parentID == id }.count, before + 1)
        let sidebar = try XCTUnwrap(host.superview).convert(NSPoint(x: 20, y: 180), from: host)
        XCTAssertFalse(host.hitTest(sidebar)?.isDescendant(of: editor) == true)
        let title = try XCTUnwrap(frames[.title])
        let titlePoint = try XCTUnwrap(host.superview).convert(NSPoint(x: title.midX, y: title.midY), from: host)
        XCTAssertFalse(host.hitTest(titlePoint)?.isDescendant(of: editor) == true)
    }
    func testFloatingTipTapCanvasPlacesCaretAfterTheLastBlock() async throws {
        let environment = environment()
        let notes = environment.notesWorkspace
        let id = notes.create(title: "空白点击", document: NativeDocument(plainText: "第一行\n第二行\n最后一行"))
        let controller = FloatingNoteWindowController.shared
        controller.attach(environment: environment)
        defer { controller.close(noteID: id) }
        controller.open(noteID: id)
        for _ in 0..<160 where environment.floatingTipTapEditors[id]?.presentedNoteID != id {
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        let editor = try XCTUnwrap(environment.floatingTipTapEditors[id])
        XCTAssertEqual(editor.presentedNoteID, id)
        let caret = try await editor.evaluateJavaScript("""
            (() => {
                const canvas = document.getElementById('canvas');
                const editor = document.querySelector('.note-body').editor;
                canvas.dispatchEvent(new MouseEvent('mousedown', {bubbles:true, cancelable:true, button: 0}));
                return editor.state.selection.from === editor.state.doc.content.size - 1;
            })()
            """) as? Bool
        XCTAssertEqual(caret, true)
        controller.close(noteID: id)
        for _ in 0..<160 where controller.isOpen(id) {
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        XCTAssertFalse(controller.isOpen(id))
    }
}
