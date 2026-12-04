import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
enum TipTapCompactTestSupport {
    static func wait(_ message: String, until condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        throw NSError(domain: "TipTapCompactEditorTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func editor(_ handle: TipTapCompactHandle, id: UUID) async throws -> TipTapCompactWebView {
        try await wait("TipTap 紧凑编辑器未加载") { handle.webView?.presentedID == id }
        return try XCTUnwrap(handle.webView)
    }

    static func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        NSApp.sendEvent(event)
        InspectorPanelTestSupport.settle(window)
    }
}

@MainActor
final class TipTapCompactEditorTests: XCTestCase {
    func testCompactBodyRetainsFirstHeadingAndRoutesTaskLinks() async throws {
        let id = UUID(), target = NativeResourceLink.task(UUID()).url
        let original = NativeDocument(blocks: [
            DocumentBlock(kind: .heading(1), runs: [.init(text: "回顾")]),
            DocumentBlock(kind: .paragraph, runs: [.init(text: "打开任务", marks: [.link(target.absoluteString)])]),
            DocumentBlock(kind: .paragraph, runs: [.init(text: "项目 · 评审", marks: [.caption, .muted])])
        ])
        let handle = TipTapCompactHandle()
        var opened: URL?
        var updated = original
        let host = NSHostingView(rootView: TipTapCompactEditorView(
            documentID: id, document: original, options: .init(label: "摘要正文", toolbar: true),
            handle: handle, onDocumentChange: { updated = $0 },
            onOpenLink: { opened = $0; return true }))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 620, height: 420)
        defer { window.close() }
        let editor = try await TipTapCompactTestSupport.editor(handle, id: id)
        let geometry = try await editor.evaluateJavaScript("""
            [document.querySelector('.note-body > h1')?.textContent,
             document.querySelectorAll('[data-note-title]').length,
             document.querySelector('#format-bar').offsetHeight,
             getComputedStyle(document.querySelector('.legacy-caption')).fontSize].join('|')
            """) as? String
        XCTAssertEqual(geometry, "回顾|0|34|12px")
        _ = try await editor.evaluateJavaScript("document.querySelector('.note-body a[href]').click()")
        try await TipTapCompactTestSupport.wait("链接没有交给周报宿主") { opened == target }

        handle.focusFirstLineStart()
        try await TipTapCompactTestSupport.wait("没有聚焦首行") {
            try await editor.evaluateJavaScript("""
                (() => { const e = document.querySelector('.note-body').editor;
                  return e.view.hasFocus() && e.state.selection.from === 1; })()
                """) as? Bool == true
        }
        try TipTapCompactTestSupport.key("A", code: 0, in: window)
        try await handle.flush()
        XCTAssertEqual(updated.blocks.first?.plainText, "A回顾")
        XCTAssertEqual(updated.blocks.first?.kind, .heading(1))
        XCTAssertTrue(updated.blocks.last?.runs.first?.marks.contains(.caption) == true)
    }

    func testLongArchivedBodyFillsOnlyTheNativeScrollView() async throws {
        let date = Date()
        let content = (1...65).map { "归档任务的第 \($0) 行正文" }.joined(separator: "\n")
        let task = Task(id: UUID(), title: "已归档任务", document: NativeDocument(plainText: content),
                        list: .inbox, priority: .none, schedule: .init(), childOrder: 0, createdAt: date, updatedAt: date)
        let host = NSHostingView(rootView: ArchivedTaskInspectorView(task: task, showsBack: false, onClose: {}))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 420, height: 390)
        defer { window.close() }
        var body: TipTapCompactWebView?
        func findEditor(_ node: NSView) -> TipTapCompactWebView? {
            (node as? TipTapCompactWebView) ?? node.subviews.lazy.compactMap(findEditor).first
        }
        try await TipTapCompactTestSupport.wait("归档正文没有撑开外层视口") {
            host.layoutSubtreeIfNeeded()
            body = findEditor(host)
            return body?.presentedID == task.id && (body?.bounds.height ?? 0) > 1_000
        }
        let editor = try XCTUnwrap(body)
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        let result = try await editor.evaluateJavaScript("""
            [document.querySelector('.note-body').isContentEditable, document.getElementById('format-bar').offsetHeight,
             getComputedStyle(document.getElementById('page')).overflowY].join('|')
            """) as? String
        XCTAssertEqual(result, "false|0|visible")
        XCTAssertFalse(editor.permitsEditing)
        let visible = editor.bounds.intersection(editor.visibleRect)
        let point = editor.convert(NSPoint(x: visible.midX, y: visible.midY), to: nil)
        let before = scroll.contentView.bounds.minY
        NSApp.sendEvent(EditorBodyScrollTests.Wheel(owner: window, point: point, amount: -5, phase: [], precise: false))
        try await TipTapCompactTestSupport.wait("归档正文上的滚轮没有滚动外层视口") {
            scroll.contentView.bounds.minY > before
        }
    }

    func testDraftEscapeAndArrowHandoffKeepTheLatestBody() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("compact-draft-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        let draft = AITaskDraft(title: "跟进评审")
        let session = AITaskDraftSession(drafts: [draft])
        let request = AITaskRequest(source: .note(UUID()), title: "评审笔记", content: "", referenceDate: Date())
        let handle = TipTapCompactHandle()
        var closed = false
        let root = NoteAITaskDraftEditorHost(session: session, draftID: draft.id, request: request,
            destination: TaskList.inbox.name, tasks: environment.taskWorkspace, editorHandle: handle, onClose: {
                _Concurrency.Task { @MainActor in
                    try await handle.flush()
                    closed = true
                }
            }).environmentObject(environment)
        let host = NSHostingView(rootView: root)
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 400, height: 356)
        defer { window.close() }
        let editor = try await TipTapCompactTestSupport.editor(handle, id: draft.id)
        let placeholder = try await editor.evaluateJavaScript("document.querySelector('.note-body p').dataset.placeholder") as? String
        XCTAssertEqual(placeholder, "添加描述…")

        handle.focusFirstLineStart()
        try await TipTapCompactTestSupport.wait("正文未聚焦到首行") {
            try await editor.evaluateJavaScript("""
                (() => { const e = document.querySelector('.note-body').editor;
                  return e.view.hasFocus() && e.state.selection.from === 1; })()
                """) as? Bool == true
        }
        _ = try await editor.evaluateJavaScript("document.addEventListener('keydown', e => window.lastDraftKey = e.key, true)")
        try TipTapCompactTestSupport.key("\u{f702}", code: 123, in: window)
        let pressed = try await editor.evaluateJavaScript("window.lastDraftKey") as? String
        XCTAssertEqual(pressed, "ArrowLeft")
        try await TipTapCompactTestSupport.wait("首行行首没有回到标题") {
            (window.firstResponder is NSTextView || window.firstResponder is NSTextField) && !editor.hasEditorFocus
        }
        try InspectorPanelTestSupport.sendReturn(to: window)
        try await TipTapCompactTestSupport.wait("回车没有从标题进入正文") { editor.hasEditorFocus }
        try TipTapCompactTestSupport.key("a", code: 0, in: window)
        try InspectorPanelTestSupport.sendEscape(to: window)
        try await TipTapCompactTestSupport.wait("Esc 未关闭候选任务窗口") { closed }
        XCTAssertEqual(session.drafts.first?.document.plainText, "a")
    }

}
