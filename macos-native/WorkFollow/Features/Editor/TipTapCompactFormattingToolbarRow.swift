import AppKit
import SwiftUI

/// Unified native 34pt formatting toolbar shared across Notes, Task Inspector, Summary, and Floating Editors.
/// Five clean linear groups scroll horizontally when narrow; only `+ 插入` stays pinned on the trailing edge.
struct TipTapCompactFormattingToolbarRow: View {
    @ObservedObject var formatting: TipTapFormattingState
    let documentID: UUID
    var taskMode = false
    var noteInserts = true
    var leadingPadding: CGFloat = 12
    let perform: (TipTapFormattingAction) -> Void
    @State private var panel: Panel?
    @State private var overflow = TipTapToolbarOverflow.defaultValue

    private enum Panel { case paragraph, ink, highlight, alignment, indent, insert }
    private let scrollSpace = "editor-format-toolbar"
    private static let paragraphMenuWidth: CGFloat = 114
    private static let insertWidth: CGFloat = 56
    private static let insertInset: CGFloat = 6
    private static let insertPanelWidth: CGFloat = 276
    private static let insertLeadingColumnWidth: CGFloat = 144

    private var state: TipTapFormattingSnapshot {
        formatting.documentID == documentID ? formatting.snapshot : .transitional
    }

    var body: some View {
        GeometryReader { viewport in
            let trailingWidth = Self.insertWidth + 2 * Self.insertInset + 1
            let scrollWidth = max(0, viewport.size.width - trailingWidth)
            HStack(spacing: 0) {
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        historyGroup
                        separator
                        paragraphMenu
                        separator
                        inlineStyleGroup
                        separator
                        listAndLayoutGroup
                        separator
                        quickBlockGroup
                    }
                    .padding(.leading, leadingPadding)
                    .padding(.trailing, 8)
                    .frame(height: 34)
                    .fixedSize(horizontal: true, vertical: false)
                    .background {
                        GeometryReader { content in
                            let frame = content.frame(in: .named(scrollSpace))
                            Color.clear.preference(key: TipTapToolbarOverflow.self,
                                value: .init(left: frame.minX < -1, right: frame.maxX > scrollWidth + 1))
                        }
                    }
                    .frame(minWidth: scrollWidth, alignment: taskMode ? .leading : .center)
                    .horizontalWheelScroll()
                }
                .coordinateSpace(name: scrollSpace)
                .scrollIndicators(.hidden)
                .onPreferenceChange(TipTapToolbarOverflow.self) { overflow = $0 }
                .overlay { overflowFade.allowsHitTesting(false) }

                Rectangle().fill(WFColors.border.opacity(0.85)).frame(width: 1, height: 15)
                insertMenu
                    .padding(.horizontal, Self.insertInset)
            }
        }
        .frame(height: 34)
        .overlay(alignment: .bottom) {
            Rectangle().fill(WFColors.border).frame(height: 1).allowsHitTesting(false)
        }
        .onChange(of: documentID) { _, _ in if panel != nil { panel = nil } }
        .onChange(of: panel != nil) { _, open in perform(.panel(open)) }
        .onDisappear { if panel != nil { perform(.panel(false)) } }
        .accessibilityIdentifier("editor.formatToolbar")
        .workflowActionAnchor("editor.formatToolbar")
    }

    private var separator: some View {
        Rectangle()
            .fill(WFColors.border.opacity(0.82))
            .frame(width: 1, height: 13)
            .padding(.horizontal, 5)
    }

    // Group 1: Undo / Redo — always first, never hidden inside another menu.
    private var historyGroup: some View {
        HStack(spacing: 1) {
            button("undo", "撤销", "arrow.uturn.backward", enabled: state.canUndo, action: .undo)
            button("redo", "重做", "arrow.uturn.forward", enabled: state.canRedo, action: .redo)
        }
    }

    // Group 2: Paragraph & Heading hierarchy (fixed width prevents horizontal jitter).
    private var paragraphMenu: some View {
        let current = Self.paragraphTitle(for: state.paragraph)
        return BusinessMenu(width: Self.paragraphMenuWidth, title: "段落样式", isPresented: binding(.paragraph)) {
            ForEach(Self.primaryParagraphStyles) { item in
                paragraphOption(item, selected: item.id == state.paragraph)
            }
            Divider()
            ForEach(Self.deepHeadingStyles) { item in
                paragraphOption(item, selected: item.id == state.paragraph)
            }
        } label: {
            HStack(spacing: 4) {
                paragraphGlyph(for: state.paragraph)
                Text(current).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Spacer(minLength: 0)
                chevron
            }
            .padding(.horizontal, 6)
            .frame(width: 80, height: 26)
            .modifier(TipTapToolbarControl(active: panel == .paragraph))
        }
        .accessibilityLabel("段落样式")
        .accessibilityValue(current)
        .disabled(!state.canSetParagraph)
        .workflowActionAnchor("editor.format.paragraph")
    }

    // Group 3: All 8 inline text controls together — zero secondary "Text Styles" menu.
    private var inlineStyleGroup: some View {
        HStack(spacing: 1) {
            button("bold", "粗体", "bold", enabled: state.inlineEditable,
                   active: state.active.contains("bold"), action: .mark("bold"))
            button("italic", "斜体", "italic", enabled: state.inlineEditable,
                   active: state.active.contains("italic"), action: .mark("italic"))
            button("underline", "下划线", "underline", enabled: state.inlineEditable,
                   active: state.active.contains("underline"), action: .mark("underline"))
            button("strike", "删除线", "strikethrough", enabled: state.inlineEditable,
                   active: state.active.contains("strike"), action: .mark("strike"))
            button("code", "行内代码", "chevron.left.forwardslash.chevron.right", symbolSize: 12,
                   enabled: state.inlineEditable, active: state.active.contains("code"), action: .mark("code"))
            colorButton(.ink, panel: .ink)
            colorButton(.highlight, panel: .highlight)
            button("clear", "清除格式", "eraser", enabled: state.inlineEditable, action: .clear)
        }
    }

    // Group 4: Lists, Alignment, Indent — all 3 list types kept together.
    private var listAndLayoutGroup: some View {
        HStack(spacing: 1) {
            button("bulletList", "无序列表", "list.bullet", enabled: state.inlineEditable,
                   active: state.active.contains("bulletList"), action: .insert("bulletList"))
            button("orderedList", "有序列表", "list.number", enabled: state.inlineEditable,
                   active: state.active.contains("orderedList"), action: .insert("orderedList"))
            button("taskList", "检查项", "checklist", enabled: state.inlineEditable,
                   active: state.active.contains("taskList"), action: .insert("taskList"))
            alignmentMenu
            indentMenu
        }
    }

    // Group 5: High-frequency structural inserts (not duplicated inside `+ 插入`).
    private var quickBlockGroup: some View {
        HStack(spacing: 1) {
            button("blockquote", "引用", "text.quote", enabled: state.inlineEditable,
                   active: state.active.contains("blockquote"), action: .insert("blockquote"))
            button("table", "插入表格", "tablecells", enabled: state.inlineEditable, action: .insert("table"))
            button("imageBlock", "插入图片", "photo", enabled: state.inlineEditable, action: .insert("imageBlock"))
            button("link", "添加链接", "link", enabled: state.inlineEditable,
                   active: state.active.contains("link"), action: .link)
        }
    }

    private var alignmentMenu: some View {
        BusinessMenu(width: PopupMetrics.menuWidthTight, title: "段落对齐", isPresented: binding(.alignment)) {
            ForEach(Self.alignments) { item in
                menuOption(item, selected: state.alignment == item.id, action: .align(item.id))
            }
        } label: {
            menuIcon(Self.alignments.first { $0.id == state.alignment }?.symbol ?? "text.alignleft",
                     active: panel == .alignment || (state.alignment != nil && state.alignment != "left"))
        }
        .disabled(state.alignment == nil)
        .accessibilityLabel("段落对齐")
        .hoverTip("段落对齐")
        .workflowActionAnchor("editor.format.alignment")
    }

    private var indentMenu: some View {
        BusinessMenu(width: PopupMetrics.menuWidthTight, title: "缩进", isPresented: binding(.indent)) {
            menuOption(Item("increaseIndent", "增加缩进", "increase.indent"), action: .indent(1))
                .hoverTip("增加缩进（Tab）")
            menuOption(Item("decreaseIndent", "减少缩进", "decrease.indent"), action: .indent(-1))
                .hoverTip("减少缩进（⇧Tab）")
        } label: {
            menuIcon("increase.indent", active: panel == .indent)
        }
        .disabled(!state.canIndent)
        .accessibilityLabel("缩进")
        .hoverTip("缩进")
        .workflowActionAnchor("editor.format.indent")
    }

    // Trailing pinned `+ 插入` menu: compact 2-column visual card grid instead of a tall plain list.
    private var insertMenu: some View {
        let visible = binding(.insert)
        return Button { visible.wrappedValue.toggle() } label: {
            HStack(spacing: 3) {
                Image(systemName: "plus").font(.system(size: 12, weight: .medium))
                Text("插入").font(.system(size: 12, weight: .medium)).fixedSize()
                chevron
            }
            .frame(width: Self.insertWidth, height: 26)
            .modifier(TipTapToolbarControl(active: panel == .insert))
        }
        .buttonStyle(.plain)
        .firstMouseAction { visible.wrappedValue.toggle() }
        .disabled(!state.inlineEditable)
        .accessibilityLabel("插入块")
        .hoverTip("插入更多块")
        .workflowActionAnchor("editor.format.insert")
        .background(AnchoredPropertyPanel(isPresented: visible, width: Self.insertPanelWidth,
                                          placement: .dropdown, title: "插入块") {
            insertGridPanel(close: { visible.wrappedValue = false })
        })
    }

    private func insertGridPanel(close: @escaping () -> Void) -> some View {
        let columns = [
            GridItem(.fixed(Self.insertLeadingColumnWidth), spacing: 6),
            GridItem(.flexible())
        ]
        return VStack(alignment: .leading, spacing: 12) {
            if taskMode {
                insertSection("任务关联", items: Self.taskInserts, columns: columns, tint: WFColors.accent, close: close)
            }
            insertSection("内容块", items: Self.extendedInserts, columns: columns, tint: WFColors.tileBlue, close: close)
            if !taskMode && noteInserts {
                insertSection("排版与高级", items: Self.noteOnlyInserts, columns: columns, tint: WFColors.tileGreen, close: close)
            }
        }
        .padding(12)
    }

    private func insertSection(_ title: String, items: [Item], columns: [GridItem], tint: Color,
                               close: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(WFType.captionStrong)
                .foregroundStyle(WFColors.tertiaryText)
                .padding(.horizontal, 4)
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(items) { item in
                    let active = state.active.contains(item.id)
                    let badgeTint = Self.insertBadgeTint(for: item.id, fallback: tint)
                    Button {
                        close()
                        perform(.insert(item.id))
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: item.symbol)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(badgeTint)
                                .frame(width: 24, height: 24)
                                .background(badgeTint.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                            Text(item.title)
                                .font(.system(size: 12, weight: active ? .semibold : .regular))
                                .foregroundStyle(active ? WFColors.accent : WFColors.text)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 34)
                        .contentShape(Rectangle())
                        .rowHoverBackground(selected: active, cornerRadius: 8)
                    }
                    .buttonStyle(.plain)
                    .workflowActionAnchor("editor.format.option." + item.id)
                }
            }
        }
    }

    private static func insertBadgeTint(for id: String, fallback: Color) -> Color {
        switch id {
        case "codeBlock", "mathBlock", "mermaid": WFColors.tileBlue
        case "callout", "toggle": WFColors.tileYellow
        case "dateChip", "fileCard", "carousel": WFColors.tileGreen
        case "twoColumns", "threeColumns": WFColors.tileCyan
        default: fallback
        }
    }

    @ViewBuilder
    private func paragraphGlyph(for id: String) -> some View {
        if id.hasPrefix("h"), let level = Int(id.dropFirst()), (1...6).contains(level) {
            HStack(alignment: .lastTextBaseline, spacing: 0.5) {
                Text("H").font(.system(size: 12, weight: .semibold))
                Text("\(level)").font(.system(size: 8.5, weight: .semibold))
            }
            .frame(width: 16, height: 15)
        } else {
            Image(systemName: "text.alignleft")
                .font(.system(size: 12, weight: .regular))
                .frame(width: 16, height: 15)
        }
    }

    private func paragraphOption(_ item: Item, selected: Bool) -> some View {
        BusinessMenuOption(item.title, selected: selected, symbol: item.symbol, compact: true) {
            perform(.paragraph(item.id))
        }
            .workflowActionAnchor("editor.format.option." + item.id)
    }

    private func button(_ id: String, _ title: String, _ symbol: String, symbolSize: CGFloat = 13.5,
                        enabled: Bool, active: Bool = false, action: TipTapFormattingAction) -> some View {
        Button { perform(action) } label: {
            Image(systemName: symbol).font(.system(size: symbolSize, weight: .regular))
                .frame(width: 26, height: 26)
                .modifier(TipTapToolbarControl(active: active))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .hoverTip(tooltip(title, for: id))
        .workflowActionAnchor("editor.format." + id)
    }

    private func colorButton(_ axis: TipTapFormattingColorAxis, panel colorPanel: Panel) -> some View {
        TipTapColorSplitButton(axis: axis, selected: state.color(for: axis), palette: formatting.palette,
                               isPresented: binding(colorPanel), perform: perform)
            .disabled(!state.inlineEditable)
    }

    private func menuOption(_ item: Item, selected: Bool = false, action: TipTapFormattingAction) -> some View {
        BusinessMenuOption(item.title, selected: selected, symbol: item.symbol) { perform(action) }
            .workflowActionAnchor("editor.format.option." + item.id)
    }

    private func menuIcon(_ symbol: String, active: Bool) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol).font(.system(size: 13.5, weight: .regular))
            chevron
        }
        .frame(width: 30, height: 26)
        .modifier(TipTapToolbarControl(active: active))
    }

    private var chevron: some View {
        Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .semibold))
    }

    private func binding(_ target: Panel) -> Binding<Bool> {
        Binding(get: { panel == target }, set: { open in
            if open {
                panel = target
            } else if panel == target {
                panel = nil
            }
        })
    }

    private var overflowFade: some View {
        HStack(spacing: 0) {
            if overflow.left {
                LinearGradient(colors: [WFColors.content, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 16)
            }
            Spacer(minLength: 0)
            if overflow.right {
                LinearGradient(colors: [.clear, WFColors.content], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 16)
            }
        }
    }

    private func tooltip(_ title: String, for id: String) -> String {
        guard let shortcut = Self.shortcuts[id] else { return title }
        return "\(title)（\(shortcut)）"
    }

    private static func paragraphTitle(for id: String) -> String {
        if let match = (primaryParagraphStyles + deepHeadingStyles).first(where: { $0.id == id }) {
            return match.title
        }
        return "正文"
    }

    private static let shortcuts = [
        "undo": "⌘Z", "redo": "⇧⌘Z", "bold": "⌘B", "italic": "⌘I", "underline": "⌘U",
        "strike": "⇧⌘X", "code": "⌘E", "link": "⌥⌘K",
        "bulletList": "⇧⌘8", "orderedList": "⇧⌘7", "taskList": "⇧⌘9",
    ]

    private struct Item: Identifiable {
        let id: String
        let title: String
        let symbol: String
        init(_ id: String, _ title: String, _ symbol: String) {
            self.id = id
            self.title = title
            self.symbol = symbol
        }
    }

    private static let primaryParagraphStyles = [
        Item("paragraph", "正文", "text.alignleft"),
        Item("h1", "标题 1", "textformat.size.larger"),
        Item("h2", "标题 2", "textformat.size"),
        Item("h3", "标题 3", "textformat.size.smaller"),
    ]
    private static let deepHeadingStyles = [
        Item("h4", "标题 4", "textformat.size.smaller"),
        Item("h5", "标题 5", "textformat.size.smaller"),
        Item("h6", "标题 6", "textformat.size.smaller"),
    ]
    private static let alignments = [
        Item("left", "左对齐", "text.alignleft"),
        Item("center", "居中对齐", "text.aligncenter"),
        Item("right", "右对齐", "text.alignright"),
    ]
    private static let taskInserts = [
        Item("task.child", "子任务", "list.bullet.indent"),
        Item("task.tags", "标签", "tag"),
        Item("task.relation", "关联任务/笔记", "link"),
        Item("task.diagram", "流程图", "point.3.connected.trianglepath.dotted"),
    ]
    private static let extendedInserts = [
        Item("codeBlock", "代码块", "curlybraces"),
        Item("horizontalRule", "分割线", "minus"),
        Item("callout", "提示卡片", "info.circle"),
        Item("mathBlock", "公式", "x.squareroot"),
        Item("fileCard", "附件", "paperclip"),
    ]
    private static let noteOnlyInserts = [
        Item("toggle", "折叠块", "chevron.right"),
        Item("dateChip", "日期", "calendar"),
        Item("mermaid", "Mermaid 图表", "point.3.connected.trianglepath.dotted"),
        Item("carousel", "轮播", "rectangle.stack"),
        Item("twoColumns", "两栏布局", "rectangle.split.2x1"),
        Item("threeColumns", "三栏布局", "rectangle.split.3x1"),
    ]
}

private struct TipTapColorSplitButton: View {
    let axis: TipTapFormattingColorAxis
    let selected: TipTapFormattingColor?
    let palette: [TipTapFormattingThemeColor]
    @Binding var isPresented: Bool
    let perform: (TipTapFormattingAction) -> Void

    @ObservedObject private var recents = TipTapRecentFormattingColors.shared
    @Environment(\.isEnabled) private var enabled
    @State private var hoveringMain = false
    @State private var hoveringMenu = false

    private var anchor: String { "editor.format." + axis.rawValue }
    private var active: Bool { selected != nil || isPresented }
    private var hovered: Bool { enabled && (hoveringMain || hoveringMenu) }

    var body: some View {
        let choice = recents.defaultColor(for: axis)
        let name = TipTapFormattingPaletteCard.name(for: choice, axis: axis, palette: palette)
        let color = TipTapFormattingPaletteCard.color(for: choice, axis: axis, palette: palette)
        let verb = selected == choice ? "取消" : "应用"
        let shortcut = axis == .highlight ? NoteFormattingShortcut.toggleHighlight.chords.first.map { "，" + $0.label } ?? "" : ""
        HStack(spacing: 0) {
            Button(action: applyDefault) {
                VStack(spacing: 1) {
                    Group {
                        if axis == .ink {
                            Text("A").font(.system(size: 12.5, weight: .medium))
                        } else {
                            Image(systemName: axis.symbol).font(.system(size: 12.5))
                        }
                    }
                    .frame(height: 14)
                    Capsule()
                        .fill(color ?? (axis == .ink ? Color.red : Color.yellow))
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5))
                        .frame(width: 13, height: 2.5)
                }
                .frame(width: 24, height: 26)
                .contentShape(Rectangle())
            }
            .background(hoveringMain && enabled ? WFColors.hover : .clear)
            .onHover { hoveringMain = $0 }
            .firstMouseAction(applyDefault)
            .accessibilityLabel(axis.title)
            .accessibilityValue(name)
            .accessibilityHint("点击" + verb + name)
            .accessibilityAddTraits(selected == choice ? .isSelected : [])
            .hoverTip("\(axis.title)：\(name)（点击\(verb)\(shortcut)）")
            .workflowActionAnchor(anchor)

            Button { isPresented.toggle() } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .semibold))
                    .frame(width: 12, height: 26)
                    .contentShape(Rectangle())
            }
            .background((hoveringMenu && enabled) || isPresented ? WFColors.hover : .clear)
            .onHover { hoveringMenu = $0 }
            .firstMouseAction { isPresented.toggle() }
            .accessibilityLabel("选择" + axis.title)
            .accessibilityAddTraits(isPresented ? .isSelected : [])
            .hoverTip("选择" + axis.title)
            .workflowActionAnchor(anchor + ".menu")
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? WFColors.accent : hovered ? WFColors.text : WFColors.secondaryText)
        .background(active ? WFColors.selection : hovered ? WFColors.hover : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .leading) {
            if hovered || isPresented {
                Rectangle().fill(WFColors.secondaryText.opacity(0.4))
                    .frame(width: 0.5, height: 14).offset(x: 23.75)
                    .allowsHitTesting(false)
            }
        }
        .opacity(enabled ? 1 : 0.34)
        .background(AnchoredPropertyPanel(isPresented: $isPresented, width: PopupMetrics.editorFormattingColorWidth,
                                          placement: .dropdown, title: axis.title) {
            TipTapFormattingPaletteCard(axis: axis, selected: selected, palette: palette) { choice in
                if let choice { recents.record(choice, for: axis) }
                isPresented = false
                perform(.color(axis, choice))
            }
        })
    }

    private func applyDefault() {
        guard enabled else { return }
        isPresented = false
        let choice = recents.defaultColor(for: axis)
        perform(.color(axis, selected == choice ? nil : choice))
    }
}

private struct TipTapToolbarOverflow: PreferenceKey {
    struct Edges: Equatable {
        var left = false
        var right = false
    }
    static let defaultValue = Edges()
    static func reduce(value: inout Edges, nextValue: () -> Edges) { value = nextValue() }
}

private struct TipTapToolbarControl: ViewModifier {
    let active: Bool
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .foregroundStyle(active ? WFColors.accent : hovered ? WFColors.text : WFColors.secondaryText)
            .background(active ? WFColors.selection : hovered && enabled ? WFColors.hover : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .opacity(enabled ? 1 : 0.34)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}
