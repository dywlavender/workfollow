import AppKit
import SwiftUI

struct TaskTrashView: View {
    @ObservedObject var workspace: TaskWorkspaceModel
    @EnvironmentObject private var environment: AppEnvironment
    @State private var dragOrigin: CGFloat?
    @State private var confirmClear = false
    @State private var purgeID: UUID?
    @State private var confirmBatchPurge = false
    @State private var query = ""
    @State private var selectedIDs: Set<UUID> = []

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= WFMetrics.splitMinimum
            let maximum = max(WFMetrics.listMinimum,
                              min(WFMetrics.listMaximum,
                                  geometry.size.width - WFMetrics.inspectorMinimum - WFMetrics.divider))
            let boundedWidth = min(max(workspace.taskListPaneWidth, WFMetrics.listMinimum), maximum)
            if wide {
                HStack(spacing: 0) {
                    list
                        .frame(width: boundedWidth)
                    Rectangle().fill(WFColors.border).frame(width: WFMetrics.divider)
                        .overlay {
                            Color.clear.frame(width: WFSpace.sm).contentShape(Rectangle())
                                .onHover { inside in
                                    if inside { NSCursor.resizeLeftRight.push() }
                                    else { NSCursor.pop() }
                                }
                                .gesture(DragGesture(minimumDistance: 1)
                                    .onChanged { value in
                                        if dragOrigin == nil { dragOrigin = boundedWidth }
                                        workspace.setTaskListPaneWidth(min(max((dragOrigin ?? boundedWidth)
                                            + value.translation.width, WFMetrics.listMinimum), maximum))
                                    }
                                    .onEnded { _ in dragOrigin = nil })
                        }
                    inspector(showBack: false)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let task = selectedTrashTask {
                inspector(showBack: true, task: task)
            } else {
                list
            }
        }
        .onAppear {
            if workspace.selectedTask?.deletedAt == nil { workspace.select(nil) }
        }
        .overlay {
            GeometryReader { overlayGeometry in
                if confirmClear {
                    TaskTrashConfirmationOverlay(
                        title: "清空垃圾桶",
                        message: "垃圾桶中的任务将被永久删除，确定清空垃圾桶吗？",
                        confirmTitle: "全部删除",
                        width: min(440, max(280, overlayGeometry.size.width - 40)),
                        onCancel: { confirmClear = false },
                        onConfirm: {
                            confirmClear = false
                            selectedIDs = []
                            workspace.emptyTrash()
                        })
                } else if confirmBatchPurge {
                    let targets = activeSelection
                    TaskTrashConfirmationOverlay(
                        title: "永久删除选中的 \(targets.count) 个任务？",
                        message: "所选任务和它们的子任务将无法恢复。",
                        confirmTitle: "永久删除",
                        width: min(440, max(280, overlayGeometry.size.width - 40)),
                        onCancel: { confirmBatchPurge = false },
                        onConfirm: {
                            confirmBatchPurge = false
                            purgeBatch(targets)
                        })
                } else if let id = purgeID {
                    TaskTrashConfirmationOverlay(
                        title: "永久删除任务？",
                        message: "该任务和它的子任务将无法恢复。",
                        confirmTitle: "永久删除",
                        width: min(440, max(280, overlayGeometry.size.width - 40)),
                        onCancel: { purgeID = nil },
                        onConfirm: {
                            purgeID = nil
                            selectedIDs.remove(id)
                            workspace.permanentlyDelete(id)
                        })
                }
            }
        }
    }

    private var selectedTrashTask: Task? {
        guard let task = workspace.selectedTask, task.deletedAt != nil else { return nil }
        return task
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredTasks: [Task] {
        let needle = trimmedQuery
        guard !needle.isEmpty else { return workspace.deletedTasks }
        return workspace.deletedTasks.filter { task in
            task.title.localizedCaseInsensitiveContains(needle)
                || task.list.name.localizedCaseInsensitiveContains(needle)
                || task.document.matches(needle, prefix: task.title)
        }
    }

    private var activeSelection: Set<UUID> {
        selectedIDs.intersection(Set(filteredTasks.map(\.id)))
    }

    private var list: some View {
        let rows = filteredTasks
        let allSelected = !rows.isEmpty && rows.allSatisfy { selectedIDs.contains($0.id) }
        return VStack(alignment: .leading, spacing: WFSpace.md) {
            HStack(spacing: WFSpace.md) {
                Label("垃圾桶", systemImage: "trash").font(WFType.pageTitle)
                Spacer(minLength: 0)
                if !rows.isEmpty {
                    Button(allSelected ? "取消全选" : "全选") {
                        selectedIDs = allSelected ? [] : Set(rows.map(\.id))
                    }
                    .buttonStyle(.plain).hidesSystemFocusEffect()
                    .font(WFType.supporting)
                    .foregroundStyle(WFColors.accent)
                }
                Button { confirmClear = true } label: { Image(systemName: "trash.slash") }
                    .buttonStyle(.plain).hidesSystemFocusEffect()
                    .hoverTip("清空垃圾桶")
                    .disabled(workspace.deletedTasks.isEmpty)
            }
            .padding(.horizontal, WFSpace.xl)
            .padding(.top, WFSpace.xl)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(WFColors.tertiaryText)
                TextField("搜索垃圾桶任务", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .frame(height: 26)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 11.5))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(WFColors.tertiaryText)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(WFColors.quickAddIdleFill, in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, WFSpace.xl)

            ScrollView {
                LazyVStack(spacing: 0) {
                    if rows.isEmpty {
                        Text(trimmedQuery.isEmpty ? "垃圾桶是空的" : "没有匹配的已删除任务")
                            .font(WFType.body).foregroundStyle(WFColors.secondaryText)
                            .frame(maxWidth: .infinity).padding(.vertical, WFSpace.page)
                    }
                    ForEach(rows) { task in
                        TrashTaskRow(task: task, workspace: workspace,
                                     checked: selectedIDs.contains(task.id),
                                     onToggleCheck: {
                                         if selectedIDs.contains(task.id) { selectedIDs.remove(task.id) }
                                         else { selectedIDs.insert(task.id) }
                                     },
                                     onRestore: {
                                         selectedIDs.remove(task.id)
                                         workspace.restoreDeleted(task.id)
                                     },
                                     onPurge: { purgeID = task.id })
                        Divider().padding(.leading, WFSpace.page)
                    }
                }
                .padding(.horizontal, WFSpace.md)
            }
            .compactScrollbars()

            if !activeSelection.isEmpty {
                batchBar(activeSelection)
                    .padding(.horizontal, WFSpace.xl)
                    .padding(.bottom, WFSpace.md)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .workfollowPageSurface()
    }

    private func batchBar(_ ids: Set<UUID>) -> some View {
        HStack(spacing: 8) {
            Text("已选 \(ids.count) 项")
                .font(WFType.captionStrong)
                .foregroundStyle(WFColors.accent)
                .monospacedDigit()
            Spacer(minLength: 4)
            Button("恢复") { restoreBatch(ids) }
                .buttonStyle(.plain)
                .font(WFType.supporting)
                .foregroundStyle(WFColors.accent)
            Button("永久删除") { confirmBatchPurge = true }
                .buttonStyle(.plain)
                .font(WFType.supporting)
                .foregroundStyle(WFColors.danger)
            Button { selectedIDs = [] } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(WFColors.tertiaryText)
                    .frame(width: 22, height: 24)
            }
            .buttonStyle(.plain)
            .hoverTip("取消选择")
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(WFColors.selection, in: RoundedRectangle(cornerRadius: 8))
    }

    private func restoreBatch(_ ids: Set<UUID>) {
        // 先恢复父任务，再恢复子任务，避免子任务因父任务尚未恢复而被跳过。
        let ordered = workspace.deletedTasks.filter { ids.contains($0.id) }
            .sorted { ($0.parentID == nil ? 0 : 1) < ($1.parentID == nil ? 0 : 1) }
        var restored = 0
        for task in ordered {
            if let parentID = task.parentID, workspace.task(for: parentID)?.deletedAt != nil { continue }
            workspace.restoreDeleted(task.id)
            restored += 1
        }
        selectedIDs.subtract(ids)
        if restored > 0 {
            environment.feedback.show(FeedbackEvent(kind: .success, message: "已恢复 \(restored) 个任务"))
        }
    }

    private func purgeBatch(_ ids: Set<UUID>) {
        for id in ids {
            guard workspace.task(for: id)?.deletedAt != nil else { continue }
            workspace.permanentlyDelete(id)
        }
        selectedIDs.subtract(ids)
    }

    @ViewBuilder
    private func inspector(showBack: Bool, task: Task? = nil) -> some View {
        if let task = task ?? selectedTrashTask {
            VStack(spacing: 0) {
                HStack(spacing: WFSpace.md) {
                    if showBack {
                        Button { workspace.select(nil) } label: {
                            Label("返回", systemImage: "chevron.left")
                        }.buttonStyle(.plain)
                    }
                    Spacer()
                    Button("恢复") { workspace.restoreDeleted(task.id) }
                        .disabled(task.parentID.flatMap { workspace.task(for: $0)?.deletedAt } != nil)
                    Button("永久删除", role: .destructive) { purgeID = task.id }
                }
                .padding(.horizontal, WFSpace.xl)
                .padding(.vertical, WFSpace.md)
                TaskInspectorShell(workspace: workspace, showBack: showBack)
            }
        } else {
            VStack(spacing: WFSpace.md) {
                Image(systemName: "hand.point.up.left").font(.title2)
                Text("选择一个任务").font(WFType.body)
            }
            .foregroundStyle(WFColors.secondaryText)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .workfollowPageSurface()
        }
    }
}

private struct TrashTaskRow: View {
    let task: Task
    @ObservedObject var workspace: TaskWorkspaceModel
    let checked: Bool
    let onToggleCheck: () -> Void
    let onRestore: () -> Void
    let onPurge: () -> Void

    var body: some View {
        HStack(spacing: WFSpace.sm) {
            Button(action: onToggleCheck) {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 13.5))
                    .foregroundStyle(checked ? WFColors.accent : WFColors.tertiaryText)
                    .frame(width: 22, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).hidesSystemFocusEffect()
            .accessibilityLabel(checked ? "取消选择" : "选择任务")
            let selectRow = { workspace.select(task.id) }
            Button(action: selectRow) {
                HStack(spacing: WFSpace.md) {
                    Image(systemName: task.isAbandoned ? "circle.slash"
                                     : task.isClosed ? "checkmark.square.fill" : "square")
                        .foregroundStyle(WFColors.tertiaryText)
                    Text(task.title.isEmpty ? "未命名任务" : task.title)
                        .font(WFType.listTitle)
                        .strikethrough(true, color: WFColors.tertiaryText)
                        .foregroundStyle(WFColors.secondaryText)
                        .lineLimit(1)
                    Spacer(minLength: WFSpace.sm)
                    Text("\(task.list.name) · \(deletedLabel)")
                        .font(WFType.supporting)
                        .foregroundStyle(WFColors.tertiaryText)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: WFMetrics.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).hidesSystemFocusEffect()
            // 窗口未激活时的首击直达（见 FirstMouseAction）。
            .firstMouseAction(selectRow)
            Button(action: onRestore) {
                Image(systemName: "arrow.uturn.backward")
            }.buttonStyle(.plain).hidesSystemFocusEffect().hoverTip("恢复任务")
                .disabled(task.parentID.flatMap { workspace.task(for: $0)?.deletedAt } != nil)
            Button(action: onPurge) { Image(systemName: "trash.slash") }
                .buttonStyle(.plain).hidesSystemFocusEffect().hoverTip("永久删除任务")
        }
        .padding(.horizontal, WFSpace.sm)
        .contentShape(Rectangle())
        .rowHoverBackground(selected: workspace.selectedTaskID == task.id || checked)
    }

    private var deletedLabel: String {
        guard let date = task.deletedAt else { return "已删除" }
        return date.formatted(date: .abbreviated, time: .omitted) + " 删除"
    }
}

private struct TaskTrashConfirmationOverlay: View {
    let title: String
    let message: String
    let confirmTitle: String
    let width: CGFloat
    let onCancel: () -> Void
    let onConfirm: () -> Void

    private var actionWidth: CGFloat { min(132, max(0, (width - 64) / 2)) }

    var body: some View {
        ZStack {
            Color.black.opacity(0.28).ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onCancel)
            VStack(alignment: .leading, spacing: 0) {
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(WFColors.onAccent)
                        .frame(width: 22, height: 22)
                        .background(.red, in: Circle())
                }
                .buttonStyle(.plain)
                .hoverTip("取消")
                .padding(.bottom, WFSpace.xs)
                Text(title)
                    .font(WFType.pageTitle)
                    .frame(maxWidth: .infinity, alignment: .center)
                Text(message)
                    .font(WFType.body)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.top, WFSpace.xl)
                HStack(spacing: WFSpace.md) {
                    Spacer(minLength: 0)
                    Button("取消", action: onCancel)
                        .buttonStyle(.bordered)
                        .frame(width: actionWidth, height: 40)
                    Button(confirmTitle, action: onConfirm)
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .frame(width: actionWidth, height: 40)
                }
                .padding(.top, WFSpace.xxl)
            }
            .padding(WFSpace.xl)
            .frame(width: width, alignment: .leading)
            .background {
                ThemedPopupSurface()
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .shadow(color: .black.opacity(0.18), radius: 22, y: 9)
            .onTapGesture {}
        }
        .onExitCommand(perform: onCancel)
    }
}
