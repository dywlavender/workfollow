import AppKit
import XCTest
@testable import WorkFollow

@MainActor
final class DocumentMarkdownImporterTests: XCTestCase {
    func testMarkdownKeepsEveryParagraphIncludingEmptyAndTrailingLines() throws {
        let value = try XCTUnwrap(DocumentMarkdownImporter.document(from:
            "# 标题\n\n- **要点**\n1. 编号\n- [x] 完成\n> 引用\n"))
        XCTAssertEqual(value.blocks.map(\.kind), [.heading(1), .paragraph, .bullet,
            .ordered, .checklist(true), .quote, .paragraph])
        XCTAssertEqual(value.plainText, "标题\n\n要点\n编号\n完成\n引用\n")
        XCTAssertEqual(value.blocks[2].runs.first?.marks, [.bold])
    }

    func testMarkdownFencesKeepCodeLiteralAndDoNotDropBlankLines() throws {
        let value = try XCTUnwrap(DocumentMarkdownImporter.document(from:
            "```swift\n# **原文**\n\n```\n\n尾段\n"))
        XCTAssertEqual(value.blocks.map(\.kind), [.code, .code, .paragraph, .paragraph, .paragraph])
        XCTAssertEqual(value.blocks[0].plainText, "# **原文**")
        XCTAssertTrue(value.blocks[0].runs.allSatisfy { $0.marks.isEmpty })
        XCTAssertEqual(value.blocks[1].plainText, "")
        XCTAssertEqual(value.blocks.last?.plainText, "")
    }

    func testMarkdownPipeTableUsesDisplayTextAndKeepsSurroundingParagraphs() throws {
        let markdown = "前段\r\n\r\n| **名称** | `字段` | [说明](https://example.test) |\r\n"
            + "| :--- | :---: | ---: |\r\n| *项目* | `a * b` | ~~旧~~ |\r\n\r\n尾段\r\n"
        let value = try XCTUnwrap(DocumentMarkdownImporter.document(from: markdown))
        XCTAssertEqual(value.blocks.map(\.kind), Array(repeating: .paragraph, count: 6))
        XCTAssertEqual(value.plainText, "前段\n\n\u{FFFC}\n\n尾段\n")
        let block = value.blocks[2]
        XCTAssertEqual(block.runs.count, 1)
        let run = try XCTUnwrap(block.runs.first)
        XCTAssertEqual(run.text, "\u{FFFC}")
        XCTAssertTrue(run.marks.isEmpty)
        XCTAssertEqual(try XCTUnwrap(run.table).rows,
            [["名称", "字段", "说明"], ["项目", "a * b", "旧"]])
    }

    func testMarkdownPipeTablesAllowOptionalBordersAndHeaderOnlyTables() throws {
        for markdown in [
            "甲 | 乙\n--- | ---\n一 | 二",
            "| 甲 | 乙\n| --- | ---\n| 一 | 二",
            "甲 | 乙 |\n--- | --- |\n一 | 二 |",
            "  | 甲 | 乙 |\n   --- | ---\n  一 | 二 |"
        ] {
            let value = try XCTUnwrap(DocumentMarkdownImporter.document(from: markdown))
            XCTAssertEqual(value.blocks.count, 1, markdown)
            XCTAssertEqual(value.blocks.first?.runs.first?.table?.rows,
                [["甲", "乙"], ["一", "二"]], markdown)
        }
        // GFM delimiters need at least one hyphen, not necessarily three.
        let headerOnly = try XCTUnwrap(DocumentMarkdownImporter.document(from: "甲 | 乙\n- | :-:"))
        XCTAssertEqual(headerOnly.blocks.first?.runs.first?.table?.rows, [["甲", "乙"]])
        let singleColumn = try XCTUnwrap(DocumentMarkdownImporter.document(from: "| |\n| --- |\n| 值 |"))
        XCTAssertEqual(singleColumn.blocks.first?.runs.first?.table?.rows, [[""], ["值"]])
    }

    func testMarkdownPipeTablePadsRaggedRowsWithoutDroppingExtraCells() throws {
        let markdown = "| 甲 | | 丙 |\n| --- | --- | --- |\n一 || 三\n| 短 |\n"
            + "| 多 | 二 | 三 | 不丢 |\n|||\n结束"
        let value = try XCTUnwrap(DocumentMarkdownImporter.document(from: markdown))
        XCTAssertEqual(value.blocks.count, 2)
        XCTAssertEqual(value.blocks.first?.runs.first?.table?.rows, [
            ["甲", "", "丙", ""], ["一", "", "三", ""], ["短", "", "", ""],
            ["多", "二", "三", "不丢"], ["", "", "", ""]
        ])
        XCTAssertEqual(value.blocks.last?.plainText, "结束")
    }

    func testMarkdownPipeTableUnescapesPipesBeforeParsingInlineDisplayText() throws {
        let markdown = #"""
        | f\|oo | `code\|pipe` |
        | --- | --- |
        | \|edges\| | **a\|b** |
        | [a\|b](https://example.test) | `*literal*\|value` |
        | left | right\|
        """#
        let value = try XCTUnwrap(DocumentMarkdownImporter.document(from: markdown))
        XCTAssertEqual(value.blocks.first?.runs.first?.table?.rows, [
            ["f|oo", "code|pipe"], ["|edges|", "a|b"],
            ["a|b", "*literal*|value"], ["left", "right|"]
        ])
    }

    func testMarkdownPipeTableSplitsUnescapedCodePipesAndHonorsEscapeParity() throws {
        let markdown = #"""
        | 左 | 右 |
        | --- | --- |
        | `a|b` | c |
        | `a\\|b` | c |
        | `a\\\|b` | c |
        """#
        let value = try XCTUnwrap(DocumentMarkdownImporter.document(from: markdown))
        // GFM splits even inside code spans; unmatched ticks remain literal.
        XCTAssertEqual(value.blocks.first?.runs.first?.table?.rows, [
            ["左", "右", ""], ["`a", "b`", "c"],
            [#"`a\\"#, "b`", "c"], [#"a\\|b"#, "c", ""]
        ])
    }

    func testMarkdownRejectsMalformedTableDelimitersAndNonTablePipeText() throws {
        for markdown in [
            "甲 | 乙\n--- | --- | ---", "甲 | 乙\n--- |", "甲 | 乙\n--- | :",
            "甲 | 乙\n--- | --x", "甲 | 乙\n--- | -- --", "甲 | 乙\n--- | ::---",
            "甲 | 乙\n--- | ---::", "甲 | 乙\n--- | --- trailing",
            "普通段落\n--- | ---", "甲\\|乙\n--- | ---", "甲 | 乙\n普通 | 文字",
            "    甲 | 乙\n    --- | ---", "\t甲 | 乙\n\t--- | ---"
        ] {
            XCTAssertNil(DocumentMarkdownImporter.document(from: markdown), markdown)
            let value = try XCTUnwrap(DocumentMarkdownImporter.document(from: "# 保留\n" + markdown))
            XCTAssertTrue(value.blocks.flatMap(\.runs).allSatisfy { $0.table == nil }, markdown)
            XCTAssertEqual(value.plainText, "保留\n" + markdown, markdown)
        }
        // A pipe header followed by a regular divider still uses the old syntax.
        let divider = try XCTUnwrap(DocumentMarkdownImporter.document(from: "甲 | 乙\n---"))
        XCTAssertEqual(divider.blocks.map(\.kind), [.paragraph, .divider])
        XCTAssertTrue(divider.blocks.flatMap(\.runs).allSatisfy { $0.table == nil })
    }

    func testMarkdownTableDoesNotConsumeFollowingFenceOrParseTablesInsideCode() throws {
        let code = ["| **原文** | `字段` |", "| --- | --- |", #"| a\|b | c |"#, "", "```"]
        let markdown = "甲 | 乙\n--- | ---\n````markdown|literal\n"
            + code.joined(separator: "\n") + "\n````\n尾段"
        let value = try XCTUnwrap(DocumentMarkdownImporter.document(from: markdown))
        XCTAssertEqual(value.blocks.map(\.kind), [.paragraph] + Array(repeating: .code, count: 5) + [.paragraph])
        XCTAssertEqual(value.blocks.first?.runs.first?.table?.rows, [["甲", "乙"]])
        let codeBlocks = value.blocks.dropFirst().dropLast()
        XCTAssertEqual(codeBlocks.map(\.plainText), code)
        XCTAssertTrue(codeBlocks.flatMap(\.runs).allSatisfy { $0.table == nil && $0.marks.isEmpty })
        XCTAssertEqual(value.blocks.last?.plainText, "尾段")
    }

    func testMarkdownTablesPreserveExistingBlockSyntaxWithPipes() throws {
        let cases: [(String, DocumentBlockKind, String)] = [
            ("# 标题 | 内容", .heading(1), "标题 | 内容"),
            ("- **粗** | 项", .bullet, "粗 | 项"),
            ("4. 四 | 项", .ordered, "四 | 项"),
            ("  - [x] 完成 | 项", .checklist(true), "完成 | 项"),
            ("> 引用 | 内容", .quote, "引用 | 内容")
        ]
        for (line, kind, text) in cases {
            let value = try XCTUnwrap(DocumentMarkdownImporter.document(from:
                "甲 | 乙\n--- | ---\n" + line + "\n"))
            XCTAssertEqual(value.blocks.map(\.kind), [.paragraph, kind, .paragraph], line)
            XCTAssertEqual(value.blocks[1].plainText, text, line)
            // A block prefix cannot become the header of a new table either.
            let notTable = try XCTUnwrap(DocumentMarkdownImporter.document(from:
                line + "\n--- | ---"))
            XCTAssertEqual(notTable.blocks.first?.kind, kind, line)
            XCTAssertTrue(notTable.blocks.flatMap(\.runs).allSatisfy { $0.table == nil }, line)
        }
    }

    func testInlineOnlyMarkdownKeepsMarksAndPlainTextFallsThrough() throws {
        XCTAssertNil(DocumentMarkdownImporter.document(from: "普通文字\n另一行"))
        let parsed = try XCTUnwrap(DocumentMarkdownImporter.document(from: "**加粗**"))
        XCTAssertEqual(parsed.blocks.first?.kind, .paragraph)
        XCTAssertEqual(parsed.blocks.first?.runs.first?.marks, [.bold])
    }

    func testMarkdownImportsTwoSpaceAndTabNestingAndNonOneStart() throws {
        let markdown = "4. 父项\n  7. 子项\n\t  - 孙项\n  8. 下一子项\n5. 下一父项\n"
        let value = try XCTUnwrap(DocumentMarkdownImporter.document(from: markdown))
        XCTAssertEqual(value.blocks.map(\.indentLevel), [0, 1, 2, 1, 0, 0])
        XCTAssertEqual(value.blocks.map(\.listStart), [4, 7, nil, nil, nil, nil])
        XCTAssertEqual(DocumentListStructure.ordinal(at: 3, in: value.blocks), 8)
        XCTAssertEqual(DocumentListStructure.ordinal(at: 4, in: value.blocks), 5)
        XCTAssertEqual(value.blocks.last?.kind, .paragraph)
    }

    private func imagePNG() throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 4,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    private func block(_ kind: DocumentBlockKind, _ text: String, _ marks: Set<DocumentMark> = []) -> DocumentBlock {
        DocumentBlock(kind: kind, runs: [DocumentRun(text: text, marks: marks)])
    }

    private func list(_ kind: DocumentBlockKind, _ text: String, _ depth: Int,
                      _ start: Int? = nil) -> DocumentBlock {
        DocumentBlock(kind: kind, runs: [DocumentRun(text: text)], indentLevel: depth, listStart: start)
    }
}
