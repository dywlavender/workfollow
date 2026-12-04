import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
final class TipTapNoteAIAdoptionTests: XCTestCase {
    func testSelectionAdoptionUsesCapturedRangeAndOneUndo() async throws {
        let (environment, id, window) = try fixture(body: "前缀 原文 后缀\n另一段")
        defer { window.close() }
        let editor = try await editor(in: environment, noteID: id)
        _ = try await editor.evaluateJavaScript("""
            (() => {
                const editor = document.querySelector('.note-body').editor;
                const doc = editor.state.doc;
                const start = doc.firstChild.nodeSize + 1 + doc.child(1).textContent.indexOf('原文');
                editor.commands.setTextSelection({from: start, to: start + 2});
            })()
            """)
        let value = try await editor.call("aiSelectionSnapshot", [:]) as? [String: Any]
        let captured = try XCTUnwrap(value)
        XCTAssertEqual(captured["text"] as? String, "原文")
        let context = try XCTUnwrap(captured["context"] as? String)
        XCTAssertTrue(context.contains("前缀"))
        XCTAssertTrue(context.contains("后缀"))
        let target = try XCTUnwrap(AISelectionTarget(editor: editor, packet: captured))
        _ = try await editor.evaluateJavaScript("""
            (() => {
                const editor = document.querySelector('.note-body').editor;
                editor.commands.setTextSelection(editor.state.doc.content.size - 1);
            })()
            """)
        let applied = await target.applyAsync("**新文**", inserting: false)
        XCTAssertTrue(applied)
        let rich = try await editor.evaluateJavaScript("""
            const paragraph = document.querySelector('.note-body > p');
            paragraph.textContent === '前缀 新文 后缀' && paragraph.querySelector('strong')?.textContent === '新文';
            """) as? Bool
        XCTAssertEqual(rich, true)
        let undone = await target.undoWriteAsync()
        XCTAssertTrue(undone)
        let restored = try await editor.evaluateJavaScript("document.querySelector('.note-body > p').textContent") as? String
        XCTAssertEqual(restored, "前缀 原文 后缀")
        let stale = await target.applyAsync("不应写入", inserting: false)
        XCTAssertFalse(stale)
    }

    func testWholeBodyAdoptionPreservesTitleAndSharesEditorHistory() async throws {
        let (environment, id, window) = try fixture(body: "原来的正文")
        defer { window.close() }
        let editor = try await editor(in: environment, noteID: id)
        let value = try await editor.call("aiBodySnapshot", [:]) as? [String: Any]
        let snapshot = try XCTUnwrap(value)
        var packet = try XCTUnwrap(TipTapAIEditorVersion(packet: snapshot)).packet
        XCTAssertEqual((snapshot["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), "原来的正文")
        packet["text"] = "# 测试标题\n\n- [ ] **核对内容**"
        let revised = try await editor.call("aiWriteBody", packet) as? Int
        XCTAssertNotNil(revised)
        let rich = try await editor.evaluateJavaScript("""
            document.querySelector('h1[data-note-title]')?.textContent === '测试标题' &&
            document.querySelectorAll('.note-body h1').length === 1 &&
            document.querySelector('li[data-type="taskItem"] strong')?.textContent === '核对内容'
            """) as? Bool
        XCTAssertEqual(rich, true)
        let stale = try await editor.call("aiWriteBody", packet) as? Int
        XCTAssertNil(stale)
        let undone = try await editor.call("command", ["name": "undo"]) as? Bool
        XCTAssertEqual(undone, true)
        let restored = try await editor.evaluateJavaScript("document.querySelector('.note-body > p').textContent") as? String
        XCTAssertEqual(restored, "原来的正文")
    }

    func testSourceModeReportsStateAndPreservesDraftUntilReturningToEditor() async throws {
        let (environment, id, window) = try fixture(body: "原来的正文")
        defer { window.close() }
        let editor = try await editor(in: environment, noteID: id)
        let snapshot = try await editor.call("aiBodySnapshot", [:]) as? [String: Any]
        var write = try XCTUnwrap(snapshot)
        write["text"] = "AI 结果"

        let entered = try await editor.call("command", ["name": "source"]) as? Bool
        XCTAssertEqual(entered, true)
        _ = try await first("原生详情没有进入源码模式") {
            editor.commandState.value.source ? true : nil
        }
        _ = try await editor.evaluateJavaScript(#"""
            (() => {
                const source = document.querySelector('#note-source textarea');
                source.value += '\n\n待应用的源码';
                source.dispatchEvent(new Event('input', {bubbles: true}));
            })()
            """#)
        let unavailable = try await editor.evaluateJavaScript("window.tipTapNotes.aiBodySnapshot() === null") as? Bool
        XCTAssertEqual(unavailable, true)
        let blockedWrite = try await editor.call("aiWriteBody", write) as? Int
        XCTAssertNil(blockedWrite)
        let source = try await editor.evaluateJavaScript("document.querySelector('#note-source textarea').value") as? String
        XCTAssertTrue(source?.contains("待应用的源码") == true)

        let exited = try await editor.call("command", ["name": "source"]) as? Bool
        XCTAssertEqual(exited, true)
        _ = try await first("原生详情没有返回笔记编辑") {
            !editor.commandState.value.source ? true : nil
        }
        let resumed = try await editor.call("aiBodySnapshot", [:]) as? [String: Any]
        XCTAssertTrue((resumed?["content"] as? String)?.contains("待应用的源码") == true)
    }

    private func fixture(body: String) throws -> (AppEnvironment, UUID, NSWindow) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("workfollow-note-ai-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        environment.navigation.destination = .notes
        let id = environment.notesWorkspace.create(title: "测试标题", document: NativeDocument(plainText: body))
        let window = InspectorPanelTestSupport.ownerWindow(for: NSHostingView(rootView:
            NotesWorkspaceView(notes: environment.notesWorkspace, navigation: environment.navigation)
                .environmentObject(environment)), width: 1180, height: 760)
        return (environment, id, window)
    }

    private func editor(in environment: AppEnvironment, noteID: UUID) async throws -> TipTapNoteWebView {
        let editor = environment.tipTapNoteEditor
        return try await first("TipTap 测试笔记未载入") {
            editor.presentedNoteID == noteID ? editor : nil
        }
    }

    private func first<T>(_ description: String, _ value: () async throws -> T?) async throws -> T {
        for _ in 0..<120 {
            if let result = try await value() { return result }
            try await _Concurrency.Task.sleep(for: .milliseconds(40))
        }
        throw NSError(domain: "TipTapNoteAIAdoptionTests", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
    }
}
