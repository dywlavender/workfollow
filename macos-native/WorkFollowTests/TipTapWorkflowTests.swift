import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
final class TipTapWorkflowTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("workfollow-note-workflow-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func task(_ title: String, document: NativeDocument = .empty, folder: String? = nil) -> Task {
        let now = Date()
        var value = Task(id: UUID(), title: title, document: document, list: .inbox, priority: .none,
                         schedule: .init(), parentID: nil, childOrder: 0, createdAt: now, updatedAt: now)
        if let folder {
            value.kind = .note
            value.note = TaskNoteMetadata(folder: folder)
        }
        return value
    }

    func testLinkSearchAndBacklinksResolveExactBlocksAcrossFormats() async throws {
        let directory = try directory()
        let target = task("团队预算", folder: "财务")
        let href = NativeResourceLink.note(target.id).url.absoluteString
        let blockID = UUID()
        let wiki = TipTapNoteNode(type: "wikiLink", attrs: ["href": .string(href), "title": .string(target.title)])
        let root = TipTapNoteNode(type: "doc", content: [
            .init(type: "noteTitle", content: [.text("一季度周报")]),
            .init(type: "paragraph", attrs: ["id": .string(blockID.uuidString)], content: [wiki, wiki]),
        ])
        let source = task("一季度周报", document: root.nativeBody(), folder: "财务")
        let legacyBlock = DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: target.title, marks: [.link(href)])])
        let legacy = task("确认采购预算", document: NativeDocument(blocks: [legacyBlock]))
        let incidentalText = task("日志", document: NativeDocument(plainText: "编号 \(target.id)"))
        var trashed = task("已删除周报", document: root.nativeBody(), folder: "财务")
        trashed.deletedAt = Date()
        try NativePreviewRepository(directory: directory).save(NativeWorkspaceSnapshot(
            tasks: [target, source, legacy, incidentalText, trashed], notes: [], notesMergedIntoTasks: true))

        let environment = AppEnvironment(directory: directory)
        let links = TipTapNoteLinks(tasks: environment.taskWorkspace, notes: environment.notesWorkspace, directory: directory)
        XCTAssertEqual(links.search("财务 周报", from: target.id).map { $0["title"] }, [source.title])
        XCTAssertEqual(links.search("确预算", from: target.id).map { $0["title"] }, [legacy.title])
        XCTAssertTrue(links.search("已删除周报", from: target.id).isEmpty)

        let backlinks = try await links.backlinks(to: target.id)
        let noteURL = NativeResourceLink.noteSectionURL(noteID: source.id, headingID: blockID)
        let legacyURL = NativeResourceLink.task(legacy.id).url.appending(queryItems: [
            URLQueryItem(name: "block", value: legacyBlock.id.uuidString),
        ])
        XCTAssertEqual(backlinks.count, 2)
        XCTAssertEqual(Set(backlinks.compactMap { $0["href"] }), [noteURL.absoluteString, legacyURL.absoluteString])

        var edited = source
        edited.document = .empty
        let references = try TipTapBacklinkScan.references(to: target.id,
            databaseURL: directory.appendingPathComponent(SQLiteWorkspaceRepository.filename), live: [edited])
        XCTAssertEqual(references, [.init(sourceID: legacy.id, blockID: legacyBlock.id)])
    }

    func testFileAttachmentsPreserveBytesAndExportWithMIME() throws {
        let directory = try directory()
        let original = directory.appendingPathComponent("项目 简报.txt")
        let data = Data("会议议程".utf8)
        try data.write(to: original)
        let files = TipTapNoteAssets(directory: directory.appendingPathComponent("Attachments"))
        let copied = try files.saveFile(from: original)
        let dropped = try files.saveFile(data, name: "会议文档.txt")
        XCTAssertEqual(copied.name, "项目 简报.txt")
        XCTAssertEqual(copied.bytes, data.count)
        XCTAssertNotEqual(copied.storedName, dropped.storedName)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(files.attachmentURL(for: copied.storedName))), data)
        XCTAssertNil(files.exportURL(for: dropped.storedName))
        let asset = try XCTUnwrap(files.exportURL(for: dropped.storedName, includeFiles: true))
        XCTAssertEqual(asset.source, "workfollow-note-asset://file/" + dropped.storedName)
        XCTAssertEqual(asset.dataURL, "data:text/plain;base64," + data.base64EncodedString())
    }

    func testFileTransferBudgetUsesTotalDecodedBytes() {
        let payloads = [["data": "SEk="], ["data": "AA=="]]
        XCTAssertTrue(TipTapNoteAssets.fileTransferFits(payloads, limit: 3))
        XCTAssertFalse(TipTapNoteAssets.fileTransferFits(payloads, limit: 2))
    }

    func testBookmarkMetadataDecodesQuotedAndEscapedPageValues() throws {
        let metadata = TipTapBookmarkMetadata.fromHTML("""
            <head><title>原始标题</title>
            <meta content='产品 &amp; 设计' property='og:title'>
            <meta name="DESCRIPTION" content="一行&#x3001;两行 &lt;计划&gt;">
            </head><body><meta name="description" content="正文"/></body>
            """)
        XCTAssertEqual(metadata.title, "产品 & 设计")
        XCTAssertEqual(metadata.description, "一行、两行 <计划>")
        XCTAssertTrue(TipTapBookmarkMetadata.accepts(try XCTUnwrap(URL(string: "https://example.com/"))))
        XCTAssertFalse(TipTapBookmarkMetadata.accepts(try XCTUnwrap(URL(string: "http://example.com/"))))
    }

    func testWebKitLinksAndFileImportUseNativeBridge() async throws {
        let directory = try directory()
        let target = task("团队预算", folder: "财务")
        let source = task("每周检查", folder: "工作")
        try NativePreviewRepository(directory: directory).save(NativeWorkspaceSnapshot(
            tasks: [source, target], notes: [], notesMergedIntoTasks: true))
        let environment = AppEnvironment(directory: directory)
        environment.navigation.destination = .notes
        environment.notesWorkspace.reveal(source.id)
        let window = InspectorPanelTestSupport.ownerWindow(for: NSHostingView(rootView:
            NotesWorkspaceView(notes: environment.notesWorkspace, navigation: environment.navigation)
                .environmentObject(environment)), width: 1180, height: 760)
        defer { window.close() }

        let editor = environment.tipTapNoteEditor
        try await wait("笔记编辑器未打开") { editor.presentedNoteID == source.id }
        try await evaluate("""
            const body = document.querySelector('.note-body');
            const paragraph = body.querySelector('p');
            const range = document.createRange();
            range.setStart(paragraph, 0);
            range.collapse(true);
            body.focus();
            const selection = getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            document.execCommand('insertText', false, '[[团队预算');
            """, editor: editor)
        try await wait("双链搜索未返回目标笔记") {
            try await boolean("document.querySelector('.wiki-option .wiki-title')?.textContent === '团队预算'", editor: editor)
        }
        try await evaluate("document.querySelector('.wiki-option').click();", editor: editor)
        try await wait("双链没有插入正文") {
            try await boolean("document.querySelector('a[data-wiki-link]')?.textContent === '团队预算'", editor: editor)
        }
        try await editor.captureLatest()
        let previousIssue = editor.onIssue
        var transferIssue: String?
        editor.onIssue = { transferIssue = $0 }
        defer { editor.onIssue = previousIssue }
        let reads = try await editor.callAsyncJavaScript("""
            const size = Object.getOwnPropertyDescriptor(Blob.prototype, 'size');
            const read = FileReader.prototype.readAsDataURL;
            let reads = 0;
            Object.defineProperty(Blob.prototype, 'size', {
                ...size, get() { return this instanceof File ? 33 * 1024 * 1024 : size.get.call(this); }
            });
            FileReader.prototype.readAsDataURL = function(file) { reads++; return read.call(this, file); };
            try {
                const data = new DataTransfer();
                data.items.add(new File(['a'], '议程甲.txt', {type: 'text/plain'}));
                data.items.add(new File(['b'], '议程乙.txt', {type: 'text/plain'}));
                document.querySelector('.note-body').dispatchEvent(new ClipboardEvent('paste',
                    {bubbles: true, cancelable: true, clipboardData: data}));
                return reads;
            } finally {
                Object.defineProperty(Blob.prototype, 'size', size);
                FileReader.prototype.readAsDataURL = read;
            }
            """, arguments: [:], in: nil, contentWorld: .page) as? Int
        XCTAssertEqual(reads, 0)
        try await wait("超限附件未显示新的上限和原生导入提示") {
            transferIssue?.contains("64 MB") == true && transferIssue?.contains("输入「/」并选择「文件」") == true
        }

        try await evaluate("""
            const data = new DataTransfer();
            data.items.add(new File(['本地附件'], '议程.txt', {type: 'text/plain'}));
            document.querySelector('.note-body').dispatchEvent(new ClipboardEvent('paste',
                {bubbles: true, cancelable: true, clipboardData: data}));
            """, editor: editor)
        try await wait("文件卡片没有插入正文") {
            try await boolean("document.querySelector('[data-file-card] .asset-name')?.textContent === '议程.txt'", editor: editor)
        }
        let storedName = try await editor.callAsyncJavaScript("return document.querySelector('[data-file-card]').dataset.storedName;",
            arguments: [:], in: nil, contentWorld: .page) as? String
        let url = directory.appendingPathComponent("Attachments").appendingPathComponent(try XCTUnwrap(storedName))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "本地附件")
        try await evaluate("""
            const exportMarkdown = window.tipTapNotes.exportMarkdown;
            window.tipTapNotes.exportMarkdown = payload => {
                window.noteTestMarkdownAssets = Object.keys(payload.images);
                return exportMarkdown(payload);
            };
            """, editor: editor)
        let markdown = try await editor.markdown(for: source.id)
        XCTAssertTrue(markdown.contains("议程.txt"))
        let encodedAssets = try await editor.callAsyncJavaScript("return window.noteTestMarkdownAssets;",
            arguments: [:], in: nil, contentWorld: .page) as? [String]
        XCTAssertEqual(encodedAssets, [])
        let blockID = try await editor.callAsyncJavaScript("return document.querySelector('[data-wiki-link]').parentElement.dataset.noteId;",
            arguments: [:], in: nil, contentWorld: .page) as? String
        let originalBlockID = try XCTUnwrap(blockID)

        environment.notesWorkspace.reveal(target.id)
        try await wait("反向链接未在目标笔记中显示") {
            try await boolean("document.querySelector('.backlink-row')?.textContent === '每周检查'", editor: editor)
        }
        try await evaluate("""
            const reveal = window.tipTapNotes.reveal;
            window.tipTapNotes.reveal = payload => {
                const found = reveal(payload);
                window.noteTestReveal = { blockID: payload.blockID, found };
                return found;
            };
            """, editor: editor)
        try await evaluate("document.querySelector('.backlink-row').click();", editor: editor)
        try await wait("点击反向链接后未切回引用笔记") { editor.presentedNoteID == source.id }
        try await wait("反向链接定位未抵达编辑器") {
            try await boolean("!!window.noteTestReveal", editor: editor)
        }
        let reveal = try await editor.callAsyncJavaScript("return window.noteTestReveal;",
            arguments: [:], in: nil, contentWorld: .page) as? [String: Any]
        XCTAssertEqual((reveal?["blockID"] as? String)?.lowercased(), originalBlockID.lowercased())
        XCTAssertEqual(reveal?["found"] as? Bool, true)
        try await wait("反向链接定位未高亮引用段落") {
            try await boolean("!!document.querySelector('.note-block-revealed [data-wiki-link]')", editor: editor)
        }
    }

    private func evaluate(_ script: String, editor: TipTapNoteWebView) async throws {
        _ = try await editor.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
    }

    private func boolean(_ script: String, editor: TipTapNoteWebView) async throws -> Bool {
        try await editor.callAsyncJavaScript("return " + script, arguments: [:], in: nil, contentWorld: .page) as? Bool == true
    }

    private func wait(_ message: String, until condition: () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await condition() { return }
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        throw NSError(domain: "TipTapWorkflowTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
