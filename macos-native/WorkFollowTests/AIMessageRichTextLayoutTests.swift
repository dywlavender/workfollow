import AppKit
import XCTest
@testable import WorkFollow

/// AI 回复正文的块级排版：间距、代码底色、列表悬挂缩进、表头。
///
/// 回归背景：块与块之间原来只靠一个裸 `\n` 连接，段落/标题/代码块挤成一
/// 面字墙（对齐 ChatGPT / Claude 的消息排版口径后收口）。
final class AIMessageRichTextLayoutTests: XCTestCase {
    private func paragraphStyle(_ rendered: NSAttributedString, of needle: String) throws -> NSParagraphStyle {
        let range = (rendered.string as NSString).range(of: needle)
        XCTAssertNotEqual(range.location, NSNotFound, "正文里应能找到 \(needle)")
        return try XCTUnwrap(rendered.attributes(at: range.location, effectiveRange: nil)[.paragraphStyle]
            as? NSParagraphStyle)
    }

    /// 段落之间要有真实间距（首段 paragraphSpacing 8、末段之前不留顶部空）。
    func testParagraphSpacing() throws {
        let rendered = AIMessageRichText.render("第一段正文。\n\n第二段正文。")
        let first = try paragraphStyle(rendered, of: "第一段")
        XCTAssertEqual(first.paragraphSpacing, 8, accuracy: 0.5)
        XCTAssertEqual(first.paragraphSpacingBefore, 0, "消息顶部不应多出空隙")
        XCTAssertEqual(first.lineSpacing, 6)
        let second = try paragraphStyle(rendered, of: "第二段")
        XCTAssertEqual(second.paragraphSpacing, 8, accuracy: 0.5)
    }

    /// 标题前留白要大于后留白，和正文拉开层级。
    func testHeadingSpacing() throws {
        let rendered = AIMessageRichText.render("第一段正文。\n\n## 标题\n\n后续正文。")
        let heading = try paragraphStyle(rendered, of: "标题")
        XCTAssertEqual(heading.paragraphSpacingBefore, 12, accuracy: 0.5)
        XCTAssertEqual(heading.paragraphSpacing, 8, accuracy: 0.5)
        // h3 与正文拉开一档字号，不再与 14pt 正文同号。
        let h3 = AIMessageRichText.render("### 小标题")
        let h3Range = (h3.string as NSString).range(of: "小标题")
        XCTAssertNotEqual(h3Range.location, NSNotFound)
        let font = try XCTUnwrap(h3.attributes(at: h3Range.location,
                                              effectiveRange: nil)[.font] as? NSFont)
        XCTAssertEqual(font.pointSize, 15)
    }

    /// 代码块不再走富文本渲染：分段层把整块围栏代码抽成独立面板段
    /// （圆角底色 + 语言标签 + 复制按钮由 AICodeBlockView 承担）。
    func testCodeBlockBecomesStandaloneSegment() throws {
        let segments = AIMessageRichText.segments("说明正文。\n\n```swift\nlet a = 1\nlet b = 2\n```")
        XCTAssertEqual(segments.count, 2, "正文段 + 代码段")
        guard case let .code(code, language) = segments[1] else {
            XCTFail("第二段应为代码段"); return
        }
        XCTAssertEqual(language, "swift")
        XCTAssertEqual(code, "let a = 1\nlet b = 2")
        // 富文本渲染不再包含代码行（代码行已移出，避免逐行色块）
        let rendered = AIMessageRichText.render("说明正文。\n\n```swift\nlet a = 1\nlet b = 2\n```")
        XCTAssertNil(rendered.string.range(of: "let a = 1"), "代码行已移出富文本渲染")
    }

    /// 列表要悬挂缩进：marker 在外、正文对齐到 tab 位，续行归并进上一项。
    func testListHangingIndent() throws {
        let rendered = AIMessageRichText.render("- 项一\n- 项二\n  续行内容")
        XCTAssertTrue(rendered.string.contains("•\t项一"), "marker 与正文之间应是制表符")
        let item = try paragraphStyle(rendered, of: "项一")
        XCTAssertEqual(item.firstLineHeadIndent, 0)
        XCTAssertEqual(item.headIndent, 14)
        XCTAssertTrue(rendered.string.contains("续行内容"), "缩进续行应保留")
    }

    /// 表格首行当表头：半粗 + 底色。
    func testTableHeaderEmphasis() throws {
        let rendered = AIMessageRichText.render("| 名称 | 数量 |\n|---|---|\n| 甲 | 2 |")
        let headerRange = (rendered.string as NSString).range(of: "名称")
        XCTAssertNotEqual(headerRange.location, NSNotFound)
        let font = try XCTUnwrap(rendered.attributes(at: headerRange.location,
                                                    effectiveRange: nil)[.font] as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: font).contains(.boldFontMask), "表头应半粗")
        XCTAssertNotNil(rendered.attributes(at: headerRange.location,
                                           effectiveRange: nil)[.backgroundColor], "表头应有底色")
    }

    /// 空正文与纯空白不崩、不产出内容。
    func testEmptyAndBlankAreSafe() {
        XCTAssertEqual(AIMessageRichText.render("").length, 0)
        XCTAssertEqual(AIMessageRichText.render("   \n\n  ").length, 0)
    }

    /// 任务列表（GFM `- [ ]`）：勾选框落成真实字形，语法符号不残留。
    func testTaskListRendersCheckboxes() throws {
        let rendered = AIMessageRichText.render("- [ ] 待办甲\n- [x] 待办乙")
        XCTAssertTrue(rendered.string.contains("☐\t待办甲"), "未勾项应是 ☐")
        XCTAssertTrue(rendered.string.contains("☑\t待办乙"), "已勾项应是 ☑")
        XCTAssertFalse(rendered.string.contains("[ ]"), "任务语法不应留在正文里")
        XCTAssertFalse(rendered.string.contains("[x]"), "任务语法不应留在正文里")
    }

    /// 引用块：行首竖线 + 内容缩进，`>` 语法符号不残留。
    func testBlockquoteRendersBarAndIndent() throws {
        let rendered = AIMessageRichText.render("> 引用内容")
        XCTAssertTrue(rendered.string.contains("▍\t引用内容"), "引用块应有行首竖线")
        XCTAssertFalse(rendered.string.contains("> 引用"), "引用语法不应留在正文里")
    }

    /// 流式输出中的未闭合围栏要立即落成代码面板（不能等闭合才显示）。
    func testUnclosedFenceBecomesCodePanel() throws {
        let segments = AIMessageRichText.segments("先说结论：\n\n```swift\nlet a = 1")
        XCTAssertEqual(segments.count, 2)
        guard case let .code(code, language) = segments[1] else {
            XCTFail("半截围栏也应成为代码段"); return
        }
        XCTAssertEqual(language, "swift")
        XCTAssertEqual(code, "let a = 1")
    }

    /// 嵌套列表按层缩进：内层 marker 缩进一档。
    func testNestedListIndent() throws {
        let rendered = AIMessageRichText.render("- 甲\n  - 乙")
        XCTAssertTrue(rendered.string.contains("•\t甲"))
        XCTAssertTrue(rendered.string.contains("•\t乙"))
        let nested = try paragraphStyle(rendered, of: "乙")
        XCTAssertEqual(nested.firstLineHeadIndent, 14)
        XCTAssertEqual(nested.headIndent, 28)
    }

    /// 显式 markdown 链接要落成真链接属性（NSTextView 据此可点开）。
    func testMarkdownLinkBecomesLink() throws {
        let rendered = AIMessageRichText.render("参考 [文档](https://example.com/doc) 一眼")
        let range = (rendered.string as NSString).range(of: "文档")
        XCTAssertNotEqual(range.location, NSNotFound)
        XCTAssertNotNil(rendered.attribute(.link, at: range.location, effectiveRange: nil),
                        "链接文字应带 .link 属性")
    }

    /// 删除线（GFM `~~`）落成真实的删除线属性。
    func testStrikethroughBecomesAttribute() throws {
        let rendered = AIMessageRichText.render("这句~~已作废~~请忽略")
        let range = (rendered.string as NSString).range(of: "已作废")
        XCTAssertNotEqual(range.location, NSNotFound)
        let style = rendered.attribute(.strikethroughStyle, at: range.location, effectiveRange: nil)
        XCTAssertNotNil(style, "删除线文字应带 strikethroughStyle")
        XCTAssertFalse(rendered.string.contains("~~"), "删除线语法不应留在正文里")
    }
}
