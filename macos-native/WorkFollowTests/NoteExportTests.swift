import AppKit
import XCTest
@testable import WorkFollow

@MainActor
final class NoteExportTests: XCTestCase {
    private func makeNote(title: String, document: NativeDocument) -> Note {
        Note(id: UUID(), title: title, document: document, folder: "未归档", updatedAt: Date())
    }

    func testMarkdownPrependsTitleAsHeading() throws {
        let note = makeNote(title: "会议纪要", document: NativeDocument(blocks: [
            DocumentBlock(kind: .bullet, runs: [DocumentRun(text: "写周报", marks: [.bold])]),
            DocumentBlock(kind: .checklist(true), runs: [DocumentRun(text: "整理文档")]),
        ]))
        let data = try NoteExportService.data(for: note, format: .markdown)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), """
        # 会议纪要
        - **写周报**
        - [x] 整理文档
        """)
    }

    func testUntitledNoteKeepsBodyOnly() throws {
        let note = makeNote(title: "  ", document: NativeDocument(plainText: "随手记一行"))
        let data = try NoteExportService.data(for: note, format: .markdown)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "随手记一行")
    }

    func testEmptyNoteThrowsForBothFormats() {
        let note = makeNote(title: "", document: .empty)
        for format in NoteExportFormat.allCases {
            XCTAssertThrowsError(try NoteExportService.data(for: note, format: format)) { error in
                XCTAssertEqual(error as? NoteExportError, .emptyDocument)
            }
        }
    }

    func testTitleOnlyNoteIsExportable() throws {
        let note = makeNote(title: "灵感", document: .empty)
        let markdown = try NoteExportService.data(for: note, format: .markdown)
        XCTAssertEqual(String(decoding: markdown, as: UTF8.self), "# 灵感\n")
        let pdf = try NoteExportService.data(for: note, format: .pdf)
        XCTAssertEqual(String(decoding: pdf.prefix(4), as: UTF8.self), "%PDF")
    }

    func testPDFHasMagicBytesAndContent() throws {
        let note = makeNote(title: "周报", document: NativeDocument(blocks: [
            DocumentBlock(kind: .heading(2), runs: [DocumentRun(text: "本周进展")]),
            DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "完成导出功能")]),
        ]))
        let pdf = try NoteExportService.data(for: note, format: .pdf)
        XCTAssertEqual(String(decoding: pdf.prefix(4), as: UTF8.self), "%PDF")
        XCTAssertGreaterThan(pdf.count, 500)
    }

    func testSuggestedFileNames() {
        XCTAssertEqual(NoteExportService.suggestedFileName(for: "工作/周报:本周", format: .markdown),
                       "工作-周报-本周.md")
        XCTAssertEqual(NoteExportService.suggestedFileName(for: "  ", format: .pdf), "未命名笔记.pdf")
        XCTAssertEqual(NoteExportService.suggestedFileName(for: "会议纪要", format: .pdf), "会议纪要.pdf")
    }
}