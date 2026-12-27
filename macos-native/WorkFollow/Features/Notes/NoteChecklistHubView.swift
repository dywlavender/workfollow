import AppKit
import SwiftUI

/// 右侧沉浸式「散落检查项」聚合画布：自动汇集所有笔记中未完成/沉淀/已完成的 `- [ ]` 检查项，
/// 支持原地勾选写回原笔记、一键转为正式待办任务、以及点击直达原笔记对应段落。
///
/// 性能原则（120fps 顺滑滚动）：
/// - 筛选与分组结果缓存到状态，滚动时不重复计算；
/// - 列表内零 `WFGlassSurface` 实时高斯模糊、零 SwiftUI `.onHover` 状态翻转与并发动画；
/// - 普通行悬停仅走 AppKit `RowHoverView` 背景层，零 SwiftUI 视图树重绘。
struct NoteChecklistHubView: View {
    @ObservedObject var notes: NotesWorkspaceModel
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.workfollowBackgroundTheme) private var backgroundTheme

    var compact: Bool = false
    var onBack: () -> Void = {}
    var onOpenNote: (UUID) -> Void
    var onRevealItem: (UUID, UUID, String) -> Void

    @AppStorage("notes.checklists.filter") private var filterRaw = NoteChecklistFilter.pending.rawValue
    @AppStorage("notes.checklists.grouping") private var groupingRaw = NoteChecklistGrouping.byNote.rawValue
    @State private var snapshot = NoteChecklistSnapshot(allItems: [], pendingCount: 0, staleCount: 0, completedCount: 0)
    @State private var displayedItems: [NoteChecklistItem] = []
    @State private var displayedGroups: [NoteChecklistNoteGroup] = []
    @State private var composerItem: NoteChecklistItem?
    @Namespace private var filterNamespace

    private var filter: NoteChecklistFilter {
        NoteChecklistFilter(rawValue: filterRaw) ?? .pending
    }

    private var grouping: NoteChecklistGrouping {
        NoteChecklistGrouping(rawValue: groupingRaw) ?? .byNote
    }

    private var cardFill: Color {
        backgroundTheme.isThemed ? WFColors.panelFill.opacity(0.84) : WFColors.panelFill
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.6)
            if displayedItems.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: grouping == .byNote ? 14 : 6) {
                        if grouping == .byNote {
                            ForEach(displayedGroups) { group in
                                NoteChecklistGroupCard(
                                    group: group,
                                    cardFill: cardFill,
                                    onOpenNote: { onOpenNote(group.noteID) },
                                    onToggle: toggleItem,
                                    onPromoteToTask: { composerItem = $0 },
                                    onReveal: { onRevealItem($0.noteID, $0.blockID, $0.text) }
                                )
                            }
                        } else {
                            ForEach(displayedItems) { item in
                                NoteChecklistItemRow(
                                    item: item,
                                    showsNoteMeta: true,
                                    onToggle: { toggleItem(item) },
                                    onPromoteToTask: { composerItem = item },
                                    onReveal: { onRevealItem(item.noteID, item.blockID, item.text) }
                                )
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(cardFill, in: RoundedRectangle(cornerRadius: 10))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 10)
                                        .strokeBorder(WFColors.border.opacity(0.75), lineWidth: 0.5)
                                }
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
        .accessibilityIdentifier("note.checklistHub")
        .onAppear(perform: reload)
        .onChange(of: notes.revision) { _, _ in reload() }
        .onChange(of: filterRaw) { _, _ in rebuildDisplay() }
        .sheet(item: $composerItem) { item in
            environment.makeNoteSelectionTaskPopover(
                initialText: item.text,
                onConfirm: { draft in
                    promoteToTask(item: item, draft: draft)
                    composerItem = nil
                },
                onCancel: { composerItem = nil }
            )
            .frame(width: 340)
            .background(WFColors.overlay)
        }
    }

    private func reload() {
        snapshot = notes.checklistSnapshot()
        rebuildDisplay()
    }

    private func rebuildDisplay() {
        displayedItems = snapshot.filteredItems(for: filter)
        displayedGroups = snapshot.groups(for: filter)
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
                Image(systemName: "checklist")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(WFColors.accent)
                    .frame(width: 26, height: 26)
                    .background(WFColors.selection, in: RoundedRectangle(cornerRadius: 7))

                Text("散落检查项")
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(WFColors.text)
            }

            filterPicker

            Spacer(minLength: 8)

            HStack(spacing: 2) {
                ForEach(NoteChecklistGrouping.allCases) { option in
                    let active = grouping == option
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) { groupingRaw = option.rawValue }
                    } label: {
                        Text(option.rawValue)
                            .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? WFColors.accent : WFColors.secondaryText)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(active ? WFColors.selection : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hidesSystemFocusEffect()
                }
            }
            .padding(2)
            .background(WFColors.quickAddIdleFill, in: RoundedRectangle(cornerRadius: 7))
        }
        .padding(.horizontal, 18)
        .frame(height: 48)
    }

    private var filterPicker: some View {
        HStack(spacing: 2) {
            ForEach(NoteChecklistFilter.allCases) { item in
                let selected = filter == item
                let count = countFor(item)
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { filterRaw = item.rawValue }
                } label: {
                    HStack(spacing: 4) {
                        Text(item.rawValue)
                            .font(.system(size: 12, weight: selected ? .semibold : .regular))
                        if count > 0 {
                            Text("\(count)")
                                .font(.system(size: 10.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(item == .stale && !selected
                                                 ? Color(nsColor: .systemOrange)
                                                 : (selected ? WFColors.accent : WFColors.tertiaryText))
                        }
                    }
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
                                .matchedGeometryEffect(id: "noteChecklistFilter", in: filterNamespace)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hidesSystemFocusEffect()
                .accessibilityIdentifier("note.checklist.filter.\(item.rawValue)")
            }
        }
        .padding(2.5)
        .background(WFColors.quickAddIdleFill, in: RoundedRectangle(cornerRadius: 8))
    }

    private func countFor(_ item: NoteChecklistFilter) -> Int {
        switch item {
        case .pending: snapshot.pendingCount
        case .stale: snapshot.staleCount
        case .completed: snapshot.completedCount
        }
    }

    // MARK: - 空状态

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: filter == .completed ? "checklist" : "checkmark.circle")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(filter == .pending ? Color(nsColor: .systemGreen).opacity(0.75) : WFColors.tertiaryText)
            VStack(spacing: 5) {
                Text(emptyTitle)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(WFColors.text)
                Text(emptySubtitle)
                    .font(WFType.supporting)
                    .foregroundStyle(WFColors.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyTitle: String {
        switch filter {
        case .pending: "所有笔记中的检查项都已完成"
        case .stale: "没有沉淀超过 7 天的未完成项"
        case .completed: "还没有已勾选的笔记检查项"
        }
    }

    private var emptySubtitle: String {
        switch filter {
        case .pending: "你在任意笔记里写下的 - [ ] 检查项都会自动汇总到这里，不再遗漏。"
        case .stale: "近期活跃笔记之外没有遗留待办，保持得很好。"
        case .completed: "勾选笔记中的检查项后，已完成记录会归集在这里。"
        }
    }

    // MARK: - 动作：原地写回 & 转正式待办

    private func toggleItem(_ item: NoteChecklistItem) {
        let wasChecked = item.checked
        _Concurrency.Task { @MainActor in
            let editor = environment.floatingTipTapEditors[item.noteID]
                ?? (environment.tipTapNoteEditor.presentedNoteID == item.noteID ? environment.tipTapNoteEditor : nil)
            if let editor {
                try? await editor.relinquishEditing(of: item.noteID)
            }
            let updated = notes.toggleChecklistItem(noteID: item.noteID, blockID: item.blockID)
            if let editor {
                editor.resumeEditing(of: item.noteID)
            }
            if updated {
                reload()
                environment.feedback.show(FeedbackEvent(
                    kind: .success,
                    message: wasChecked ? "已恢复为未完成" : "已完成并同步到「\(item.noteTitle)」"
                ))
            }
        }
    }

    private func promoteToTask(item: NoteChecklistItem, draft: TaskQuickComposer.Draft) {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        _ = environment.taskWorkspace.createTasksFromSelection(
            title,
            noteID: item.noteID,
            blockID: item.blockID,
            listName: draft.listName,
            schedule: draft.schedule,
            priority: draft.priority,
            tags: draft.tags,
            reminder: draft.reminder,
            reminderOffsets: draft.reminderOffsets.isEmpty ? nil : draft.reminderOffsets,
            repeatFrequency: draft.frequency,
            recurrenceRule: draft.recurrenceRule,
            feedback: environment.feedback,
            viewTask: { [weak environment] id in
                guard let environment else { return }
                environment.taskWorkspace.select(id)
                environment.navigate(to: .allTasks)
            }
        )
    }
}

private struct NoteChecklistGroupCard: View {
    let group: NoteChecklistNoteGroup
    let cardFill: Color
    let onOpenNote: () -> Void
    let onToggle: (NoteChecklistItem) -> Void
    let onPromoteToTask: (NoteChecklistItem) -> Void
    let onReveal: (NoteChecklistItem) -> Void

    private var completedCount: Int {
        max(0, group.totalCount - group.pendingCount)
    }

    private var progress: Double {
        guard group.totalCount > 0 else { return 0 }
        return Double(completedCount) / Double(group.totalCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button(action: onOpenNote) {
                    HStack(spacing: 7) {
                        NoteDirectoryGlyph(icon: NoteDirectoryIcon.resolve(group.icon), symbol: "doc.text", size: 14)
                            .foregroundStyle(WFColors.secondaryText)
                        Text(group.title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(WFColors.text)
                            .lineLimit(1)
                        if !group.folderPath.isEmpty {
                            Text(group.folderPath.joined(separator: " › "))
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

                HStack(spacing: 5) {
                    ZStack {
                        Circle()
                            .stroke(WFColors.border, lineWidth: 1.5)
                        Circle()
                            .trim(from: 0, to: progress)
                            .stroke(progress >= 1 ? Color(nsColor: .systemGreen) : WFColors.accent,
                                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 12, height: 12)

                    Text("\(completedCount)/\(group.totalCount)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(WFColors.tertiaryText)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 4)

            Rectangle()
                .fill(WFColors.border.opacity(0.6))
                .frame(height: 0.5)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(group.items) { item in
                    NoteChecklistItemRow(
                        item: item,
                        showsNoteMeta: false,
                        onToggle: { onToggle(item) },
                        onPromoteToTask: { onPromoteToTask(item) },
                        onReveal: { onReveal(item) }
                    )
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(WFColors.border.opacity(0.85), lineWidth: 0.5)
        }
    }
}

private struct NoteChecklistItemRow: View {
    let item: NoteChecklistItem
    let showsNoteMeta: Bool
    let onToggle: () -> Void
    let onPromoteToTask: () -> Void
    let onReveal: () -> Void

    private static let reminderFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M/d HH:mm"
        return formatter
    }()

    var body: some View {
        HStack(alignment: .center, spacing: 9) {
            Button(action: onToggle) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4.5)
                        .fill(item.checked ? WFColors.accent : Color.clear)
                    RoundedRectangle(cornerRadius: 4.5)
                        .strokeBorder(item.checked ? WFColors.accent : WFColors.secondaryText.opacity(0.55),
                                      lineWidth: 1.25)
                    if item.checked {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.white)
                    }
                }
                .frame(width: 15, height: 15)
                .contentShape(Rectangle().inset(by: -5))
            }
            .buttonStyle(.plain)
            .hidesSystemFocusEffect()
            .help(item.checked ? "标为未完成" : "勾选完成")
            .accessibilityLabel(item.checked ? "取消勾选：\(item.text)" : "勾选完成：\(item.text)")

            Button(action: onReveal) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.text)
                        .font(.system(size: 13))
                        .foregroundStyle(item.checked ? WFColors.tertiaryText : WFColors.text)
                        .strikethrough(item.checked, color: WFColors.tertiaryText)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    if showsNoteMeta {
                        HStack(spacing: 5) {
                            Text(item.noteTitle)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(WFColors.secondaryText)
                                .lineLimit(1)
                            if !item.folderPath.isEmpty {
                                Text("·")
                                    .foregroundStyle(WFColors.tertiaryText)
                                Text(item.folderPath.joined(separator: " › "))
                                    .font(.system(size: 11))
                                    .foregroundStyle(WFColors.tertiaryText)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hidesSystemFocusEffect()

            HStack(spacing: 6) {
                if !item.checked {
                    Button(action: onPromoteToTask) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 12.5))
                            .foregroundStyle(WFColors.tertiaryText.opacity(0.75))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                            .rowHoverBackground(selected: false, cornerRadius: 5)
                    }
                    .buttonStyle(.plain)
                    .hidesSystemFocusEffect()
                    .help("转为正式待办任务")
                }

                if let reminderAt = item.reminderAt {
                    HStack(spacing: 3) {
                        Image(systemName: "bell")
                            .font(.system(size: 9.5))
                        Text(Self.reminderFormatter.string(from: reminderAt))
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                    }
                    .foregroundStyle(WFColors.accent)
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .background(WFColors.selection, in: Capsule())
                }

                if item.isStale {
                    Text("沉淀 \(item.staleDays) 天")
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Color(nsColor: .systemOrange))
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(Color(nsColor: .systemOrange).opacity(0.12), in: Capsule())
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(minHeight: 32)
        .contentShape(Rectangle())
        .rowHoverBackground(selected: false, cornerRadius: 7)
    }
}
