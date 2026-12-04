import AppKit
import Combine
import SwiftUI
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
final class FloatingTipTapPiTests: XCTestCase {
    func testMainNoteSelectionStreamsAppliesAndUndoes() async throws {
        try await verifySelectionRewrite(surface: .main)
    }

    func testFloatingNoteSelectionStreamsAppliesAndUndoes() async throws {
        try await verifySelectionRewrite(surface: .floating)
    }

    private func verifySelectionRewrite(surface: TipTapNoteSurface) async throws {
        let variables = ProcessInfo.processInfo.environment
        guard variables["WORKFOLLOW_NOTE_PI_LIVE"] == "1" else {
            throw XCTSkip("Enable WORKFOLLOW_NOTE_PI_LIVE=1 to send the fictional note fixtures to Pi")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("floating-tiptap-pi-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        environment.meetingStore.configuration.minutesModel = variables["WORKFOLLOW_NOTE_PI_MODEL"] ?? ""
        environment.meetingStore.configuration.executable = variables["WORKFOLLOW_NOTE_PI_EXECUTABLE"] ?? ""
        let controller = FloatingNoteWindowController.shared
        controller.attach(environment: environment)
        environment.navigation.destination = .notes
        environment.notesWorkspace.aiPaneVisible = false
        let original = "海鸥模拟项目那个验收材料有点乱，周五上午十点之前麻烦小林把缺的两份东西理出来，再把更清楚的版本发给组员。"
        let noteID = environment.notesWorkspace.create(title: "虚构项目验收", document: NativeDocument(plainText: original))
        let owner = InspectorPanelTestSupport.ownerWindow(for: NSHostingView(rootView:
            NotesWorkspaceView(notes: environment.notesWorkspace, navigation: environment.navigation)
                .environmentObject(environment)),
            width: 1180, height: 740)
        defer { owner.close(); FloatingNoteWindowController.shared.closeAll() }
        let main = environment.tipTapNoteEditor
        try await wait("主窗笔记没有打开") { main.presentedNoteID == noteID }
        if surface == .main {
            try await verifyPiRewrite(main, noteID: noteID, original: original, in: environment, label: "主窗")
        } else {
            controller.open(noteID: noteID)
            try await wait("浮窗笔记没有打开") { environment.floatingTipTapEditors[noteID]?.presentedNoteID == noteID }
            let floating = try XCTUnwrap(environment.floatingTipTapEditors[noteID])
            try await verifyPiRewrite(floating, noteID: noteID, original: original, in: environment, label: "浮窗")
            controller.close(noteID: noteID)
            try await wait("浮窗未关闭") { environment.floatingTipTapEditors[noteID] == nil }
        }
    }

    private func verifyPiRewrite(_ editor: TipTapNoteWebView, noteID: UUID, original: String,
                                 in environment: AppEnvironment, label: String) async throws {
        let window = try XCTUnwrap(editor.window)
        window.makeKeyAndOrderFront(nil)
        editor.focusEditor()
        let model = NoteAIConversationStore.shared.model(for: noteID)
        var streamed = false
        let watch = model.conversation.$record.sink { record in
            if record.messages.last?.state == .generating, record.messages.last?.text.isEmpty == false {
                streamed = true
            }
        }
        defer { watch.cancel() }
        let editorWidth = editor.bounds.width
        let began = Date()
        let started = try await editor.evaluateJavaScript("""
            (() => {
                const editor = document.querySelector('.note-body').editor;
                const doc = editor.state.doc;
                editor.view.focus();
                editor.commands.setTextSelection({from: doc.firstChild.nodeSize + 1, to: doc.content.size - 1});
                document.querySelector('.ai-writing-trigger').click();
                const polish = [...document.querySelectorAll('.select-popover .popover-option')]
                    .find(option => option.textContent.includes('润色'));
                polish?.click();
                return !!polish;
            })()
            """) as? Bool
        XCTAssertEqual(started, true)
        try await wait("\(label)没有收到回复", seconds: 130) {
            guard let message = model.conversation.record.messages.last, message.role == .assistant else { return false }
            return message.state != .generating
        }
        let message = try XCTUnwrap(model.conversation.record.messages.last)
        guard message.state == .complete else {
            throw NSError(domain: "FloatingTipTapPiTests", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: message.error ?? "Pi 没有完成"])
        }
        guard streamed else {
            throw NSError(domain: "FloatingTipTapPiTests", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "\(label)未收到生成期间的流式正文"])
        }
        let target = try XCTUnwrap(model.selectionTarget(for: message))
        XCTAssertEqual(target.source.content, original)
        let replacement = try XCTUnwrap(message.artifacts?.first(where: { $0.kind == .writing })?.content)
        XCTAssertTrue(replacement.contains("周五") && replacement.contains("小林"))
        XCTAssertEqual(editor.bounds.width, editorWidth, accuracy: 1)
        XCTAssertFalse(environment.notesWorkspace.aiPaneVisible)

        try await wait("\(label)没有显示原位替换按钮") {
            try await editor.evaluateJavaScript("""
                !!document.querySelector('.note-inline-ai:not([hidden]) [data-action=replace]:not([hidden]):not(:disabled)')
                """) as? Bool == true
        }
        _ = try await editor.evaluateJavaScript("document.querySelector('.note-inline-ai [data-action=replace]').click()")
        try await wait("\(label)改写没有保存") { environment.notesWorkspace.note(noteID)?.document.plainText != original }
        try await wait("\(label)没有记录此次改写的撤销动作") { editor.commandState.value.canUndo }
        window.makeKeyAndOrderFront(nil)
        editor.focusEditor()
        try await wait("\(label)改写后正文未取得键盘焦点") { editor.hasEditorFocus }
        XCTAssertTrue(environment.tipTapNoteCommandRouter.perform("undo", requiresEditorFocus: true))
        try await wait("\(label)未一次撤销至原文") { environment.notesWorkspace.note(noteID)?.document.plainText == original }
        XCTAssertTrue(environment.tipTapNoteCommandRouter.perform("source"))
        try await wait("\(label)未进入源码模式") { editor.commandState.value.source }
        let context = try await editor.call("aiBodySnapshot", [:]) as? [String: Any]
        XCTAssertNil(context)
        XCTAssertTrue(environment.tipTapNoteCommandRouter.perform("source"))
        try await wait("\(label)未返回富文本") { !editor.commandState.value.source }
        print("\(label)真实 Pi 原位流式输出、替换、一次撤销与源码保护通过（\(Int(Date().timeIntervalSince(began))) 秒）")
    }

    private func wait(_ message: String, seconds: Double = 6, until ready: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try await ready() { return }
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        throw NSError(domain: "FloatingTipTapPiTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
