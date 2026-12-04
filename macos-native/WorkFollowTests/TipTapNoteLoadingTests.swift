import AppKit
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
final class TipTapNoteLoadingTests: XCTestCase {
    private func makeEnvironment() -> AppEnvironment {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tiptap-note-loading-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return AppEnvironment(directory: directory)
    }

    func testFailedLoadKeepsOutgoingEditsAndLetsAnotherNoteOpen() async throws {
        let environment = makeEnvironment()
        let notes = environment.notesWorkspace
        let first = notes.create(title: "原笔记", document: NativeDocument(plainText: "原文"))
        let incompatible = TipTapNoteNode(type: "doc", content: [
            .init(type: "noteTitle", content: [.text("旧格式")]),
            .init(type: "legacyUnsupportedBlock")
        ])
        let invalid = notes.create(title: "旧格式", document: incompatible.nativeBody())
        let next = notes.create(title: "另一篇笔记", document: NativeDocument(plainText: "可正常打开的正文"))
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor)
        defer { window.close() }
        var issue: String?
        editor.onIssue = { issue = $0 }

        editor.display(try XCTUnwrap(notes.note(first)), dark: false, outline: false)
        try await wait("原笔记未打开") { editor.presentedNoteID == first }
        let token = try XCTUnwrap(editor.activeToken)
        _ = try await editor.evaluateJavaScript("""
            const note = document.querySelector('.note-body').editor;
            note.commands.insertContentAt(note.state.doc.content.size - 1, '和待保存内容');
            """)
        editor.display(try XCTUnwrap(notes.note(invalid)), dark: false, outline: false)
        try await wait("不兼容的正文未报告加载失败") { issue != nil }
        XCTAssertEqual(notes.note(first)?.document.plainText, "原文和待保存内容")
        XCTAssertEqual(notes.note(invalid)?.document.noteBlocks, incompatible)
        let priorSessionSurvived = try await editor.callAsyncJavaScript(
            "return window.tipTapNotes.snapshot(token) !== null;",
            arguments: ["token": token], in: nil, contentWorld: .page
        ) as? Bool
        XCTAssertEqual(priorSessionSurvived, true)

        editor.display(try XCTUnwrap(notes.note(next)), dark: false, outline: false)
        try await wait("一篇笔记加载失败后，下一篇笔记仍停在空白页") {
            editor.presentedNoteID == next && issue == nil
        }
        let body = try await editor.evaluateJavaScript("document.querySelector('.note-body > p').textContent") as? String
        XCTAssertEqual(body, "可正常打开的正文")

        editor.display(try XCTUnwrap(notes.note(first)), dark: false, outline: false)
        try await wait("无法切回原笔记") { editor.presentedNoteID == first }
        let restored = try await editor.evaluateJavaScript("document.querySelector('.note-body > p').textContent") as? String
        XCTAssertEqual(restored, "原文和待保存内容")
    }

    func testMissingWebSessionDoesNotBlockSwitchingToAnotherNote() async throws {
        let environment = makeEnvironment()
        let notes = environment.notesWorkspace
        let first = notes.create(title: "原笔记", document: NativeDocument(plainText: "已保存正文"))
        let next = notes.create(title: "另一篇笔记", document: NativeDocument(plainText: "切换后的正文"))
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor)
        defer { window.close() }
        editor.display(try XCTUnwrap(notes.note(first)), dark: false, outline: false)
        try await wait("原笔记未打开") { editor.presentedNoteID == first }

        let reopened = try await editor.callAsyncJavaScript("""
            return window.tipTapNotes.open({
              id, token, dark: false, outline: false, readOnly: false,
              document: document.querySelector('.note-body').editor.getJSON(),
            });
            """, arguments: ["id": first.uuidString, "token": UUID().uuidString],
            in: nil, contentWorld: .page) as? Bool
        XCTAssertEqual(reopened, true)
        do {
            try await editor.captureLatest()
            XCTFail("手动保存应报告原编辑会话已失效")
        } catch TipTapNoteWebView.Failure.notOpen {}

        editor.display(try XCTUnwrap(notes.note(next)), dark: false, outline: false)
        try await wait("旧会话阻止了后续笔记打开") { editor.presentedNoteID == next }
        XCTAssertEqual(notes.note(first)?.document.plainText, "已保存正文")
        let body = try await editor.evaluateJavaScript("document.querySelector('.note-body > p').textContent") as? String
        XCTAssertEqual(body, "切换后的正文")
    }

    func testMissingWebSessionDoesNotBlockQuitFlush() async throws {
        let environment = makeEnvironment()
        let notes = environment.notesWorkspace
        let id = notes.create(title: "退出校验", document: NativeDocument(plainText: "已保存正文"))
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor)
        defer { window.close() }
        editor.display(try XCTUnwrap(notes.note(id)), dark: false, outline: false)
        try await wait("笔记未打开") { editor.presentedNoteID == id }

        let reopened = try await editor.callAsyncJavaScript("""
            return window.tipTapNotes.open({
              id, token, dark: false, outline: false, readOnly: false,
              document: document.querySelector('.note-body').editor.getJSON(),
            });
            """, arguments: ["id": id.uuidString, "token": UUID().uuidString],
            in: nil, contentWorld: .page) as? Bool
        XCTAssertEqual(reopened, true)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            environment.flush(closingApplication: true) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        XCTAssertEqual(notes.note(id)?.document.plainText, "已保存正文")
    }

    func testMissingWebSessionDoesNotBlockClosingFloatingNote() async throws {
        let environment = makeEnvironment()
        let controller = FloatingNoteWindowController.shared
        controller.attach(environment: environment)
        defer { controller.closeAll() }
        let id = environment.notesWorkspace.create(title: "浮窗关闭校验", document: NativeDocument(plainText: "浮窗正文"))
        controller.open(noteID: id)
        try await wait("浮窗笔记未打开") { environment.floatingTipTapEditors[id]?.presentedNoteID == id }
        let editor = try XCTUnwrap(environment.floatingTipTapEditors[id])
        let panel = try XCTUnwrap(editor.window)

        let reopened = try await editor.callAsyncJavaScript("""
            return window.tipTapNotes.open({
              id, token, dark: false, outline: false, readOnly: false,
              document: document.querySelector('.note-body').editor.getJSON(),
            });
            """, arguments: ["id": id.uuidString, "token": UUID().uuidString],
            in: nil, contentWorld: .page) as? Bool
        XCTAssertEqual(reopened, true)

        panel.performClose(nil)
        try await wait("会话失效后浮窗未能关闭") {
            !controller.isOpen(id) && environment.floatingTipTapEditors[id] == nil
        }
    }

    private func wait(_ message: String, until ready: () -> Bool) async throws {
        for _ in 0..<100 {
            if ready() { return }
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        throw NSError(domain: "TipTapNoteLoadingTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
