import AppKit
import ObjectiveC
import SwiftUI
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
final class NotePolishTests: XCTestCase {
    func testCanvasDisplaysCoverAndOwnsTagsWithoutChangingDocument() async throws {
        let (environment, directory) = try fixture()
        let notes = environment.notesWorkspace
        let title = "项目笔记"
        let id = notes.create(title: title, document: NativeDocument(plainText: "确认周五验收"))
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor)
        defer { window.close() }
        editor.display(try XCTUnwrap(notes.note(id)), dark: false, outline: false)
        try await wait("普通笔记没有显示") { editor.presentedNoteID == id }
        try await assertJS(editor, """
            const metadata = document.querySelector('.note-meta-stats').getBoundingClientRect();
            const title = document.querySelector('[data-note-title]').getBoundingClientRect();
            return document.querySelector('.note-cover').hidden && document.querySelector('.note-page-tags').hidden &&
            document.querySelector('.note-meta').offsetHeight === 0 && Math.abs(metadata.left - title.left) < 0.5
            """)

        notes.setTags(["项目"], for: id)
        notes.setNoteCover("gradient:mist", for: id)
        editor.display(try XCTUnwrap(notes.note(id)), dark: true, outline: false, themed: true)
        try await assertJS(editor, """
            return document.querySelector('.note-cover').dataset.gradient === 'mist' &&
            document.querySelector('.note-cover').offsetHeight === 132 &&
            document.querySelector('[data-note-title]').nextElementSibling.textContent.includes('项目') &&
            document.documentElement.dataset.appearance === 'dark'
            """)

        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAABoAAAAOCAIAAAC+b5sUAAAAJ0lEQVR4nGN0yrrCQD3AREWzGEaNowQwUaQbA4waRz5gokDvkDMOALiWAZxPCgA6AAAAAElFTkSuQmCC"))
        let assets = TipTapNoteAssets(directory: directory.appendingPathComponent("Attachments"))
        let stored = try XCTUnwrap(try assets.saveImage(png, name: "测试.png")["src"].flatMap(URL.init(string:)))
        notes.setNoteCover("file:" + stored.lastPathComponent, position: 32, for: id)
        editor.display(try XCTUnwrap(notes.note(id)), dark: false, outline: false)
        try await wait("本地封面没有渲染") {
            try await editor.evaluateJavaScript("""
                document.querySelector('.note-cover > img')?.naturalWidth === 26 &&
                document.querySelector('.note-cover > img').style.objectPosition === '50% 32%'
                """) as? Bool == true
        }
        let snapshot = try await TipTapNoteExport.snapshot(of: id, from: editor, as: .html)
        let html = String(decoding: try await snapshot.data(title: title, as: .html), as: UTF8.self)
        XCTAssertTrue(html.contains("class=\"note-cover\""))
        XCTAssertTrue(html.contains("data:image/png;base64,"))
        XCTAssertTrue(html.contains("50% 32%"))
        XCTAssertEqual(notes.note(id)?.document.plainText, "确认周五验收")
        try await environment.flushWorkspaceChanges()
        let reopened = AppEnvironment(directory: directory)
        XCTAssertEqual(reopened.notesWorkspace.note(id)?.cover, "file:" + stored.lastPathComponent)
        XCTAssertEqual(reopened.notesWorkspace.note(id)?.coverPosition, 32)
    }

    func testSelectedLinesCreatePreciseLinksAndUndoAsOneAction() async throws {
        let (environment, _) = try fixture()
        let first = DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "准备评审")])
        let second = DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "通知相关人员")])
        let noteID = environment.notesWorkspace.create(title: "项目",
            document: NativeDocument(blocks: [first, second]))
        let window = showWorkspace(environment)
        defer { window.close() }
        let editor = environment.tipTapNoteEditor
        try await wait("编辑器未打开") { editor.presentedNoteID == noteID }
        try await assertJS(editor, """
            const e = document.querySelector('.note-body').editor;
            e.view.focus();
            e.commands.setTextSelection({from: e.state.doc.firstChild.nodeSize + 1, to: e.state.doc.content.size - 1});
            document.querySelector('.create-tasks').click();
            return true;
            """)
        func created() -> [Task] { environment.taskWorkspace.allTasks.filter { $0.sourceNoteID == noteID } }
        try await wait("划词没有创建两条任务") { created().count == 2 }
        XCTAssertEqual(Set(created().map(\.title)), ["准备评审", "通知相关人员"])
        let backlink = NativeResourceLink.noteSectionURL(noteID: noteID, headingID: first.id)
        for task in created() {
            XCTAssertTrue(task.document.blocks[0].runs.last?.marks.contains(
                .link(backlink.absoluteString)) == true)
        }
        XCTAssertEqual(environment.feedback.presentation?.event.destinationTitle, "查看")
        environment.feedback.undo()
        XCTAssertTrue(created().isEmpty)

        try await assertJS(editor, """
            const e = document.querySelector('.note-body').editor;
            const from = e.state.doc.firstChild.nodeSize + 1;
            e.commands.setTextSelection({from, to: from + '准备评审'.length});
            return window.tipTapNotes.command({name: 'createTasks'});
            """)
        try await wait("单条待办没有显示回链入口") {
            try await editor.evaluateJavaScript("!!document.querySelector('.note-task-link-offer')") as? Bool == true
        }
        _ = try await editor.evaluateJavaScript("document.querySelector('.note-task-link-offer').click()")
        try await assertJS(editor, "document.querySelector('[data-wiki-link][data-kind=task]')?.textContent === '准备评审'")
        XCTAssertTrue(environment.openResourceLink(backlink))
        try await wait("回链没有高亮原段落") {
            try await editor.evaluateJavaScript("document.querySelector('.note-block-revealed')?.textContent.startsWith('准备评审') === true") as? Bool == true
        }
    }

    func testDateAndTagUseEditorTriggersAndRoundTripThroughSource() async throws {
        let (environment, _) = try fixture()
        let noteID = environment.notesWorkspace.create(title: "计划", document: NativeDocument(plainText: "安排"))
        let window = showWorkspace(environment)
        defer { window.close() }
        let editor = environment.tipTapNoteEditor
        try await wait("编辑器未打开") { editor.presentedNoteID == noteID }
        _ = try await editor.evaluateJavaScript("document.querySelector('[aria-label=\"管理笔记标签\"]').click()")
        let tagPanel = { InspectorPanelTestSupport.visibleWindows(below: window).first { $0.title == "笔记标签" } }
        try await wait("未打开笔记标签选择器") { tagPanel() != nil }
        try InspectorPanelTestSupport.sendEscape(to: XCTUnwrap(tagPanel()))
        try await wait("按 Esc 后标签选择器未关闭") { tagPanel() == nil }
        try await assertJS(editor, """
            const e = document.querySelector('.note-body').editor;
            e.view.focus();
            e.commands.setTextSelection(e.state.doc.content.size - 1);
            return e.commands.insertContent(' @明天');
            """)
        try await assertJS(editor, "document.querySelector('.wiki-option')?.textContent.includes('明天') === true")
        try await assertJS(editor, "document.querySelector('.wiki-suggestions[data-kind=date]').offsetWidth === 232")
        _ = try await editor.evaluateJavaScript("document.querySelector('.wiki-option').click()")
        try await assertJS(editor, "document.querySelector('.note-date-chip')?.textContent.includes('明天') === true")
        let day = try await editor.evaluateJavaScript("document.querySelector('.note-date-chip').dataset.noteDate") as? String
        XCTAssertEqual(day?.count, 10)
        try await assertJS(editor, """
            const e = document.querySelector('.note-body').editor;
            e.commands.setTextSelection(e.state.doc.content.size - 1);
            return e.commands.insertContent(' #评审');
            """)
        try await wait("没有收到笔记标签候选") {
            try await editor.evaluateJavaScript("document.querySelector('.wiki-option')?.textContent.includes('新建标签') === true") as? Bool == true
        }
        try await assertJS(editor, """
            const width = document.querySelector('.wiki-suggestions[data-kind=tag]').offsetWidth;
            return width >= 200 && width <= 280;
            """)
        _ = try await editor.evaluateJavaScript("document.querySelector('.wiki-option').click()")
        try await wait("内联标签没有同步") { environment.notesWorkspace.note(noteID)?.tags == ["评审"] }
        try await assertJS(editor, """
            window.tipTapNotes.command({name: 'source'});
            const source = document.querySelector('#note-source textarea');
            source.value += '\\n';
            source.dispatchEvent(new Event('input', {bubbles: true}));
            window.tipTapNotes.command({name: 'source'});
            return !!document.querySelector('.note-date-chip') && !!document.querySelector('.note-inline-tag');
            """)
        let markdown = try await editor.markdown(for: noteID)
        XCTAssertTrue(markdown.contains(try XCTUnwrap(day)))
        XCTAssertFalse(markdown.contains("data-note-date"))
        _ = try await editor.evaluateJavaScript("document.querySelector('.note-page-tag button + button').click()")
        try await wait("移除页头标签后内联标签未转换为普通文字") {
            let note = environment.notesWorkspace.note(noteID)
            return note?.tags.isEmpty == true && note?.document.noteBlocks?.inlineTagNames.isEmpty == true
        }
    }

    func testSectionFoldingOpensOnFindAndLeavesUndoUntouched() async throws {
        let (environment, _) = try fixture()
        let heading = DocumentBlock(kind: .heading(2), runs: [DocumentRun(text: "实现")])
        let folded = DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "在折叠区查找")])
        let next = DocumentBlock(kind: .heading(2), runs: [DocumentRun(text: "附录")])
        let id = environment.notesWorkspace.create(title: "方案",
            document: NativeDocument(blocks: [heading, folded, next, paragraph("附录内容")]))
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor, width: 950, height: 540)
        defer { window.close() }
        editor.display(try XCTUnwrap(environment.notesWorkspace.note(id)), dark: false, outline: true,
                       readingStyle: NoteReadingStyle(outlineMode: .mini, focusMode: true, typewriter: true))
        try await wait("编辑器未打开") { editor.presentedNoteID == id }
        try await assertJS(editor, """
            const e = document.querySelector('.note-body').editor;
            document.querySelector('.section-fold-toggle').click();
            return !!document.querySelector('.note-section-hidden') &&
              document.querySelector('.section-fold-summary').textContent === '已折叠 1 块' &&
              e.state.doc.textContent.includes('在折叠区查找') &&
              document.querySelector('#outline').dataset.mode === 'mini'
            """)
        XCTAssertFalse(editor.commandState.value.canUndo)
        try await assertJS(editor, """
            window.tipTapNotes.command({name: 'find'});
            const input = document.querySelector('.note-find input');
            input.value = '在折叠区查找';
            input.dispatchEvent(new Event('input', {bubbles: true}));
            document.querySelector('.note-find button[aria-label="下一处"]').click();
            return !document.querySelector('.note-section-hidden') && !!document.querySelector('.note-find-hit.current');
            """)
        XCTAssertFalse(editor.commandState.value.canUndo)
        try await assertJS(editor, "!!document.querySelector('.is-focused-block') && document.documentElement.dataset.typewriter === 'true'")
    }

    func testSummaryDoesNotHydrateBodyAndDiffGroupsReplacements() throws {
        let original = NativeDocument(plainText: "用于摘要的首行\n正文第二行")
        let deferred = DeferredDocument(summary: DocumentSummary(original), loader: { original },
            search: { _, _ in false }, report: { _ in })
        XCTAssertEqual(NativeDocument(deferred: deferred).firstLinePreview, "用于摘要的首行")
        XCTAssertFalse(deferred.isLoaded)
        func document(_ lines: [String]) -> TipTapNoteNode {
            TipTapNoteNode(type: "doc", content: [.init(type: "noteTitle", content: [.text("标题")])]
                + lines.map { .init(type: "paragraph", content: [.text($0)]) })
        }
        let differences = NoteHistoryDifference.compare(
            document(["相同", "初稿", "重复", "重复", "删去"]),
            document(["相同", "新版", "重复", "重复", "新增甲", "新增乙"]))
        XCTAssertEqual(differences.map(\.removed), [["初稿"], ["删去"]])
        XCTAssertEqual(differences.map(\.inserted), [["新版"], ["新增甲", "新增乙"]])
    }

    func testFilteredDirectoryUsesSummaryCardHeightAndContent() throws {
        let (environment, _) = try fixture()
        let notes = environment.notesWorkspace
        let id = notes.create(folder: "工作", title: "验收",
            document: NativeDocument(plainText: "本周交付计划\n准备同步"))
        notes.toggleFavorite(id)
        _ = notes.create(title: "另一个笔记")
        let outlineHost = NSHostingView(rootView: NativeNotesOutline(notes: notes,
            options: NoteDirectoryOptions(filter: .starred, density: .cards),
            selectedNoteID: id, floatingNoteIDs: [], onOpenNote: { _ in },
            onNewSubfolder: { _, _ in }, onContextMenu: { _, _ in }))
        let window = InspectorPanelTestSupport.ownerWindow(for: outlineHost, width: 330, height: 360)
        defer { window.close() }
        let outline = try NotesDirectoryTestSupport.outline(in: outlineHost)
        XCTAssertEqual(outline.numberOfRows, 1)
        XCTAssertGreaterThanOrEqual(outline.rect(ofRow: 0).height, 58)
        let card = try XCTUnwrap(outline.view(atColumn: 0, row: 0, makeIfNecessary: true))
        let labels = card.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains("验收"))
        XCTAssertTrue(labels.contains("本周交付计划"))
    }

    func testTopFormatToolbarSingleGripHandleAndTitleProtection() async throws {
        let (environment, _) = try fixture()
        let id = environment.notesWorkspace.create(title: "格式栏验收",
            document: NativeDocument(blocks: [paragraph("正文内容测试")]))
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor, width: 960, height: 560)
        defer { window.close() }
        editor.display(try XCTUnwrap(environment.notesWorkspace.note(id)), dark: false, outline: true,
                       readingStyle: NoteReadingStyle(outlineMode: .mini, toolbar: true))
        try await wait("编辑器未打开") { editor.presentedNoteID == id }

        try await assertJS(editor, """
            const bar = document.getElementById('format-bar');
            const handle = document.querySelector('.block-handle');
            const handleButtons = handle.querySelectorAll('button');
            return bar && bar.offsetHeight >= 34 &&
              bar.querySelectorAll('.format-bar-group').length === 5 &&
              handleButtons.length === 1 && handleButtons[0].draggable === true &&
              !handle.querySelector('[aria-label="插入块"]');
            """)

        try await assertJS(editor, """
            const e = document.querySelector('.note-body').editor;
            const start = e.state.doc.firstChild.nodeSize + 1;
            e.chain().focus().setTextSelection({ from: start, to: start + 2 }).run();
            const bold = document.querySelector('#format-bar [aria-label="粗体"]');
            const clear = document.querySelector('#format-bar [aria-label="清除格式"]');
            bold.click();
            const boldActive = e.isActive('bold') && bold.getAttribute('aria-pressed') === 'true';
            clear.click();
            return boldActive && !e.isActive('bold') && bold.getAttribute('aria-pressed') === 'false';
            """)

        try await assertJS(editor, """
            const e = document.querySelector('.note-body').editor;
            e.chain().focus().setTextSelection(2).run();
            return document.querySelector('#format-bar [aria-label="粗体"]').disabled === true &&
              document.querySelector('#format-bar .toolbar-block-type').disabled === true &&
              document.querySelector('#format-bar .toolbar-insert').disabled === true;
            """)

        try await assertJS(editor, """
            window.tipTapNotes.command({ name: 'source' });
            const hiddenInSource = document.getElementById('format-bar').offsetHeight === 0;
            window.tipTapNotes.command({ name: 'source' });
            return hiddenInSource && document.getElementById('format-bar').offsetHeight >= 34;
            """)

        editor.display(try XCTUnwrap(environment.notesWorkspace.note(id)), dark: false, outline: true,
                       readingStyle: NoteReadingStyle(outlineMode: .mini, toolbar: false))
        try await wait("关闭格式栏偏好未生效") {
            (try? await editor.evaluateJavaScript("document.getElementById('format-bar').offsetHeight === 0") as? Bool) == true
        }
    }

    func testNativeHeadingReturnContinuesTheSelectedLevelUntilAnEmptyLine() async throws {
        let (editor, window) = try await interactiveEditor("return [p('')];")
        defer { window.close() }
        try await caret(editor, "")
        try await click(editor, ".toolbar-block-type", in: window)
        try await click(editor, ".popover-option[data-value=h2]", in: window)
        try await assertJS(editor, "document.querySelector('.note-body > h2') !== null")

        let client = try XCTUnwrap(window.firstResponder as? any NSTextInputClient)
        let implicit = NSRange(location: NSNotFound, length: 0)
        client.insertText("项目背景", replacementRange: implicit)
        try await wait("第一行标题未收到输入") {
            try await editor.evaluateJavaScript("document.querySelector('.note-body > h2')?.textContent === '项目背景'") as? Bool == true
        }
        try key("\r", code: 36, in: window)
        client.insertText("实施安排", replacementRange: implicit)
        try await wait("第二行未收到输入") {
            try await editor.evaluateJavaScript("document.querySelector('.note-body').textContent.includes('实施安排')") as? Bool == true
        }
        try key("\r", code: 36, in: window)
        try key("\r", code: 36, in: window)
        client.insertText("正文内容", replacementRange: implicit)
        try await wait("正文未收到输入") {
            try await editor.evaluateJavaScript("document.querySelector('.note-body').textContent.includes('正文内容')") as? Bool == true
        }

        let rows = try await editor.evaluateJavaScript("""
            Array.from(document.querySelectorAll('.note-body > :is(p,h1,h2,h3,h4,h5,h6):not([data-note-title])'),
                       block => block.tagName + ' ' + block.textContent)
            """) as? [String]
        XCTAssertEqual(rows, ["H2 项目背景", "H2 实施安排", "P 正文内容"])
    }

    func testNativeIMEConfirmationKeepsTheCandidateInItsHeading() async throws {
        let (editor, window) = try await interactiveEditor("return [h('', 2)];")
        defer { window.close() }
        try await caret(editor, "")
        _ = try await editor.callAsyncJavaScript("""
            const root = document.querySelector('.note-body');
            root.addEventListener('compositionend', () => {
              // WebKit can end composition before delivering the confirmation key.
              root.dispatchEvent(new KeyboardEvent('keydown', {key:'Enter', keyCode:13, bubbles:true, cancelable:true}));
            }, {once:true});
            """, arguments: [:], in: nil, contentWorld: .page)
        let client = try XCTUnwrap(window.firstResponder as? any NSTextInputClient)
        let implicit = NSRange(location: NSNotFound, length: 0)
        client.setMarkedText("houxuanci", selectedRange: NSRange(location: 9, length: 0), replacementRange: implicit)
        try await wait("WebKit 未收到原生组合输入") {
            try await editor.evaluateJavaScript("document.querySelector('.note-body').editor.view.composing") as? Bool == true
        }

        let nativeBreak = try await editor.evaluateJavaScript("""
            document.querySelector('.note-body').dispatchEvent(new InputEvent('beforeinput', {
              inputType:'insertParagraph', isComposing:true, cancelable:true, bubbles:true
            }))
            """) as? Bool
        XCTAssertEqual(nativeBreak, false, "确认候选时应取消原生换段")

        client.insertText("候选词", replacementRange: implicit)
        InspectorPanelTestSupport.settle(window)
        let rows = try await editor.evaluateJavaScript("""
            const e = document.querySelector('.note-body').editor;
            e.getJSON().content.slice(1).map(({type,content}) => type + ':' + (content?.map(node => node.text).join('') ?? ''))
            """) as? [String]
        XCTAssertEqual(rows, ["heading:候选词"])
        try key("\r", code: 36, in: window)
        try await assertJS(editor, "document.querySelector('.note-body > h2:nth-of-type(2)')?.textContent === ''")
    }

    func testNativeTabKeepsFocusInEachEditingContext() async throws {
        let (editor, window) = try await interactiveEditor("""
            const cell = (text, header = false) => ({type:header?'tableHeader':'tableCell',content:[p(text)]});
            return [p('普通段落'), p('后续段落'), h('二级标题',2), list('列表第一项','列表第二项'),
              {type:'table',content:[
                {type:'tableRow',content:[cell('首格',true),cell('表头',true)]},
                {type:'tableRow',content:[cell('正文格'),cell('末格')]}
              ]},
              {type:'codeBlock',content:[{type:'text',text:'let score = 1'}]}];
            """)
        defer { window.close() }

        try await caret(editor, "原生交互验收")
        try key("\t", code: 48, modifiers: .shift, in: window)
        try await assertJS(editor, "document.querySelector('.note-body').editor.state.selection.$from.parent.type.name === 'noteTitle'")
        try key("\t", code: 48, in: window)
        try await assertJS(editor, "document.querySelector('.note-body').editor.state.selection.$from.parent.textContent === '普通段落'")
        try key("\t", code: 48, in: window)
        try await assertJS(editor, "document.querySelector('.note-body > p[data-indent]').dataset.indent === '1'")
        try key("\u{7f}", code: 51, in: window)
        try await assertJS(editor, "!document.querySelector('.note-body > p[data-indent]')")

        try await caret(editor, "二级标题")
        try key("\t", code: 48, in: window)
        try await assertJS(editor, "document.querySelector('.note-body > h2[data-indent]').dataset.indent === '1'")
        try key("\t", code: 48, modifiers: .shift, in: window)
        try await assertJS(editor, "!document.querySelector('.note-body > h2[data-indent]')")
        try await assertJS(editor, """
            const e = document.querySelector('.note-body').editor;
            const from = e.state.doc.firstChild.nodeSize + 1;
            return e.commands.setTextSelection({from,to:from + e.state.doc.child(1).nodeSize + 2});
            """)
        try key("\t", code: 48, in: window)
        try await assertJS(editor, "document.querySelectorAll('.note-body > p[data-indent]').length === 2")
        try key("\t", code: 48, modifiers: .shift, in: window)
        try await assertJS(editor, "!document.querySelector('.note-body > p[data-indent]')")
        try await caret(editor, "列表第一项")
        try key("\t", code: 48, in: window)
        try await assertJS(editor, "document.querySelector('.note-body').editor.view.hasFocus() && !document.querySelector('.note-body ul ul')")
        try await caret(editor, "列表第二项")
        try key("\t", code: 48, in: window)
        try await assertJS(editor, "document.querySelector('.note-body ul ul').textContent === '列表第二项'")
        try key("\t", code: 48, modifiers: .shift, in: window)
        try await assertJS(editor, "!document.querySelector('.note-body ul ul')")
        try await caret(editor, "首格")
        try key("\t", code: 48, modifiers: .shift, in: window)
        try await assertJS(editor, "document.querySelector('.note-body').editor.state.selection.$from.parent.textContent === '首格'")
        try await caret(editor, "末格")
        try key("\t", code: 48, in: window)
        try await assertJS(editor, "document.querySelector('.note-body table').rows.length === 3")
        try await caret(editor, "let score = 1")
        try key("\t", code: 48, in: window)
        try await assertJS(editor, "document.querySelector('.note-body .note-code code').textContent.startsWith('  let score')")
        try key("\t", code: 48, modifiers: .shift, in: window)
        XCTAssertTrue(editor.hasEditorFocus)
        try await assertJS(editor, "document.querySelector('.note-body .note-code code').textContent === 'let score = 1' && document.querySelector('.note-body').editor.view.hasFocus()")
    }

    func testNarrowSelectionToolbarKeepsLinkOnSameRow() async throws {
        let (editor, window) = try await interactiveEditor("return [p('Drag through ordinary note text here.')];")
        defer { window.close() }
        let bubble = "document.querySelector('[data-tippy-root] .tippy-box[data-state=visible] .format-bubble')"
        window.setContentSize(NSSize(width: 300, height: editor.frame.height))
        try await assertJS(editor, "window.innerWidth === 300")
        try await dragText(editor, selector: ".note-body > p", window: window)
        try await assertJS(editor, """
            const panel = \(bubble);
            const buttons = [...panel.querySelectorAll('button')].filter(button => button.offsetWidth > 0);
            const link = panel.querySelector('[data-mark=link]');
            const bounds = panel.getBoundingClientRect();
            const top = link.getBoundingClientRect().top;
            return buttons.includes(link) && buttons.every(button => Math.abs(button.getBoundingClientRect().top - top) < 1)
              && bounds.left >= 0 && link.getBoundingClientRect().right <= bounds.right && bounds.right <= innerWidth;
            """)
        try await captureEditor(editor, "00-narrow-selection")
    }

    func testNativeMouseSelectionShowsOnlyUsefulCommands() async throws {
        let (editor, window) = try await interactiveEditor("""
            return [p('Drag through ordinary note text here.'), {type:'codeBlock',
              content:[{type:'text',text:'let selectedCode = 42'}]}];
            """)
        defer { window.close() }
        try await dragText(editor, selector: ".note-body > p", window: window)
        let bubble = "document.querySelector('[data-tippy-root] .tippy-box[data-state=visible] .format-bubble')"
        try await assertJS(editor, "!!\(bubble)?.querySelector('[data-mark=bold]')")
        try await click(editor, ".toolbar-color", in: window)
        try await assertJS(editor, """
            return !!document.querySelector('.color-swatches[data-palette=toolbar-color]') &&
              [...document.querySelectorAll('[data-tippy-root]:has(.format-bubble)')]
                .every(root => getComputedStyle(root).visibility === 'hidden');
            """)
        try await captureEditor(editor, "01-light-palette")
        try await click(editor, ".toolbar-color", in: window)
        try await assertJS(editor, "!document.querySelector('.color-swatches[data-palette=toolbar-color]')")
        try await dragText(editor, selector: ".note-code code", window: window)
        try await assertJS(editor, """
            const panel = \(bubble);
            const visible = [...panel.querySelectorAll('button')].filter(button => button.offsetWidth > 0);
            return panel.dataset.code === 'true' && visible.length === 2 &&
              visible[0].ariaLabel === 'AI 写作' && visible[1].classList.contains('create-tasks');
            """)
        try await captureEditor(editor, "02-code-selection")
    }

    func testNativeFormattingKeysUseEditorBeforeTheApplicationMenu() async throws {
        let (editor, window) = try await interactiveEditor("return [p('格式快捷键')];")
        defer { window.close() }
        let originalMenu = NSApp.mainMenu
        let menu = NSMenu()
        let application = NSMenuItem()
        let applicationMenu = NSMenu()
        let probe = MenuShortcutProbe()
        let system = NSMenuItem(title: "隐藏其他应用", action: #selector(MenuShortcutProbe.activate), keyEquivalent: "h")
        system.keyEquivalentModifierMask = [.command, .option]
        system.target = probe
        applicationMenu.items = [system]
        application.submenu = applicationMenu
        menu.items = [application]
        NSApp.mainMenu = menu
        defer { NSApp.mainMenu = originalMenu }
        try await caret(editor, "格式快捷键", selectAll: true)
        try key("X", unmodified: "x", code: 7, modifiers: [.command, .shift], in: window)
        try await assertJS(editor, "!!document.querySelector('.note-body p s')")
        try key("S", unmodified: "s", code: 1, modifiers: [.command, .shift], in: window)
        try await assertJS(editor, "!document.querySelector('.note-body p s')")
        _ = try await editor.call("paletteRecents", ["items": [
            ["axis": "ink", "tone": "pink"], ["axis": "highlight", "tone": "teal"]
        ]])
        try key("˙", unmodified: "h", code: 4, modifiers: [.command, .option], in: window)
        try await assertJS(editor, "!!document.querySelector('.note-body p mark[data-highlight-tone=teal]')")
        XCTAssertEqual(probe.invocations, 0)
        try key("˚", unmodified: "k", code: 40, modifiers: [.command, .option], in: window)
        try await assertJS(editor, "document.activeElement === document.querySelector('.link-popover input')")
        try InspectorPanelTestSupport.sendEscape(to: window)
        let other = NSTextField()
        window.contentView = other
        window.makeFirstResponder(other)
        try key("˙", unmodified: "h", code: 4, modifiers: [.command, .option], in: window)
        XCTAssertEqual(probe.invocations, 1)
    }

    func testToolbarStylesStayInsideContainersAndKeepButtonPositions() async throws {
        let (editor, window) = try await interactiveEditor("""
            return [p('正文'), h('一级标题',1), h('二级标题',2), h('三级标题',3), list('无序测试'),
              {type:'callout',attrs:{kind:'tip',title:'提示'},content:[p('提示内'),p('提示邻段')]},
              {type:'toggle',attrs:{label:'折叠',collapsed:false},content:[p('折叠内'),p('折叠邻段')]},
              {type:'blockquote',content:[p('引用内'),p('引用邻段')]},
              {type:'columns',attrs:{ratios:[40,60]},content:[{type:'column',content:[p('分栏内')]},{type:'column',content:[p('右栏')]}]},
              {type:'codeBlock',content:[{type:'text',text:'let toolbar = true'}]}];
            """)
        defer { window.close() }
        var geometry: [Double]?
        for text in ["正文", "一级标题", "二级标题", "三级标题", "无序测试", "提示内", "折叠内", "引用内", "分栏内", "let toolbar = true"] {
            try await caret(editor, text)
            let measured = try await editor.evaluateJavaScript("""
                Array.from(document.querySelectorAll('#format-bar .format-bar-group:nth-of-type(n+2) button'),
                  button => button.getBoundingClientRect().x)
                """)
            let positions = try XCTUnwrap(measured as? [Double])
            if let geometry {
                XCTAssertEqual(geometry.count, positions.count)
                for (a, b) in zip(geometry, positions) { XCTAssertLessThan(abs(a - b), 0.5) }
            } else { geometry = positions }
        }
        for text in ["提示内", "折叠内", "引用内", "分栏内"] {
            try await caret(editor, text)
            try await click(editor, ".toolbar-block-type", in: window)
            try await click(editor, ".select-popover [data-value=h2]", in: window)
            try await caret(editor, text)
            let appliedLevel = try await editor.evaluateJavaScript("document.querySelector('.note-body').editor.state.selection.$from.parent.attrs.level") as? Int
            XCTAssertEqual(appliedLevel, 2, text)
            try await click(editor, ".toolbar-alignment", in: window)
            try await click(editor, ".select-popover [data-value=center]", in: window)
            try await assertJS(editor, "document.querySelector('.note-body').editor.state.selection.$from.parent.attrs.align === 'center'")
            try await caret(editor, text, selectAll: true)
            try await click(editor, ".toolbar-clear", in: window)
            try await assertJS(editor, "document.querySelector('.note-body').editor.state.selection.$from.parent.type.name === 'paragraph'")
            try await click(editor, ".toolbar-block-type", in: window)
            try await click(editor, ".select-popover [data-value=bulletList]", in: window)
        }
        try await assertJS(editor, """
            return [
              ['.note-callout ul','提示内'],['.note-toggle ul','折叠内'],
              ['.note-body > blockquote ul','引用内'],['.note-column-grid ul','分栏内'],
            ].every(([selector,text]) => document.querySelector(selector)?.textContent === text) &&
              document.querySelector('.note-column-grid [data-note-column]:last-child').textContent === '右栏' &&
              ['提示邻段','折叠邻段','引用邻段'].every(text => document.querySelector('.note-body').textContent.includes(text));
            """)
        _ = try await editor.call("appearance", ["dark": true])
        try await captureEditor(editor, "03-dark-toolbar")
        window.setContentSize(NSSize(width: 420, height: 520))
        try await wait("窄窗未显示工具栏右端渐隐") {
            try await editor.evaluateJavaScript("document.getElementById('format-bar').hasAttribute('data-scroll-right')") as? Bool == true
        }
        _ = try await editor.evaluateJavaScript("document.getElementById('format-bar').scrollLeft = 220")
        try await wait("工具栏左端渐隐未随横向滚动更新") {
            try await editor.evaluateJavaScript("document.getElementById('format-bar').hasAttribute('data-scroll-left')") as? Bool == true
        }
        try await captureEditor(editor, "04-narrow-toolbar")
    }

    func testNativeSourceShortcutAndClipboardPreserveStyledBlocksAndInlineTokens() async throws {
        let (editor, window) = try await interactiveEditor("""
            const tones = ['gray','brown','orange','amber','green','teal','blue','indigo','purple','pink','red'];
            const palette = {type:'paragraph',content:tones.map((tone,index) => ({
              type:'text',text:String(index + 1) + ' ',marks:[{type:'textStyle',attrs:{tone}},{type:'highlight',attrs:{tone}}]
            }))};
            palette.content.push({type:'dateChip',attrs:{date:'2026-12-17'}});
            return [p('只缩进'), h('标题居中',2,{align:'center'}), palette,
              {type:'columns',attrs:{ratios:[40,60]},content:[{type:'column',content:[p('左栏')]},{type:'column',content:[p('右栏')]}]},
              {type:'table',content:[{type:'tableRow',content:[{type:'tableHeader',attrs:{backgroundColor:'pink'},content:[p('表格')]}]}]}];
            """)
        defer { window.close() }
        try await caret(editor, "只缩进")
        try key("\t", code: 48, in: window)
        try key("/", code: 44, modifiers: .command, in: window)
        let sourceValue = try await editor.evaluateJavaScript("document.querySelector('#note-source textarea').value")
        let source = try XCTUnwrap(sourceValue as? String)
        for attribute in ["data-indent", "data-align", "data-ink-tone", "data-highlight-tone", "data-note-columns", "data-ratios", "data-cell-bg", "data-note-date"] {
            XCTAssertTrue(source.contains(attribute), attribute)
        }
        _ = try await editor.evaluateJavaScript("""
            (() => {
              const input = document.querySelector('#note-source textarea');
              input.value += '\\n\\n补充一行';
              input.dispatchEvent(new Event('input',{bubbles:true}));
            })()
            """)
        try key("/", code: 44, modifiers: .command, in: window)
        let rich = """
            (() => [
              document.querySelector('.note-body p[data-indent]')?.dataset.indent,
              document.querySelector('.note-body h2[data-align]')?.dataset.align,
              new Set([...document.querySelectorAll('.note-body [data-ink-tone]')].map(node=>node.dataset.inkTone)).size,
              new Set([...document.querySelectorAll('.note-body [data-highlight-tone]')].map(node=>node.dataset.highlightTone)).size,
              document.querySelector('.note-body .note-column-grid')?.style.getPropertyValue('--note-columns-template').includes('40.0000fr'),
              document.querySelector('.note-body th')?.dataset.cellBg,
              document.querySelector('.note-body [data-note-date]')?.dataset.noteDate
            ].join('|'))()
            """
        let expected = "1|center|11|11|true|pink|2026-12-17"
        let afterSource = try await editor.evaluateJavaScript(rich) as? String
        XCTAssertEqual(afterSource, expected)
        try await assertJS(editor, "document.querySelector('.note-body').textContent.includes('补充一行')")
        let pasteboard = NSPasteboard.general
        let restorePasteboard = savePasteboardContents(pasteboard)
        defer { restorePasteboard() }
        let changeCount = pasteboard.changeCount
        _ = try await editor.call("command", ["name": "copyMarkdown"])
        try await wait("Markdown 没有写入剪贴板") { pasteboard.changeCount != changeCount }
        try await assertJS(editor, """
            const e = document.querySelector('.note-body').editor;
            e.commands.setContent({type:'doc',content:[{type:'noteTitle'},{type:'paragraph'}]}, true);
            e.view.focus();
            return e.commands.setTextSelection(1);
            """)
        try key("v", code: 9, modifiers: .command, in: window)
        let afterPaste = try await editor.evaluateJavaScript(rich) as? String
        XCTAssertEqual(afterPaste, expected)
    }

    func testNativeAlertShortcutsAndMarkdownPasteKeepCalloutBodiesEditable() async throws {
        let (editor, window) = try await interactiveEditor("return [p('[!NOTE]'),p('[!TIP]'),p('')];")
        defer { window.close() }
        let shortcuts: [(String, String, UInt16, String)] = [
            ("[!NOTE]", " ", 49, "note"),
            ("[!TIP]", "\r", 36, "tip"),
        ]
        for (marker, trigger, code, kind) in shortcuts {
            try await caret(editor, marker, selectAll: true)
            try key("\u{f703}", code: 124, in: window)
            try key(trigger, code: code, in: window)
            try await assertJS(editor, """
                const state = document.querySelector('.note-body').editor.state;
                const card = state.selection.$from.node(-1);
                return card.type.name === 'callout' && card.attrs.kind === '\(kind)' &&
                  card.firstChild.type.name === 'paragraph' && card.firstChild.content.size === 0;
                """)
        }

        let pasteboard = NSPasteboard.general
        let restorePasteboard = savePasteboardContents(pasteboard)
        defer { restorePasteboard() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("""
            > [!WARNING] 发布检查
            >
            > **第一段正文**
            >
            > - 上层
            >   - 下层

            > [!IMPORTANT]
            >
            > - 首项

            > [!CAUTION]
            """, forType: .string))
        try await caret(editor, "")
        try key("v", code: 9, modifiers: .command, in: window)
        try await assertJS(editor, """
            const warning = document.querySelector('.note-callout[data-kind=warning]');
            const important = document.querySelector('.note-callout[data-kind=important] .callout-body');
            const empty = document.querySelector('.note-callout[data-kind=caution] .callout-body');
            return warning?.querySelector('.callout-label')?.value === '发布检查' &&
              warning.querySelector('.callout-body > p:first-child strong')?.textContent === '第一段正文' &&
              warning.querySelector('.callout-body ul ul li')?.textContent === '下层' &&
              important?.firstElementChild.tagName === 'UL' && important.textContent === '首项' &&
              empty?.childElementCount === 1 && empty.firstElementChild.tagName === 'P' && !empty.textContent;
            """)
    }

    func testSingleLineMarkdownAlertPasteAndCodeMarkExclusion() async throws {
        let (environment, _) = try fixture()
        let boldCode = DocumentBlock(kind: .paragraph, runs: [
            DocumentRun(text: "pexpire", marks: [.bold, .code]),
            DocumentRun(text: " 续期"),
        ])
        let quoteTip = DocumentBlock(kind: .quote, runs: [
            DocumentRun(text: "[!TIP] 支持完整 5 种 GitHub Alerts，内部可嵌套 "),
            DocumentRun(text: "行内代码", marks: [.code]),
            DocumentRun(text: " 和列表。"),
        ])
        let noteID = environment.notesWorkspace.create(title: "标准提示与代码标记",
            document: NativeDocument(blocks: [boldCode, quoteTip]))
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor, width: 960, height: 560)
        defer { window.close() }
        editor.display(try XCTUnwrap(environment.notesWorkspace.note(noteID)), dark: false, outline: false)
        try await wait("编辑器未打开") { editor.presentedNoteID == noteID }
        try await assertJS(editor, """
            const tip = document.querySelector('.note-callout[data-kind=tip]');
            return document.querySelector('.note-body > p code')?.textContent === 'pexpire' &&
              tip?.querySelector('.callout-body code')?.textContent === '行内代码' &&
              tip.querySelector('.callout-body')?.textContent.includes('支持完整 5 种') &&
              !document.querySelector('.note-body blockquote');
            """)

        // Standard single-line Markdown alert paste renders as a rich Callout card.
        try await assertJS(editor, """
            const e = document.querySelector('.note-body').editor;
            const end = e.state.doc.content.size - 1;
            e.chain().focus().insertContentAt(end, { type: 'paragraph' }).setTextSelection(end + 2).run();
            const dt = new DataTransfer();
            dt.setData('text/plain', '> [!WARNING] 单行 `代码` 说明');
            e.view.dom.dispatchEvent(new ClipboardEvent('paste', { clipboardData: dt, bubbles: true, cancelable: true }));
            const warn = document.querySelector('.note-callout[data-kind=warning]');
            return warn?.querySelector('.callout-label')?.value === '' &&
              warn?.querySelector('.callout-body code')?.textContent === '代码';
            """)
    }

    private func savePasteboardContents(_ pasteboard: NSPasteboard) -> () -> Void {
        let saved = (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        return {
            pasteboard.clearContents()
            if !saved.isEmpty { pasteboard.writeObjects(saved) }
        }
    }

    private func interactiveEditor(_ content: String) async throws -> (TipTapNoteWebView, NSWindow) {
        let (environment, _) = try fixture()
        let id = environment.notesWorkspace.create(title: "原生交互验收")
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor, width: 980, height: 640)
        editor.display(try XCTUnwrap(environment.notesWorkspace.note(id)), dark: false, outline: false)
        try await wait("编辑器未打开") { editor.presentedNoteID == id }
        editor.focusEditor()
        try await assertJS(editor, """
            const e = document.querySelector('.note-body').editor;
            const p = (text,attrs) => ({type:'paragraph',attrs,content:text?[{type:'text',text}]:[]});
            const h = (text,level,attrs) => ({...p(text),type:'heading',attrs:{level,...attrs}});
            const list = (...items) => ({type:'bulletList',content:items.map(text => ({type:'listItem',content:[p(text)]}))});
            const blocks = (() => { \(content) })();
            return e.commands.setContent({type:'doc',content:[e.getJSON().content[0],...blocks]}, true);
            """)
        addTeardownBlock { withExtendedLifetime(environment) {} }
        return (editor, window)
    }

    private func caret(_ editor: TipTapNoteWebView, _ text: String, selectAll: Bool = false) async throws {
        let found = try await editor.callAsyncJavaScript("""
            const e = document.querySelector('.note-body').editor;
            let range;
            e.state.doc.descendants((node,pos) => {
              if (node.isTextblock && node.textContent === text) range = {from:pos + 1,to:pos + 1 + (selectAll ? node.content.size : 0)};
            });
            if (!range) return false;
            e.view.focus();
            e.commands.setTextSelection(range);
            e.view.dispatch(e.state.tr.scrollIntoView());
            return e.view.hasFocus();
            """, arguments: ["text": text, "selectAll": selectAll], in: nil, contentWorld: .page) as? Bool
        XCTAssertEqual(found, true, text)
    }

    private func key(_ characters: String, unmodified: String? = nil, code: UInt16,
                     modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: unmodified ?? characters, isARepeat: false, keyCode: code))
        NSApp.sendEvent(event)
        InspectorPanelTestSupport.settle(window, duration: 0.06)
    }

    private func click(_ editor: TipTapNoteWebView, _ selector: String, in window: NSWindow) async throws {
        let result = try await editor.callAsyncJavaScript("""
            const button = document.querySelector(selector);
            if (!button || button.disabled) return null;
            button.scrollIntoView({block:'nearest',inline:'nearest'});
            document.getAnimations().filter(animation=>animation.animationName === 'note-menu-in').forEach(animation=>animation.finish());
            const rect = button.getBoundingClientRect();
            window.noteTestClick = false;
            button.addEventListener('click', event => { window.noteTestClick = event.isTrusted; }, {once:true});
            return [rect.x,rect.y,rect.width,rect.height];
            """, arguments: ["selector": selector], in: nil, contentWorld: .page)
        let bounds = try XCTUnwrap(result as? [Double], selector)
        try InspectorPanelTestSupport.click(NSRect(x: bounds[0], y: bounds[1], width: bounds[2], height: bounds[3]),
                                            in: editor, window: window)
        try await wait("原生点击未抵达 \(selector)") {
            try await editor.evaluateJavaScript("window.noteTestClick") as? Bool == true
        }
    }

    private func dragText(_ editor: TipTapNoteWebView, selector: String, window: NSWindow) async throws {
        window.makeKeyAndOrderFront(nil)
        editor.focusEditor()
        let result = try await editor.callAsyncJavaScript("""
            const line = document.querySelector(selector);
            line.scrollIntoView({block:'nearest'});
            const walker = document.createTreeWalker(line,NodeFilter.SHOW_TEXT);
            const first = walker.nextNode();
            let last = first;
            for (let next; (next = walker.nextNode());) last = next;
            const point = (node,offset) => {
              const range = new Range();
              range.setStart(node,offset);
              range.setEnd(node,offset + 1);
              const rect = range.getBoundingClientRect();
              return [rect.left,rect.top + rect.height / 2];
            };
            window.noteDragTarget = line;
            window.noteDragEvents = [];
            window.noteDragObserver?.abort();
            window.noteDragObserver = new AbortController();
            const signal = window.noteDragObserver.signal;
            window.noteBubbleDelay = null;
            let releasedAt;
            const onAppearance = () => {
              const panel = document.querySelector('[data-tippy-root] .tippy-box[data-state=visible] .format-bubble');
              if (releasedAt == null || !panel || getComputedStyle(panel.closest('[data-tippy-root]')).visibility === 'hidden') return;
              window.noteBubbleDelay = performance.now() - releasedAt;
              observer.disconnect();
            };
            const observer = new MutationObserver(onAppearance);
            observer.observe(document.body,{subtree:true,childList:true,attributes:true,attributeFilter:['data-state']});
            signal.addEventListener('abort',() => observer.disconnect(),{once:true});
            document.addEventListener('pointerup',event => {
              if (event.isTrusted) { releasedAt = performance.now(); queueMicrotask(onAppearance); }
            },{capture:true,once:true,signal});
            for (const name of ['pointerdown','pointermove','pointerup']) {
              document.addEventListener(name,event => window.noteDragEvents.push(
                [name,event.isTrusted,event.buttons,event.clientX,event.clientY]), {signal,capture:true});
            }
            return [...point(first,Math.min(1,first.length - 1)),...point(last,last.length - 1)];
            """, arguments: ["selector": selector], in: nil, contentWorld: .page)
        let points = try XCTUnwrap(result as? [Double], selector)
        let start = NSPoint(x: points[0], y: points[1]), end = NSPoint(x: points[2], y: points[3])
        func mouse(_ type: NSEvent.EventType, point: NSPoint) throws -> NSEvent {
            let local = NSPoint(x: point.x, y: editor.isFlipped ? point.y : editor.bounds.height - point.y)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: editor.convert(local, to: nil),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        let up = try mouse(.leftMouseUp, point: end)
        // Like WebKitTestRunner, keep the pressed-button state in the test process while sending native events.
        let getter = try XCTUnwrap(class_getClassMethod(NSEvent.self, #selector(getter: NSEvent.pressedMouseButtons)))
        var buttons = 1
        let readButtons: @convention(block) (AnyObject) -> Int = { _ in buttons }
        let implementation = imp_implementationWithBlock(readButtons)
        let original = method_setImplementation(getter, implementation)
        defer {
            if buttons != 0 { buttons = 0; NSApp.sendEvent(up) }
            method_setImplementation(getter, original)
            imp_removeBlock(implementation)
        }
        NSApp.sendEvent(try mouse(.leftMouseDown, point: start))
        InspectorPanelTestSupport.settle(window, duration: 0.04)
        for step in [0.4, 0.7, 1.0] {
            let point = NSPoint(x: start.x + (end.x - start.x) * step, y: start.y + (end.y - start.y) * step)
            NSApp.sendEvent(try mouse(.leftMouseDragged, point: point))
            InspectorPanelTestSupport.settle(window, duration: 0.04)
        }
        do {
            try await wait("鼠标未形成选区") {
                try await editor.evaluateJavaScript("""
                    !window.getSelection().isCollapsed &&
                      window.noteDragTarget.contains(window.getSelection().anchorNode) &&
                      window.noteDragTarget.contains(window.getSelection().focusNode)
                    """) as? Bool == true
            }
        } catch {
            let events = try await editor.evaluateJavaScript("JSON.stringify(window.noteDragEvents)") as? String
            throw NSError(domain: "NotePolishTests", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "鼠标未形成选区 \(selector) \(start) → \(end) \(events ?? "")"
            ])
        }
        let visibleBubble = """
            [...document.querySelectorAll('[data-tippy-root] .tippy-box[data-state=visible] .format-bubble')]
              .some(panel => getComputedStyle(panel.closest('[data-tippy-root]')).visibility !== 'hidden')
            """
        let visibleWhileDragging = try await editor.evaluateJavaScript(visibleBubble) as? Bool
        XCTAssertEqual(visibleWhileDragging, false)
        buttons = 0
        NSApp.sendEvent(up)
        try await wait("松手之后未显示划词工具条") {
            try await editor.evaluateJavaScript(visibleBubble) as? Bool == true
        }
        let measuredDelay = try await editor.evaluateJavaScript("window.noteBubbleDelay") as? Double
        let delay = try XCTUnwrap(measuredDelay, selector)
        XCTAssertLessThan(delay, 180, "松手后划词工具条的显示延迟（ms）")
        try await assertJS(editor, """
            const events = window.noteDragEvents.filter(event => event[1]);
            return events.some(event => event[0] === 'pointerdown' && event[2] === 1) &&
              events.some(event => event[0] === 'pointermove' && event[2] === 1) &&
              events.some(event => event[0] === 'pointerup' && event[2] === 0);
            """)
    }

    private final class MenuShortcutProbe: NSObject {
        var invocations = 0
        @objc func activate() { invocations += 1 }
    }

    private func captureEditor(_ editor: TipTapNoteWebView, _ name: String) async throws {
        guard let path = ProcessInfo.processInfo.environment["WORKFOLLOW_EDITOR126_CAPTURES"] else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = try await editor.evaluateJavaScript("document.getAnimations().forEach(animation => animation.finish())")
        let image = try await editor.takeSnapshot(configuration: WKSnapshotConfiguration())
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: directory.appendingPathComponent(name + ".png"))
    }

    private func paragraph(_ text: String) -> DocumentBlock {
        DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: text)])
    }

    private func fixture() throws -> (AppEnvironment, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("note-polish-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        environment.navigation.destination = .notes
        return (environment, directory)
    }

    private func showWorkspace(_ environment: AppEnvironment) -> NSWindow {
        InspectorPanelTestSupport.ownerWindow(for: NSHostingView(rootView:
            NotesWorkspaceView(notes: environment.notesWorkspace, navigation: environment.navigation)
                .environmentObject(environment)), width: 1180, height: 740)
    }

    private func assertJS(_ editor: TipTapNoteWebView, _ script: String,
                          file: StaticString = #filePath, line: UInt = #line) async throws {
        let result = try await editor.evaluateJavaScript("(() => {" + (
            script.contains("\n") ? script : "return " + script) + "\n})()") as? Bool
        XCTAssertEqual(result, true, file: file, line: line)
    }

    private func wait(_ message: String, until condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        throw NSError(domain: "NotePolishTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
