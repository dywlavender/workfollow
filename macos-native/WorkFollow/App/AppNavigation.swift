import Combine
import Foundation

enum NativeDestination: String, CaseIterable, Identifiable {
    case today, tomorrow, inbox, allTasks, nextSevenDays, completed, abandoned, trash, notes, notesTrash, calendar, matrix
    case focus, summary, taskActivity, countdown, meetings, aiChat
    static let taskDestinations: [NativeDestination] = [
        .nextSevenDays, .today, .tomorrow, .inbox, .summary, .taskActivity, .allTasks, .completed, .abandoned, .trash
    ]
    var id: String { rawValue }
    var title: String {
        switch self {
        case .today: return "今天"
        case .tomorrow: return "明天"
        case .inbox: return "收集箱"
        case .allTasks: return "所有任务"
        case .nextSevenDays: return "最近 7 天"
        case .completed: return "已完成"
        case .abandoned: return "已放弃"
        case .trash, .notesTrash: return "垃圾桶"
        case .notes: return "全部笔记"
        case .calendar: return "日历"
        case .matrix: return "四象限"
        case .focus: return "专注"
        case .summary: return "摘要"
        case .taskActivity: return "动态"
        case .countdown: return "倒数纪念日"
        case .meetings: return "会议纪要"
        case .aiChat: return "AI 对话"
        }
    }
    var symbol: String {
        switch self {
        case .today: return "sun.max"
        case .tomorrow: return "sunrise"
        case .inbox: return "tray"
        case .allTasks: return "list.bullet.rectangle"
        case .nextSevenDays: return "calendar.badge.clock"
        case .completed: return "checkmark.circle"
        case .abandoned: return "xmark.square"
        case .trash, .notesTrash: return "trash"
        case .notes: return "text.alignleft"
        case .calendar: return "calendar"
        case .matrix: return "square.grid.2x2"
        case .focus: return "timer"
        case .summary: return "square.and.pencil"
        case .taskActivity: return "clock.arrow.circlepath"
        case .countdown: return "hourglass"
        case .meetings: return "mic.fill"
        case .aiChat: return "bubble.left.and.bubble.right.fill"
        }
    }
    var isTaskList: Bool { Self.taskDestinations.contains(self) }
    var isNotes: Bool { self == .notes || self == .notesTrash }
}

@MainActor
final class AppNavigation: ObservableObject {
    @Published var destination: NativeDestination = .today
    /// 从摘要或小组件“在日历中查看”时携带的一次性日期：日历消费后清空，
    /// 切到周视图并定位到该日期所在周。
    @Published var calendarRevealRequest: Date?
    init(destination: NativeDestination = .today) { self.destination = destination }

    var taskSelectionToPreserveOnNextNavigation: UUID?

    func openTaskList(_ name: String, in workspace: TaskWorkspaceModel) {
        workspace.openFilter(nil)
        if destination != .allTasks { destination = .allTasks }
        if workspace.activeList != name { workspace.activeList = name }
        if workspace.activeTag != nil { workspace.activeTag = nil }
        workspace.select(nil)
        workspace.clearBulkSelection()
    }
}
