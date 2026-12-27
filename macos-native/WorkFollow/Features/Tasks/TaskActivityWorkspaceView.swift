import AppKit
import SwiftUI

/// 待办「动态」时间轴工作区：按真实发生时间展示每天新建、完成、推进的任务，
/// 特别适合回看「今天建了哪些排在未来日期的待办」以及每日进出节奏。
/// 宽屏点中任意任务时，右侧平滑展开真实 `TaskInspectorShell`，无需来回跳转。
struct TaskActivityWorkspaceView: View {
    @TaskDataObserved var workspace: TaskWorkspaceModel
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.workfollowBackgroundTheme) private var backgroundTheme

    @AppStorage("tasks.activity.range") private var rangeRaw = TaskActivityRange.today.rawValue
    @AppStorage("tasks.activity.filter") private var filterRaw = TaskActivityFilter.all.rawValue
    @State private var snapshot = TaskActivitySnapshot.empty
    @State private var rows: [TimelineRow] = []
    @State private var inspectorTaskID: UUID?
    @State private var copied = false
    @Namespace private var rangeNamespace
    @Namespace private var filterNamespace

    private enum TimelineRow: Identifiable {
        case dayHeader(TaskActivityDayGroup, isFirstGroup: Bool)
        case event(TaskActivityFeedItem, highlightDot: Bool, isFirstInDay: Bool, isLastInDay: Bool)

        var id: String {
            switch self {
            case .dayHeader(let group, _): "day-\(group.dayStart.timeIntervalSince1970)"
            case .event(let event, _, _, _): event.id
            }
        }
    }

    private var range: TaskActivityRange {
        TaskActivityRange(rawValue: rangeRaw) ?? .today
    }

    private var filter: TaskActivityFilter {
        TaskActivityFilter(rawValue: filterRaw) ?? .all
    }

    private var cardFill: Color {
        backgroundTheme.isThemed ? WFColors.panelFill.opacity(0.84) : WFColors.panelFill
    }

    private var activeInspectorID: UUID? {
        guard let id = inspectorTaskID,
              let task = workspace.task(for: id),
              !task.isNoteTask, task.deletedAt == nil else { return nil }
        return id
    }

    var body: some View {
        GeometryReader { geometry in
            let canSplit = geometry.size.width >= 820
            let showingInspector = activeInspectorID != nil
            HStack(spacing: 0) {
                if canSplit || !showingInspector {
                    feedColumn
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if showingInspector {
                    if canSplit {
                        Rectangle()
                            .fill(WFColors.border)
                            .frame(width: WFMetrics.divider)
                    }
                    inspectorColumn(compact: !canSplit)
                        .frame(width: canSplit ? min(420, max(360, geometry.size.width * 0.42)) : nil)
                        .frame(maxWidth: canSplit ? nil : .infinity, maxHeight: .infinity)
                }
            }
        }
        .workfollowPageSurface()
        .accessibilityIdentifier("task.activityWorkspace")
        .onAppear(perform: reload)
        .onChange(of: workspace.revision) { _, _ in reload() }
        .onChange(of: rangeRaw) { _, _ in reload() }
        .onChange(of: filterRaw) { _, _ in reload() }
        .onKeyPress(.escape) {
            guard inspectorTaskID != nil else { return .ignored }
            withAnimation(.easeOut(duration: 0.16)) { inspectorTaskID = nil }
            return .handled
        }
    }

    private func reload() {
        let built = TaskActivityBuilder.build(
            tasks: workspace.allTasks,
            range: range,
            filter: filter,
            now: workspace.clock(),
            calendar: workspace.calendar
        )
        snapshot = built
        var nextRows: [TimelineRow] = []
        for (groupIndex, group) in built.groups.enumerated() {
            nextRows.append(.dayHeader(group, isFirstGroup: groupIndex == 0))
            for (eventIndex, event) in group.events.enumerated() {
                nextRows.append(.event(
                    event,
                    highlightDot: groupIndex == 0 && eventIndex == 0,
                    isFirstInDay: eventIndex == 0,
                    isLastInDay: eventIndex == group.events.count - 1
                ))
            }
        }
        rows = nextRows
    }

    // MARK: - 左侧/居中时间轴主栏

    private var feedColumn: some View {
        VStack(spacing: 0) {
            headerBar
            filterStrip
            Divider().opacity(0.6)
            if rows.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            switch row {
                            case .dayHeader(let group, let isFirstGroup):
                                dayHeader(group)
                                    .padding(.top, isFirstGroup ? 0 : 22)
                                    .padding(.bottom, 10)
                            case .event(let event, let highlightDot, let isFirstInDay, let isLastInDay):
                                TaskActivityTimelineRow(
                                    event: event,
                                    highlightDot: highlightDot,
                                    isFirstInDay: isFirstInDay,
                                    isLastInDay: isLastInDay,
                                    isSelected: activeInspectorID == event.taskID,
                                    cardFill: cardFill,
                                    onToggleComplete: { toggleComplete(event) },
                                    onSelect: { selectTask(event.taskID) }
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.vertical, 22)
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .compactScrollbars()
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(WFColors.accent)
                    .frame(width: 26, height: 26)
                    .background(WFColors.selection, in: RoundedRectangle(cornerRadius: 7))

                Text("待办动态")
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(WFColors.text)
            }

            rangePicker

            Spacer(minLength: 8)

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
            .disabled(snapshot.groups.isEmpty)
            .opacity(snapshot.groups.isEmpty ? 0.45 : 1)
            .hoverTip("复制为结构化 Markdown，方便复盘或贴进周报")

            Button {
                copyMarkdown()
                environment.navigate(to: .summary)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 11, weight: .medium))
                    Text("去写周报")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(WFColors.accent)
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(WFColors.selection, in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .hidesSystemFocusEffect()
            .disabled(snapshot.groups.isEmpty)
            .opacity(snapshot.groups.isEmpty ? 0.45 : 1)
            .hoverTip("已自动复制动态并前往工作总结 / 周报")
        }
        .padding(.horizontal, 18)
        .frame(height: 48)
    }

    private var rangePicker: some View {
        HStack(spacing: 2) {
            ForEach(TaskActivityRange.allCases) { item in
                let selected = range == item
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { rangeRaw = item.rawValue }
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
                                    .matchedGeometryEffect(id: "taskActivityRange", in: rangeNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hidesSystemFocusEffect()
                .accessibilityIdentifier("task.activity.range.\(item.rawValue)")
            }
        }
        .padding(2.5)
        .background(WFColors.quickAddIdleFill, in: RoundedRectangle(cornerRadius: 8))
    }

    private var filterStrip: some View {
        HStack(spacing: 6) {
            ForEach(TaskActivityFilter.allCases) { item in
                let selected = filter == item
                let count = countFor(item)
                Button {
                    withAnimation(.easeOut(duration: 0.14)) { filterRaw = item.rawValue }
                } label: {
                    HStack(spacing: 4) {
                        Text(item.rawValue)
                            .font(.system(size: 12, weight: selected ? .semibold : .regular))
                        if count > 0 {
                            Text("\(count)")
                                .font(.system(size: 10.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(selected ? WFColors.accent : WFColors.tertiaryText)
                        }
                    }
                    .foregroundStyle(selected ? WFColors.accent : WFColors.secondaryText)
                    .padding(.horizontal, 9)
                    .frame(height: 24)
                    .background {
                        if selected {
                            Capsule()
                                .fill(WFColors.selection)
                                .matchedGeometryEffect(id: "taskActivityFilter", in: filterNamespace)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hidesSystemFocusEffect()
                .accessibilityIdentifier("task.activity.filter.\(item.rawValue)")
            }

            Spacer(minLength: 8)

            if snapshot.totalCreated > 0 || snapshot.totalCompleted > 0 {
                HStack(spacing: 10) {
                    if snapshot.totalCreated > 0 {
                        Text("+\(snapshot.totalCreated) 新建")
                            .foregroundStyle(WFColors.accent)
                    }
                    if snapshot.totalCompleted > 0 {
                        Text("✓\(snapshot.totalCompleted) 完成")
                            .foregroundStyle(Color(nsColor: .systemGreen))
                    }
                }
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 8)
    }

    private func countFor(_ item: TaskActivityFilter) -> Int {
        switch item {
        case .all: snapshot.totalAll
        case .created: snapshot.totalCreated
        case .completed: snapshot.totalCompleted
        case .updated: snapshot.totalUpdated
        }
    }

    private func dayHeader(_ group: TaskActivityDayGroup) -> some View {
        HStack(spacing: 8) {
            Text(group.title)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(WFColors.text)
            Text(group.subtitle)
                .font(.system(size: 12))
                .foregroundStyle(WFColors.tertiaryText)
            Rectangle()
                .fill(WFColors.border.opacity(0.65))
                .frame(height: 0.5)
            HStack(spacing: 8) {
                if group.createdCount > 0 {
                    Text("+\(group.createdCount) 新建")
                        .foregroundStyle(WFColors.accent.opacity(0.9))
                }
                if group.completedCount > 0 {
                    Text("✓\(group.completedCount) 完成")
                        .foregroundStyle(Color(nsColor: .systemGreen).opacity(0.9))
                }
            }
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
        }
    }

    // MARK: - 右侧任务详情联动画布

    private func inspectorColumn(compact: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if compact {
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) { inspectorTaskID = nil }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 10, weight: .semibold))
                            Text("返回动态")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(WFColors.accent)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background(WFColors.selection, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .hidesSystemFocusEffect()
                } else {
                    Text("任务详情")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(WFColors.secondaryText)
                }
                Spacer(minLength: 4)
                if !compact {
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) { inspectorTaskID = nil }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(WFColors.secondaryText)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                            .rowHoverBackground(selected: false, cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    .hidesSystemFocusEffect()
                    .hoverTip("收起详情（Esc）")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 36)
            .overlay(alignment: .bottom) {
                Rectangle().fill(WFColors.border.opacity(0.65)).frame(height: 0.5)
            }

            TaskInspectorShell(workspace: workspace, showBack: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 空状态

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(WFColors.tertiaryText)
            VStack(spacing: 5) {
                Text("\(range.rawValue)还没有\(filter == .all ? "" : filter.rawValue)待办动态")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(WFColors.text)
                Text("不管任务排在今天、下周还是未排期，只要新建、完成或更新了进展，都会按真实时间归集在这里。")
                    .font(WFType.supporting)
                    .foregroundStyle(WFColors.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }
            if range == .today {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { rangeRaw = TaskActivityRange.lastSevenDays.rawValue }
                } label: {
                    Text("查看近 7 天动态")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(WFColors.accent)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(WFColors.selection, in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .hidesSystemFocusEffect()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 动作

    private func selectTask(_ id: UUID) {
        workspace.select(id)
        withAnimation(.easeOut(duration: 0.16)) {
            inspectorTaskID = id
        }
    }

    private func toggleComplete(_ event: TaskActivityFeedItem) {
        guard !event.isAbandoned else { return }
        if event.isCompleted {
            _ = workspace.restore(event.taskID)
        } else {
            _ = workspace.complete(event.taskID)
        }
        reload()
    }

    private func copyMarkdown() {
        let markdown = TaskActivityBuilder.markdownExport(snapshot: snapshot, range: range)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        copied = true
        environment.feedback.show(FeedbackEvent(kind: .success, message: "已复制「\(range.rawValue)」待办动态"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { copied = false }
    }
}

private struct TaskActivityTimelineRow: View {
    let event: TaskActivityFeedItem
    let highlightDot: Bool
    let isFirstInDay: Bool
    let isLastInDay: Bool
    let isSelected: Bool
    let cardFill: Color
    let onToggleComplete: () -> Void
    let onSelect: () -> Void

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    var body: some View {
        rowCard
            .padding(.leading, 27)
            .padding(.bottom, isLastInDay ? 0 : 8)
            .background(alignment: .topLeading) {
                timelineRail
            }
    }

    private var dotColor: Color {
        switch event.kind {
        case .completed: Color(nsColor: .systemGreen)
        case .created: WFColors.accent
        case .updated: WFColors.secondaryText
        case .abandoned: WFColors.danger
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
                        .fill(dotColor.opacity(0.18))
                        .frame(width: 13, height: 13)
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                } else {
                    Circle()
                        .fill(WFColors.content)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().strokeBorder(dotColor.opacity(0.65), lineWidth: 1.25))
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

    private var rowCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onToggleComplete) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4.5)
                        .fill(event.isCompleted ? Color(nsColor: .systemGreen) : Color.clear)
                    RoundedRectangle(cornerRadius: 4.5)
                        .strokeBorder(checkboxBorderColor, lineWidth: 1.25)
                    if event.isCompleted {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.white)
                    } else if event.isAbandoned {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(WFColors.tertiaryText)
                    }
                }
                .frame(width: 15, height: 15)
                .padding(.top, 2)
                .contentShape(Rectangle().inset(by: -5))
            }
            .buttonStyle(.plain)
            .hidesSystemFocusEffect()
            .disabled(event.isAbandoned)

            Button(action: onSelect) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 7) {
                        Text(event.title)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(event.isCompleted || event.isAbandoned ? WFColors.secondaryText : WFColors.text)
                            .strikethrough(event.isCompleted || event.isAbandoned, color: WFColors.tertiaryText)
                            .lineLimit(1)

                        Spacer(minLength: 6)

                        if let schedule = event.scheduleLabel {
                            schedulePill(schedule)
                        }

                        eventPill

                        Text(Self.timeFormatter.string(from: event.occurredAt))
                            .font(.system(size: 11))
                            .foregroundStyle(WFColors.tertiaryText)
                            .monospacedDigit()
                    }

                    HStack(spacing: 8) {
                        HStack(spacing: 4) {
                            Image(systemName: "tray")
                                .font(.system(size: 10))
                            Text(event.listName)
                                .font(.system(size: 11.5))
                                .lineLimit(1)
                        }
                        .foregroundStyle(WFColors.tertiaryText)

                        if event.priority != .none {
                            Image(systemName: "flag.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(event.priority.menuColor)
                        }

                        if let preview = event.preview {
                            Text("·")
                                .foregroundStyle(WFColors.tertiaryText.opacity(0.6))
                            Text(preview)
                                .font(.system(size: 11.5))
                                .foregroundStyle(WFColors.secondaryText)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hidesSystemFocusEffect()
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? WFColors.selection : cardFill, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isSelected ? WFColors.accent.opacity(0.45) : WFColors.border.opacity(0.8),
                              lineWidth: 0.5)
        }
        .rowHoverBackground(selected: false, cornerRadius: 10)
    }

    private var checkboxBorderColor: Color {
        if event.isCompleted { return Color(nsColor: .systemGreen) }
        if event.isAbandoned { return WFColors.tertiaryText.opacity(0.5) }
        if event.priority != .none { return event.priority.menuColor.opacity(0.85) }
        return WFColors.secondaryText.opacity(0.55)
    }

    private func schedulePill(_ label: String) -> some View {
        let isUnscheduled = label == "未排期"
        let prefix = (!isUnscheduled && event.kind == .created && event.scheduleIsFuture) ? "→ " : ""
        let foreground: Color = event.scheduleIsOverdue
            ? WFColors.danger
            : (event.scheduleIsFuture ? WFColors.accent : WFColors.tertiaryText)
        let fill: Color = event.scheduleIsOverdue
            ? WFColors.danger.opacity(0.10)
            : (event.scheduleIsFuture ? WFColors.selection : WFColors.hover)
        return Text(prefix + label)
            .font(.system(size: 10.5, weight: event.scheduleIsFuture || event.scheduleIsOverdue ? .medium : .regular))
            .monospacedDigit()
            .foregroundStyle(foreground)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(fill, in: Capsule())
    }

    private var eventPill: some View {
        let label = event.createdAndCompletedSameDay ? "新建并完成" : event.kind.label
        let foreground: Color
        let fill: Color
        switch event.kind {
        case .completed:
            foreground = Color(nsColor: .systemGreen)
            fill = Color(nsColor: .systemGreen).opacity(0.12)
        case .created:
            foreground = WFColors.accent
            fill = WFColors.selection
        case .updated:
            foreground = WFColors.secondaryText
            fill = WFColors.hover
        case .abandoned:
            foreground = WFColors.danger
            fill = WFColors.danger.opacity(0.10)
        }
        return Text(label)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 6.5)
            .frame(height: 18)
            .background(fill, in: Capsule())
    }
}
