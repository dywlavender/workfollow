import Foundation

enum TaskActivityRange: String, CaseIterable, Identifiable {
    case today = "今天"
    case lastSevenDays = "近 7 天"
    case thisWeek = "本周"
    case lastThirtyDays = "近 30 天"

    var id: String { rawValue }

    func startDate(relativeTo now: Date, calendar: Calendar) -> Date {
        let dayStart = calendar.startOfDay(for: now)
        switch self {
        case .today:
            return dayStart
        case .lastSevenDays:
            return calendar.date(byAdding: .day, value: -6, to: dayStart) ?? dayStart
        case .thisWeek:
            return SummaryReviewBuilder.weekStart(of: now, calendar: calendar)
        case .lastThirtyDays:
            return calendar.date(byAdding: .day, value: -29, to: dayStart) ?? dayStart
        }
    }
}

enum TaskActivityFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case created = "新建"
    case completed = "完成"
    case updated = "更新"

    var id: String { rawValue }
}

struct TaskActivityFeedItem: Identifiable, Equatable {
    enum Kind: String, Equatable {
        case created
        case completed
        case updated
        case abandoned

        var label: String {
            switch self {
            case .created: "新建"
            case .completed: "完成"
            case .updated: "更新"
            case .abandoned: "放弃"
            }
        }
    }

    var id: String { "\(kind.rawValue)-\(taskID.uuidString)-\(Int(occurredAt.timeIntervalSince1970))" }
    let taskID: UUID
    let kind: Kind
    let occurredAt: Date
    let title: String
    let listName: String
    let priority: TaskPriority
    let isCompleted: Bool
    let isAbandoned: Bool
    let scheduleLabel: String?
    let scheduleIsFuture: Bool
    let scheduleIsOverdue: Bool
    let createdAndCompletedSameDay: Bool
    let preview: String?
}

struct TaskActivityDayGroup: Identifiable, Equatable {
    var id: Date { dayStart }
    let dayStart: Date
    let title: String
    let subtitle: String
    let createdCount: Int
    let completedCount: Int
    let updatedCount: Int
    let events: [TaskActivityFeedItem]
}

struct TaskActivitySnapshot: Equatable {
    let groups: [TaskActivityDayGroup]
    let totalAll: Int
    let totalCreated: Int
    let totalCompleted: Int
    let totalUpdated: Int

    static let empty = TaskActivitySnapshot(groups: [], totalAll: 0, totalCreated: 0, totalCompleted: 0, totalUpdated: 0)
}

enum TaskActivityBuilder {
    static func build(
        tasks: [Task],
        range: TaskActivityRange,
        filter: TaskActivityFilter,
        now: Date,
        calendar: Calendar
    ) -> TaskActivitySnapshot {
        let cutoff = range.startDate(relativeTo: now, calendar: calendar)
        let todayStart = calendar.startOfDay(for: now)
        let eligible = tasks.filter { !$0.isNoteTask && $0.deletedAt == nil }

        // 先收集所有原子事件（供准确的顶部筛选计数与每日节奏统计）
        var rawCreated: [TaskActivityFeedItem] = []
        var rawCompleted: [TaskActivityFeedItem] = []
        var rawUpdated: [TaskActivityFeedItem] = []
        var rawAllMerged: [TaskActivityFeedItem] = []

        for task in eligible {
            let trimmedTitle = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = trimmedTitle.isEmpty ? "未命名任务" : trimmedTitle
            let preview = task.document.firstLinePreview?
                .replacingOccurrences(of: "\u{FFFC}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanPreview = (preview?.isEmpty == false) ? preview : nil
            let scheduleInfo = formatSchedule(task.schedule, todayStart: todayStart, now: now, calendar: calendar)

            let createdInRange = task.createdAt >= cutoff
            let completedAt = task.status == .completed ? task.completedAt : nil
            let completedInRange = completedAt.map { $0 >= cutoff } ?? false
            let abandonedAt = task.abandonedAt
            let abandonedInRange = abandonedAt.map { $0 >= cutoff } ?? false

            let createdDay = calendar.startOfDay(for: task.createdAt)
            let completedDay = completedAt.map { calendar.startOfDay(for: $0) }
            let sameDayDone = createdInRange && completedInRange && createdDay == completedDay

            func makeEvent(_ kind: TaskActivityFeedItem.Kind, at date: Date, sameDay: Bool = false) -> TaskActivityFeedItem {
                TaskActivityFeedItem(
                    taskID: task.id,
                    kind: kind,
                    occurredAt: date,
                    title: displayTitle,
                    listName: task.list.name,
                    priority: task.priority,
                    isCompleted: task.status == .completed,
                    isAbandoned: task.abandonedAt != nil,
                    scheduleLabel: scheduleInfo.label,
                    scheduleIsFuture: scheduleInfo.isFuture,
                    scheduleIsOverdue: task.status == .active && task.abandonedAt == nil && scheduleInfo.isOverdue,
                    createdAndCompletedSameDay: sameDay,
                    preview: cleanPreview
                )
            }

            if createdInRange {
                let event = makeEvent(.created, at: task.createdAt, sameDay: sameDayDone)
                rawCreated.append(event)
                if !sameDayDone {
                    rawAllMerged.append(event)
                }
            }

            if let completedAt, completedInRange {
                let event = makeEvent(.completed, at: completedAt, sameDay: sameDayDone)
                rawCompleted.append(event)
                rawAllMerged.append(event)
            }

            if let abandonedAt, abandonedInRange {
                rawAllMerged.append(makeEvent(.abandoned, at: abandonedAt))
            }

            // 推进/更新：在时间段内修改过，且与创建/完成/放弃不在同一短操作窗口内
            if task.updatedAt >= cutoff {
                let updatedDay = calendar.startOfDay(for: task.updatedAt)
                let nearCreate = abs(task.updatedAt.timeIntervalSince(task.createdAt)) < 300
                let nearComplete = completedAt.map { abs(task.updatedAt.timeIntervalSince($0)) < 60 } ?? false
                let nearAbandon = abandonedAt.map { abs(task.updatedAt.timeIntervalSince($0)) < 60 } ?? false
                let sameDayAsCreate = createdInRange && updatedDay == createdDay
                let sameDayAsComplete = completedInRange && updatedDay == completedDay
                if !nearCreate && !nearComplete && !nearAbandon && !sameDayAsCreate && !sameDayAsComplete {
                    let event = makeEvent(.updated, at: task.updatedAt)
                    rawUpdated.append(event)
                    rawAllMerged.append(event)
                }
            }
        }

        // 计算每日新建 / 完成 / 更新计数（始终基于真实事实，不受单个筛选器干扰）
        let createdByDay = Dictionary(grouping: rawCreated) { calendar.startOfDay(for: $0.occurredAt) }
        let completedByDay = Dictionary(grouping: rawCompleted) { calendar.startOfDay(for: $0.occurredAt) }
        let updatedByDay = Dictionary(grouping: rawUpdated) { calendar.startOfDay(for: $0.occurredAt) }

        let chosenEvents: [TaskActivityFeedItem] = switch filter {
        case .all: rawAllMerged
        case .created: rawCreated
        case .completed: rawCompleted
        case .updated: rawUpdated
        }

        let grouped = Dictionary(grouping: chosenEvents) { calendar.startOfDay(for: $0.occurredAt) }
        let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
        let fullFormatter = DateFormatter()
        fullFormatter.locale = Locale(identifier: "zh_CN")
        fullFormatter.dateFormat = "M月d日 EEEE"
        let shortFormatter = DateFormatter()
        shortFormatter.locale = Locale(identifier: "zh_CN")
        shortFormatter.dateFormat = "M月d日"

        let groups = grouped.keys.sorted(by: >).map { day -> TaskActivityDayGroup in
            let title: String
            if day == todayStart { title = "今天" }
            else if day == yesterdayStart { title = "昨天" }
            else { title = shortFormatter.string(from: day) }

            let sortedEvents = (grouped[day] ?? []).sorted { lhs, rhs in
                if lhs.occurredAt != rhs.occurredAt { return lhs.occurredAt > rhs.occurredAt }
                return lhs.id < rhs.id
            }
            return TaskActivityDayGroup(
                dayStart: day,
                title: title,
                subtitle: fullFormatter.string(from: day),
                createdCount: createdByDay[day]?.count ?? 0,
                completedCount: completedByDay[day]?.count ?? 0,
                updatedCount: updatedByDay[day]?.count ?? 0,
                events: sortedEvents
            )
        }

        return TaskActivitySnapshot(
            groups: groups,
            totalAll: rawAllMerged.count,
            totalCreated: rawCreated.count,
            totalCompleted: rawCompleted.count,
            totalUpdated: rawUpdated.count
        )
    }

    static func markdownExport(snapshot: TaskActivitySnapshot, range: TaskActivityRange) -> String {
        var lines: [String] = ["# 待办动态（\(range.rawValue)）", ""]
        for group in snapshot.groups {
            var stats: [String] = []
            if group.createdCount > 0 { stats.append("+\(group.createdCount) 新建") }
            if group.completedCount > 0 { stats.append("✓\(group.completedCount) 完成") }
            let suffix = stats.isEmpty ? "" : " · " + stats.joined(separator: " / ")
            lines.append("## \(group.title)（\(group.subtitle)\(suffix)）")
            lines.append("")
            for event in group.events {
                let mark = event.isCompleted ? "- [x]" : "- [ ]"
                let tag = event.createdAndCompletedSameDay ? "新建并完成" : event.kind.label
                let schedule = event.scheduleLabel.map { " · 排期：\($0)" } ?? ""
                lines.append("\(mark) **[\(tag)]** \(event.title)（\(event.listName)\(schedule)）")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct ScheduleInfo {
        let label: String?
        let isFuture: Bool
        let isOverdue: Bool
    }

    private static func formatSchedule(
        _ schedule: TaskSchedule,
        todayStart: Date,
        now: Date,
        calendar: Calendar
    ) -> ScheduleInfo {
        guard let due = schedule.dueAt else {
            return ScheduleInfo(label: "未排期", isFuture: false, isOverdue: false)
        }
        let dueDay = calendar.startOfDay(for: due)
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart
        let isOverdue = ScheduleOverdue.isOverdue(schedule: schedule, now: now, calendar: calendar)
        let isFuture = dueDay >= tomorrowStart
        let text = TaskDateLabel.text(due, hasTime: schedule.hasTime, now: now, calendar: calendar)
        return ScheduleInfo(label: text, isFuture: isFuture, isOverdue: isOverdue)
    }
}
