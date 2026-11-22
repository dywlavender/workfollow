import AppKit
import Markdown
import SwiftUI

struct AIMessageContent: View {
    let text: String

    var body: some View {
        // 按段渲染：富文本段（标题/列表/表格/段落）走 NSAttributedString，
        // 围栏代码块走独立的圆角面板——NSTextView 逐行底色做不出"一整个
        // 代码块"（行间隙与行宽参差都是留白），独立面板才是正解。
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(AIMessageRichText.segments(text).enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .rich(let attributed):
                    AISelectableMessageText(attributed: attributed)
                case .code(let code, let language):
                    AICodeBlockView(code: code, language: language)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("ai.message.body")
    }
}

/// 只读、可选、随内容自适应高度的富文本视图。
///
/// 高度交给 `sizeThatFits`：外层 `ScrollView` 负责滚动，这条消息本身不能
/// 再套一层滚动视图，否则鼠标拖选到视图边缘就会被内部滚动劫持。
private struct AISelectableMessageText: NSViewRepresentable {
    let attributed: NSAttributedString

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        /// 上一次渲染用的源文本与宽度，避免每次布局都重排富文本。
        var renderedText: String?
        var renderedWidth: CGFloat = 0
        var renderedAppearance: NSAppearance.Name?
    }

    func makeNSView(context: Context) -> NativeReadonlyTextView {
        let view = NativeReadonlyTextView()
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.focusRingType = .none
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        // 只读正文不参与光标/拖放，但要把链接点得动。
        view.isAutomaticLinkDetectionEnabled = false
        view.linkTextAttributes = [
            .foregroundColor: WFColors.nsAccent,
            .underlineStyle: 0,
            .cursor: NSCursor.pointingHand
        ]
        return view
    }

    func updateNSView(_ view: NativeReadonlyTextView, context: Context) {
        let appearanceName = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        let width = view.bounds.width
        guard context.coordinator.renderedText != attributed.string
                || context.coordinator.renderedAppearance != appearanceName else { return }
        context.coordinator.renderedText = attributed.string
        context.coordinator.renderedAppearance = appearanceName

        view.textStorage?.setAttributedString(attributed)
        // 换文档后旧选区失效，必须清掉，否则可能提示「选区越界」。
        view.setSelectedRange(NSRange(location: 0, length: 0))
        context.coordinator.renderedWidth = 0
        view.invalidateIntrinsicContentSize()
        _ = width
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeReadonlyTextView,
                      context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        guard let container = nsView.textContainer, let layout = nsView.textLayoutManager else { return nil }
        container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        layout.ensureLayout(for: NSRect(origin: .zero, size: container.containerSize))
        let height = layout.usageBoundsForTextContainer.height
        // 只用「宽度 + 高度」回报，宽度仍由外层 frame 决定。
        return CGSize(width: width, height: ceil(height))
    }

    static func dismantleNSView(_ view: NativeReadonlyTextView, coordinator: Coordinator) {
        view.textStorage?.setAttributedString(NSAttributedString(string: ""))
    }
}

/// 一个「不可编辑但可选中」的 `NSTextView`。
/// 不复用 `NativeTextView`：后者带着整套编辑器状态（工具条、斜杠面板、
/// 标签补全、撤销栈），只读正文用不上，也会让它多背一份文档生命周期。
private final class NativeReadonlyTextView: NSTextView {
    override var acceptsFirstResponder: Bool { true }
    // 只读但仍接受鼠标拖选。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 围栏代码块的独立面板：圆角底色 + 语言标签 + 复制按钮 + 等宽正文。
/// NSTextView 的逐行 run 背色做不出"一整个代码块"（行间隙留白、宽度参差），
/// 独立视图才是唯一能做出块形态的方案。
private struct AICodeBlockView: View {
    let code: String
    let language: String?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                SwiftUI.Text(language ?? "代码")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(WFColors.secondaryText)
                Spacer(minLength: 0)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                } label: {
                    SwiftUI.Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundStyle(WFColors.secondaryText)
                }
                .buttonStyle(.plain)
                .hoverTip("复制代码")
                .accessibilityLabel(copied ? "已复制" : "复制代码")
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 2)

            SwiftUI.Text(code)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color(nsColor: WFColors.nsDocumentText))
                .textSelection(.enabled)
                .lineSpacing(2)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: WFColors.nsCodeFill), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(WFColors.border, lineWidth: 1))
    }
}

// MARK: - Markdown → 富文本

/// 把 AI 回复的 Markdown 渲染成一段 `NSAttributedString`。
///
/// 解析交给 Apple 官方 swift-markdown（CommonMark + GFM 扩展：表格、
/// 删除线、任务列表）。此前是手写的行级切分，任务列表、引用块、嵌套列表
/// 这些 AI 常输出的结构都覆盖不到；换库后行内/块级口径与主流 Markdown
/// 对齐（含未闭合围栏的流式半截代码块）。渲染口径与库无关：围栏代码块
/// 仍拆成独立面板（AICodeBlockView），其余块拼成一条富文本。
///
/// 注意本文件同时 import SwiftUI 与 Markdown：两个模块都导出 `Text`/`Image`/`Table`，
/// 视图代码与节点映射里的 SwiftUI 类型一律带命名空间限定。
enum AIMessageRichText {
    private enum Block {
        case paragraph(String)
        case heading(String, Int)
        case code(String, language: String?)
        case list([Item])
        case quote(String)
        case table([[String]])
        case divider

        struct Item {
            let level: Int
            let marker: String
            var content: String
            /// 任务列表项（GFM `- [ ]`）：nil = 普通项；true = 已勾选。
            var taskDone: Bool? = nil
        }
    }

    /// 消息分段：正文富文本与代码面板分别渲染。
    enum MessageSegment {
        case rich(NSAttributedString)
        case code(code: String, language: String?)
    }

    private static var bodyFont: NSFont { .systemFont(ofSize: 14) }
    private static var codeFont: NSFont { .monospacedSystemFont(ofSize: 12, weight: .regular) }

    private static func headingFont(level: Int) -> NSFont {
        // h3 与正文拉开一档字号，只靠粗细区分会和 14pt 正文糊在一起。
        .systemFont(ofSize: level == 1 ? 20 : level == 2 ? 17 : 15, weight: .semibold)
    }

    /// 先分段再渲染：代码块成为独立面板，其余块拼成一条富文本。
    static func segments(_ text: String) -> [MessageSegment] {
        var runs: [MessageSegment] = []
        var rich: [Block] = []
        func flushRich() {
            guard !rich.isEmpty else { return }
            runs.append(.rich(render(rich, startsMessage: runs.isEmpty)))
            rich = []
        }
        for block in parse(text) {
            if case let .code(code, language) = block {
                flushRich()
                runs.append(.code(code: code, language: language))
            } else {
                rich.append(block)
            }
        }
        flushRich()
        return runs
    }

    static func render(_ text: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var first = true
        for block in parse(text) {
            if case .code = block { continue }   // 代码块由 AICodeBlockView 面板渲染
            if !first { result.append(NSAttributedString(string: "\n")) }
            result.append(render(block, startsMessage: first))
            first = false
        }
        return result
    }

    private static func render(_ blocks: [Block], startsMessage: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for (index, block) in blocks.enumerated() {
            if index > 0 { result.append(NSAttributedString(string: "\n")) }
            result.append(render(block, startsMessage: startsMessage && index == 0))
        }
        return result
    }

    private static func render(_ block: Block, startsMessage: Bool) -> NSAttributedString {
        switch block {
        case let .paragraph(value):
            return spaced(inline(value, font: bodyFont), lineSpacing: 6, before: 0, inner: 0, after: 8)
        case let .heading(value, level):
            let before: CGFloat = level == 1 ? 14 : level == 2 ? 12 : 10
            return spaced(inline(value, font: headingFont(level: level)), lineSpacing: 2,
                          before: startsMessage ? 0 : before, inner: 0, after: 8)
        case let .code(value, _):
            // 分段渲染路径里代码块走独立面板；这条兜底只服务直接 render(text:)。
            let content = NSMutableAttributedString()
            let lines = value.components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                content.append(NSAttributedString(string: line, attributes: [
                    .font: codeFont,
                    .foregroundColor: WFColors.nsDocumentText,
                    .backgroundColor: WFColors.nsCodeFill
                ]))
                if index < lines.count - 1 { content.append(NSAttributedString(string: "\n")) }
            }
            return spaced(content, lineSpacing: 2, before: startsMessage ? 0 : 2,
                          inner: 0, after: 10, headIndent: 6)
        case let .list(items):
            return listContent(items, startsMessage: startsMessage)
        case let .quote(value):
            // 引用块：行首一道竖线字形 + 次级正文字色。NSTextView 画不出真
            // 左边框，用竖线字符充当；正文缩进由 tab 位与悬挂缩进共同承担。
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 6
            style.paragraphSpacingBefore = startsMessage ? 0 : 2
            style.paragraphSpacing = 8
            style.firstLineHeadIndent = 0
            style.headIndent = 12
            style.tabStops = [NSTextTab(textAlignment: .left, location: 12)]
            let result = NSMutableAttributedString()
            result.append(NSAttributedString(string: "▍\t", attributes: [
                .font: bodyFont,
                .foregroundColor: WFColors.nsAccent
            ]))
            result.append(inline(value, font: bodyFont, color: .secondaryLabelColor))
            result.addAttribute(.paragraphStyle, value: style,
                                range: NSRange(location: 0, length: result.length))
            return result
        case let .table(rows):
            // 表格在单个文本视图里没有真列宽，用制表符分隔保证可读且可整段选中；
            // 首行当表头：半粗 + 底色，扫一眼分得开。
            let content = NSMutableAttributedString()
            for (index, row) in rows.enumerated() {
                let header = index == 0
                var attributes: [NSAttributedString.Key: Any] = [
                    .font: header ? weight(bodyFont, .semibold) : bodyFont,
                    .foregroundColor: WFColors.nsDocumentText
                ]
                if header { attributes[.backgroundColor] = WFColors.nsCodeFill }
                content.append(NSAttributedString(
                    string: row.joined(separator: "    "), attributes: attributes))
                if index < rows.count - 1 { content.append(NSAttributedString(string: "\n")) }
            }
            return spaced(content, lineSpacing: 4, before: startsMessage ? 0 : 2,
                          inner: 0, after: 10)
        case .divider:
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineSpacing = 2
            paragraph.paragraphSpacingBefore = startsMessage ? 0 : 4
            paragraph.paragraphSpacing = 8
            return NSAttributedString(string: "———", attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph
            ])
        }
    }

    /// 列表项逐条渲染：悬挂缩进（marker 在外、正文对齐到 tab 位），嵌套按层缩进。
    private static func listContent(_ items: [Block.Item], startsMessage: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for (index, item) in items.enumerated() {
            if index > 0 { result.append(NSAttributedString(string: "\n")) }
            let base = CGFloat(min(item.level, 3)) * 14
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 5
            style.firstLineHeadIndent = base
            style.headIndent = base + 14
            style.tabStops = [NSTextTab(textAlignment: .left, location: base + 14)]
            style.paragraphSpacingBefore = index == 0 && startsMessage ? 0 : 2
            style.paragraphSpacing = index == items.count - 1 ? 8 : 2
            let start = result.length
            // 任务勾选框着色：已完成强调色、未完成次级灰，普通 marker 用正文色。
            let markerColor: NSColor
            switch item.taskDone {
            case .some(true): markerColor = WFColors.nsAccent
            case .some(false): markerColor = .secondaryLabelColor
            case .none: markerColor = WFColors.nsDocumentText
            }
            result.append(NSAttributedString(string: item.marker + "\t", attributes: [
                .font: bodyFont,
                .foregroundColor: markerColor
            ]))
            result.append(inline(item.content, font: bodyFont))
            // 段落样式必须铺满整段（含续行），只挂在 marker 上排版不可靠。
            result.addAttribute(.paragraphStyle, value: style,
                                range: NSRange(location: start, length: result.length - start))
        }
        return result
    }

    /// 给整块内容逐段落挂段落属性：块间距全走 `paragraphStyle`，块与块之间
    /// 不再只靠一个裸 `\n` 挤在一起。注意 AppKit 里相邻两段的间距是
    /// 上一段 `paragraphSpacing` + 下一段 `paragraphSpacingBefore` 相加。
    ///
    /// - `before` 块首段上方留白（首块由调用方压成 0，消息顶部不留空）
    /// - `inner` 块内段落之间的留白（代码块/表格行要贴紧，取 0）
    /// - `after` 末段下方留白
    private static func spaced(_ content: NSAttributedString, lineSpacing: CGFloat,
                               before: CGFloat, inner: CGFloat, after: CGFloat,
                               headIndent: CGFloat = 0) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: content)
        let ns = result.string as NSString
        guard ns.length > 0 else { return result }
        var paragraphRanges: [NSRange] = []
        var start = 0
        for index in 0..<ns.length where ns.character(at: index) == unichar(0x0A) {
            paragraphRanges.append(NSRange(location: start, length: index - start))
            start = index + 1
        }
        paragraphRanges.append(NSRange(location: start, length: ns.length - start))
        for (index, range) in paragraphRanges.enumerated() where range.length > 0 {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = lineSpacing
            style.paragraphSpacingBefore = index == 0 ? before : inner
            style.paragraphSpacing = index == paragraphRanges.count - 1 ? after : inner
            if headIndent > 0 {
                style.firstLineHeadIndent = headIndent
                style.headIndent = headIndent
            }
            result.addAttribute(.paragraphStyle, value: style, range: range)
        }
        return result
    }

    /// 行内 Markdown → 字体/删除线/链接。
    ///
    /// `AttributedString(markdown:)` 只产出 `inlinePresentationIntent` 标记，
    /// AppKit 不会据此自动换字体，所以这里把掩码解释成真实属性。
    private static func inline(_ source: String, font: NSFont,
                               color: NSColor = WFColors.nsDocumentText) -> NSAttributedString {
        guard let parsed = try? AttributedString(
            markdown: source,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return plain(source, font: font, color: color)
        }
        let result = NSMutableAttributedString()
        for run in parsed.runs {
            let piece = String(parsed[run.range].characters)
            guard !piece.isEmpty else { continue }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color
            ]
            var resolved = font
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.stronglyEmphasized) { resolved = weight(font, .semibold) }
                if intent.contains(.emphasized) { resolved = italicize(resolved) }
                if intent.contains(.code) { resolved = .monospacedSystemFont(ofSize: font.pointSize - 2, weight: .regular) }
                if intent.contains(.strikethrough) {
                    attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
            }
            attributes[.font] = resolved
            if let link = run.link {
                attributes[.link] = link
                attributes[.foregroundColor] = WFColors.nsAccent
            }
            result.append(NSAttributedString(string: piece, attributes: attributes))
        }
        if result.length == 0 { return plain(source, font: font, color: color) }
        return result
    }

    private static func plain(_ source: String, font: NSFont,
                              color: NSColor = WFColors.nsDocumentText) -> NSAttributedString {
        NSAttributedString(string: source, attributes: [
            .font: font,
            .foregroundColor: color
        ])
    }

    private static func weight(_ font: NSFont, _ weight: NSFont.Weight) -> NSFont {
        NSFontManager.shared.convert(font, toHaveTrait: weight == .semibold ? .boldFontMask : [])
    }

    private static func italicize(_ font: NSFont) -> NSFont {
        NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
    }

    // MARK: 分块

    /// 顶层块解析：swift-markdown 负责 CommonMark + GFM（表格/删除线/任务
    /// 列表）解析，本函数只做 AST → Block 的降维映射。行内内容用 `format()`
    /// 还原成 Markdown 源文（正确转义），再由 `inline(_:)` 统一渲染字体/链接。
    /// 关掉 smart 引号/破折号转换，保证复制出的正文与源文逐字一致。
    private static func parse(_ text: String) -> [Block] {
        let document = Document(parsing: text, options: [.disableSmartOpts])
        var result: [Block] = []
        for node in document.children {
            append(node, to: &result)
        }
        return result
    }

    private static func append(_ node: Markup, to result: inout [Block]) {
        switch node {
        case let paragraph as Paragraph:
            result.append(.paragraph(blockText(paragraph)))
        case let heading as Heading:
            result.append(.heading(inlineSource(heading.children), heading.level))
        case let codeBlock as CodeBlock:
            // 围栏/缩进代码块；围栏行上的语言标注在 language。围栏代码的
            // 内容以换行结尾，渲染前削掉，与旧口径一致。
            let language = codeBlock.language.flatMap { $0.isEmpty ? nil : $0 }
            result.append(.code(codeBlock.code.trimmingCharacters(in: .newlines),
                                language: language))
        case let bullet as UnorderedList:
            result.append(.list(listItems(of: bullet, baseLevel: 0, ordered: false)))
        case let ordered as OrderedList:
            result.append(.list(listItems(of: ordered, baseLevel: 0, ordered: true)))
        case let quote as BlockQuote:
            let content = quote.children.map { blockText($0) }.joined(separator: "\n")
            if !content.isEmpty { result.append(.quote(content)) }
        case let table as Markdown.Table:
            result.append(.table(tableRows(table)))
        case is ThematicBreak:
            result.append(.divider)
        case let html as HTMLBlock:
            // AI 回复里偶见的裸 HTML（<br> 等）按原样当正文渲染，与旧口径一致。
            result.append(.paragraph(blockText(html)))
        default:
            break
        }
    }

    /// 行内节点还原成 Markdown 源文；`format()` 会正确转义特殊字符，
    /// `inline(_:)` 再解释一遍字体/链接，不丢任何一层语义。
    private static func inlineSource(_ nodes: any Sequence<Markup>) -> String {
        nodes.map { cleanText($0) }.joined()
    }

    /// 块级/行内内容还原成 Markdown 源文。
    ///
    /// 直接对树内节点调 `format()` 会带上祖先上下文：引用里的段落返回
    /// `> 引用内容`，列表项里的段落带前导空格，文档里靠后的块还会被补上
    /// `\n\n` 分隔符——formatter 自己的表格单元格实现也是先把节点
    /// `detachedFromParent` 摘出来再打印。摘出后一律干净；trim 只兜底
    /// 清掉块级首尾空白（不承载语义）。
    private static func cleanText(_ node: Markup) -> String {
        node.detachedFromParent.format().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 块级内容还原成 Markdown 源文（见 cleanText 的上下文说明）。
    private static func blockText(_ node: Markup) -> String {
        cleanText(node)
    }

    /// 拍平嵌套列表：level 决定缩进档位（每档 14pt，封顶 3 层）。
    /// 任务列表（GFM `- [ ]`）把勾选状态落回 item；有序列表按出现顺序编号。
    private static func listItems(of list: Markup, baseLevel: Int, ordered: Bool) -> [Block.Item] {
        var items: [Block.Item] = []
        for (index, child) in list.children.enumerated() {
            guard let item = child as? ListItem else { continue }
            let content = item.children
                .filter { !($0 is UnorderedList) && !($0 is OrderedList) }
                .map { blockText($0) }
                .joined(separator: "\n")
            let marker: String
            switch item.checkbox {
            case .checked: marker = "☑"
            case .unchecked: marker = "☐"
            default: marker = ordered ? "\(index + 1)." : "•"
            }
            items.append(Block.Item(level: min(baseLevel, 3), marker: marker,
                                    content: content,
                                    taskDone: item.checkbox.map { $0 == .checked }))
            for nested in item.children where nested is UnorderedList || nested is OrderedList {
                items.append(contentsOf: listItems(of: nested, baseLevel: baseLevel + 1,
                                                   ordered: nested is OrderedList))
            }
        }
        return items
    }

    /// GFM 表格 → 行数组（表头 + 数据行）；列对齐交给渲染层统一处理。
    /// 0.9 版把表格类型收进 `Table` 命名空间：head 是单行，body 里才是 Row。
    private static func tableRows(_ table: Markdown.Table) -> [[String]] {
        func cellText(_ cell: Markdown.Table.Cell) -> String {
            cell.children.map { cleanText($0) }.joined()
        }
        var rows: [[String]] = []
        let headCells = table.head.children.compactMap { $0 as? Markdown.Table.Cell }
            .map(cellText)
        rows.append(headCells)
        for child in table.body.children {
            guard let row = child as? Markdown.Table.Row else { continue }
            rows.append(row.children.compactMap { $0 as? Markdown.Table.Cell }.map(cellText))
        }
        return rows
    }
}
