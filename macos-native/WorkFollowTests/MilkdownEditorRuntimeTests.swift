import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class MilkdownEditorRuntimeTests: XCTestCase {
    @MainActor final class Model: ObservableObject {
        @Published var id = UUID()
        @Published var document = NativeDocument(plainText: "原始中文🙂内容")
        let handle = DocumentEditorHandle()
        var profile = DocumentProfile()
    }
    struct Host: View {
        @ObservedObject var model: Model
        var growing = false
        var readOnly = false
        var body: some View {
            DocumentEditor(documentID: model.id, document: model.document,
                onDocumentChange: { model.document = $0 }, onEscape: { .keepInspector }, onEditingChanged: { _ in },
                profile: model.profile, contentSized: growing, handle: model.handle, readOnly: readOnly)
                .frame(width: 700, height: growing ? nil : 460)
        }
    }
    private func wait(_ message: String, _ condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await _Concurrency.Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "MilkdownRuntimeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    private func fixture(readOnly: Bool = false, document: NativeDocument? = nil, profile: DocumentProfile = .init()) async throws -> (Model, MilkdownWebView, NSWindow) {
        let model = Model()
        if let document { model.document = document }
        model.profile = profile
        let host = NSHostingView(rootView: Host(model: model, readOnly: readOnly))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 720, height: 480)
        addTeardownBlock { @MainActor in window.contentView = nil; window.close() }
        try await wait("编辑器未加载：\(model.handle.webView?.loadError ?? "等待 WebKit")") { model.handle.webView?.isDocumentReady == true }
        return (model, try XCTUnwrap(model.handle.webView), window)
    }

    func testMultilineSelectionPaintsVisibleHighlight() async throws {
        let document = NativeDocument(blocks: [
            .init(kind: .paragraph, runs: [.init(text: "第一行正文")]),
            .init(kind: .bullet, runs: [.init(text: "第二行列表")]),
            .init(kind: .paragraph, runs: [.init(text: "第三行正文")]),
        ])
        let (_, view, window) = try await fixture(document: document)
        window.makeFirstResponder(view)
        try MilkdownTestSupport.command(view, "focus")
        let sample = try XCTUnwrap(MilkdownTestSupport.script(view, """
            (() => {
              const row = document.querySelector('.wf-bullet')?.getBoundingClientRect();
              if (!row) return null;
              return { x: row.left + row.width * .75, y: row.top + row.height / 2 };
            })()
            """) as? [String: CGFloat])
        let x = try XCTUnwrap(sample["x"]), y = try XCTUnwrap(sample["y"])
        func colorInMiddleRow() async throws -> NSColor {
            let image: NSImage = try await withCheckedThrowingContinuation { continuation in
                view.webView.takeSnapshot(with: nil) { image, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(with: Result { try XCTUnwrap(image) }) }
                }
            }
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
            let bounds = view.webView.bounds
            return try XCTUnwrap(bitmap.colorAt(x: Int(x * CGFloat(bitmap.pixelsWide) / bounds.width),
                y: Int(y * CGFloat(bitmap.pixelsHigh) / bounds.height))?.usingColorSpace(.sRGB))
        }
        let unselected = try await colorInMiddleRow()
        let selection = NSRange(location: 2, length: 13)
        try MilkdownTestSupport.select(view, selection)
        XCTAssertEqual(try MilkdownTestSupport.range(view), selection)
        let selected = try await colorInMiddleRow()
        XCTAssertGreaterThan(
            abs(selected.redComponent - unselected.redComponent) +
            abs(selected.greenComponent - unselected.greenComponent) +
            abs(selected.blueComponent - unselected.blueComponent) +
            abs(selected.alphaComponent - unselected.alphaComponent),
            0.08, "跨行选中后，中间列表行应在 WebKit 快照中出现底色"
        )
        try MilkdownTestSupport.select(view, NSRange(location: 2, length: 0))
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.getElementById('wf-selection-layer').hidden") as? Bool, true)
    }

    /// 标题回车接力：光标落在正文第一行末尾；第一行空着时就是行首。
    func testFocusFirstLineLandsAtFirstLineEnd() async throws {
        let (model, view, _) = try await fixture(document: NativeDocument(plainText: "第一行正文\n第二行正文"))
        model.handle.focusFirstLine()
        try await wait("光标没有落到第一行末尾") {
            guard let range = try? MilkdownTestSupport.range(view) else { return false }
            return range == NSRange(location: 5, length: 0)
        }
        XCTAssertTrue(MilkdownTestSupport.isFocused(view))
    }

    /// 标题右方向键接力：光标落在正文第一行行首。
    func testFocusFirstLineStartLandsAtDocumentStart() async throws {
        let (model, view, _) = try await fixture(document: NativeDocument(plainText: "第一行正文\n第二行正文"))
        model.handle.focusFirstLineStart()
        try await wait("光标没有落到第一行行首") {
            guard let range = try? MilkdownTestSupport.range(view) else { return false }
            return range == NSRange(location: 0, length: 0)
        }
        XCTAssertTrue(MilkdownTestSupport.isFocused(view))
    }

    /// 正文第一行行首按左方向键：上报 leftEdgePressed，宿主把焦点交还标题栏；
    /// 光标不在行首时（第二行行首）不能误报。
    func testLeftEdgeAtDocumentStartRequestsTitleFocus() async throws {
        let (model, view, _) = try await fixture(document: NativeDocument(plainText: "第一行正文\n第二行正文"))
        var leftEdgeRequests = 0
        model.handle.onLeftEdge = { leftEdgeRequests += 1 }
        try MilkdownTestSupport.command(view, "focusFirstLineStart")
        try await wait("光标没有落到第一行行首") { (try? MilkdownTestSupport.range(view))?.location == 0 }
        try MilkdownTestSupport.script(view, """
            document.querySelector('.ProseMirror').dispatchEvent(
              new KeyboardEvent('keydown', { key: 'ArrowLeft', bubbles: true, cancelable: true }))
            """)
        try await wait("leftEdgePressed 没有上报") { leftEdgeRequests == 1 }
        // 光标不在第一行行首时（第二行中间）按左方向键：不上报。合成事件不会驱动
        // 浏览器原生光标移动，所以这里只断言「没有重复上报」，移动语义由真机覆盖。
        try MilkdownTestSupport.select(view, NSRange(location: 8, length: 0))
        try MilkdownTestSupport.script(view, """
            document.querySelector('.ProseMirror').dispatchEvent(
              new KeyboardEvent('keydown', { key: 'ArrowLeft', bubbles: true, cancelable: true }))
            """)
        try await _Concurrency.Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(leftEdgeRequests, 1, "不在行首时不应上报")
        XCTAssertEqual((try? MilkdownTestSupport.range(view))?.location, 8, "光标不应移动")
    }

    /// 选中样式条常驻时按 Esc：只收起样式条，不向宿主上报 escapePressed。
    func testEscapeDismissesSelectionToolbar() async throws {
        var profile = DocumentProfile()
        profile.selectionToolbarEnabled = true
        let (_, view, _) = try await fixture(document: NativeDocument(plainText: "第一行正文\n第二行正文"), profile: profile)
        try MilkdownTestSupport.select(view, NSRange(location: 0, length: 3))
        try await wait("选区浮条没有出现") {
            guard let value = try? MilkdownTestSupport.script(view, "document.getElementById('wf-selection').hidden"),
                  let hidden = value as? Bool else { return false }
            return !hidden
        }
        try MilkdownTestSupport.script(view, """
            document.querySelector('.ProseMirror').dispatchEvent(
              new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }))
            """)
        try await wait("Esc 没有收起样式条") {
            guard let value = try? MilkdownTestSupport.script(view, "document.getElementById('wf-selection').hidden"),
                  let hidden = value as? Bool else { return false }
            return hidden
        }
        try MilkdownTestSupport.call(view, "configure", ["viewport": ["top": 0, "bottom": 460]])
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.getElementById('wf-selection').hidden") as? Bool, true)
    }

    /// 第一行选字时上方放不下浮条，应翻到选区下方，不压住第一行文字。
    func testSelectionToolbarClearsFirstLine() async throws {
        var profile = DocumentProfile()
        profile.selectionToolbarEnabled = true
        let (_, view, _) = try await fixture(document: NativeDocument(plainText: "第一行正文\n第二行正文"), profile: profile)
        try MilkdownTestSupport.command(view, "focus")
        try MilkdownTestSupport.select(view, NSRange(location: 0, length: 3))
        try await wait("选区浮条没有出现") {
            guard let value = try? MilkdownTestSupport.script(view, "document.getElementById('wf-selection').hidden"),
                  let hidden = value as? Bool else { return false }
            return !hidden
        }
        let geometry = try XCTUnwrap(MilkdownTestSupport.script(view, """
            (() => { const bar = document.getElementById('wf-selection').getBoundingClientRect();
              const text = window.getSelection().getRangeAt(0).getBoundingClientRect();
              return {barTop: bar.top, barBottom: bar.bottom, textTop: text.top, textBottom: text.bottom}; })()
            """) as? [String: CGFloat])
        let barTop = try XCTUnwrap(geometry["barTop"]), barBottom = try XCTUnwrap(geometry["barBottom"])
        let textTop = try XCTUnwrap(geometry["textTop"]), textBottom = try XCTUnwrap(geometry["textBottom"])
        XCTAssertTrue(barTop >= textBottom || barBottom <= textTop,
            "选区浮条不应覆盖第一行文字（浮条 \(barTop)-\(barBottom)，文字 \(textTop)-\(textBottom)）")
    }

    func testSelectionToolbarStaysClearWhenSelectionFillsTheViewport() async throws {
        var profile = DocumentProfile()
        profile.selectionToolbarEnabled = true
        let text = "第一行正文\n第二行正文\n第三行正文"
        let (_, view, _) = try await fixture(document: NativeDocument(plainText: text), profile: profile)
        try MilkdownTestSupport.command(view, "focus")
        try MilkdownTestSupport.select(view, NSRange(location: 0, length: text.utf16.count))
        let geometry = try XCTUnwrap(MilkdownTestSupport.script(view, """
            (() => { const r = window.getSelection().getRangeAt(0).getBoundingClientRect();
              return {top: r.top, bottom: r.bottom}; })()
            """) as? [String: CGFloat])
        try MilkdownTestSupport.call(view, "configure", ["viewport": geometry])
        let hidden = "document.getElementById('wf-selection').hidden"
        XCTAssertEqual(try MilkdownTestSupport.script(view, hidden) as? Bool, true)
        try MilkdownTestSupport.call(view, "configure", ["viewport": ["top": 0, "bottom": 460]])
        XCTAssertEqual(try MilkdownTestSupport.script(view, hidden) as? Bool, false)
    }

    func testProductionBodyLoadsEditsAndUsesItsOwnUndoHistory() async throws {
        let (model, view, _) = try await fixture()
        let original = model.document
        _ = try await view.call("command", ["name": "select", "payload": ["from": 1, "to": 3]])
        _ = try await view.call("command", ["name": "format", "payload": ["id": "bold"]])
        await view.flush()
        XCTAssertTrue(model.document.blocks[0].runs.contains { $0.marks.contains(.bold) })
        _ = try await view.call("command", ["name": "undo"]); await view.flush()
        XCTAssertEqual(model.document, original)
        _ = try await view.call("command", ["name": "redo"]); await view.flush()
        XCTAssertTrue(model.document.blocks[0].runs.contains { $0.marks.contains(.bold) })
        XCTAssertEqual(model.document.blocks[0].id, original.blocks[0].id)
    }

    func testSavedHeadingKeepsIdentityAndStylesWhenChangingLevelOrInsertingParagraph() async throws {
        let persisted = NativeDocument(blocks: [
            .init(kind: .heading(2), runs: [.init(text: "项目进展", marks: [.bold, .textColor("#aa3311")])],
                  indentLevel: 1, align: .center),
            .init(kind: .paragraph, runs: [.init(text: "原有后文")]),
        ])
        let original = try JSONDecoder().decode(NativeDocument.self, from: JSONEncoder().encode(persisted))
        let heading = try XCTUnwrap(original.blocks.first)
        let (model, view, _) = try await fixture(document: original)
        let headingTag = "document.querySelector('.wf-heading > .wf-block-content')?.tagName"
        XCTAssertEqual(try MilkdownTestSupport.script(view, headingTag) as? String, "H2")

        try MilkdownTestSupport.select(view, NSRange(location: 2, length: 0))
        try MilkdownTestSupport.command(view, "format", ["id": "heading3"])
        await view.flush()
        var thirdLevel = heading
        thirdLevel.kind = .heading(3)
        XCTAssertEqual(model.document.blocks, [thirdLevel, original.blocks[1]])
        XCTAssertEqual(try MilkdownTestSupport.range(view), NSRange(location: 2, length: 0))
        XCTAssertEqual(try MilkdownTestSupport.script(view, headingTag) as? String, "H3")
        try MilkdownTestSupport.command(view, "undo")
        await view.flush()
        XCTAssertEqual(model.document, original)

        try MilkdownTestSupport.select(view, NSRange(location: 0, length: 0))
        try dispatchNewline(view)
        await view.flush()
        XCTAssertEqual(model.document.blocks.count, 3)
        XCTAssertEqual(model.document.blocks.first?.kind, .paragraph)
        XCTAssertEqual(model.document.blocks.first?.plainText, "")
        XCTAssertEqual(Array(model.document.blocks.dropFirst()), original.blocks)
        try MilkdownTestSupport.command(view, "undo")
        await view.flush()
        XCTAssertEqual(model.document, original)
        XCTAssertEqual(try MilkdownTestSupport.script(view, headingTag) as? String, "H2")
    }

    func testFormatBrushOnlyChangesSelectedTextAndUndoesWholeParagraphInOneStep() async throws {
        let sourceMarks: Set<DocumentMark> = [.bold, .textColor("#aa3311")]
        let source = DocumentBlock(kind: .heading(2), runs: [.init(text: "标题颜色", marks: sourceMarks)],
                                   indentLevel: 1, align: .center)
        let reminder = ChecklistItemMeta(reminderAt: Date(timeIntervalSinceReferenceDate: 9000), allDay: true)
        let target = DocumentBlock(kind: .checklist(true), runs: [.init(text: "保留前后", marks: [.italic])],
                                   align: .right, checklist: reminder)
        let original = NativeDocument(blocks: [source, target])
        let (_, view, _) = try await fixture(document: original)
        try MilkdownTestSupport.command(view, "focus")

        for range in [NSRange(location: 6, length: 2), NSRange(location: 5, length: 4)] {
            try MilkdownTestSupport.select(view, NSRange(location: 0, length: 4))
            try MilkdownTestSupport.command(view, "captureStyle")
            try MilkdownTestSupport.select(view, range)
            try MilkdownTestSupport.command(view, "applyStyle")
            await view.flush()
            let painted = try XCTUnwrap(view.document.blocks.last)
            XCTAssertEqual(painted.id, target.id)
            XCTAssertEqual(painted.checklist, reminder)
            if range.length == 2 {
                XCTAssertEqual(painted.kind, .checklist(true))
                XCTAssertEqual(painted.align, .right)
                XCTAssertEqual(painted.runs.map(\.text), ["保", "留前", "后"])
                XCTAssertEqual(painted.runs.map(\.marks), [[.italic], sourceMarks, [.italic]])
            } else {
                XCTAssertEqual(painted.kind, .heading(2))
                XCTAssertEqual(painted.align, .center)
                XCTAssertEqual(painted.indentLevel, 1)
                XCTAssertEqual(painted.runs.map(\.marks), [sourceMarks])
            }
            try MilkdownTestSupport.command(view, "undo")
            await view.flush()
            XCTAssertEqual(view.document, original)
        }
    }

    func testClearFormatKeepsPartialListSelectionAndRestoresWholeListWithOneUndo() async throws {
        let marks: Set<DocumentMark> = [.underline, .link("https://example.com")]
        let original = NativeDocument(blocks: [
            .init(kind: .ordered, runs: [.init(text: "有序列表", marks: marks)], listStart: 7, align: .right),
            .init(kind: .paragraph, runs: [.init(text: "原有后文")]),
        ])
        let (_, view, _) = try await fixture(document: original)
        try MilkdownTestSupport.command(view, "focus")

        try MilkdownTestSupport.select(view, NSRange(location: 1, length: 2))
        try MilkdownTestSupport.command(view, "clear")
        await view.flush()
        let partial = try XCTUnwrap(view.document.blocks.first)
        XCTAssertEqual(partial.kind, .ordered)
        XCTAssertEqual(partial.listStart, 7)
        XCTAssertEqual(partial.align, .right)
        XCTAssertEqual(partial.runs.map(\.marks), [marks, [], marks])
        try MilkdownTestSupport.command(view, "undo")
        await view.flush()
        XCTAssertEqual(view.document, original)

        try MilkdownTestSupport.select(view, NSRange(location: 0, length: 4))
        try MilkdownTestSupport.command(view, "clear")
        await view.flush()
        XCTAssertEqual(view.document.blocks.first?.kind, .paragraph)
        XCTAssertNil(view.document.blocks.first?.align)
        XCTAssertEqual(view.document.blocks.first?.runs.map(\.marks), [[]])
        XCTAssertEqual(view.document.blocks.last, original.blocks.last)
        try MilkdownTestSupport.command(view, "undo")
        await view.flush()
        XCTAssertEqual(view.document, original)
    }

    func testIndentAndOutdentKeepRealListStructureAndStoredNumbering() async throws {
        let first = DocumentBlock(kind: .ordered, runs: [.init(text: "第一项")], listStart: 7)
        let second = DocumentBlock(kind: .ordered, runs: [.init(text: "第二项")])
        let last = DocumentBlock(kind: .paragraph, runs: [.init(text: "保持后文")])
        let original = NativeDocument(blocks: [first, second, last])
        let (_, view, _) = try await fixture(document: original)
        try MilkdownTestSupport.select(view, NSRange(location: 5, length: 0))

        try MilkdownTestSupport.command(view, "indent", ["delta": 1])
        await view.flush()
        XCTAssertEqual(view.document.blocks.map(\.id), [first.id, second.id, last.id])
        XCTAssertEqual(view.document.blocks.map(\.indentLevel), [0, 1, 0])
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelectorAll('.ProseMirror > ol > li > ol > li').length") as? Int, 1)
        XCTAssertEqual(try MilkdownTestSupport.script(view, "Array.from(document.querySelectorAll('.wf-ordered .wf-marker'), n => n.textContent)") as? [String], ["7.", "1."])

        try MilkdownTestSupport.command(view, "indent", ["delta": -1])
        await view.flush()
        XCTAssertEqual(view.document, original)
        XCTAssertEqual(try MilkdownTestSupport.script(view, "Array.from(document.querySelectorAll('.wf-ordered .wf-marker'), n => n.textContent)") as? [String], ["7.", "8."])
        try MilkdownTestSupport.command(view, "undo")
        await view.flush()
        XCTAssertEqual(view.document.blocks.map(\.indentLevel), [0, 1, 0])
    }

    func testChangedBoldShortcutUsesTheNewKeyInTheEditor() async throws {
        let store = AppShortcutStore.shared
        let original = store.chord(for: .bold)
        try store.set(AppShortcutChord("b", [.command, .shift]), for: .bold)
        defer { try? store.set(original, for: .bold) }
        let (model, view, _) = try await fixture()
        try MilkdownTestSupport.select(view, NSRange(location: 0, length: 2))
        let before = model.document

        try MilkdownTestSupport.script(view, """
            document.querySelector('.ProseMirror').dispatchEvent(
              new KeyboardEvent('keydown', { key: 'b', metaKey: true, bubbles: true, cancelable: true }))
            """)
        await view.flush()
        XCTAssertEqual(model.document, before, "改键后旧组合键不再加粗")

        try MilkdownTestSupport.script(view, """
            document.querySelector('.ProseMirror').dispatchEvent(
              new KeyboardEvent('keydown', { key: 'B', metaKey: true, shiftKey: true, bubbles: true, cancelable: true }))
            """)
        await view.flush()
        XCTAssertTrue(model.document.blocks[0].runs.contains { $0.marks.contains(.bold) })
    }
    func testReadOnlyBodyRejectsEditing() async throws {
        let (model, view, _) = try await fixture(readOnly: true)
        let original = model.document
        let result = try await view.call("command", ["name": "insertText", "payload": ["text": "不应写入"]])
        XCTAssertEqual(result as? Bool, false); await view.flush(); XCTAssertEqual(model.document, original)
    }
    func testAISelectionReplacementIsAcknowledgedAndStaleSelectionIsRejected() async throws {
        let (model, view, _) = try await fixture()
        _ = try await view.call("command", ["name": "select", "payload": ["from": 1, "to": 3]])
        let object = try await view.call("getSelection")
        let packet = try XCTUnwrap(object as? [String: Any], "Selection returned \(String(describing: object))")
        let selection = try JSONDecoder().decode(MilkdownSelection.self, from: JSONSerialization.data(withJSONObject: packet))
        let target = try XCTUnwrap(AISelectionTarget(editor: view, selection: selection))
        let applied = await target.applyAsync("修改", inserting: false)
        XCTAssertTrue(applied); await view.flush(); XCTAssertTrue(model.document.plainText.hasPrefix("修改"))
        let repeated = await target.applyAsync("不能重复", inserting: false)
        XCTAssertFalse(repeated)
    }

    func testMultilineAIAdoptionCreatesNativeBlocksAndUndoRestoresOriginal() async throws {
        let (model, view, _) = try await fixture()
        let original = model.document
        _ = try await view.call("command", ["name": "selectPlain", "payload": ["from": 0, "to": original.plainText.utf16.count]])
        let selection = try MilkdownTestSupport.selection(view)
        let target = try XCTUnwrap(AISelectionTarget(editor: view, selection: selection))
        let applied = await target.applyAsync("第一段\n第二段\n", inserting: false)
        XCTAssertTrue(applied)
        await view.flush()
        XCTAssertEqual(model.document.plainText, "第一段\n第二段\n")
        XCTAssertEqual(model.document.blocks.count, 3)
        _ = try await view.call("command", ["name": "undo"]); await view.flush()
        XCTAssertEqual(model.document, original)
    }

    func testEveryToolbarBlockCommandProducesSupportedNativeKinds() async throws {
        let (model, view, _) = try await fixture()
        for command in DocumentFormatCommand.commands where command.block != nil {
            _ = try await view.call("command", ["name": "format", "payload": ["id": "paragraph"]])
            _ = try await view.call("command", ["name": "format", "payload": ["id": String(command.id.dropFirst(7))]])
            await view.flush()
            XCTAssertEqual(model.document.blocks[0].kind, command.block, command.id)
            XCTAssertEqual(model.document.blocks[0].bodySize, command.bodySize, command.id)
        }
    }

    func testInlineTableAndFormulaEditsReachNativeDocumentAndUndo() async throws {
        let table = NativeTable(rows: [["甲", "乙"], ["1", "2"]]), formula = NativeFormula(latex: "x^2")
        let document = NativeDocument(blocks: [.init(kind: .paragraph, runs: [
            .init(text: "\u{fffc}", table: table), .init(text: "\u{fffc}", formula: formula)
        ])])
        let (model, view, _) = try await fixture(document: document)
        try MilkdownTestSupport.script(view, "(() => { const field=document.querySelector('textarea'); field.value='修改单元格'; field.dispatchEvent(new Event('input',{bubbles:true})); })()")
        await view.flush()
        XCTAssertEqual(model.document.blocks[0].runs[0].table?.rows[0][0], "修改单元格")
        try MilkdownTestSupport.script(view, "document.querySelector('.wf-embed-controls button').click()")
        await view.flush()
        XCTAssertEqual(model.document.blocks[0].runs[0].table?.rows.count, 3)
        XCTAssertEqual(model.document.blocks[0].runs[0].table?.rows[0][0], "修改单元格")
        _ = try await view.call("command", ["name": "undo"]); await view.flush()
        try MilkdownTestSupport.script(view, "(() => { const field=document.querySelector('input'); field.value='\\\\frac{a}{b}'; field.dispatchEvent(new Event('input',{bubbles:true})); })()")
        await view.flush()
        XCTAssertEqual(model.document.blocks[0].runs[1].formula?.latex, "\\frac{a}{b}")
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelectorAll('.katex').length") as? Int, 1)
        _ = try await view.call("command", ["name": "undo"]); await view.flush()
        XCTAssertEqual(model.document.blocks[0].runs[1].formula?.latex, "x^2")
        _ = try await view.call("command", ["name": "undo"]); await view.flush()
        XCTAssertEqual(model.document, document)
    }

    func testChecklistToggleRetainsReminderAndUsesNativeMetadata() async throws {
        let reminder = Date(timeIntervalSinceReferenceDate: 9000)
        let document = NativeDocument(blocks: [.init(kind: .checklist(false), runs: [.init(text: "检查项")],
            checklist: .init(reminderAt: reminder))])
        let (model, view, _) = try await fixture(document: document)
        let offset = try XCTUnwrap(MilkdownTestSupport.script(view, """
            (() => { const content = document.querySelector('.wf-checklist > .wf-block-content');
              const checkbox = document.querySelector('[role=checkbox]').getBoundingClientRect();
              const lineHeight = parseFloat(getComputedStyle(content).lineHeight);
              return checkbox.top + checkbox.height / 2 - content.getBoundingClientRect().top - lineHeight / 2;
            })()
            """) as? Double)
        XCTAssertEqual(offset, 0, accuracy: 0.5, "复选框应居中对齐首行文字")
        try MilkdownTestSupport.script(view, "document.querySelector('.wf-marker').click()")
        await view.flush()
        XCTAssertEqual(model.document.blocks[0].kind, .checklist(true))
        XCTAssertEqual(model.document.blocks[0].checklist?.reminderAt, reminder)
        XCTAssertNotNil(model.document.blocks[0].checklist?.completedAt)
        XCTAssertEqual(model.document.blocks[0].id, document.blocks[0].id)
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelector('[role=checkbox]').getAttribute('aria-checked')") as? String, "true")
    }

    func testHostOwnedDocumentTransactionUndoAndRedoUseTheirBusinessCallbacks() async throws {
        let (model, view, _) = try await fixture()
        let original = model.document, replacement = NativeDocument(plainText: "关联任务插入后的正文")
        var commits = 0, inverses = 0
        XCTAssertTrue(model.handle.replaceDocument(replacement, commit: { model.document = $0; commits += 1 },
            inverseCommit: { model.document = $0; inverses += 1 }))
        try await wait("宿主事务未提交") { commits == 1 }
        _ = try await view.call("command", ["name": "undo"]); await view.flush()
        XCTAssertEqual(inverses, 1); XCTAssertEqual(model.document, original)
        _ = try await view.call("command", ["name": "redo"]); await view.flush()
        XCTAssertEqual(commits, 2); XCTAssertEqual(model.document, replacement)
    }

    func testNativePrivateAndRichClipboardPastePreserveBlocksAndStyles() async throws {
        let (model, view, _) = try await fixture()
        let fragment = NativeDocument(blocks: [.init(kind: .heading(2), runs: [.init(text: "粘贴标题", marks: [.bold])]),
            .init(kind: .checklist(false), runs: [.init(text: "检查项")])])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        _ = DocumentClipboardCodec.write(.init(document: fragment, startsAtParagraphBoundary: true, endsAtParagraphBoundary: true), to: board)
        try MilkdownTestSupport.select(view, NSRange(location: 0, length: model.document.plainText.utf16.count))
        view.paste(from: board)
        try await wait("内部剪贴板未写入") { model.document.plainText.contains("粘贴标题") }
        XCTAssertTrue(model.document.blocks.contains { $0.kind == .heading(2) && $0.runs.contains { $0.marks.contains(.bold) } })
        board.clearContents(); board.setString("<p><b>外部粗体</b></p><p>另一段</p>", forType: .html)
        try MilkdownTestSupport.command(view, "focusEnd"); view.paste(from: board)
        try await wait("HTML 剪贴板未写入") { model.document.plainText.contains("外部粗体") }
        XCTAssertTrue(model.document.blocks.flatMap(\.runs).contains { $0.text.contains("外部粗体") && $0.marks.contains(.bold) })
    }

    func testImageLoadsFromNativeAssetAndResizesWithoutSendingItsPayloadBack() async throws {
        let image = NSImage(size: NSSize(width: 32, height: 16))
        image.lockFocus(); NSColor.systemBlue.setFill(); NSRect(x: 0, y: 0, width: 32, height: 16).fill(); image.unlockFocus()
        let tiff = try XCTUnwrap(image.tiffRepresentation), bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let file = NativeAttachment(id: UUID(), name: "虚构图片.png", storedName: "data:image/png;base64," + png.base64EncodedString())
        let document = NativeDocument(blocks: [.init(kind: .paragraph, runs: [.init(text: "\u{fffc}", attachment: file)])])
        let (model, view, _) = try await fixture(document: document)
        try MilkdownTestSupport.wait("图片资源没有加载") { (try? MilkdownTestSupport.script(view, "document.querySelector('.wf-embed img').naturalWidth")) as? Int == bitmap.pixelsWide }
        let wire = try await view.call("getDoc")
        let data = try JSONSerialization.data(withJSONObject: wire)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("base64"))
        _ = try await view.call("command", ["name": "updateEmbed", "payload": ["id": file.id.uuidString, "value": ["width": 160, "height": 80]]])
        await view.flush()
        let resized = try XCTUnwrap(model.document.blocks[0].runs[0].attachment)
        XCTAssertEqual(resized.storedName, file.storedName)
        XCTAssertEqual(resized.displayWidth, 160); XCTAssertEqual(resized.displayHeight, 80)
        _ = try await view.call("command", ["name": "undo"]); await view.flush()
        XCTAssertEqual(model.document, document)
    }

    func testNativeKeyboardInputTriggersMarkdownBlocksAndInlineMarks() async throws {
        for (source, kind, text, mark) in [
            ("# 标题", DocumentBlockKind.heading(1), "标题", Optional<DocumentMark>.none),
            ("- [x] 检查", .checklist(true), "检查", nil),
            ("```代码", .code, "代码", nil),
            ("**粗**", .paragraph, "粗", .bold),
            ("~下划~", .paragraph, "下划", .underline),
            ("::高亮::", .paragraph, "高亮", .highlight)
        ] {
            let (model, view, window) = try await fixture(document: .empty)
            let client = try MilkdownTestSupport.inputClient(view)
            for character in source {
                client.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
                InspectorPanelTestSupport.settle(window, duration: 0.025)
            }
            await view.flush()
            XCTAssertEqual(model.document.plainText, text, source)
            XCTAssertEqual(model.document.blocks[0].kind, kind, source)
            if case .heading(let level) = kind {
                XCTAssertEqual(try MilkdownTestSupport.script(view,
                    "document.querySelector('.wf-heading > .wf-block-content')?.tagName") as? String, "H\(level)")
            }
            if let mark { XCTAssertTrue(model.document.blocks[0].runs.contains { $0.marks.contains(mark) }, source) }
            window.contentView = nil; window.close()
        }
    }

    func testNestedListEnterOutdentsBeforeExitingAndDividerKeepsNeighbours() async throws {
        let document = NativeDocument(blocks: [.init(kind: .ordered, runs: [.init(text: "第七项")], indentLevel: 1, listStart: 7)])
        let (model, view, _) = try await fixture(document: document)
        try MilkdownTestSupport.command(view, "focusEnd")
        let enter = "document.querySelector('.ProseMirror').dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true}))"
        try MilkdownTestSupport.script(view, enter); await view.flush()
        XCTAssertEqual(model.document.blocks.map(\.indentLevel), [1, 1])
        XCTAssertEqual(try MilkdownTestSupport.script(view, "Array.from(document.querySelectorAll('.wf-ordered .wf-marker')).map(n=>n.textContent)") as? [String], ["7.", "8."])
        try MilkdownTestSupport.script(view, enter); await view.flush()
        XCTAssertEqual(model.document.blocks.last?.indentLevel, 0)
        XCTAssertEqual(model.document.blocks.last?.kind, .ordered)
        try MilkdownTestSupport.script(view, enter); await view.flush()
        XCTAssertEqual(model.document.blocks.last?.kind, .paragraph)
        try MilkdownTestSupport.command(view, "insertDivider"); await view.flush()
        XCTAssertTrue(model.document.blocks.contains { $0.kind == .divider })
        XCTAssertEqual(model.document.blocks[0], document.blocks[0])
    }

    func testExternalReminderUpdatePreservesBodyUndoAndRedo() async throws {
        let original = NativeDocument(blocks: [.init(kind: .checklist(false), runs: [.init(text: "原文")])])
        let (model, view, _) = try await fixture(document: original)
        try MilkdownTestSupport.command(view, "focusEnd")
        let client = try MilkdownTestSupport.inputClient(view)
        client.insertText("补充", replacementRange: NSRange(location: NSNotFound, length: 0))
        await view.flush()
        try await wait("输入尚未提交") { model.document.plainText == "原文补充" }
        var updated = model.document
        let reminder = Date(timeIntervalSinceReferenceDate: 9000)
        updated.blocks[0].checklist = .init(reminderAt: reminder)
        model.document = updated
        try await wait("外部更新未载入") { view.isDocumentReady && view.document == updated }
        try MilkdownTestSupport.command(view, "undo"); await view.flush()
        XCTAssertEqual(model.document.plainText, "原文")
        XCTAssertEqual(model.document.blocks[0].checklist?.reminderAt, reminder)
        try MilkdownTestSupport.command(view, "redo"); await view.flush()
        XCTAssertEqual(model.document.plainText, "原文补充")
        XCTAssertEqual(model.document.blocks[0].checklist?.reminderAt, reminder)
        model.id = UUID(); model.document = NativeDocument(plainText: "另一篇")
        try await wait("新文档未载入") { view.isDocumentReady && view.documentIdentity == model.id }
        XCTAssertEqual(try MilkdownTestSupport.command(view, "undo") as? Bool, false)
    }

    func testHostTransactionUndoAfterRapidTypingAndExternalMetadataUsesInverse() async throws {
        let (model, view, _) = try await fixture()
        let original = model.document
        var linked = false
        try MilkdownTestSupport.command(view, "focusEnd")
        XCTAssertTrue(model.handle.insertReference(.init(title: "关联笔记", target: "workfollow://note/test"),
            commit: { model.document = $0; linked = true }, undoCommit: { model.document = $0; linked = false }))
        try await wait("关联未提交") { linked }
        let client = try MilkdownTestSupport.inputClient(view)
        client.insertText("续写", replacementRange: NSRange(location: NSNotFound, length: 0))
        await view.flush()
        try MilkdownTestSupport.command(view, "undo"); await view.flush()
        XCTAssertTrue(linked); XCTAssertTrue(model.document.plainText.hasSuffix("关联笔记"))
        var updated = model.document; updated.blocks[0].align = .right
        model.document = updated
        try await wait("段落属性未载入") { view.isDocumentReady && view.document == updated }
        try MilkdownTestSupport.command(view, "undo"); await view.flush()
        XCTAssertFalse(linked); XCTAssertEqual(model.document.plainText, original.plainText)
        XCTAssertEqual(model.document.blocks[0].align, .right)
        try MilkdownTestSupport.command(view, "redo"); await view.flush()
        XCTAssertTrue(linked)
        client.insertText("再次续写", replacementRange: NSRange(location: NSNotFound, length: 0))
        await view.flush()
        try MilkdownTestSupport.command(view, "undo"); await view.flush()
        XCTAssertTrue(linked); XCTAssertTrue(model.document.plainText.hasSuffix("关联笔记"))
        try MilkdownTestSupport.command(view, "undo"); await view.flush()
        XCTAssertFalse(linked)
    }

    func testFocusedFormulaUndoAndRedoSynchronizeInputAndPreview() async throws {
        let document = NativeDocument(blocks: [.init(kind: .paragraph, runs: [.init(text: "\u{fffc}", formula: .init(latex: "x"))])])
        let (model, view, _) = try await fixture(document: document)
        try MilkdownTestSupport.script(view, "(() => { const f=document.querySelector('.wf-embed input'); f.focus(); f.value='x^2'; f.setSelectionRange(3,3); f.dispatchEvent(new Event('input',{bubbles:true})); })()")
        await view.flush()
        try MilkdownTestSupport.command(view, "undo"); await view.flush()
        XCTAssertEqual(model.document.blocks[0].runs[0].formula?.latex, "x")
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelector('.wf-embed input').value") as? String, "x")
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.activeElement===document.querySelector('.wf-embed input')") as? Bool, true)
        try MilkdownTestSupport.command(view, "redo"); await view.flush()
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelector('.wf-embed input').value") as? String, "x^2")
        try MilkdownTestSupport.script(view, "(() => { const f=document.querySelector('.wf-embed input'); f.dispatchEvent(new CompositionEvent('compositionstart',{bubbles:true})); f.value='组合中'; window.workfollowEditor.command('undo'); })()")
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelector('.wf-embed input').value") as? String, "组合中")
        try MilkdownTestSupport.script(view, "document.querySelector('.wf-embed input').dispatchEvent(new CompositionEvent('compositionend',{bubbles:true}))")
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelector('.wf-embed input').value") as? String, "x")
    }

    func testSpellingPreferenceUpdatesExistingAndNewEditors() async throws {
        let previous = UserDefaults.standard.object(forKey: EditorPreferences.spellCheckingKey)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: EditorPreferences.spellCheckingKey) }
            else { UserDefaults.standard.removeObject(forKey: EditorPreferences.spellCheckingKey) }
            NotificationCenter.default.post(name: EditorPreferences.spellCheckingDidChange, object: nil)
        }
        EditorPreferences.setSpellCheckingEnabled(false)
        let document = NativeDocument(blocks: [.init(kind: .paragraph, runs: [.init(text: "\u{fffc}", table: .empty()), .init(text: "\u{fffc}", formula: .init(latex: "x"))])])
        let (_, view, _) = try await fixture(document: document)
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror').spellcheck") as? Bool, false)
        EditorPreferences.setSpellCheckingEnabled(true)
        try await wait("拼写设置未刷新") { (try? MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror').spellcheck")) as? Bool == true }
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelector('textarea').spellcheck") as? Bool, true)
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelector('.wf-embed input').spellcheck") as? Bool, false)
        let (_, next, _) = try await fixture()
        XCTAssertEqual(try MilkdownTestSupport.script(next, "document.querySelector('.ProseMirror').spellcheck") as? Bool, true)
        EditorPreferences.setSpellCheckingEnabled(false)
        try await wait("关闭拼写设置未刷新") { (try? MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror').spellcheck")) as? Bool == false }
    }

    func testSlashMenuEscapesShortBodyBoundsAndKeepsItsCommandsAndKeyboardSelection() async throws {
        let model = Model(); model.document = .empty
        let host = NSHostingView(rootView: ScrollView { Host(model: model, growing: true) }.frame(width: 720, height: 400))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 720, height: 400)
        defer { window.contentView = nil; window.close() }
        let view = try await MilkdownTestSupport.editorAsync(in: host)
        try MilkdownTestSupport.command(view, "insertText", ["text": "/"])
        try await wait("斜杠菜单没有出现") { view.menuPanel?.isVisible == true }
        let panel = try XCTUnwrap(view.menuPanel)
        XCTAssertTrue(panel.parent === window)
        XCTAssertGreaterThan(panel.frame.height, view.frame.height + 100, "菜单高度应独立于短正文，不被 WebKit 底边裁掉")
        XCTAssertTrue(EditorPopupGeometry.bounds(in: window).contains(panel.frame))
        let packet = try XCTUnwrap(MilkdownTestSupport.call(view, "getMenu") as? [String: Any])
        let items = try XCTUnwrap(packet["items"] as? [[String: Any]])
        XCTAssertTrue(items.contains { $0["id"] as? String == "shared.drawio" })
        let before = try XCTUnwrap(packet["selected"] as? Int)
        try MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror').dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowDown',bubbles:true,cancelable:true}))")
        let moved = try XCTUnwrap(MilkdownTestSupport.call(view, "getMenu") as? [String: Any])
        XCTAssertEqual(moved["selected"] as? Int, (before + 1) % items.count)
        try MilkdownTestSupport.chooseMenu(view, title: "二级标题")
        await view.flush()
        XCTAssertEqual(model.document.blocks[0].kind, .heading(2))
        XCTAssertEqual(model.document.plainText, "")
        XCTAssertNil(view.menuPanel)
    }

    func testAtMentionCompletesAndInsertsLinkedRun() async throws {
        let taskID = UUID(), noteID = UUID()
        var profile = DocumentProfile()
        profile.mentionCandidates = { [
            DocumentMention(id: taskID, kind: .task, title: "核对成本"),
            DocumentMention(id: noteID, kind: .note, title: "评审纪要"),
        ] }
        let (model, view, _) = try await fixture(document: .empty, profile: profile)
        try MilkdownTestSupport.command(view, "insertText", ["text": "@核"])
        try await wait("提及浮层没有出现") { view.menuPanel?.isVisible == true }
        try MilkdownTestSupport.chooseMenu(view, title: "核对成本")
        await view.flush()
        XCTAssertEqual(model.document.plainText, "@核对成本 ")
        let linked = try XCTUnwrap(model.document.blocks[0].runs.first { !$0.marks.isEmpty })
        XCTAssertEqual(linked.text, "@核对成本", "链接只覆盖触发符与标题，尾随空格不着链")
        XCTAssertEqual(linked.marks.first, .link("workfollow://task/\(taskID.uuidString)"))
        // 候选过滤后无命中则不出浮层
        try MilkdownTestSupport.command(view, "insertText", ["text": "@不存在"])
        try await wait("查询无命中时浮层应保持关闭") { view.menuPanel?.isVisible != true }
    }

    func testIncrementalCommitMergesChangedBlockAndPreservesSiblings() async throws {
        let first = UUID(), second = UUID(), third = UUID()
        let document = NativeDocument(blocks: [
            DocumentBlock(id: first, kind: .paragraph, runs: [DocumentRun(text: "首块")]),
            DocumentBlock(id: second, kind: .paragraph, runs: [DocumentRun(text: "中间")]),
            DocumentBlock(id: third, kind: .quote, runs: [DocumentRun(text: "尾块")]),
        ])
        let (model, view, _) = try await fixture(document: document)
        // 光标放进中间块末尾（块1 占 0..4，块2 文字在 5..7）后输入一个字
        try MilkdownTestSupport.command(view, "select", ["from": 7])
        try MilkdownTestSupport.command(view, "insertText", ["text": "改"])
        await view.flush()
        XCTAssertEqual(model.document.plainText, "首块\n中间改\n尾块")
        XCTAssertEqual(model.document.blocks.map(\.id), [first, second, third], "兄弟块身份从缓存原样恢复")
        XCTAssertEqual(model.document.blocks[1].runs.first?.text, "中间改")
    }

    /// 增量序列化契约：未改动块靠节点身份命中缓存，编辑一个块只重新序列化这一个块。
    func testIncrementalSerializationOnlyTouchesEditedBlock() async throws {
        let document = NativeDocument(plainText: "首块\n中间\n尾块")
        let (model, view, _) = try await fixture(document: document)
        _ = try await view.call("getDoc") // 预热：首次全量序列化进缓存
        try MilkdownTestSupport.command(view, "select", ["from": 7]) // 光标进中间块，选区快照也走按块缓存
        let baseline = try XCTUnwrap(MilkdownTestSupport.script(view, "window.workfollowEditor.serializeCount()") as? Int)
        try MilkdownTestSupport.command(view, "insertText", ["text": "改"])
        await view.flush()
        XCTAssertEqual(model.document.plainText, "首块\n中间改\n尾块")
        let delta = (try XCTUnwrap(MilkdownTestSupport.script(view, "window.workfollowEditor.serializeCount()") as? Int)) - baseline
        XCTAssertEqual(delta, 1, "编辑一个块只应重新序列化这一个块，实际 \(delta)")
    }

    /// 代码块高亮契约：语言按块缓存后，连续击键不再重复跑 highlightAuto 全语言扫描。
    func testCodeBlockTypingDoesNotRescanHighlightLanguages() async throws {
        let document = NativeDocument(blocks: [
            DocumentBlock(id: UUID(), kind: .code, runs: [DocumentRun(text: String(repeating: "const sum = a + b;\n", count: 8))]),
        ])
        let (_, view, _) = try await fixture(document: document)
        _ = try await view.call("getDoc") // 预热：首帧高亮已完成语言检测
        try MilkdownTestSupport.command(view, "select", ["from": 20])
        let baseline = try XCTUnwrap(MilkdownTestSupport.script(view, "window.workfollowEditor.highlightAutoCount()") as? Int)
        try MilkdownTestSupport.command(view, "insertText", ["text": "2"])
        await view.flush()
        let delta = (try XCTUnwrap(MilkdownTestSupport.script(view, "window.workfollowEditor.highlightAutoCount()") as? Int)) - baseline
        XCTAssertEqual(delta, 0, "连续击键不应重复全语言扫描，实际 \(delta)")
    }

    /// 跨行选区不把块外操作件画进选区：把手/序号/提醒/删除一律 user-select:none，
    /// 跨块 range 途经时的底色由 ::selection 透明兜底（无法在测试里断言绘制）。
    func testBlockChromeIsNotSelectable() async throws {
        let (_, view, _) = try await fixture(document: NativeDocument(plainText: "第一行\n第二行\n第三行"))
        let states = try XCTUnwrap(MilkdownTestSupport.script(view, """
          ['wf-block-handle','wf-marker','wf-reminder','wf-delete'].map(name => {
            const el = document.querySelector('.' + name);
            return el ? String(getComputedStyle(el).webkitUserSelect) : 'missing';
          }).join(',')
        """) as? String)
        XCTAssertEqual(states, "none,none,none,none", "块外操作件必须不参与选区：\(states)")
    }

    /// 搜索走按块缓存的 plainText：块被编辑后缓存必须失效，命中位置按新文本算。
    func testSearchLocatesEditedPlainTextAcrossBlocks() async throws {
        let (model, view, _) = try await fixture(document: NativeDocument(plainText: "第一段甲\n第二段乙丙\n第三段丁"))
        _ = try await view.call("getDoc")
        XCTAssertEqual(try MilkdownTestSupport.command(view, "search", ["query": "乙丙"]) as? Bool, true)
        XCTAssertEqual(try MilkdownTestSupport.range(view), NSRange(location: 8, length: 2))
        try MilkdownTestSupport.select(view, NSRange(location: 10, length: 0))
        try MilkdownTestSupport.command(view, "insertText", ["text": "插"])
        await view.flush()
        XCTAssertEqual(model.document.plainText, "第一段甲\n第二段乙丙插\n第三段丁")
        XCTAssertEqual(try MilkdownTestSupport.command(view, "search", ["query": "乙丙插"]) as? Bool, true)
        XCTAssertEqual(try MilkdownTestSupport.range(view), NSRange(location: 8, length: 3))
    }

    /// 行内日期用视图层装饰标记，不写进文档模型。
    func testInlineDatePhrasesAreDecoratedWithoutChangingDocument() async throws {
        let (model, view, _) = try await fixture(document: NativeDocument(plainText: "周五前提交方案\n明天上午同步"))
        try await wait("行内日期没有被标记") {
            (try? MilkdownTestSupport.script(view, "document.querySelectorAll('.wf-inline-date').length")) as? Int == 2
        }
        let texts = try XCTUnwrap(MilkdownTestSupport.script(view,
            "Array.from(document.querySelectorAll('.wf-inline-date')).map(n=>n.textContent)") as? [String])
        XCTAssertEqual(texts, ["周五前", "明天"])
        XCTAssertEqual(model.document.plainText, "周五前提交方案\n明天上午同步")
    }

    /// ghost text 只在光标锚点显示，Tab 采纳后写进文档且不再残留。
    func testGhostTextDisplaysAtCaretAndTabAdoptsIt() async throws {
        let (model, view, _) = try await fixture(document: NativeDocument(plainText: "这是一段足够长的正文内容"))
        try MilkdownTestSupport.command(view, "focusEnd")
        let state = try XCTUnwrap(MilkdownTestSupport.script(view, "window.workfollowEditor.ghostState()") as? [String: Any])
        let request = try XCTUnwrap(state["request"] as? Int), anchor = try XCTUnwrap(state["anchor"] as? Int)
        let documentID = try XCTUnwrap(state["documentID"] as? String), epoch = try XCTUnwrap(state["epoch"] as? String)
        let payload: [String: Any] = ["text": "，再补一句", "documentID": documentID, "epoch": epoch,
                                      "anchor": anchor, "request": request]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        XCTAssertEqual(try MilkdownTestSupport.script(view, "window.workfollowEditor.applyGhost(\(json))") as? Bool, true)
        try await wait("ghost text 没有出现") {
            (try? MilkdownTestSupport.script(view, "document.querySelector('.wf-ghost')?.textContent")) as? String == "，再补一句"
        }
        try MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror').dispatchEvent(new KeyboardEvent('keydown',{key:'Tab',bubbles:true,cancelable:true}))")
        await view.flush()
        XCTAssertEqual(model.document.plainText, "这是一段足够长的正文内容，再补一句")
        // querySelector 未命中返回 JS null（过桥是 NSNull 而非 nil），改用显式回退值断言。
        XCTAssertNil(try MilkdownTestSupport.script(view, "document.querySelector('.wf-ghost')?.textContent ?? null") as? String,
                     "Tab 采纳后 ghost 不应残留")
    }

    /// 派发一次回车 keydown（合成事件，配合 composition 事件模拟输入法各时序）。
    private func pressEnter(_ view: MilkdownWebView) throws {
        try MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror').dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',keyCode:13,which:13,bubbles:true,cancelable:true}))")
    }

    // A native newline can arrive without keydown just after composition ends.
    private func dispatchNewline(_ view: MilkdownWebView) throws {
        try MilkdownTestSupport.script(view, """
            document.querySelector('.ProseMirror').dispatchEvent(new InputEvent('beforeinput', {
              inputType: 'insertParagraph', bubbles: true, cancelable: true
            }))
            """)
    }

    /// 输入法确认候选词的回车不允许触发「空列表项退出列表」降级，覆盖三种时序：
    /// compositionend 先于回车且间隔较大 / compositionend 未到达（组合进行中） / keyCode 229。
    func testImeCommitEnterNeverDowngradesEmptyListItem() async throws {
        let document = NativeDocument(blocks: [
            DocumentBlock(id: UUID(), kind: .checklist(false), runs: [DocumentRun(text: "任务")]),
            DocumentBlock(id: UUID(), kind: .checklist(false), runs: []),
        ])
        let (model, view, _) = try await fixture(document: document)
        let client = try MilkdownTestSupport.inputClient(view)
        // 时序一：compositionend 先派发，提交文本由稍后的 insertText 落地，间隔超过旧 60ms 窗口
        try MilkdownTestSupport.select(view, NSRange(location: 3, length: 0)) // 光标进空检查项
        try MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror').dispatchEvent(new CompositionEvent('compositionend',{bubbles:true}))")
        try await _Concurrency.Task.sleep(for: .milliseconds(150))
        try pressEnter(view)
        client.insertText("补充", replacementRange: NSRange(location: NSNotFound, length: 0))
        await view.flush()
        XCTAssertEqual(model.document.blocks.count, 2, "不应多出或丢失块")
        XCTAssertEqual(model.document.blocks[1].kind, .checklist(false), "空检查项不应被输入法确认回车降级成段落")
        XCTAssertEqual(model.document.blocks[1].plainText, "补充")
        // 时序二（首次提交实测形态）：compositionend 尚未到达，组合仍在进行中
        try MilkdownTestSupport.select(view, NSRange(location: 2, length: 0)) // 光标回「任务」项末尾
        try MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror').dispatchEvent(new CompositionEvent('compositionstart',{bubbles:true}))")
        try pressEnter(view)
        try MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror').dispatchEvent(new CompositionEvent('compositionend',{bubbles:true}))")
        client.insertText("二", replacementRange: NSRange(location: NSNotFound, length: 0))
        await view.flush()
        XCTAssertEqual(model.document.blocks[0].plainText, "任务二", "提交文本应落在原检查项")
        XCTAssertEqual(model.document.blocks.count, 2)
        // 时序三：keyCode 229（IME 处理中的形态）
        try pressEnter229(view)
        client.insertText("三", replacementRange: NSRange(location: NSNotFound, length: 0))
        await view.flush()
        XCTAssertEqual(model.document.blocks[0].plainText, "任务二三", "229 形态同样只提交文字")
        XCTAssertEqual(model.document.blocks.count, 2)
    }
    private func pressEnter229(_ view: MilkdownWebView) throws {
        try MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror').dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',keyCode:229,which:229,bubbles:true,cancelable:true}))")
    }

    func testNativeReturnWhileEnteringAListItemPreservesTheList() async throws {
        for kind in [DocumentBlockKind.checklist(true), .bullet] {
            var existing = DocumentBlock(kind: kind, runs: [.init(text: "已有事项")], indentLevel: 1)
            if kind == .checklist(true) {
                existing.checklist = .init(completedAt: Date(timeIntervalSinceReferenceDate: 8000),
                                           reminderAt: Date(timeIntervalSinceReferenceDate: 9000))
            }
            let document = NativeDocument(blocks: [existing])
            let (model, view, window) = try await fixture(document: document)
            let client = try MilkdownTestSupport.inputClient(view)
            try MilkdownTestSupport.command(view, "focusEnd")
            try pressEnter(view)
            await view.flush()
            let item = try XCTUnwrap(model.document.blocks.last)
            let nextKind: DocumentBlockKind = kind == .bullet ? .bullet : .checklist(false)
            XCTAssertNotEqual(item.id, existing.id)
            XCTAssertEqual(item.kind, nextKind)
            let compositionRevision = view.revision
            client.setMarkedText("新增事项", selectedRange: NSRange(location: 4, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            try MilkdownTestSupport.wait("没有收到原生组合输入") {
                view.revision > compositionRevision && view.document.blocks.last?.plainText == "新增事项"
            }
            client.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            InspectorPanelTestSupport.settle(window)
            client.unmarkText()
            // 组字和提交后的文字相同，等 WebKit 确实结束组字再验证下一次回车。
            try MilkdownTestSupport.wait("WebKit 未结束组合输入", timeout: 2) {
                (try? MilkdownTestSupport.script(view, "workfollowEditor.imeLog().some(entry => entry.e === 'ce')")) as? Bool == true
            }
            await view.flush()
            XCTAssertEqual(model.document.blocks.count, 2)
            XCTAssertEqual(model.document.blocks.first, existing)
            let committed = try XCTUnwrap(model.document.blocks.last)
            XCTAssertEqual(committed.id, item.id)
            XCTAssertEqual(committed.kind, nextKind)
            XCTAssertEqual(committed.indentLevel, existing.indentLevel)
            XCTAssertEqual(committed.plainText, "新增事项")

            try dispatchNewline(view)
            try MilkdownTestSupport.wait("确认候选词后回车未新增一项", timeout: 2) {
                view.document.blocks.count == 3
            }
            await view.flush()
            XCTAssertEqual(Array(model.document.blocks.prefix(2)), [existing, committed])
            XCTAssertEqual(model.document.blocks.count, 3, "确认文字后的下一次回车应立即新增一项")
            XCTAssertEqual(model.document.blocks.last?.kind, nextKind)
            XCTAssertEqual(model.document.blocks.last?.plainText, "")
            window.contentView = nil
            window.close()
        }
    }

    func testReturnAfterCommittingChineseTextContinuesTheFormattedBlock() async throws {
        let formats: [(command: String, kind: DocumentBlockKind, nextKind: DocumentBlockKind)] = [
            ("bullet", .bullet, .bullet),
            ("checklist", .checklist(false), .checklist(false)),
            ("codeBlock", .code, .code),
            ("ordered", .ordered, .ordered),
            ("quote", .quote, .quote),
            ("heading2", .heading(2), .paragraph),
            ("body3", .paragraph, .paragraph),
        ]
        for (format, kind, nextKind) in formats {
            let preceding = DocumentBlock(kind: .paragraph, runs: [.init(text: "会议信息")])
            let first = DocumentBlock(kind: .paragraph, runs: [], indentLevel: 1, align: .center)
            let (model, view, window) = try await fixture(document: .init(blocks: [preceding, first]))
            defer { window.contentView = nil; window.close() }
            let client = try MilkdownTestSupport.inputClient(view)
            try MilkdownTestSupport.command(view, "focusEnd")
            try MilkdownTestSupport.command(view, "format", ["id": format])
            let bodySize: DocumentBodySize? = format == "body3" ? .large : nil
            try MilkdownTestSupport.wait("没有应用格式 \(format)") {
                view.document.blocks.last?.kind == kind && view.document.blocks.last?.bodySize == bodySize
            }
            try commitChineseText(client, in: view)
            let committed = try XCTUnwrap(view.document.blocks.last)
            XCTAssertEqual(committed.id, first.id, format)
            XCTAssertEqual(committed.kind, kind, "刚上屏时应保留 \(format) 格式")
            XCTAssertEqual(committed.bodySize, bodySize, format)
            XCTAssertEqual(committed.align, first.align, format)
            XCTAssertEqual(committed.indentLevel, first.indentLevel, format)

            try dispatchNewline(view)
            try MilkdownTestSupport.wait("\(format) 中的文字上屏后，单独按回车应新增一行", timeout: 2) {
                view.document.blocks.count == 3
            }
            await view.flush()
            XCTAssertEqual(Array(model.document.blocks.prefix(2)), [preceding, committed])
            XCTAssertEqual(model.document.blocks.last?.kind, nextKind, format)
            XCTAssertEqual(model.document.blocks.last?.plainText, "")
        }
    }


    private func commitChineseText(_ client: any NSTextInputClient, in view: MilkdownWebView,
                                   prefix: String = "", suffix: String = "") throws {
        let implicitRange = NSRange(location: NSNotFound, length: 0)
        client.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0),
                             replacementRange: implicitRange)
        try MilkdownTestSupport.wait("没有收到原生组字内容", timeout: 2) {
            view.document.blocks.last?.plainText == prefix + "nihao" + suffix
        }
        client.insertText("你好", replacementRange: implicitRange)
        try MilkdownTestSupport.wait("中文候选尚未提交", timeout: 2) {
            view.document.blocks.last?.plainText == prefix + "你好" + suffix &&
                (try? MilkdownTestSupport.script(view, "workfollowEditor.imeLog().some(event => event.e === 'ce')")) as? Bool == true
        }
    }

    func testChineseInputKeepsInlineTypingStylesAfterReturn() async throws {
        let formats: [(String, [String: String], DocumentMark)] = [
            ("format", ["id": "bold"], .bold),
            ("format", ["id": "italic"], .italic),
            ("format", ["id": "underline"], .underline),
            ("format", ["id": "strikethrough"], .strikethrough),
            ("format", ["id": "inlineCode"], .code),
            ("format", ["id": "highlight"], .highlight),
            ("color", ["value": "#35669A"], .textColor("#35669A")),
            ("highlight", ["value": "#FCB566"], .highlightColor("#FCB566")),
        ]
        for (command, payload, mark) in formats {
            let (_, view, window) = try await fixture(document: .init(blocks: [.init(kind: .paragraph, runs: [])]))
            defer { window.contentView = nil; window.close() }
            let client = try MilkdownTestSupport.inputClient(view)
            try MilkdownTestSupport.command(view, command, payload)
            try commitChineseText(client, in: view)
            let committed = try XCTUnwrap(view.document.blocks.first)
            XCTAssertEqual(committed.runs, [.init(text: "你好", marks: [mark])], "候选词上屏后应保留 \(mark)")
            try dispatchNewline(view)
            try MilkdownTestSupport.wait("输入 \(mark) 后未正常换行", timeout: 2) {
                view.document.blocks.count == 2
            }
            XCTAssertEqual(view.document.blocks.first, committed, "换行后前一行应保留 \(mark)")
        }
    }

    func testChineseInputInsideStyledTextRetainsItsLinkAndColors() async throws {
        let marks: Set<DocumentMark> = [
            .bold, .textColor("#35669A"), .highlightColor("#FCB566"), .link("https://example.com"),
        ]
        let block = DocumentBlock(kind: .paragraph, runs: [.init(text: "工作记录", marks: marks)])
        let (_, view, _) = try await fixture(document: .init(blocks: [block]))
        let client = try MilkdownTestSupport.inputClient(view)
        try MilkdownTestSupport.select(view, NSRange(location: 2, length: 0))
        try commitChineseText(client, in: view, prefix: "工作", suffix: "记录")
        let committed = try XCTUnwrap(view.document.blocks.first)
        XCTAssertTrue(committed.runs.allSatisfy { $0.marks == marks }, "编辑已带样式的文字时应保留颜色和链接")
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelector('.wf-block-content a')?.getAttribute('href')") as? String,
                       "https://example.com")
        try MilkdownTestSupport.command(view, "undo")
        await view.flush()
        XCTAssertEqual(view.document.blocks.first, block)
        try MilkdownTestSupport.command(view, "redo")
        await view.flush()
        XCTAssertEqual(view.document.blocks.first, committed)
        try MilkdownTestSupport.command(view, "focusEnd")
        try dispatchNewline(view)
        try MilkdownTestSupport.wait("换行未完成", timeout: 2) { view.document.blocks.count == 2 }
        client.insertText("下一行", replacementRange: NSRange(location: NSNotFound, length: 0))
        try MilkdownTestSupport.wait("下一行文字未完成", timeout: 2) { view.document.blocks.last?.plainText == "下一行" }
        XCTAssertEqual(view.document.blocks.first, committed)
        XCTAssertEqual(view.document.blocks.last?.runs.flatMap(\.marks), [])
    }

    /// 无输入法活动时空列表项回车仍是合法的「退出列表」降级，列表项中回车新增一项。
    func testPlainEnterOnEmptyListItemExitsList() async throws {
        let document = NativeDocument(blocks: [
            DocumentBlock(id: UUID(), kind: .bullet, runs: [DocumentRun(text: "甲")]),
            DocumentBlock(id: UUID(), kind: .bullet, runs: []),
        ])
        let (model, view, _) = try await fixture(document: document)
        try MilkdownTestSupport.select(view, NSRange(location: 2, length: 0)) // 光标进空列表项
        try pressEnter(view)
        await view.flush()
        XCTAssertEqual(model.document.blocks.count, 2)
        XCTAssertEqual(model.document.blocks[1].kind, .paragraph, "空列表项的普通回车应正常退出列表")
        // 有内容的列表项回车应新增一项
        try MilkdownTestSupport.select(view, NSRange(location: 1, length: 0)) // 光标到「甲」末尾
        try pressEnter(view)
        await view.flush()
        XCTAssertEqual(model.document.blocks.count, 3)
        XCTAssertEqual(model.document.blocks[0].kind, .bullet)
        XCTAssertEqual(model.document.blocks[1].kind, .bullet, "列表项中回车应新增列表项")
        XCTAssertEqual(model.document.blocks[1].plainText, "")
    }
}
