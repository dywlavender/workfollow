import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class SummaryDraftInteractionTests: XCTestCase {
    private final class Draft: ObservableObject {
        @Published var document: NativeDocument
        init(_ value: NativeDocument) { document = value }
    }
    private struct EditorSurface: View {
        @ObservedObject var draft: Draft
        let handle: TipTapCompactHandle
        let id: UUID
        var body: some View {
            TipTapCompactEditorView(documentID: id, document: draft.document,
                options: .init(toolbar: true), handle: handle, onDocumentChange: { draft.document = $0 })
                .frame(width: 700, height: 400)
        }
    }
    private func document(_ results: String, reflection: String) -> NativeDocument {
        NativeDocument(blocks: [
            DocumentBlock(kind: .heading(2), runs: [.init(text: "本周成果")]),
            DocumentBlock(kind: .paragraph, runs: [.init(text: results)]),
            DocumentBlock(kind: .heading(2), runs: [.init(text: "本周复盘")]),
            DocumentBlock(kind: .paragraph, runs: [.init(text: reflection)])])
    }
    func testPartialAdoptionKeepsOriginalReflectionAndNoSelectionKeepsWholeOriginal() throws {
        let original = document("完成评审", reflection: "我写的复盘")
        let candidate = document("已完成方案评审", reflection: "AI 改写的复盘")
        let review = SummaryDraftReview(original: original, candidate: candidate)
        let results = try XCTUnwrap(review.sections.first { $0.title == "本周成果" })
        let adopted = review.applying([results.id])
        XCTAssertTrue(adopted.plainText.contains("已完成方案评审"))
        XCTAssertTrue(adopted.plainText.contains("我写的复盘"))
        XCTAssertFalse(adopted.plainText.contains("AI 改写的复盘"))
        XCTAssertEqual(review.applying([]), original)
        XCTAssertEqual(review.applying(review.changedIDs).plainText, candidate.plainText)
    }
    func testRewrittenTaskTitleKeepsLinkToOriginalTask() {
        let target = NativeResourceLink.task(UUID()).url.absoluteString
        let original = NativeDocument(blocks: [DocumentBlock(kind: .paragraph,
            runs: [DocumentRun(text: "方案评审", marks: [.link(target)])])])
        let candidate = NativeDocument(plainText: "已完成方案评审并确认结论")
        let review = SummaryDraftReview(original: original, candidate: candidate)
        let result = review.applying(review.changedIDs)
        XCTAssertTrue(result.blocks.flatMap(\.runs).contains { $0.text == "方案评审" && $0.marks.contains(.link(target)) })
    }

    func testPartialAdoptionPreservesUnselectedRichBlocks() throws {
        let original = try LegacyQuillToTipTapMigrator.compactDocument(document("完成评审", reflection: "手写复盘"))
        let card = TipTapNoteNode(type: "callout", attrs: ["kind": .string("tip"), "title": .string("复盘方式")], content: [
            .init(type: "paragraph", content: [.text("保留卡片格式")])
        ])
        let native = TipTapNoteNode(type: "doc", content: original.children + [card]).nativeBody()
        let review = SummaryDraftReview(original: native, candidate: document("评审结果已确认", reflection: "AI 草稿"))
        let results = try XCTUnwrap(review.sections.first { $0.title == "本周成果" })
        let adopted = review.applying([results.id])
        XCTAssertTrue(adopted.plainText.contains("评审结果已确认"))
        XCTAssertEqual(adopted.noteBlocks?.children.last, card)
    }

    func testAdoptionUsesOneNativeUndoAndRedoWithHostState() async throws {
        let original = document("完成评审", reflection: "手写复盘")
        let candidate = document("完成方案评审并确认结论", reflection: "手写复盘")
        let draft = Draft(original), handle = TipTapCompactHandle(), id = UUID()
        let host = NSHostingView(rootView: EditorSurface(draft: draft, handle: handle, id: id))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 700, height: 400)
        defer { window.contentView = nil; window.close() }
        let editor = try await TipTapCompactTestSupport.editor(handle, id: id)
        handle.focusEditor()
        let accepted = try await handle.replaceDocument(candidate)
        XCTAssertTrue(accepted)
        XCTAssertEqual(draft.document.plainText, candidate.plainText)
        XCTAssertTrue(handle.webView === editor)
        try await TipTapCompactTestSupport.wait("AI 改写未加入撤销历史") { editor.canUndo }
        editor.perform("undo")
        try await TipTapCompactTestSupport.wait("撤销未恢复原始结构") { draft.document.blocks == original.blocks }
        XCTAssertFalse(editor.canUndo)
        editor.perform("redo")
        try await TipTapCompactTestSupport.wait("重做未恢复采用的草稿") { draft.document.blocks == candidate.blocks }
        XCTAssertEqual(draft.document.plainText, candidate.plainText)
    }
}
