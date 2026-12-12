import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class FloatingEditorIntegrationTests: XCTestCase {
    private let windows = FloatingEditorWindowController.shared

    override func setUp() { super.setUp(); windows.closeAll() }
    override func tearDown() { windows.closeAll(); super.tearDown() }

    private func fixture() throws -> (AppEnvironment, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("floating-editor-tests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        FloatingNoteWindowController.shared.attach(environment: environment)
        StickyNoteWindowController.shared.attach(environment: environment)
        return (environment, directory)
    }

    private func editor(in panel: FloatingEditorPanel) throws -> TipTapCompactWebView {
        try TipTapTaskTestSupport.editor(in: try XCTUnwrap(panel.contentView))
    }

    private func editors(in view: NSView) -> [TipTapCompactWebView] { TipTapTaskTestSupport.editors(in: view) }

    private func wait(_ message: String, until ready: () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await ready() { return }
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        throw NSError(domain: "FloatingEditorIntegrationTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func floatingNote(_ id: UUID, in environment: AppEnvironment) async throws -> TipTapNoteWebView {
        try await wait("TipTap 浮窗尚未打开") { environment.floatingTipTapEditors[id]?.presentedNoteID == id }
        return try XCTUnwrap(environment.floatingTipTapEditors[id])
    }

    func testFloatingNoteHandoffTransfersPendingEditAndPreservesRichBlocks() async throws {
        let (environment, directory) = try fixture()
        let notes = environment.notesWorkspace
        let linked = notes.create(title: "引用说明", select: false)
        let id = notes.create(title: "入口验收")
        environment.navigation.destination = .notes
        let host = NSHostingView(rootView: NotesWorkspaceView(notes: notes, navigation: environment.navigation)
            .environmentObject(environment))
        let owner = InspectorPanelTestSupport.ownerWindow(for: host, width: 1180, height: 740)
        defer { windows.closeAll(); owner.close() }
        let main = environment.tipTapNoteEditor
        try await wait("主窗未显示笔记") { main.presentedNoteID == id }
        let source = try await main.call("command", ["name": "source"]) as? Bool
        XCTAssertEqual(source, true)
        let markdown = [
            "# 入口验收", "", "原正文", "", "| 事项 | 状态 |", "| --- | --- |", "| 周报 | 完成 |", "",
            "```swift", "let count = 3", "```", "",
            "<a data-wiki-link=\"true\" href=\"workfollow://note/\(linked.uuidString)\">引用说明</a>", "",
            "> [!TIP]", "> 核对进度。"
        ].joined(separator: "\n")
        _ = try await main.callAsyncJavaScript("""
            const source = document.querySelector('#note-source textarea');
            source.value = markdown;
            source.dispatchEvent(new Event('input', {bubbles: true}));
            return window.tipTapNotes.command({name: 'source'});
            """, arguments: ["markdown": markdown], in: nil, contentWorld: .page)

        let attrs = try await main.evaluateJavaScript("""
            (() => {
              const editor = document.querySelector('.note-body').editor;
              const doc = editor.state.doc, tr = editor.state.tr;
              let colored = false;
              doc.descendants((node, pos) => {
                if (node.type.name === 'paragraph' && node.textContent === '原正文') {
                  tr.setNodeMarkup(pos, undefined, {...node.attrs, bg: 'blue'});
                } else if (node.type.name === 'tableCell' && !colored) {
                  colored = true;
                  tr.setNodeMarkup(pos, undefined, {...node.attrs, backgroundColor: 'green'});
                } else if (node.type.name === 'codeBlock') {
                  tr.setNodeMarkup(pos, undefined, {...node.attrs, filename: 'Report.swift'});
                }
              });
              editor.view.dispatch(tr);
              return !!editor.view.dom.querySelector('[data-block-bg=blue]') &&
                !!editor.view.dom.querySelector('[data-cell-bg=green]') &&
                !!editor.view.dom.querySelector('[data-wiki-link]');
            })()
            """) as? Bool
        XCTAssertEqual(attrs, true)
        try await main.captureLatest()

        let reopened = try await main.call("command", ["name": "source"]) as? Bool
        XCTAssertEqual(reopened, true)
        _ = try await main.evaluateJavaScript(#"""
            const source = document.querySelector('#note-source textarea');
            source.value += '\n\n主窗尚未提交';
            source.dispatchEvent(new Event('input', {bubbles: true}));
            """#)
        XCTAssertFalse(notes.note(id)?.document.plainText.contains("主窗尚未提交") == true)
        FloatingNoteWindowController.shared.open(noteID: id)
        let editor = try await floatingNote(id, in: environment)
        try await wait("主窗未转为只读") { !main.permitsEditing }
        let surface = try await editor.evaluateJavaScript("document.documentElement.dataset.surface") as? String
        XCTAssertEqual(surface, "floating")
        XCTAssertTrue(editor.permitsEditing)
        XCTAssertTrue(notes.note(id)?.document.plainText.contains("主窗尚未提交") == true)
        let mirrored = try await main.evaluateJavaScript("document.querySelector('.note-body').isContentEditable") as? Bool
        XCTAssertEqual(mirrored, false)
        let rich = try await editor.evaluateJavaScript("""
            Boolean(document.querySelector('[data-block-bg=blue]') &&
                document.querySelector('[data-cell-bg=green]') &&
                document.querySelector('[data-wiki-link]') &&
                document.querySelector('.code-filename').value === 'Report.swift')
            """) as? Bool
        XCTAssertEqual(rich, true)
        let original = try XCTUnwrap(notes.note(id)?.document.noteBlocks)

        _ = try await editor.evaluateJavaScript("""
            (() => {
              const editor = document.querySelector('.note-body').editor;
              editor.commands.insertContentAt(editor.state.doc.content.size, {type:'paragraph',content:[{type:'text',text:'浮窗写入'}]});
            })()
            """)
        try await wait("主窗镜像未更新") {
            (try await main.evaluateJavaScript("document.querySelector('.note-body').textContent.includes('浮窗写入')") as? Bool) == true
        }
        let revised = try XCTUnwrap(notes.note(id)?.document.noteBlocks)
        XCTAssertEqual(Array(revised.children.prefix(original.children.count)), original.children)
        let panel = try XCTUnwrap(editor.window)
        panel.performClose(nil)
        try await wait("关闭后未归还编辑权") { !FloatingNoteWindowController.shared.isOpen(id) && main.permitsEditing }
        let saved = try XCTUnwrap(NativePreviewRepository(directory: directory).load()?.tasks.first { $0.id == id })
        XCTAssertEqual(saved.document.noteBlocks, revised)
    }

    func testTaskAndNoteUseSharedWindowPolicyAndRemainIndependent() async throws {
        let (environment, _) = try fixture()
        let taskID = try XCTUnwrap(environment.taskWorkspace.createTask(title: "任务", in: .inbox).taskID)
        let noteID = environment.notesWorkspace.create()
        StickyNoteWindowController.shared.open(taskID: taskID)
        FloatingNoteWindowController.shared.open(noteID: noteID)
        let task = try XCTUnwrap(windows.panel(for: .task(taskID)))
        let noteEditor = try await floatingNote(noteID, in: environment)
        let note = try XCTUnwrap(noteEditor.window)
        XCTAssertEqual(task.level, note.level)
        XCTAssertEqual(task.styleMask, note.styleMask)
        XCTAssertEqual(task.minSize, note.minSize)
        XCTAssertEqual(task.collectionBehavior, note.collectionBehavior)
        try await wait("任务浮窗正文未打开") { task.editorHandle.webView?.isDocumentReady == true }
        let taskEditor = try XCTUnwrap(task.editorHandle.webView)
        _ = try await taskEditor.evaluateJavaScript("document.querySelector('.note-body').editor.commands.insertContent('任务正文')")
        try await taskEditor.flush()
        _ = try await noteEditor.evaluateJavaScript("""
            const editor = document.querySelector('.note-body').editor;
            editor.commands.setTextSelection(editor.state.doc.content.size - 1);
            editor.commands.insertContent('笔记正文');
            """)
        try await noteEditor.captureLatest()
        XCTAssertEqual(environment.taskWorkspace.task(for: taskID)?.document.plainText, "任务正文")
        XCTAssertEqual(environment.notesWorkspace.note(noteID)?.document.plainText, "笔记正文")
        StickyNoteWindowController.shared.closeAll()
        XCTAssertTrue(FloatingNoteWindowController.shared.isOpen(noteID))
        environment.notesWorkspace.delete(noteID)
        try await wait("已删除笔记的浮窗仍开着") { self.windows.panel(for: .note(noteID)) == nil }
    }

    func testTaskInspectorTransfersBodyToFloatingEditorAndRestoresItOnClose() throws {
        let (environment, _) = try fixture()
        let workspace = environment.taskWorkspace
        let id = try XCTUnwrap(workspace.createTask(title: "任务编辑权", in: .inbox).taskID)
        workspace.select(id)
        let host = InspectorPanelTestSupport.inspectorHost(workspace: workspace, environment: environment)
        let owner = InspectorPanelTestSupport.ownerWindow(for: host)
        defer { windows.closeAll(); owner.close() }
        let mainEditor = try TipTapTaskTestSupport.editor(in: host, id: id)
        let client = try TipTapTaskTestSupport.inputClient(mainEditor)
        client.setMarkedText("切出组合", selectedRange: NSRange(location: 4, length: 0), replacementRange: client.selectedRange())
        InspectorPanelTestSupport.settle(owner)
        try InspectorPanelTestSupport.clickButton(containing: "打开浮窗", in: owner)
        let floating = try XCTUnwrap(windows.panel(for: .task(id)))
        let editor = try editor(in: floating)
        InspectorPanelTestSupport.settle(owner)
        XCTAssertTrue(editors(in: host).contains { $0.documentIdentity == id && $0.isReadOnly })
        XCTAssertEqual(editor.document.plainText, "切出组合")
        try TipTapTaskTestSupport.command(editor, "focusEnd")
        try TipTapTaskTestSupport.command(editor, "insertText", ["text": "回到主页后保留"])
        StickyNoteWindowController.shared.close(taskID: id)
        InspectorPanelTestSupport.settle(owner)
        let restored = try TipTapTaskTestSupport.editor(in: host, id: id, readOnly: false)
        XCTAssertEqual(restored.document.plainText, "切出组合回到主页后保留")
    }

    func testFloatingNoteSwitchBackRemainsEditable() async throws {
        let (environment, _) = try fixture()
        let notes = environment.notesWorkspace
        let first = notes.create(title: "新建笔记", document: NativeDocument(plainText: "初始草稿"), select: false)
        let second = notes.create(title: "参考文档", document: NativeDocument(plainText: "需要复制的内容"), select: false)
        FloatingNoteWindowController.shared.open(noteID: first)
        let editor = try await floatingNote(first, in: environment)
        defer { FloatingNoteWindowController.shared.closeAll() }
        XCTAssertTrue(editor.permitsEditing)

        FloatingNoteWindowController.shared.switchNote(from: first, to: second)
        try await wait("浮窗未切换到参考文档") { editor.presentedNoteID == second && editor.permitsEditing }

        FloatingNoteWindowController.shared.switchNote(from: second, to: first)
        try await wait("浮窗切回原笔记后仍应可编辑") { editor.presentedNoteID == first && editor.permitsEditing }
        let editable = try await editor.evaluateJavaScript("document.querySelector('.note-body')?.getAttribute('contenteditable')") as? String
        XCTAssertEqual(editable, "true", "切回曾经切出过的浮窗笔记不应停留在只读态")
    }

    func testNoteCloseCommitsSourceAndPersistsRichDocument() async throws {
        let (environment, directory) = try fixture()
        let id = environment.notesWorkspace.create(title: "标题",
            document: NativeDocument(blocks: [
                DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "甲", marks: [.bold])])
            ]))
        FloatingNoteWindowController.shared.open(noteID: id)
        let editor = try await floatingNote(id, in: environment)
        let panel = try XCTUnwrap(editor.window)
        panel.makeKeyAndOrderFront(nil)
        XCTAssertTrue(panel.makeFirstResponder(editor))
        editor.focusEditor()
        _ = try await editor.evaluateJavaScript("""
            const editor = document.querySelector('.note-body').editor;
            editor.commands.focus('end');
            """)
        try await wait(focusDescription("浮窗未接收键盘焦点", editor: editor, panel: panel)) {
            editor.hasEditorFocus && panel.firstResponder is NSTextInputClient
        }
        let client = try XCTUnwrap(panel.firstResponder as? NSTextInputClient)
        let implicit = NSRange(location: NSNotFound, length: 0)
        client.setMarkedText("zuhe", selectedRange: NSRange(location: 4, length: 0), replacementRange: implicit)
        client.insertText("组合输入", replacementRange: implicit)
        try await wait("中文输入未上屏") {
            (try await editor.evaluateJavaScript("document.querySelector('.note-body').textContent.includes('组合输入')") as? Bool) == true
        }
        try await _Concurrency.Task.sleep(for: .milliseconds(80))
        let entered = try await editor.call("command", ["name": "source"]) as? Bool
        XCTAssertEqual(entered, true)
        _ = try await editor.evaluateJavaScript(#"""
            const source = document.querySelector('#note-source textarea');
            source.value += '\n\n浮窗源码';
            source.dispatchEvent(new Event('input', {bubbles: true}));
            """#)
        panel.performClose(nil)
        try await wait("源码没有保存并关闭") { self.windows.panel(for: .note(id)) == nil }
        let saved = try XCTUnwrap(NativePreviewRepository(directory: directory).load()?.tasks.first { $0.id == id })
        XCTAssertEqual(saved.title, "标题")
        XCTAssertEqual(saved.document.plainText, "甲组合输入\n浮窗源码")
        XCTAssertTrue(saved.document.blocks[0].runs[0].marks.contains(.bold))
        XCTAssertNotNil(saved.document.noteBlocks)
    }

    func testFocusedCommandsAndBlockLinkStayOnFloatingNote() async throws {
        let (environment, _) = try fixture()
        let notes = environment.notesWorkspace
        let first = notes.create(title: "主页", document: NativeDocument(plainText: "主窗保持"))
        let cited = DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "第二段 重复词")])
        let id = notes.create(title: "浮窗", document: NativeDocument(blocks: [
            DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "第一段 重复词")]),
            cited
        ]), select: false)
        environment.navigation.destination = .notes
        let owner = InspectorPanelTestSupport.ownerWindow(for: NSHostingView(rootView:
            NotesWorkspaceView(notes: notes, navigation: environment.navigation).environmentObject(environment)),
            width: 1180, height: 740)
        defer { windows.closeAll(); owner.close() }
        let main = environment.tipTapNoteEditor
        try await wait("主窗未显示笔记") { main.presentedNoteID == first }
        FloatingNoteWindowController.shared.open(noteID: id)
        let editor = try await floatingNote(id, in: environment)
        let panel = try XCTUnwrap(editor.window)
        panel.makeKeyAndOrderFront(nil)
        editor.focusEditor()
        try await wait(focusDescription("浮窗命令上下文未生效", editor: editor, panel: panel)) {
            environment.activeTipTapNoteEditor === editor && editor.hasEditorFocus
        }
        let commands = environment.tipTapNoteCommandRouter
        XCTAssertTrue(commands.perform("find"))
        try await wait("查找条未打开") {
            (try await editor.evaluateJavaScript("!!document.querySelector('.note-find')?.querySelector('input:focus')") as? Bool) == true
        }
        XCTAssertTrue(commands.perform("source"))
        try await wait("浮窗源码状态未投影") { commands.value.source }
        XCTAssertFalse(main.commandState.value.source)
        let snapshot = try await editor.call("aiBodySnapshot", [:]) as? [String: Any]
        XCTAssertNil(snapshot)
        XCTAssertTrue(commands.perform("source"))
        try await wait("未从浮窗源码返回") { !commands.value.source }

        owner.makeKeyAndOrderFront(nil)
        let url = NativeResourceLink.noteSectionURL(noteID: id, headingID: cited.id)
            .appending(queryItems: [URLQueryItem(name: "match", value: "重复词")])
        XCTAssertTrue(environment.openResourceLink(url))
        try await wait("块链接未定位引用的段落") {
            (try await editor.evaluateJavaScript(#"""
                getSelection().toString() === '重复词' && getSelection().anchorNode?.textContent?.startsWith('第二段')
                """#) as? Bool) == true
        }
        XCTAssertTrue(panel.isKeyWindow)
        XCTAssertEqual(notes.selectedID, first)

        let packet = try await editor.call("aiSelectionSnapshot", [:]) as? [String: Any]
        let target = try XCTUnwrap(AISelectionTarget(editor: editor, packet: try XCTUnwrap(packet)))
        let applied = await target.applyAsync("已修订", inserting: false)
        XCTAssertTrue(applied)
        try await wait("浮窗撤销状态未投影") { commands.value.canUndo }
        XCTAssertTrue(commands.perform("undo", requiresEditorFocus: true))
        try await wait("浮窗 AI 改写未撤销") { commands.value.canRedo }
        XCTAssertTrue(commands.perform("redo", requiresEditorFocus: true))
        try await editor.captureLatest()
        XCTAssertEqual(notes.note(first)?.document.plainText, "主窗保持")
        XCTAssertTrue(notes.note(id)?.document.plainText.contains("第二段 已修订") == true)

        let entry = CommandPaletteEntry(id: "floating-search", kind: .note, title: "浮窗", subtitle: "",
            symbol: "note", action: .openNote(id), revealQuery: "已修订", blockID: cited.id)
        owner.makeKeyAndOrderFront(nil)
        XCTAssertTrue(environment.searchSession.open(entry, environment: environment, navigation: environment.navigation))
        try await wait("全局搜索未切回浮窗") { panel.isKeyWindow }
        XCTAssertEqual(notes.selectedID, first)
        XCTAssertEqual(main.presentedNoteID, first)
        XCTAssertFalse(main.commandState.value.canUndo)
        XCTAssertTrue(notes.visitHistory.canGoBack)
        environment.moveNoteVisit(by: -1)
        try await wait("回退未回到主窗") { owner.isKeyWindow }
        XCTAssertTrue(notes.visitHistory.canGoForward)
        environment.moveNoteVisit(by: 1)
        try await wait("前进未回到浮窗") { panel.isKeyWindow }
        let historyOrigin = try XCTUnwrap(environment.activeTipTapNoteEditor)
        environment.showNoteHistory(id, from: historyOrigin)
        try await wait("版本历史没有挂到浮窗") { panel.attachedSheet != nil }
        XCTAssertNil(owner.attachedSheet)
        panel.endSheet(try XCTUnwrap(panel.attachedSheet))
        try await wait("版本历史未关闭") { panel.attachedSheet == nil }
        FloatingNoteWindowController.shared.close(noteID: id)
        try await wait("测试浮窗未关闭") { self.windows.panel(for: .note(id)) == nil }
    }

    func testExportSheetUsesOriginWindowAndSavesFloatingSnapshot() async throws {
        let (environment, _) = try fixture()
        let notes = environment.notesWorkspace
        let id = notes.create(title: "导出验收", document: NativeDocument(plainText: "原文"))
        environment.navigation.destination = .notes
        let owner = InspectorPanelTestSupport.ownerWindow(for: NSHostingView(rootView:
            NotesWorkspaceView(notes: notes, navigation: environment.navigation).environmentObject(environment)),
            width: 1180, height: 740)
        defer { windows.closeAll(); owner.close() }
        let main = environment.tipTapNoteEditor
        try await wait("主窗未显示待导出笔记") { main.presentedNoteID == id }
        FloatingNoteWindowController.shared.open(noteID: id)
        let editor = try await floatingNote(id, in: environment)
        let panel = try XCTUnwrap(editor.window)
        _ = try await editor.call("command", ["name": "source"])
        _ = try await editor.evaluateJavaScript(#"""
            const source = document.querySelector('#note-source textarea');
            source.value += '\n\n导出前提交浮窗源码';
            source.dispatchEvent(new Event('input', {bubbles: true}));
            """#)
        owner.makeKeyAndOrderFront(nil)
        environment.exportTipTapNote(try XCTUnwrap(notes.note(id)), as: .html, from: main)
        try await wait("保存面板没有挂在主窗") { owner.attachedSheet != nil }
        XCTAssertNil(panel.attachedSheet)
        XCTAssertTrue(notes.note(id)?.document.plainText.contains("导出前提交浮窗源码") == true)
        owner.endSheet(try XCTUnwrap(owner.attachedSheet), returnCode: .cancel)
        panel.makeKeyAndOrderFront(nil)
        environment.exportTipTapNote(try XCTUnwrap(notes.note(id)), as: .pdf, from: editor)
        try await wait("保存面板没有挂在浮窗") { panel.attachedSheet != nil }
        XCTAssertNil(owner.attachedSheet)
        panel.endSheet(try XCTUnwrap(panel.attachedSheet), returnCode: .cancel)
        try await wait("PDF 保存面板未关闭") { panel.attachedSheet == nil }
        environment.exportTipTapNote(try XCTUnwrap(notes.note(id)), as: .markdown, from: editor)
        try await wait("Markdown 导出没有挂在浮窗") { panel.attachedSheet != nil }
        panel.endSheet(try XCTUnwrap(panel.attachedSheet), returnCode: .cancel)
        FloatingNoteWindowController.shared.close(noteID: id)
        try await wait("导出测试浮窗未关闭") { self.windows.panel(for: .note(id)) == nil }
    }

    func testQuitFlushPersistsPendingSourceAcrossFloatingWindows() async throws {
        let (environment, directory) = try fixture()
        let controller = FloatingNoteWindowController.shared
        let first = environment.notesWorkspace.create(title: "先写的笔记", select: false)
        let second = environment.notesWorkspace.create(title: "后写的笔记", select: false)
        for id in [first, second] { controller.open(noteID: id) }
        let firstEditor = try await floatingNote(first, in: environment)
        let secondEditor = try await floatingNote(second, in: environment)
        for editor in [firstEditor, secondEditor] {
            _ = try await editor.call("command", ["name": "source"])
            _ = try await editor.evaluateJavaScript(#"""
                const field = document.querySelector('#note-source textarea');
                field.value += '\n\n退出前待提交';
                field.dispatchEvent(new Event('input', {bubbles: true}));
                """#)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            environment.flush(closingApplication: true) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        let snapshot = try XCTUnwrap(NativePreviewRepository(directory: directory).load())
        for id in [first, second] {
            let saved = try XCTUnwrap(snapshot.tasks.first { $0.id == id })
            XCTAssertEqual(saved.document.plainText.trimmingCharacters(in: .whitespacesAndNewlines), "退出前待提交")
            controller.close(noteID: id)
        }
        try await wait("退出保存后的测试浮窗未关闭") { !controller.isOpen(first) && !controller.isOpen(second) }
    }

    private func focusDescription(_ message: String, editor: TipTapNoteWebView, panel: NSWindow) -> String {
        let responder = panel.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        return "\(message) (key=\(panel.isKeyWindow), appKeyMatches=\(NSApp.keyWindow === panel), responder=\(responder), focus=\(editor.hasEditorFocus))"
    }
}
