import AppKit
import XCTest
@testable import WorkFollow

@MainActor
final class EditorCraftV2Tests: XCTestCase {
    func testCombinedPaletteAndAlignmentExport() async throws {
        let (environment, editor, id, window) = try await open("样式示例")
        defer { window.close() }
        try await check(editor, """
            const e = document.querySelector('.note-body').editor;
            const start = e.state.doc.firstChild.nodeSize + 1;
            e.view.focus();
            e.commands.setTextSelection({from:start,to:start + 4});
            const color = document.querySelector('.toolbar-color');
            const highlight = document.querySelector('.toolbar-highlight');
            color.click();
            const inkTones = document.querySelectorAll('.color-swatches .tone-swatches button');
            const inkHexes = document.querySelectorAll('.color-swatches .hex-swatches button');
            if (inkTones.length !== 12 || inkHexes.length !== 60) return false;
            document.querySelector('.color-swatches .tone-swatches [data-tone=pink]').click();
            highlight.click();
            const hlTones = document.querySelectorAll('.color-swatches .tone-swatches button');
            const hlHexes = document.querySelectorAll('.color-swatches .hex-swatches button');
            if (hlTones.length !== 12 || hlHexes.length !== 60) return false;
            document.querySelector('.color-swatches .tone-swatches [data-tone=teal]').click();
            highlight.click();
            const recents = document.querySelectorAll('.recent-swatches button');
            if (recents.length > 6 || recents[0]?.dataset.tone !== 'teal') return false;
            highlight.click();
            document.querySelector('.toolbar-alignment').click();
            Array.from(document.querySelectorAll('.popover-option')).find(row => row.textContent.includes('居中对齐')).click();
            const ink = document.querySelector('.note-body [data-ink-tone=pink]');
            const mark = document.querySelector('.note-body [data-highlight-tone=teal]');
            const light = getComputedStyle(ink).color === 'rgb(173, 60, 117)' &&
              getComputedStyle(mark).backgroundColor === 'rgb(210, 236, 236)';
            window.tipTapNotes.appearance({dark: true});
            return light && getComputedStyle(ink).color === 'rgb(242, 168, 206)' &&
              getComputedStyle(mark).backgroundColor === 'rgb(28, 58, 61)' &&
              getComputedStyle(document.querySelector('.note-body > p')).textAlign === 'center';
            """)
        try await editor.captureLatest()
        let snapshot = try await TipTapNoteExport.snapshot(of: id, from: editor, as: .html)
        let html = String(decoding: try await snapshot.data(title: "样式", as: .html), as: UTF8.self)
        XCTAssertTrue(html.contains("data-align=\"center\""))
        XCTAssertTrue(html.contains("data-ink-tone=\"pink\""))
        XCTAssertTrue(html.contains("data-highlight-tone=\"teal\""))
        XCTAssertEqual(environment.notesWorkspace.note(id)?.document.plainText, "样式示例")
    }

    func testChineseRulesAndCompositionGuard() async throws {
        let (_, editor, _, window) = try await open("")
        defer { window.close() }
        try await check(editor, """
            const e = document.querySelector('.note-body').editor;
            e.view.focus();
            const fill = mark => {
              e.commands.setContent({type:'doc',content:[{type:'noteTitle'},{type:'paragraph',content:[{type:'text',text:mark}]}]}, true);
              e.commands.setTextSelection(e.state.doc.content.size - 1);
            };
            const space = () => {
              const pos = e.state.selection.from;
              return e.view.someProp('handleTextInput', handle => handle(e.view, pos, pos, ' '));
            };
            for (const [marker,type] of [['1、','orderedList'],['【】','taskList'],['【 】','taskList'],['【x】','taskList'],['》','blockquote'],['——','horizontalRule']]) {
              fill(marker);
              if (!space() || e.state.doc.child(1).type.name !== type) return false;
              if (marker === '【x】' && !e.state.doc.child(1).firstChild.attrs.checked) return false;
            }
            fill('——');
            e.view.dom.dispatchEvent(new CompositionEvent('compositionstart', {bubbles:true}));
            const ignored = !space() && e.state.doc.child(1).textContent === '——';
            e.view.dom.dispatchEvent(new CompositionEvent('compositionend', {bubbles:true}));
            return ignored;
            """)
    }

    func testTableTabAndWholeColumnWithLeadingParagraph() async throws {
        let (_, editor, _, window) = try await open("")
        defer { window.close() }
        try await check(editor, """
            const e = document.querySelector('.note-body').editor;
            e.view.focus();
            e.commands.setTextSelection(e.state.doc.content.size - 1);
            e.commands.insertTable({rows:2, cols:2, withHeaderRow:true});
            let last;
            e.state.doc.descendants((n,p) => { if (n.type.name === 'tableCell') last = p; });
            e.commands.setTextSelection(last + 2);
            e.view.dom.dispatchEvent(new KeyboardEvent('keydown',{key:'Tab',bubbles:true,cancelable:true}));
            const table = document.querySelector('.note-body table');
            if (table.rows.length !== 3 || e.state.selection.$from.index(e.state.selection.$from.depth - 2) !== 0) return false;
            table.scrollIntoView({block:'center'});
            return true;
            """)
        try await wait(editor, "表格整列抓条未显示", """
            (() => {
              if (!document.querySelector('.table-column-select').hidden) return true;
              const cell = document.querySelector('.note-body table').rows[1].cells[0];
              const rect = cell.getBoundingClientRect();
              cell.dispatchEvent(new PointerEvent('pointermove', {bubbles:true,
                clientX:(rect.left + rect.right) / 2, clientY:(rect.top + rect.bottom) / 2}));
              return false;
            })()
            """)
        try await check(editor, """
            document.querySelector('.table-column-select').click();
            const e = document.querySelector('.note-body').editor;
            if (e.state.selection.toJSON().type !== 'cell' || document.querySelectorAll('.selectedCell').length !== 3) return false;
            document.querySelector('.note-lead-insert button').click();
            return e.state.doc.child(1).type.name === 'paragraph' && e.state.doc.child(2).type.name === 'table';
            """)
    }

    func testColumnsRoundTripAndNarrowLayout() async throws {
        let (environment, editor, id, window) = try await open("")
        defer { window.close() }
        try await check(editor, """
            const e = document.querySelector('.note-body').editor;
            e.view.focus();
            e.commands.setTextSelection(e.state.doc.content.size - 1);
            e.commands.insertContent('/分栏');
            Array.from(document.querySelectorAll('.slash-row')).find(row => row.textContent.includes('两栏布局')).click();
            const positions = [];
            e.state.doc.descendants((n,p) => { if (n.type.name === 'column') positions.push(p + 2); });
            if (positions.length !== 2) return false;
            e.view.dispatch(e.state.tr.insertText('右栏资料', positions[1]).insertText('左栏计划', positions[0]));
            document.querySelector('.note-column-resize').dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowRight',bubbles:true}));
            return e.state.doc.child(1).attrs.ratios[0] === 52;
            """)
        let markdown = try await editor.markdown(for: id)
        XCTAssertTrue(markdown.contains("data-note-columns"))
        XCTAssertTrue(markdown.contains("左栏计划") && markdown.contains("右栏资料"))
        XCTAssertTrue(environment.notesWorkspace.note(id)?.document.plainText.contains("左栏计划\n右栏资料") == true)

        window.setContentSize(NSSize(width: 520, height: 550))
        try await wait(editor, "窄窗未折为单栏", "innerWidth < 560 && getComputedStyle(document.querySelector('.note-column-grid')).gridTemplateColumns.split(' ').length === 1")
        try await check(editor, """
            window.tipTapNotes.command({name:'source'});
            const box = document.querySelector('#note-source textarea');
            box.value += '\\n';
            box.dispatchEvent(new Event('input',{bubbles:true}));
            window.tipTapNotes.command({name:'source'});
            const e = document.querySelector('.note-body').editor;
            if (e.state.doc.child(1).childCount !== 2 || e.state.doc.child(1).attrs.ratios[0] !== 52) return false;
            document.querySelector('.note-column-tools button[aria-label="取消分栏"]').click();
            return e.state.doc.child(1).textContent === '左栏计划' && e.state.doc.child(2).textContent === '右栏资料';
            """)
    }

    func testBlockBatchUndoAndNativeContextMenuBypass() async throws {
        let (_, editor, _, window) = try await open("第一段\n第二段\n第三段")
        defer { window.close() }
        try await check(editor, """
            const e = document.querySelector('.note-body').editor;
            const documentJSON = e.getJSON();
            for (const index of [1, 3]) documentJSON.content[index].type = 'codeBlock';
            e.commands.setContent(documentJSON, true);
            const cards = e.view.dom.querySelectorAll(':scope > .note-code');
            const before = JSON.stringify(e.getJSON());
            for (const n of cards) {
              n.dispatchEvent(new PointerEvent('pointermove',{bubbles:true}));
              document.querySelector('.block-handle button').dispatchEvent(new MouseEvent('click',{bubbles:true,shiftKey:true}));
            }
            if (e.view.dom.querySelectorAll('.note-multi-selected').length !== 2 || JSON.stringify(e.getJSON()) !== before) return false;
            document.querySelector('.note-batch-tools .popover-trigger').click();
            Array.from(document.querySelectorAll('.popover-option')).find(row => row.textContent.includes('提示卡片')).click();
            if (e.state.doc.child(1).type.name !== 'callout' || e.state.doc.child(1).childCount !== 2) return false;
            if (!e.commands.undo() || JSON.stringify(e.getJSON()) !== before) return false;
            const p = e.view.dom.querySelector(':scope > p');
            const start = e.state.doc.firstChild.nodeSize + e.state.doc.child(1).nodeSize + 1;
            e.commands.setTextSelection({from:start,to:start + 3});
            const event = new MouseEvent('contextmenu',{bubbles:true,cancelable:true});
            p.dispatchEvent(event);
            const menu = document.querySelector('.note-context-menu');
            const handled = event.defaultPrevented && !menu.hidden && menu.textContent.includes('转为待办');
            const native = new MouseEvent('contextmenu',{bubbles:true,cancelable:true,altKey:true});
            p.dispatchEvent(native);
            return handled && !native.defaultPrevented && menu.hidden;
            """)
    }

    func testInlineAIStreamsAppliesUndoesAndTransfersSameConversation() async throws {
        let (environment, editor, id, window) = try await open("等待修改的原文")
        defer { window.close() }
        let model = NoteAIConversationStore.shared.model(for: id)
        model.input = "右侧未发送草稿"
        var finishFirst: CheckedContinuation<Void, Never>?
        defer { finishFirst?.resume(); model.stop() }
        var attempts = 0
        editor.onWritingSelection = { [weak editor] packet in
            editor?.inlineWriting.begin(packet) { _ in
                { _, _, _, _, update in
                    attempts += 1
                    update(AITextUpdate(kind: "text", text: "流式预览"))
                    if attempts == 1 { await withCheckedContinuation { finishFirst = $0 } }
                    return "整理后的正文"
                }
            }
        }
        environment.notesWorkspace.aiPaneVisible = false
        editor.onOpenWritingConversation = { environment.notesWorkspace.aiPaneVisible = true }
        defer { editor.onOpenWritingConversation = nil }
        let selectAndPolish = """
            const e = document.querySelector('.note-body').editor;
            const start = e.state.doc.firstChild.nodeSize + 1;
            e.view.focus();
            e.commands.setTextSelection({from:start,to:start + 7});
            document.querySelector('.ai-writing-trigger').click();
            Array.from(document.querySelectorAll('.popover-option')).find(row => row.textContent.includes('润色')).click();
            return !document.querySelector('.note-inline-ai').hidden;
            """
        try await check(editor, selectAndPolish)
        try await wait(editor, "未收到原位流式预览", """
            document.querySelector('.note-inline-ai-preview').textContent === '流式预览' && !!document.querySelector('.note-ai-locked')
            """)
        XCTAssertFalse(environment.notesWorkspace.aiPaneVisible)
        XCTAssertEqual(model.input, "右侧未发送草稿")
        finishFirst?.resume()
        finishFirst = nil
        try await wait(editor, "未显示替换动作", "document.querySelector('.note-inline-ai').dataset.state === 'complete'")
        _ = try await editor.evaluateJavaScript("document.querySelector('.note-inline-ai [data-action=replace]').click()")
        try await wait(editor, "原位结果未写回", "document.querySelector('.note-body > p').textContent === '整理后的正文'")
        try await check(editor, """
            return window.tipTapNotes.command({name:'undo'}) && document.querySelector('.note-body > p').textContent === '等待修改的原文';
            """)
        try await wait(editor, "写回后浮层未关闭", "document.querySelector('.note-inline-ai').hidden")
        try await check(editor, selectAndPolish)
        try await wait(editor, "第二次生成未结束", "document.querySelector('.note-inline-ai').dataset.state === 'complete'")
        let messages = model.conversation.record.messages
        try await check(editor, """
            const e = document.querySelector('.note-body').editor;
            e.commands.setTextSelection(e.state.doc.content.size - 1);
            e.commands.insertContent('。');
            return document.querySelector('.note-inline-ai [data-action=replace]').disabled;
            """)
        _ = try await editor.evaluateJavaScript("document.querySelector('.note-inline-ai [data-action=transfer]').click()")
        for _ in 0..<50 where !environment.notesWorkspace.aiPaneVisible {
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(environment.notesWorkspace.aiPaneVisible)
        XCTAssertEqual(model.conversation.record.messages, messages)
    }

    func testInlineAIRetryInsertsBelowWithOneUndo() async throws {
        let (_, editor, id, window) = try await open("选中的原句\n后续段落")
        defer { NoteAIConversationStore.shared.model(for: id).stop(); window.close() }
        editor.onWritingSelection = { [weak editor] packet in
            editor?.inlineWriting.begin(packet) { _ in
                var attempts = 0
                return { _, _, _, _, update in
                    attempts += 1
                    if attempts == 1 {
                        update(AITextUpdate(kind: "text", text: "正在处理"))
                        try await _Concurrency.Task.sleep(for: .seconds(30))
                    }
                    return "插入的正文"
                }
            }
        }
        try await check(editor, """
            const e = document.querySelector('.note-body').editor;
            const start = e.state.doc.firstChild.nodeSize + 1;
            e.view.focus();
            e.commands.setTextSelection({from:start,to:start + 3});
            document.querySelector('.ai-writing-trigger').click();
            Array.from(document.querySelectorAll('.popover-option')).find(row => row.textContent.includes('润色')).click();
            return !document.querySelector('.note-inline-ai').hidden;
            """)
        try await wait(editor, "停止按钮未显示", "document.querySelector('.note-inline-ai-preview').textContent === '正在处理'")
        _ = try await editor.evaluateJavaScript("document.querySelector('.note-inline-ai [data-action=stop]').click()")
        try await wait(editor, "未停止生成", "document.querySelector('.note-inline-ai').dataset.state === 'stopped'")
        _ = try await editor.evaluateJavaScript("document.querySelector('.note-inline-ai [data-action=regenerate]').click()")
        try await wait(editor, "重新生成未完成", "document.querySelector('.note-inline-ai').dataset.state === 'complete'")
        _ = try await editor.evaluateJavaScript("document.querySelector('.note-inline-ai [data-action=insert]').click()")
        try await wait(editor, "插入未完成", "document.querySelector('.note-inline-ai').hidden")
        try await check(editor, """
            const lines = () => Array.from(document.querySelectorAll('.note-body > p'), node => node.textContent).join('|');
            return lines() === '选中的原句|插入的正文|后续段落' &&
              window.tipTapNotes.command({name:'undo'}) && lines() === '选中的原句|后续段落';
            """)
    }

    private func open(_ body: String) async throws -> (AppEnvironment, TipTapNoteWebView, UUID, NSWindow) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("note-craft-v2-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        environment.navigation.destination = .notes
        let id = environment.notesWorkspace.create(title: "编辑验收", document: NativeDocument(plainText: body))
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor, width: 900, height: 620)
        editor.display(try XCTUnwrap(environment.notesWorkspace.note(id)), dark: false, outline: false)
        for _ in 0..<150 where editor.presentedNoteID != id {
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(editor.presentedNoteID, id)
        editor.focusEditor()
        return (environment, editor, id, window)
    }

    private func check(_ editor: TipTapNoteWebView, _ js: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let value = try await editor.evaluateJavaScript("(() => {\n" + js + "\n})()") as? Bool
        XCTAssertEqual(value, true, file: file, line: line)
    }

    private func wait(_ editor: TipTapNoteWebView, _ message: String, _ js: String) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while ContinuousClock.now < deadline {
            if try await editor.evaluateJavaScript(js) as? Bool == true { return }
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        throw NSError(domain: "EditorCraftV2Tests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
