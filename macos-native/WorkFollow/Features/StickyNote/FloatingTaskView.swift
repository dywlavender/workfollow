import SwiftUI

/// Task actions for the floating TipTap editor.
struct FloatingTaskView: View {
    let taskID: UUID
    @ObservedObject var workspace: TaskWorkspaceModel
    let environment: AppEnvironment?
    let editorHandle: TipTapCompactHandle
    let onClose: () -> Void
    let onOpenInMain: () -> Void
    private enum Picker { case tags, relation }
    @State private var picker: Picker?

    var body: some View {
        if let task = workspace.task(for: taskID), task.deletedAt == nil {
            FloatingEditorView(documentID: taskID,
                title: Binding(get: { workspace.task(for: taskID)?.title ?? "" },
                               set: { _ = workspace.setTitle(taskID, $0) }),
                document: task.document,
                options: .task(task, floating: true, aiSelection: AISelectionWindowController.shared.isAvailable),
                directory: environment?.workspaceDirectory ?? NativePreviewRepository.directory,
                onDocumentChange: { _ = workspace.setDocument(taskID, $0) },
                taskActions: .forTask(taskID, workspace: workspace, environment: environment, createChild: {
                    onOpenInMain()
                    workspace.requestChildTitleEditor(for: taskID)
                }, openTags: { picker = .tags }, openRelation: { picker = .relation }),
                editorHandle: editorHandle,
                onIssue: { environment?.feedback.show(FeedbackEvent(kind: .error, message: $0)) },
                onClose: onClose, actions: actions(task),
                topBar: {
                    FloatingTaskTopBar(taskID: taskID, workspace: workspace)
                })
        }
    }

    private func actions(_ task: Task) -> some View {
        HStack(spacing: 10) {
            Button { picker = picker == .tags ? nil : .tags } label: {
                Image(systemName: "tag").frame(width: 24, height: 24)
            }
            .hoverTip("标签")
            .background(AnchoredPropertyPanel(isPresented: binding(.tags),
                width: PopupMetrics.tagPickerWidth, prefersAbove: true,
                placement: .verticalInOwner, title: "任务标签") {
                    TaskTagPickerPopover(initialTags: task.tags, workspace: workspace,
                        onCancel: { picker = nil }, onApply: { tags in
                            workspace.setTags(taskID, tags)
                            picker = nil
                        })
                })
            Button { picker = picker == .relation ? nil : .relation } label: {
                Image(systemName: "link").frame(width: 24, height: 24)
            }
            .hoverTip("关联任务或笔记")
            .background(AnchoredPropertyPanel(isPresented: binding(.relation),
                width: PopupMetrics.relationPickerWidth, prefersAbove: true,
                placement: .verticalInOwner, title: "任务关联") {
                    TaskRelationPicker(sourceTaskID: taskID, tasks: workspace.allTasks,
                        notes: environment?.notesWorkspace.notes ?? [], sourceNoteID: task.sourceNoteID,
                        onSelect: { target in
                            guard TaskRelationSelection.apply(target, sourceTaskID: taskID,
                                workspace: workspace, notes: environment?.notesWorkspace.notes ?? [],
                                handle: editorHandle, requiresSelection: false) else { return false }
                            picker = nil
                            return true
                        }, onCancel: { picker = nil })
                })
        }
        .buttonStyle(.plain).foregroundStyle(WFColors.secondaryText)
    }

    private func binding(_ value: Picker) -> Binding<Bool> {
        Binding(get: { picker == value }, set: { if !$0, picker == value { picker = nil } })
    }
}
