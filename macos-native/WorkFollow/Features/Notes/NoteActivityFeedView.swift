import AppKit
import SwiftUI

/// 右侧沉浸式「笔记动态」时间轴画布：按日聚合今天 / 近 7 天 / 本周 / 近 30 天内
/// 在各篇笔记里净新增或改动的段落，支持点击片段直达原段落与一键复制/带入周报。
///
/// 性能原则（120fps 顺滑滚动）：
/// - 扁平化 `LazyVStack` 按单张卡片懒加载，避免一整天一次性实例化；
/// - 零嵌套 `.fixedSize`、零列表内 `WFGlassSurface` 实时模糊、零卡片级 SwiftUI `.onHover` 状态重绘；
/// - 时间轴纵线与片段竖条通过 `.overlay/.background` 贴合绘制，单次布局即可无缝贯通。
struct NoteActivityFeedView: View {
    @ObservedObject var notes: NotesWorkspaceModel
    @ObservedObject private var floatingNotes = FloatingNoteWindowController.shared
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.workfollowBackgroundTheme) private var backgroundTheme

    var compact: Bool = false
    var onBack: () -> Void = {}
    var onOpenNote: (UUID) -> Void
    var onRevealSnippet: (UUID, UUID?, String) -> Void

    @AppStorage("notes.activity.range") private var rangeRaw = NoteActivityRange.today.rawValue
    @State private var groups: [NoteActivityDayGroup] = []
    @State private var rows: [TimelineRow] = []
    @State private var totalNotes = 0
    @State private var totalSnippets = 0
    @State private var loading = false
    @State private var expandedEntries: Set<UUID> = []
    @State private var copied = false
    @Namespace private var rangeNamespace

    private enum TimelineRow: Identifiable {
        case dayHeader(dayStart: Date, title: String, subtitle: String, count: Int, isFirstGroup: Bool)
        case entry(NoteActivityEntry, highlightDot: Bool, isFirstInDay: Bool, isLastInDay: Bool)

        var id: String {
            switch self {
            case .dayHeader(let day, _, _, _, _): "day-\(day.timeIntervalSince1970)"
            case .entry(let entry, _, _, _): "entry-\(entry.noteID.uuidString)"
            }
        }
    }

    private var range: NoteActivityRange {
        NoteActivityRange(rawValue: rangeRaw) ?? .today
    }

    private var rangeBinding: Binding<NoteActivityRange> {
        Binding(get: { range }, set: { rangeRaw = $0.rawValue })
    }

    private var cardFill: Color {
        backgroundTheme.isThemed ? WFColors.panelFill.opacity(0.84) : WFColors.panelFill
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.6)
            if loading && rows.isEmpty {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在整理笔记动态…")
                        .font(WFType.supporting)
                        .foregroundStyle(WFColors.secondaryText)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            switch row {
                            case .dayHeader(_, let title, let subtitle, let count, let isFirstGroup):
                                dayHeader(title: title, subtitle: subtitle, count: count)
                                    .padding(.top, isFirstGroup ? 0 : 22)
                                    .padding(.bottom, 10)
                            case .entry(let entry, let highlightDot, let isFirstInDay, let isLastInDay):
                                NoteActivityTimelineItem(
                                    entry: entry,
                                    highlightDot: highlightDot,
                                    isFirstInDay: isFirstInDay,
                                    isLastInDay: isLastInDay,
                                    isFloating: floatingNotes.isOpen(entry.noteID),
                                    isExpanded: expandedEntries.contains(entry.noteID),
                                    cardFill: cardFill,
                                    onToggleExpand: {
                                        if expandedEntries.contains(entry.noteID) {
                                            expandedEntries.remove(entry.noteID)
                                        } else {
                                            expandedEntries.insert(entry.noteID)
                                        }
                                    },
                                    onOpenNote: { onOpenNote(entry.noteID) },
                                    onOpenFloating: {
                                        if floatingNotes.isOpen(entry.noteID) {
                                            floatingNotes.bringToFront(noteID: entry.noteID)
                                        } else {
                                            floatingNotes.open(noteID: entry.noteID)
                                        }
                                    },
                                    onRevealSnippet: { snippet in
                                        onRevealSnippet(entry.noteID, snippet.blockID, snippet.text)
                                    }
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 24)
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .compactScrollbars()
            }
        }
        .accessibilityIdentifier("note.activityFeed")
        .task(id: ReloadKey(range: range, revision: notes.revision)) {
            await reload()
        }
    }

    private struct ReloadKey: Equatable {
        let range: NoteActivityRange
        let revision: Int
    }

    private func reload() async {
        let currentRevision = notes.revision
        if let cached = notes.cachedActivityGroups(for: range) {
            applyGroups(cached)
            loading = false
            return
        }
        loading = true
        let snapshotNotes = notes.notes
        let folderPath: (String) -> [String] = { notes.folderPath(named: $0) }
        let createdAt: (UUID) -> Date? = { notes.createdAt(for: $0) }
        let now = notes.currentClock
        let calendar = notes.calendar
        let historyStore = environment.noteHistoryStore
        let built = await NoteActivityBuilder.build(
            notes: snapshotNotes,
            folderPath: folderPath,
            createdAt: createdAt,
            range: range,
            now: now,
            calendar: calendar,
            historyStore: historyStore
        )
        guard !_Concurrency.Task.isCancelled else { return }
        notes.storeActivityGroups(built, for: range, revision: currentRevision)
        applyGroups(built)
        loading = false
    }

    private func applyGroups(_ built: [NoteActivityDayGroup]) {
        groups = built
        var nextRows: [TimelineRow] = []
        var noteCount = 0
        var snippetCount = 0
        for (groupIndex, group) in built.enumerated() {
            nextRows.append(.dayHeader(
                dayStart: group.dayStart,
                title: group.title,
                subtitle: group.subtitle,
                count: group.entries.count,
                isFirstGroup: groupIndex == 0
            ))
            for (entryIndex, entry) in group.entries.enumerated() {
                noteCount += 1
                snippetCount += entry.snippets.count
                nextRows.append(.entry(
                    entry,
                    highlightDot: groupIndex == 0 && entryIndex == 0,
                    isFirstInDay: entryIndex == 0,
                    isLastInDay: entryIndex == group.entries.count - 1
                ))
            }
        }
        rows = nextRows
        totalNotes = noteCount
        totalSnippets = snippetCount
    }

    // MARK: - 顶栏

    private var headerBar: some View {
        HStack(spacing: 12) {
            if compact {
                Button(action: onBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(WFColors.secondaryText)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                        .rowHoverBackground(selected: false, cornerRadius: 6)
                }
                .buttonStyle(.plain)
                .hidesSystemFocusEffect()
                .hoverTip("返回笔记列表")
            }

            NoteHistoryNavButtons(notes: notes) { offset in
                environment.moveNoteVisit(by: offset)
            }

            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(WFColors.accent)
                    .frame(width: 26, height: 26)
                    .background(WFColors.selection, in: RoundedRectangle(cornerRadius: 7))

                Text("笔记动态")
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(WFColors.text)
            }

            rangePicker

            Spacer(minLength: 8)

            if totalNotes > 0 {
                Text("\(totalNotes) 篇 · \(totalSnippets) 段")
                    .font(WFType.caption)
                    .foregroundStyle(WFColors.tertiaryText)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            Button {
                copyMarkdown()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                    Text(copied ? "已复制" : "复制动态")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(copied ? WFColors.accent : WFColors.secondaryText)
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(copied ? WFColors.selection : WFColors.hover)
                )
            }
            .buttonStyle(.plain)
            .hidesSystemFocusEffect()
            .disabled(groups.isEmpty)
            .opacity(groups.isEmpty ? 0.45 : 1)
            .hoverTip("复制为结构化 Markdown，方便粘贴到周报或复盘")

            Button {
                createSummaryNote()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "doc.badge.plus")
                        .font(.system(size: 11, weight: .medium))
                    Text("生成总结笔记")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(WFColors.accent)
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(WFColors.selection, in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .hidesSystemFocusEffect()
            .disabled(groups.isEmpty)
            .opacity(groups.isEmpty ? 0.45 : 1)
            .hoverTip("把当前动态一键生成为结构化周报/总结笔记并打开编辑")
        }
        .padding(.horizontal, 18)
        .frame(height: 48)
    }

    private var rangePicker: some View {
        HStack(spacing: 2) {
            ForEach(NoteActivityRange.allCases) { item in
                let selected = range == item
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        rangeBinding.wrappedValue = item
                    }
                } label: {
                    Text(item.rawValue)
                        .font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? WFColors.text : WFColors.secondaryText)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(WFColors.segmentedThumbFill)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                                    )
                                    .shadow(color: Color.black.opacity(0.08), radius: 2, y: 1)
                                    .matchedGeometryEffect(id: "noteActivityRange", in: rangeNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hidesSystemFocusEffect()
                .accessibilityIdentifier("note.activity.range.\(item.rawValue)")
            }
        }
        .padding(2.5)
        .background(WFColors.quickAddIdleFill, in: RoundedRectangle(cornerRadius: 8))
    }

    private func dayHeader(title: String, subtitle: String, count: Int) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(WFColors.text)
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(WFColors.tertiaryText)
            Rectangle()
                .fill(WFColors.border.opacity(0.65))
                .frame(height: 0.5)
            Text("\(count) 篇")
                .font(WFType.caption)
                .foregroundStyle(WFColors.tertiaryText)
                .monospacedDigit()
        }
    }

    // MARK: - 空状态

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(WFColors.tertiaryText)
            VStack(spacing: 5) {
                Text("\(range.rawValue)还没有笔记改动")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(WFColors.text)
                Text("你在任意项目或主题笔记中新增的段落，都会自动按时间归集到这里。")
                    .font(WFType.supporting)
                    .foregroundStyle(WFColors.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            HStack(spacing: 8) {
                if range == .today {
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) { rangeRaw = NoteActivityRange.lastSevenDays.rawValue }
                    } label: {
                        Text("查看近 7 天动态")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(WFColors.accent)
                            .padding(.horizontal, 12)
                            .frame(height: 28)
                            .background(WFColors.selection, in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    let id = notes.create(folder: NoteFolderTree.unfiledName, title: "")
                    onOpenNote(id)
                } label: {
                    Text("新建笔记")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(WFColors.secondaryText)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(WFColors.hover, in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func copyMarkdown() {
        let markdown = NoteActivityBuilder.markdownExport(groups: groups, range: range)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        copied = true
        environment.feedback.show(FeedbackEvent(kind: .success, message: "已复制「\(range.rawValue)」笔记动态"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { copied = false }
    }

    private func createSummaryNote() {
        guard !groups.isEmpty else { return }
        let title = NoteActivityBuilder.summaryNoteTitle(range: range, now: notes.currentClock)
        let folder = NoteActivityBuilder.preferredSummaryFolder(in: notes.folders)
        let document = NoteActivityBuilder.summaryDocument(groups: groups, range: range)
        let newID = notes.create(folder: folder, title: title, document: document, select: false)
        onOpenNote(newID)
        environment.feedback.show(FeedbackEvent(kind: .success, message: "已生成「\(title)」并存入「\(folder)」"))
    }
}

private struct NoteActivityTimelineItem: View {
    let entry: NoteActivityEntry
    let highlightDot: Bool
    let isFirstInDay: Bool
    let isLastInDay: Bool
    let isFloating: Bool
    let isExpanded: Bool
    let cardFill: Color
    let onToggleExpand: () -> Void
    let onOpenNote: () -> Void
    let onOpenFloating: () -> Void
    let onRevealSnippet: (NoteActivitySnippet) -> Void

    private let previewLimit = 4

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private var visibleSnippets: ArraySlice<NoteActivitySnippet> {
        isExpanded ? entry.snippets[...] : entry.snippets.prefix(previewLimit)
    }

    private var hiddenCount: Int {
        max(0, entry.snippets.count - previewLimit)
    }

    var body: some View {
        cardContent
            .padding(.leading, 27)
            .padding(.bottom, isLastInDay ? 0 : 12)
            .background(alignment: .topLeading) {
                timelineRail
            }
    }

    private var timelineRail: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(isFirstInDay ? Color.clear : WFColors.border.opacity(0.85))
                .frame(width: 1, height: 18)
            ZStack {
                if highlightDot {
                    Circle()
                        .fill(WFColors.accent.opacity(0.18))
                        .frame(width: 13, height: 13)
                    Circle()
                        .fill(WFColors.accent)
                        .frame(width: 7, height: 7)
                } else {
                    Circle()
                        .fill(WFColors.content)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().strokeBorder(WFColors.secondaryText.opacity(0.45), lineWidth: 1.25))
                }
            }
            .frame(width: 13, height: 13)
            Rectangle()
                .fill(isLastInDay ? Color.clear : WFColors.border.opacity(0.85))
                .frame(width: 1)
                .frame(maxHeight: .infinity)
        }
        .frame(width: 13)
        .allowsHitTesting(false)
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            cardHeader
            if !entry.snippets.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(visibleSnippets) { snippet in
                        NoteActivitySnippetRow(
                            snippet: snippet,
                            isFallback: entry.isFallbackSummary,
                            onTap: { onRevealSnippet(snippet) }
                        )
                    }
                }
                if hiddenCount > 0 {
                    Button(action: onToggleExpand) {
                        HStack(spacing: 4) {
                            Text(isExpanded ? "收起片段" : "展开其余 \(hiddenCount) 段")
                                .font(.system(size: 11.5, weight: .medium))
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .foregroundStyle(WFColors.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                        .rowHoverBackground(selected: false, cornerRadius: 5)
                    }
                    .buttonStyle(.plain)
                    .hidesSystemFocusEffect()
                }
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(WFColors.border.opacity(0.85), lineWidth: 0.5)
        }
    }

    private var cardHeader: some View {
        HStack(spacing: 8) {
            Button(action: onOpenNote) {
                HStack(spacing: 7) {
                    NoteDirectoryGlyph(icon: NoteDirectoryIcon.resolve(entry.icon), symbol: "doc.text", size: 14)
                        .foregroundStyle(WFColors.secondaryText)
                    Text(entry.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WFColors.text)
                        .lineLimit(1)
                    if !entry.folderPath.isEmpty {
                        Text(entry.folderPath.joined(separator: " › "))
                            .font(.system(size: 11.5))
                            .foregroundStyle(WFColors.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hidesSystemFocusEffect()

            Spacer(minLength: 6)

            Button(action: onOpenFloating) {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(isFloating ? WFColors.accent : WFColors.tertiaryText.opacity(0.75))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
                    .rowHoverBackground(selected: isFloating, cornerRadius: 5)
            }
            .buttonStyle(.plain)
            .hidesSystemFocusEffect()
            .help(isFloating ? "切到独立浮窗" : "在浮窗中打开")

            statusPill

            Text(Self.timeFormatter.string(from: entry.updatedAt))
                .font(.system(size: 11))
                .foregroundStyle(WFColors.tertiaryText)
                .monospacedDigit()
        }
    }

    private var statusPill: some View {
        let label: String
        let foreground: Color
        let fill: Color
        if entry.isCreatedInRange {
            label = "新建"
            foreground = Color(nsColor: .systemGreen)
            fill = Color(nsColor: .systemGreen).opacity(0.12)
        } else if entry.isFallbackSummary {
            label = "已更新"
            foreground = WFColors.secondaryText
            fill = WFColors.hover
        } else {
            label = "+\(entry.snippets.count) 段"
            foreground = WFColors.accent
            fill = WFColors.selection
        }
        return Text(label)
            .font(.system(size: 10.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(foreground)
            .padding(.horizontal, 6.5)
            .frame(height: 18)
            .background(fill, in: Capsule())
    }
}

private struct NoteActivitySnippetRow: View {
    let snippet: NoteActivitySnippet
    let isFallback: Bool
    let onTap: () -> Void

    private var barColor: Color {
        if case .checklist(true) = snippet.kind {
            return Color(nsColor: .systemGreen).opacity(0.55)
        }
        return isFallback ? WFColors.border : WFColors.accent.opacity(0.6)
    }

    private var showsKindIcon: Bool {
        if case .paragraph = snippet.kind { return false }
        return true
    }

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 7) {
                if showsKindIcon {
                    Image(systemName: snippet.kind.symbol)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(iconColor)
                        .frame(width: 14, height: 17)
                }

                Text(snippet.text)
                    .font(textFont)
                    .foregroundStyle(textColor)
                    .strikethrough(isChecked, color: WFColors.tertiaryText)
                    .lineSpacing(2.5)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 10)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(barColor)
                    .frame(width: 2)
                    .padding(.vertical, 2)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .rowHoverBackground(selected: false, cornerRadius: 7)
        }
        .buttonStyle(.plain)
        .hidesSystemFocusEffect()
    }

    private var isChecked: Bool {
        if case .checklist(true) = snippet.kind { return true }
        return false
    }

    private var textFont: Font {
        switch snippet.kind {
        case .heading: .system(size: 13, weight: .semibold)
        case .code: .system(size: 12, design: .monospaced)
        default: .system(size: 13)
        }
    }

    private var textColor: Color {
        if isChecked { return WFColors.tertiaryText }
        if case .quote = snippet.kind { return WFColors.secondaryText }
        return WFColors.text.opacity(0.92)
    }

    private var iconColor: Color {
        if case .checklist(true) = snippet.kind { return Color(nsColor: .systemGreen) }
        return WFColors.tertiaryText
    }
}
