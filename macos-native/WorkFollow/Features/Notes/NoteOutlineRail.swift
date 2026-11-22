import SwiftUI

/// 语雀式笔记大纲栏：编辑器右侧窄栏，列出文档标题层级，随滚动高亮当前
/// 阅读位置，点击跳转。
///
/// 数据链路：标题列表与几何由编辑器 webview 上报（editor.js collectOutline →
/// MilkdownWebView.outlineChanged → DocumentEditorHandle.outline）；活动标题由
/// 原生滚动视口推算（MilkdownWebView.updateViewport → outlineActiveIndex），
/// 跳转直接滚原生 NSScrollView（scrollToOutlineTop），web 不参与。
struct NoteOutlineRail: View {
    let entries: [MilkdownOutlineEntry]
    let activeIndex: Int
    /// 点击跳转：宿主滚动编辑器并点亮该条目（带上下标供跳转直达高亮）。
    var onJump: (MilkdownOutlineEntry, Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.indent")
                    .font(.system(size: 11))
                Text("大纲")
                    .font(WFType.supporting.weight(.medium))
                Spacer(minLength: 0)
                if !entries.isEmpty {
                    Text("\(entries.count)")
                        .font(WFType.caption)
                        .foregroundStyle(WFColors.tertiaryText)
                }
            }
            .foregroundStyle(WFColors.secondaryText)
            .padding(.horizontal, 14)
            // 与编辑器工具条行、AI 栏头部同为 44pt：三列分隔线横向齐平。
            .frame(height: 44)
            Divider()
            if entries.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "text.justify")
                        .font(.system(size: 15))
                    Text("正文还没有标题")
                        .font(WFType.caption)
                }
                .foregroundStyle(WFColors.tertiaryText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("note.outline.empty")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                                row(index: index, entry: entry).id(entry.id)
                            }
                        }
                        .padding(.vertical, 8)
                    }
                    .onChange(of: activeIndex) { _, newIndex in
                        // 跟随阅读位置滚动，长文档的当前节不会溜出可视区。
                        guard entries.indices.contains(newIndex) else { return }
                        withAnimation(.easeOut(duration: 0.16)) {
                            proxy.scrollTo(entries[newIndex].id, anchor: .center)
                        }
                    }
                }
            }
        }
        .frame(width: 190)
        .frame(maxHeight: .infinity)
        .background(WorkfollowReadingSurface())
        .accessibilityIdentifier("note.outline.rail")
    }

    private func row(index: Int, entry: MilkdownOutlineEntry) -> some View {
        let active = index == activeIndex
        return Button { onJump(entry, index) } label: {
            HStack(spacing: 0) {
                Rectangle()
                    .fill(active ? WFColors.accent : Color.clear)
                    .frame(width: 3, height: 15)
                Text(entry.text.isEmpty ? "未命名标题" : entry.text)
                    .font(WFType.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(active ? WFColors.accent : WFColors.secondaryText)
                    .padding(.leading, 9 + CGFloat(min(max(entry.level, 1), 4) - 1) * 12)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(active ? WFColors.selection : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("跳转到：\(entry.text.isEmpty ? "未命名标题" : entry.text)")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
