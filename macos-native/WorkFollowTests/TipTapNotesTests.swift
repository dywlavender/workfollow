import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
final class TipTapNotesTests: XCTestCase {
    private func fixture() throws -> (AppEnvironment, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("workfollow-tiptap-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        environment.navigation.destination = .notes
        return (environment, directory)
    }

    private func window(for environment: AppEnvironment) -> NSWindow {
        InspectorPanelTestSupport.ownerWindow(for: NSHostingView(rootView:
            NotesWorkspaceView(notes: environment.notesWorkspace, navigation: environment.navigation)
                .environmentObject(environment)), width: 1180, height: 760)
    }

    private func wait(_ description: String, until condition: () async throws -> Bool) async throws {
        for _ in 0..<240 {
            if try await condition() { return }
            try await _Concurrency.Task.sleep(for: .milliseconds(40))
        }
        throw NSError(domain: "TipTapNotesTests", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
    }

    private func loaded(_ environment: AppEnvironment, id: UUID) async throws -> TipTapNoteWebView {
        let editor = environment.tipTapNoteEditor
        try await wait("TipTap 笔记没有打开") { editor.presentedNoteID == id }
        return editor
    }

    private func paste(_ markdown: String, in editor: TipTapNoteWebView) async throws {
        _ = try await editor.callAsyncJavaScript("""
            const editor = document.querySelector('.note-body');
            editor.focus();
            const transfer = new DataTransfer();
            transfer.setData('text/plain', markdown);
            editor.dispatchEvent(new ClipboardEvent('paste', { bubbles: true, cancelable: true, clipboardData: transfer }));
            """, arguments: ["markdown": markdown], in: nil, contentWorld: .page)
    }

    private func flush(_ environment: AppEnvironment) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            environment.flush { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }

    func testRichMarkdownPastePreviewControlsAndExport() async throws {
        let (environment, _) = try fixture()
        let id = environment.notesWorkspace.create()
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: id)

        let markdown = #"""
        # 产品笔记

        ## 写作检查

        > [!TIP]
        > **保留格式**
        >
        > - 嵌套列表
        >
        > | 名称 | 状态 |
        > | :--- | ---: |
        > | **样例** | 已确认 |

        - [x] 已完成
          - [ ] 第二层

        涉及金额 $100 / $200，公式 $E=mc^2$。

        $$
        x^2+y^2
        $$

        <details open><summary>更多资料</summary>
        <div data-toggle-body="true">

        **折叠正文**

        </div>
        </details>

        «««javascript
        const color = "blue";
        «««

        «««mermaid
        flowchart LR
          A[记录] --> B[整理]
        «««

        ««««carousel
        | 第一页 |
        | --- |
        | 执行 |
        <!-- slide -->
        第二页内容
        ««««
        """#.replacingOccurrences(of: "«", with: "\u{60}")
        try await paste(markdown, in: editor)

        try await wait("Markdown 粘贴未生成完整富块") {
            (try await editor.evaluateJavaScript("""
                Boolean(document.querySelector('h1[data-note-title]')?.textContent === '产品笔记'
                 && document.querySelector('.note-callout[data-kind="tip"] .callout-body table strong')
                 && document.querySelector('.note-callout[data-kind="tip"] .callout-body ul')
                 && document.querySelector('ul[data-type="taskList"] ul[data-type="taskList"]')
                 && document.querySelector('.note-math-inline .katex')
                 && document.querySelectorAll('.note-math-inline').length === 1
                 && document.querySelector('.note-body').textContent.includes('$100 / $200')
                 && document.querySelector('.note-math-block .katex')
                 && document.querySelector('.note-toggle .toggle-body strong')
                 && document.querySelector('.note-code[data-language="javascript"] .code-token')
                 && document.querySelector('.note-diagram svg')
                 && document.querySelector('.carousel-slide table'))
                """) as? Bool) == true
        }
        let js = try await editor.evaluateJavaScript("""
            (() => {
              const code = document.querySelector('.note-code[data-language="javascript"]');
              const token = code.querySelector('.code-token');
              const light = getComputedStyle(token).color;
              const graph = document.querySelector('.note-diagram').innerHTML;
              const carousel = document.querySelector('.code-preview:has(.carousel-nav)');
              carousel.querySelector('[aria-label="下一页"]').click();
              document.querySelector('.toggle-button').click();
              document.querySelector('.note-diagram svg').dispatchEvent(new MouseEvent('click', { bubbles: true }));
              const enlarged = document.querySelector('.lightbox')?.open;
              document.querySelector('.lightbox [aria-label="关闭"]').click();
              window.tipTapNotes.appearance({dark:true});
              window.tipTapNotes.outline({visible:true});
              window.originalMermaid = graph;
              return [light !== getComputedStyle(token).color, !code.querySelector('.cm-gutters'),
                  carousel.dataset.index === '1', !getComputedStyle(document.querySelector('#outline')).display.includes('none'),
                  document.querySelector('.toggle-body').dataset.collapsed === 'true', enlarged === true];
            })()
            """) as? [Bool]
        XCTAssertEqual(js, Array(repeating: true, count: 6))

        try await wait("Mermaid 未随深色重绘") {
            (try await editor.evaluateJavaScript("""
                document.querySelector('.note-diagram').innerHTML !== window.originalMermaid &&
                    !!document.querySelector('.note-diagram svg') && document.querySelector('.carousel-slide').textContent.includes('第二页内容')
                """) as? Bool) == true
        }
        let exported = try await editor.markdown(for: id)
        XCTAssertTrue(exported.hasPrefix("# 产品笔记"))
        XCTAssertTrue(exported.contains("> [!TIP]"))
        XCTAssertTrue(exported.contains("<!-- slide -->"))
        XCTAssertTrue(exported.contains("| **样例** | 已确认 |"))
        XCTAssertTrue(exported.contains("<details>"))
        XCTAssertEqual(environment.notesWorkspace.note(id)?.title, "产品笔记")
    }

    func testLegacyNoteKeepsOriginalBlobAndSavesCurrentIndexedContent() async throws {
        let (environment, directory) = try fixture()
        let old = environment.notesWorkspace.create(title: "旧标题", document: NativeDocument(blocks: [
            DocumentBlock(kind: .heading(2), runs: [DocumentRun(text: "旧小节")]),
            DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "未完成")], checklist: .init(reminderAt: Date(timeIntervalSince1970: 20))),
            DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "原文", marks: [.bold])])
        ]))
        let next = environment.notesWorkspace.create(title: "另一篇", document: NativeDocument(plainText: "备用正文"))
        environment.notesWorkspace.selectedID = old
        try await flush(environment)
        let repository = SQLiteWorkspaceRepository(directory: directory)
        let upgrader = try SQLiteDatabase(url: repository.url)
        try upgrader.transaction {
            try upgrader.execute("ALTER TABLE task_documents DROP COLUMN block_doc")
            try upgrader.execute("ALTER TABLE task_documents DROP COLUMN block_projection")
            try upgrader.execute("PRAGMA user_version=3")
        }
        let db = try SQLiteDatabase(url: repository.url, readOnly: true)
        let idValue = SQLiteDatabase.Value.text(old.uuidString)
        let original = try XCTUnwrap(db.rows("SELECT document FROM task_documents WHERE id=?", [idValue]).first?[0])
        _ = try repository.load(deferred: true)
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: old)
        let before = try await editor.evaluateJavaScript("""
            Boolean(document.querySelector('.note-body h2')?.textContent === '旧小节'
                && document.querySelector('.note-body li[data-type="taskItem"]')?.textContent.includes('未完成')
                && document.querySelector('.note-body strong')?.textContent === '原文')
            """) as? Bool
        XCTAssertEqual(before, true)
        XCTAssertNil(try db.rows("SELECT block_doc FROM task_documents WHERE id=?", [idValue]).first?[0])

        _ = try await editor.evaluateJavaScript("""
            (() => {
              const body = document.querySelector('.note-body');
              body.focus();
              const range = document.createRange(); range.selectNodeContents(body.lastElementChild);
              range.collapse(false);
              getSelection().removeAllRanges(); getSelection().addRange(range);
            })()
            """)
        try await _Concurrency.Task.sleep(for: .milliseconds(65))
        try await paste("**可搜索的新笔记内容**", in: editor)
        environment.notesWorkspace.selectedID = next
        _ = try await loaded(environment, id: next)
        try await flush(environment)
        let row = try XCTUnwrap(db.rows("SELECT document,block_doc,plain_text FROM task_documents WHERE id=?", [idValue]).first)
        XCTAssertEqual(row[0], original)
        XCTAssertNotNil(row[1])
        XCTAssertTrue(String(decoding: try XCTUnwrap(row[2]), as: UTF8.self).contains("可搜索的新笔记内容"))
        let loadedBody = try XCTUnwrap(repository.taskDocument(id: old))
        XCTAssertNotNil(loadedBody.noteBlocks)
        XCTAssertTrue(loadedBody.plainText.contains("可搜索的新笔记内容"))
        XCTAssertTrue(loadedBody.blocks.contains { $0.checklist?.reminderAt == Date(timeIntervalSince1970: 20) })
        let reloaded = try XCTUnwrap(repository.load(deferred: true)?.tasks.first(where: { $0.id == old }))
        XCTAssertTrue(reloaded.document.matches("可搜索的新笔记内容"))
        environment.notesWorkspace.selectedID = old
        let reopened = try await loaded(environment, id: old)
        XCTAssertTrue(reopened === editor)
    }

    func testExperimentalMarkdownNotesAreImportedOnceUnderTheirOriginalIDs() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("workfollow-comparison-import-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let modules = directory.appendingPathComponent("modules", isDirectory: true)
        try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
        let id = UUID()
        let file = modules.appendingPathComponent("markdown-notes.json")
        let data = try JSONSerialization.data(withJSONObject: [
            ["id": id.uuidString, "title": "对照笔记", "markdown": "# 对照笔记\n\n> [!NOTE]\n> **原本正文**\n"]
        ])
        try data.write(to: file)
        let environment = AppEnvironment(directory: directory)
        environment.navigation.destination = .notes
        let imported = try XCTUnwrap(environment.notesWorkspace.note(id))
        XCTAssertEqual(imported.folder, "Markdown 笔记")
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: id)
        let text = try await editor.evaluateJavaScript("document.querySelector('.note-callout strong')?.textContent") as? String
        XCTAssertEqual(text, "原本正文")
        XCTAssertFalse(try NativePreviewRepository(directory: directory).importMarkdownComparisonNotes())
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testImagePasteWritesAnAttachmentAndShowsLightbox() async throws {
        let (environment, directory) = try fixture()
        let id = environment.notesWorkspace.create(title: "图片")
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: id)
        var imageIssue: String?
        editor.onIssue = { imageIssue = $0 }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 10, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        for y in 0..<8 { for x in 0..<10 { bitmap.setColor(.blue, atX: x, y: y) } }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        _ = try await editor.callAsyncJavaScript("""
              const target = document.querySelector('.note-body'), paragraph = target.querySelector('p');
              target.focus();
              getSelection().collapse(paragraph, 0);
              const png = atob(encoded);
              const data = new DataTransfer();
              data.items.add(new File([Uint8Array.from(png, char => char.charCodeAt(0))], '测试.png', { type: 'image/png' }));
              target.dispatchEvent(new ClipboardEvent('paste', { bubbles: true, cancelable: true, clipboardData: data }));
            """, arguments: ["encoded": png.base64EncodedString()], in: nil, contentWorld: .page)
        do {
            try await wait("粘贴的本地图片未显示") {
                (try await editor.evaluateJavaScript("document.querySelector('.note-image img')?.naturalWidth") as? Int) == 10
            }
        } catch {
            let source = try? await editor.evaluateJavaScript("document.querySelector('.note-body')?.innerHTML")
            let files = try? FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("Attachments").path)
            XCTFail("图片粘贴失败。正文 \(String(describing: source))，附件 \(String(describing: files))，错误 \(String(describing: imageIssue))")
            return
        }
        let fullWidth = try await editor.evaluateJavaScript("""
            (() => {
              const block = document.querySelector('.note-image');
              block.querySelector('[aria-label="撑满宽度"]').click();
              return block.dataset.align === 'full'
                && Math.abs(block.querySelector('.note-image-area').offsetWidth - block.clientWidth) <= 1;
            })()
            """) as? Bool
        XCTAssertEqual(fullWidth, true)
        let opens = try await editor.evaluateJavaScript("document.querySelector('.note-image img').click(); document.querySelector('.lightbox').open") as? Bool
        XCTAssertEqual(opens, true)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("Attachments").path)
        XCTAssertEqual(names.count, 1)
        let markdown = try await editor.markdown(for: id)
        XCTAssertTrue(markdown.contains("data:image/png;base64,"))
        XCTAssertTrue(markdown.contains("data-align=\"full\""))
    }
    func testNativeCompositionTitleReturnAndChecklistContinuation() async throws {
        let (environment, _) = try fixture()
        let id = environment.notesWorkspace.create()
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: id)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor)
        _ = try await editor.evaluateJavaScript("""
            const root = document.querySelector('.note-body');
            root.focus();
            getSelection().collapse(root.firstElementChild, 0);
            """)
        try await _Concurrency.Task.sleep(for: .milliseconds(90))
        let client = try XCTUnwrap(window.firstResponder as? any NSTextInputClient)
        let implicit = NSRange(location: NSNotFound, length: 0)
        client.setMarkedText("huiyi", selectedRange: NSRange(location: 5, length: 0), replacementRange: implicit)
        try await _Concurrency.Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(environment.notesWorkspace.note(id)?.title, "")
        client.insertText("会议", replacementRange: implicit)
        try await wait("中文标题未保存") { environment.notesWorkspace.note(id)?.title == "会议" }
        try InspectorPanelTestSupport.sendReturn(to: window)
        let inBody = try await editor.evaluateJavaScript("""
            const anchor = getSelection().anchorNode;
            Boolean((anchor instanceof Element ? anchor : anchor.parentElement).closest('p'));
            """) as? Bool
        XCTAssertEqual(inBody, true)

        client.insertText("/检查", replacementRange: implicit)
        try await wait("斜杠菜单没有显示检查项") {
            (try await editor.evaluateJavaScript("!document.querySelector('.slash-menu').hidden && document.querySelector('.slash-menu').textContent.includes('检查项')") as? Bool) == true
        }
        try InspectorPanelTestSupport.sendReturn(to: window)
        try await wait("检查项未插入") {
            (try await editor.evaluateJavaScript("document.querySelectorAll('li[data-type=taskItem]').length") as? Int) == 1
        }
        client.setMarkedText("queren", selectedRange: NSRange(location: 6, length: 0), replacementRange: implicit)
        try await _Concurrency.Task.sleep(for: .milliseconds(60))
        client.insertText("确认", replacementRange: implicit)
        try await wait("中文正文未保存") { environment.notesWorkspace.note(id)?.document.plainText == "确认" }
        try InspectorPanelTestSupport.sendReturn(to: window)
        try await wait("回车未新增一条检查项") {
            (try await editor.evaluateJavaScript("document.querySelectorAll('li[data-type=taskItem]').length") as? Int) == 2
        }
        let first = try await editor.evaluateJavaScript("document.querySelector('li[data-type=taskItem] p').textContent") as? String
        XCTAssertEqual(first, "确认")
        let checkboxOffset = """
            (() => {
              const [first, second] = document.querySelectorAll('li[data-type=taskItem] > label > input');
              return second.getBoundingClientRect().left - first.getBoundingClientRect().left;
            })()
            """
        let emptyRowOffset = try await editor.evaluateJavaScript(checkboxOffset) as? Double
        XCTAssertEqual(try XCTUnwrap(emptyRowOffset), 0, accuracy: 0.5, "回车新增的空检查项应与上一条对齐")

        client.insertText("跟进", replacementRange: implicit)
        try await wait("新检查项未收到正文输入") {
            (try await editor.evaluateJavaScript(
                "[...document.querySelectorAll('li[data-type=taskItem] p')].at(-1)?.textContent === '跟进'"
            ) as? Bool) == true
        }
        let filledRowOffset = try await editor.evaluateJavaScript(checkboxOffset) as? Double
        XCTAssertEqual(try XCTUnwrap(filledRowOffset), 0, accuracy: 0.5, "输入正文后勾选框应保持对齐")
    }
    func testLongNoteHasAnIndependentScrollViewportAndRestoresPosition() async throws {
        let (environment, _) = try fixture()
        let long = (1...160).map { "第\($0)段虚构正文。用于验证笔记的滚动位置和切换。" }.joined(separator: "\n")
        let first = environment.notesWorkspace.create(title: "长笔记", document: NativeDocument(plainText: long))
        let second = environment.notesWorkspace.create(title: "短笔记", document: NativeDocument(plainText: "简短正文"))
        environment.notesWorkspace.selectedID = first
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: first)
        let scrollable = try await editor.evaluateJavaScript("""
            (() => {
              const surface = document.getElementById('page');
              surface.scrollTop = 1200;
              return surface.scrollHeight > surface.clientHeight && surface.scrollTop === 1200;
            })()
            """) as? Bool
        XCTAssertEqual(scrollable, true)
        environment.notesWorkspace.selectedID = second
        _ = try await loaded(environment, id: second)
        environment.notesWorkspace.selectedID = first
        _ = try await loaded(environment, id: first)
        try await wait("未恢复长笔记的滚动位置") {
            (try await editor.evaluateJavaScript("document.getElementById('page').scrollTop") as? Int) == 1200
        }
    }
    func testParagraphContextMenuAndSelectionFormatting() async throws {
        let (environment, _) = try fixture()
        let id = environment.notesWorkspace.create(title: "块操作", document: NativeDocument(plainText: "甲方\n乙方\n丙方"))
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: id)
        _ = try await editor.evaluateJavaScript("""
            (() => {
              const body = document.querySelector('.note-body');
              const first = body.querySelector('p');
              body.focus();
              const range = document.createRange();
              range.selectNodeContents(first);
              getSelection().removeAllRanges();
              getSelection().addRange(range);
            })()
            """)
        try await wait("所选文字未显示格式工具栏") {
            (try await editor.evaluateJavaScript("document.querySelector('[data-tippy-root] .format-bubble')?.offsetWidth > 0") as? Bool) == true
        }
        let bubbleAppearance = try await editor.evaluateJavaScript("""
            Boolean(document.querySelector('.bubble-ai .popover-glyph :is(svg, .wf-symbol)') &&
              document.querySelector('.tippy-box[data-animation=shift-away]'))
            """) as? Bool
        XCTAssertEqual(bubbleAppearance, true)
        _ = try await editor.evaluateJavaScript("document.querySelector('.format-bubble [aria-label=粗体]').click()")
        try await wait("粗体操作未作用到选区") {
            (try await editor.evaluateJavaScript("document.querySelector('.note-body p strong')?.textContent") as? String) == "甲方"
        }
        _ = try await editor.evaluateJavaScript("""
            (() => {
              const body = document.querySelector('.note-body');
              const first = body.querySelector('p');
              const rect = first.getBoundingClientRect();
              body.editor.commands.setTextSelection(body.editor.state.selection.from);
              first.dispatchEvent(new PointerEvent('pointermove', {
                bubbles: true, clientX: rect.left + 10, clientY: rect.top + 8
              }));
              first.dispatchEvent(new MouseEvent('contextmenu', {
                bubbles: true, cancelable: true, clientX: rect.left + 10, clientY: rect.top + 8
              }));
              document.querySelector('.note-context-menu [aria-label=复制块]').click();
            })()
            """)
        let paragraphs = try await editor.evaluateJavaScript("""
            Array.from(document.querySelectorAll('.note-body > p'), item => item.textContent)
            """) as? [String]
        XCTAssertEqual(paragraphs, ["甲方", "甲方", "乙方", "丙方"])
    }

    func testListBlockLinkColorAndConversionUseTheProductionSchema() async throws {
        let (environment, _) = try fixture()
        let id = environment.notesWorkspace.create(title: "列表块")
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: id)
        try await paste("- 无序项\n\n1. 有序项\n\n- [ ] 待办项\n\n等待转换", in: editor)
        let result = try await editor.callAsyncJavaScript("""
            const api = window.tipTapNotes, body = document.querySelector('.note-body');
            const lists = [...body.querySelectorAll(':scope > :is(ul,ol)')];
            const firstIDs = lists.map(list => list.dataset.noteId);
            function openBlockMenu(element) {
              const rect = element.getBoundingClientRect();
              element.dispatchEvent(new MouseEvent('contextmenu', {
                bubbles: true, cancelable: true, clientX: rect.left + 12, clientY: rect.top + 8
              }));
            }
            function color(element) {
              const id = element.dataset.noteId;
              openBlockMenu(element);
              document.querySelector('.note-context-menu [aria-label="块背景色"]').click();
              document.querySelector('.color-swatches[data-palette=block] [data-tone=blue]').click();
              return body.querySelector('[data-note-id="' + id + '"]');
            }
            color(lists[0]);
            const paragraph = color(body.querySelector(':scope > p:last-child'));
            const paragraphID = paragraph.dataset.noteId;
            const padded = parseFloat(getComputedStyle(paragraph).paddingInlineStart) > 0;
            openBlockMenu(paragraph);
            document.querySelector('.note-context-menu .block-convert').click();
            const previousFormat = document.querySelector('.select-popover [aria-selected=true]')?.textContent;
            [...document.querySelectorAll('.select-popover .popover-option')].find(row => row.textContent === '无序列表').click();
            const converted = body.lastElementChild;
            const matchingIdentity = converted.dataset.noteId === paragraphID && converted.dataset.blockBg === 'blue';
            const revealed = api.reveal({token, query: '', blockID: firstIDs[0]});
            const highlightsList = !!body.querySelector('ul[data-note-id="' + firstIDs[0] + '"].note-block-revealed');
            api.command({name: 'source'});
            const field = document.querySelector('#note-source textarea');
            field.value += '\\n补充文字\\n';
            field.dispatchEvent(new Event('input', {bubbles: true}));
            const applied = api.command({name: 'source'});
            const retained = applied && body.querySelector('ul[data-note-id="' + paragraphID + '"][data-block-bg=blue]');
            return [firstIDs.length === 3 && firstIDs.every(Boolean) && new Set(firstIDs).size === 3,
              padded, previousFormat === '正文', converted.matches('ul'), matchingIdentity, revealed && highlightsList, !!retained];
            """, arguments: ["token": try XCTUnwrap(editor.activeToken)], in: nil, contentWorld: .page) as? [Bool]
        XCTAssertEqual(result, Array(repeating: true, count: 7))
    }

    func testToggleLabelCommitsOnlyFinalCompositionAndSupportsUndo() async throws {
        let (environment, _) = try fixture()
        let root = TipTapNoteNode(type: "doc", content: [
            .init(type: "noteTitle", content: [.text("折叠块")]),
            .init(type: "toggle", attrs: ["label": .string("原来的标题")], content: [
                .init(type: "paragraph", content: [.text("正文")]),
            ]),
        ])
        let id = environment.notesWorkspace.create(title: "折叠块", document: root.nativeBody())
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: id)
        let result = try await editor.callAsyncJavaScript("""
            const api = window.tipTapNotes, label = document.querySelector('[aria-label="折叠块标题"]');
            const markdown = () => api.exportMarkdown({token, images: {}});
            label.focus();
            const before = (await api.capture({token})).revision;
            label.dispatchEvent(new CompositionEvent('compositionstart', {bubbles: true}));
            for (const value of ['h', 'hui', 'huiyi']) {
              label.value = value;
              label.dispatchEvent(new InputEvent('input', {bubbles: true, data: value, isComposing: true}));
            }
            const preEditUnchanged = markdown().includes('<summary>原来的标题</summary>') &&
              (await api.capture({token})).revision === before && label.value === 'huiyi';
            label.value = '会议记录';
            label.dispatchEvent(new CompositionEvent('compositionend', {bubbles: true, data: label.value}));
            label.dispatchEvent(new InputEvent('input', {bubbles: true, data: label.value}));
            const committedOnce = markdown().includes('<summary>会议记录</summary>') &&
              (await api.capture({token})).revision === before + 1;
            const undone = api.command({name: 'undo'}) && markdown().includes('<summary>原来的标题</summary>');
            return [preEditUnchanged, committedOnce, undone];
            """, arguments: ["token": try XCTUnwrap(editor.activeToken)], in: nil, contentWorld: .page) as? [Bool]
        XCTAssertEqual(result, Array(repeating: true, count: 3))
    }

    func testPolishedErgonomicsPlaceholderCanvasExitLinkBarFindAndCallout() async throws {
        let (environment, _) = try fixture()
        let id = environment.notesWorkspace.create(title: "这是一个超过十个字符的长标题")
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: id)

        // 1. Body placeholder must still appear even when title is long.
        let bodyPlaceholder = try await editor.evaluateJavaScript(
            "document.querySelector('.note-body > p')?.getAttribute('data-placeholder') || ''"
        ) as? String
        XCTAssertEqual(bodyPlaceholder, "开始写作，或输入 / 插入内容")

        // 2. Paste trailing code block, callout, and link; verify callout trigger width, canvas exit, link bar, and find counter.
        let md = #"""
        > [!TIP]
        > 提示正文

        访问 [GitHub](https://github.com)

        «««swift
        let ok = true
        «««
        """#.replacingOccurrences(of: "«", with: "\u{60}")
        try await paste(md, in: editor)

        try await wait("内容未粘贴完成") {
            (try await editor.evaluateJavaScript(
                "Boolean(document.querySelector('.note-callout') && document.querySelector('.note-code') && document.querySelector('.note-body a[href]'))"
            ) as? Bool) == true
        }

        let checks = try await editor.evaluateJavaScript("""
            (() => {
              const calloutTriggerW = document.querySelector('.callout-type')?.getBoundingClientRect().width || 0;
              const page = document.getElementById('page');
              page.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, cancelable: true, button: 0 }));
              const lastIsParagraph = document.querySelector('.note-body')?.lastElementChild?.tagName === 'P';

              const link = document.querySelector('.note-body a[href]');
              link.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
              const linkBarVisible = Boolean(document.querySelector('.link-bar'));

              window.tipTapNotes.command({ name: 'find' });
              const findInput = document.querySelector('.note-find input');
              findInput.value = '提示';
              findInput.dispatchEvent(new Event('input', { bubbles: true }));
              const countText = document.querySelector('.note-find-count')?.textContent || '';
              document.querySelector('.note-find [aria-label="关闭查找"]')?.click();
              const findClosed = !document.querySelector('.note-find');

              return { calloutTriggerW, lastIsParagraph, linkBarVisible, countText, findClosed };
            })()
            """) as? [String: Any]

        let report = try XCTUnwrap(checks)
        XCTAssertGreaterThan(report["calloutTriggerW"] as? Double ?? 0, 35)
        XCTAssertEqual(report["lastIsParagraph"] as? Bool, true)
        XCTAssertEqual(report["linkBarVisible"] as? Bool, true)
        XCTAssertEqual(report["countText"] as? String, "1 处")
        XCTAssertEqual(report["findClosed"] as? Bool, true)
    }

    func testSourceEditingAndBatchReplaceShareTheNativeUndoHistory() async throws {
        let (environment, _) = try fixture()
        let id = environment.notesWorkspace.create(title: "源码和查找", document: NativeDocument(plainText: "Alpha 一\nalpha 二\nAlpha 三"))
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: id)
        let source = try await editor.evaluateJavaScript("""
            (() => {
              const api = window.tipTapNotes;
              api.command({name: 'source'});
              const input = document.querySelector('#note-source textarea');
              const result = input.value;
              api.command({name: 'source'});
              return result;
            })()
            """) as? String
        XCTAssertTrue(source?.hasPrefix("# 源码和查找") == true)
        XCTAssertFalse(editor.commandState.value.canUndo)
        let counts = try await editor.evaluateJavaScript("""
            (() => {
              const api = window.tipTapNotes;
              api.command({name: 'source'});
              const source = document.querySelector('#note-source textarea');
              source.value += '\\n\\n## 补充章节\\n';
              source.dispatchEvent(new Event('input', { bubbles: true }));
              const committed = api.command({name: 'source'});
              api.command({name: 'findReplace'});
              const input = document.querySelector('.note-find-row input');
              input.value = 'Alpha';
              input.dispatchEvent(new Event('input', { bubbles: true }));
              const hitCount = document.querySelectorAll('.note-find-hit').length;
              document.querySelector('[aria-label="区分大小写"]').click();
              document.querySelector('[aria-label="下一处"]').click();
              const current = document.querySelector('.note-find-count').textContent;
              document.querySelector('.note-replace-row input').value = 'Beta';
              Array.from(document.querySelectorAll('.note-replace-row button')).find(button => button.textContent === '全部替换').click();
              document.querySelector('[aria-label="关闭查找"]').click();
              return { committed, hitCount, current };
            })()
            """) as? [String: Any]
        XCTAssertEqual(counts?["committed"] as? Bool, true)
        XCTAssertEqual(counts?["hitCount"] as? Int, 3)
        XCTAssertEqual(counts?["current"] as? String, "1 / 2")
        try await wait("原生撤销菜单未更新") { editor.commandState.value.canUndo }
        let after = try await editor.evaluateJavaScript("Array.from(document.querySelectorAll('.note-body > p'), p => p.textContent)") as? [String]
        XCTAssertEqual(after, ["Beta 一", "alpha 二", "Beta 三"])
        editor.performEditorCommand("undo")
        try await wait("全部替换没有一次撤销") {
            (try await editor.evaluateJavaScript("Array.from(document.querySelectorAll('.note-body > p'), p => p.textContent)") as? [String]) ==
                ["Alpha 一", "alpha 二", "Alpha 三"]
        }
        try await wait("原生重做菜单未更新") { editor.commandState.value.canRedo }
        let heading = try await editor.evaluateJavaScript("document.querySelector('.note-body h2')?.textContent") as? String
        XCTAssertEqual(heading, "补充章节")
    }

    func testCodeAndCalloutControlsRoundTripThroughMarkdownSource() async throws {
        let (environment, _) = try fixture()
        let id = environment.notesWorkspace.create(title: "卡片样式")
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: id)
        let markdown = #"""
        > [!TIP] 自定义标题
        > 提示正文

        «««swift
        let ok = true
        «««
        """#.replacingOccurrences(of: "«", with: "\u{60}")
        try await paste(markdown, in: editor)
        let checked = try await editor.evaluateJavaScript("""
            (() => {
              const code = document.querySelector('.note-code');
              code.querySelector('[aria-label="代码行号"]').click();
              code.querySelector('[aria-label="自动换行"]').click();
              const file = code.querySelector('.code-filename');
              file.focus();
              file.value = 'Writing Notes.swift';
              file.blur();
              code.querySelector('.code-language').click();
              const search = document.querySelector('[aria-label="搜索语言"]');
              search.value = 'liuchengtu';
              search.dispatchEvent(new Event('input', { bubbles: true }));
              const filtered = [...document.querySelectorAll('.popover-option')].map(item => item.textContent);
              search.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', bubbles: true}));
              window.tipTapNotes.command({name: 'source'});
              const source = document.querySelector('#note-source textarea');
              source.value += '\\n\\n结束。\\n';
              source.dispatchEvent(new Event('input', {bubbles: true}));
              window.tipTapNotes.command({name: 'source'});
              return filtered;
            })()
            """) as? [String]
        XCTAssertEqual(checked, ["Mermaid"])
        let retained = try await editor.evaluateJavaScript("""
            Boolean(document.querySelector('.note-code[data-wrap=true][data-line-numbers=true] .code-filename')?.value === 'Writing Notes.swift'
              && document.querySelector('.note-callout[data-kind=tip] .callout-label')?.value === '自定义标题'
              && document.querySelector('.note-body').textContent.includes('结束。'))
            """) as? Bool
        XCTAssertEqual(retained, true)
    }

    func testUntitledSourceKeepsTheFirstBodyHeadingAndEmptyParagraph() async throws {
        let (environment, _) = try fixture()
        let id = environment.notesWorkspace.create()
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: id)
        let preserved = try await editor.evaluateJavaScript("""
            (() => {
              const api = window.tipTapNotes;
              api.command({name: 'source'});
              let field = document.querySelector('#note-source textarea');
              field.value = '#\\n\\n# 正文标题\\n\\n<p></p>\\n\\n**保留正文**\\n';
              field.dispatchEvent(new Event('input', {bubbles: true}));
              if (!api.command({name: 'source'})) return false;
              api.command({name: 'source'});
              field = document.querySelector('#note-source textarea');
              field.value += '\\n续写内容\\n';
              field.dispatchEvent(new Event('input', {bubbles: true}));
              if (!api.command({name: 'source'})) return false;
              const body = document.querySelector('.note-body');
              return body.querySelector('h1[data-note-title]').textContent === ''
                && body.querySelector('h1:not([data-note-title])')?.textContent === '正文标题'
                && body.querySelector('h1:not([data-note-title]) + p')?.textContent === ''
                && body.querySelector('p strong')?.textContent === '保留正文'
                && body.lastElementChild.textContent === '续写内容';
            })()
            """) as? Bool
        XCTAssertEqual(preserved, true)
        try await editor.captureLatest()
        XCTAssertEqual(environment.notesWorkspace.note(id)?.title, "")
    }

    func testTableEdgeControlsAndCellAttributesSurviveSourceEditing() async throws {
        let (environment, _) = try fixture()
        let id = environment.notesWorkspace.create(title: "表格操作")
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: id)
        try await paste("| 事项 | 状态 |\n| --- | --- |\n| 周报 | 完成 |", in: editor)
        let result = try await editor.callAsyncJavaScript("""
            const api = window.tipTapNotes;
            const wrapper = document.querySelector('.tableWrapper');
            const bounds = wrapper.getBoundingClientRect();
            wrapper.dispatchEvent(new PointerEvent('pointermove', {bubbles: true, clientX: bounds.left + 10, clientY: bounds.top + 10}));
            await new Promise(requestAnimationFrame);
            const row = document.querySelector('.table-edge.row-edge'), column = document.querySelector('.table-edge.column-edge');
            const hasControls = !row.hidden && !column.hidden;
            row.click();
            column.click();
            document.querySelector('.table-tools [aria-label="单元格底色"]').click();
            document.querySelector('.color-swatches[data-palette=cell] [data-tone=blue]').click();
            document.querySelector('.table-tools [aria-label="切换首行表头"]').click();
            api.command({name: 'source'});
            const field = document.querySelector('#note-source textarea');
            field.value += '\\n表格说明\\n';
            field.dispatchEvent(new Event('input', {bubbles: true}));
            if (!api.command({name: 'source'})) return [];
            const table = document.querySelector('.note-body table');
            return [hasControls, table.rows.length === 3, table.rows[0].cells.length === 3,
              !table.querySelector('th'), !!table.querySelector('td[data-cell-bg=blue]'),
              document.querySelector('.note-body > p:last-child')?.textContent === '表格说明'];
            """, arguments: [:], in: nil, contentWorld: .page) as? [Bool]
        XCTAssertEqual(result, Array(repeating: true, count: 6))
    }

    func testDenseRichNoteScrollAndAppearanceUpdates() async throws {
        let (environment, _) = try fixture()
        let id = environment.notesWorkspace.create(title: "混合内容长笔记")
        let window = window(for: environment)
        defer { window.close() }
        let editor = try await loaded(environment, id: id)
        let baseline = try await editor.callAsyncJavaScript("""
            const intervals = [];
            let previous = await new Promise(requestAnimationFrame);
            for (let i = 0; i < 24; i++) {
              const current = await new Promise(requestAnimationFrame);
              intervals.push(current - previous);
              previous = current;
            }
            return intervals.sort((a, b) => a - b)[12];
            """, arguments: [:], in: nil, contentWorld: .page) as? Double
        let paper = String(repeating: "笔记正文用于验证长文档中编辑器的滚动、配色和排版。", count: 3)
        let image = NSImage(size: NSSize(width: 768, height: 432), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            NSBezierPath(rect: rect).fill()
            NSColor.white.withAlphaComponent(0.75).setFill()
            NSBezierPath(rect: NSRect(x: 48, y: 280, width: 390, height: 36)).fill()
            NSBezierPath(rect: NSRect(x: 48, y: 196, width: 490, height: 24)).fill()
            NSBezierPath(rect: NSRect(x: 48, y: 154, width: 450, height: 24)).fill()
            return true
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).base64EncodedString()
        let table = "| 样例 | 状态 |\n| --- | --- |\n| 描述 | 进行中 |"
        let diagram = "«««mermaid\nflowchart LR\n  A[记录] --> B[整理]\n«««\n\n$$\nx^2+y^2\n$$"
            .replacingOccurrences(of: "«", with: "\u{60}")
        let markdown = (1...10).map { section in
            (1...9).map { "第\(section)-\($0)段\(paper)" }.joined(separator: "\n\n") +
                "\n\n![图 \(section)](data:image/png;base64,\(png))\n\n" +
                (section.isMultiple(of: 2) ? table : "") + (section == 4 ? "\n\n\(diagram)" : "")
        }.joined(separator: "\n\n")
        try await paste(markdown, in: editor)
        try await wait("混合内容未完整渲染") {
            (try await editor.evaluateJavaScript("""
                Boolean(document.querySelectorAll('.note-image img').length === 10
                  && Array.from(document.querySelectorAll('.note-image img')).every(image => image.naturalWidth >= 768)
                  && document.querySelectorAll('.note-body table').length === 5
                  && document.querySelectorAll('.note-body > p').length === 90
                  && document.querySelector('.note-diagram svg')
                  && document.querySelector('.note-math-block .katex'))
                """) as? Bool) == true
        }
        let timing = try await editor.callAsyncJavaScript("""
            await document.fonts.ready;
            const page = document.getElementById('page');
            const api = window.tipTapNotes;
            page.scrollTop = 0;
            api.presentation({themed: true, size: 'comfortable', font: 'serif', width: 'wide'});
            api.appearance({dark: true});
            const dark = getComputedStyle(document.querySelector('.note-body')).fontSize === '16.5px'
              && document.documentElement.dataset.appearance === 'dark'
              && getComputedStyle(document.body).backgroundColor === 'rgba(0, 0, 0, 0)';
            api.appearance({dark: false});
            api.presentation({themed: false});
            const light = document.documentElement.dataset.appearance === 'light'
              && getComputedStyle(document.body).backgroundColor !== 'rgba(0, 0, 0, 0)';
            const frames = [], documentHeight = page.scrollHeight;
            let previous = await new Promise(requestAnimationFrame);
            for (let frame = 1; frame <= 48; frame++) {
              page.scrollTop = (documentHeight - page.clientHeight) * frame / 48;
              const current = await new Promise(requestAnimationFrame);
              frames.push(current - previous);
              previous = current;
            }
            return { frames, dark, light, reachedEnd: page.scrollTop > 0 && page.scrollTop + page.clientHeight >= documentHeight - 2 };
            """, arguments: [:], in: nil, contentWorld: .page) as? [String: Any]
        XCTAssertEqual(timing?["dark"] as? Bool, true)
        XCTAssertEqual(timing?["light"] as? Bool, true)
        XCTAssertEqual(timing?["reachedEnd"] as? Bool, true)
        let frames = try XCTUnwrap(timing?["frames"] as? [Double]).sorted()
        XCTAssertEqual(frames.count, 48)
        if let p95 = frames.dropFirst(45).first {
            print("TipTap dense scroll WebKit frame interval (ms), baseline=\(baseline ?? 0), p50=\(frames[24]), p95=\(p95)")
        }
    }
}
