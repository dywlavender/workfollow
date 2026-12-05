import SwiftUI

/// 列表区的批量动作条（任务栏优化第三批）。
///
/// 滴答的 `TTTaskListViewController` 有 `isMultipleModeForOneSelected` /
/// `firstModelForMultipleSelection`：多选是一个**显式模式**，选中多条时操作入口
/// 就在手边。本地多选（Cmd/Shift 点击）早就有了，但动作只在右侧
/// `TaskBatchPanelView`——鼠标要横穿整个窗口才能删掉刚框住的十条。
///
/// 这条 bar 是"手边入口"，不是第二套语义：所有动作都转发到 `TaskBatchOperation`
/// （`TaskActions.swift`），撤销/HUD 与右侧面板完全一致。
struct TaskBulkActionBar: View {
    @ObservedObject var workspace: TaskWorkspaceModel
    /// 打开完整面板（右侧详情栏那份），留给"更多"。
    var onOpenPanel: () -> Void

    private var count: Int { workspace.bulkSelection.count }

    var body: some View {
        HStack(spacing: 2) {
            Text("已选 \(count) 项")
                .font(WFType.control)
                .foregroundStyle(WFColors.text)
                .monospacedDigit()
                .lineLimit(1)
            Spacer(minLength: WFSpace.xs)
            compactAction("完成", symbol: "checkmark.circle") { workspace.applyBulk(.complete) }
            dateMenu
            listMenu
            priorityMenu
            compactAction("置顶", symbol: "pin") { workspace.applyBulk(.pin(true)) }
            compactAction("删除", symbol: "trash", tint: WFColors.danger) { workspace.applyBulk(.delete) }
            compactAction("更多", symbol: "ellipsis.circle", action: onOpenPanel)
            Button { workspace.clearBulkSelection() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WFColors.secondaryText)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverTip("取消选择（Esc）")
            .accessibilityLabel("取消选择")
        }
        .padding(.horizontal, WFSpace.sm)
        .frame(height: TaskListMetrics.bulkBarHeight)
        .background(WFColors.secondarySurface, in: RoundedRectangle(cornerRadius: WFMetrics.corner))
        .overlay(RoundedRectangle(cornerRadius: WFMetrics.corner)
            .stroke(WFColors.border, lineWidth: 1))
        .padding(.horizontal, WFSpace.xl)
        .padding(.vertical, WFSpace.xs)
        // Esc 退出批量（与右侧面板同一个出口口径）。
        .onExitCommand { workspace.clearBulkSelection() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("批量操作，已选择 \(count) 项")
    }

    private var dateMenu: some View {
        BusinessMenu(width: PopupMetrics.menuWidthCompact, title: "批量改期") {
            BusinessMenuOption("今天", symbol: "sun.max") {
                workspace.applyBulk(.schedule(TaskSchedule(dueAt: workspace.dateFromToday(0))))
            }
            BusinessMenuOption("明天", symbol: "sunrise") {
                workspace.applyBulk(.schedule(TaskSchedule(dueAt: workspace.dateFromToday(1))))
            }
            BusinessMenuOption("下周", symbol: "calendar.badge.clock") {
                workspace.applyBulk(.schedule(TaskSchedule(dueAt: workspace.dateFromToday(7))))
            }
            Divider()
            BusinessMenuOption("清除日期", symbol: "calendar.badge.minus") {
                workspace.applyBulk(.schedule(TaskSchedule()))
            }
        } label: {
            iconActionLabel("calendar")
        }
        .fixedSize()
        .hoverTip("批量改期")
        .accessibilityLabel("批量改期")
    }

    private var listMenu: some View {
        BusinessMenu(width: PopupMetrics.menuWidthCompact, title: "移动到清单") {
            BusinessMenuOption(TaskList.inbox.name, symbol: "tray") {
                workspace.applyBulk(.move(TaskList.inbox.name))
            }
            let lists = workspace.activeListNames.filter { $0 != TaskList.inbox.name }
            if !lists.isEmpty { Divider() }
            ForEach(lists, id: \.self) { name in
                BusinessMenuOption(name, symbol: "list.bullet") {
                    workspace.applyBulk(.move(name))
                }
            }
        } label: {
            iconActionLabel("folder")
        }
        .fixedSize()
        .hoverTip("批量移动到清单")
        .accessibilityLabel("批量移动到清单")
    }

    private var priorityMenu: some View {
        BusinessMenu(width: PopupMetrics.menuWidthCompact, title: "批量优先级") {
            ForEach([TaskPriority.high, .medium, .low, .none], id: \.self) { priority in
                BusinessMenuOption(priority.title, symbol: "flag.fill", color: priority.menuColor) {
                    workspace.applyBulk(.priority(priority))
                }
            }
        } label: {
            iconActionLabel("flag")
        }
        .fixedSize()
        .hoverTip("批量设置优先级")
        .accessibilityLabel("批量设置优先级")
    }

    private func iconActionLabel(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 11.5))
            .foregroundStyle(WFColors.secondaryText)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
            .rowHoverBackground(selected: false, cornerRadius: 5)
    }

    private func compactAction(_ title: String, symbol: String, tint: Color = WFColors.secondaryText,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
                .rowHoverBackground(selected: false, cornerRadius: 5)
        }
        .buttonStyle(.plain)
        .hoverTip(title)
        .accessibilityLabel(title)
    }
}
