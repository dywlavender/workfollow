import Foundation

/// Narrow callbacks supplied by the task host. The shared editor never owns a workspace.
struct TaskEditorHostActions {
    let createChild: () -> Void
    let openTags: () -> Void
    let openRelation: () -> Void
    let openLink: (String) -> Bool
    /// `#` 标签补全：候选来自工作区已有标签，选中后把标签挂到任务上。
    var availableTags: () -> [String] = { [] }
    var addTag: (String) -> Void = { _ in }
    /// `~` 清单补全：候选是未归档清单，选中后把任务移进该清单。
    var availableLists: () -> [String] = { [] }
    var moveToList: (String) -> Void = { _ in }
    /// 粘贴文件成附件（TI2-03 剩余项）。
    var pasteFiles: ([URL]) -> Void = { _ in }
    var checklistReminderNotice: () -> String? = { nil }
    var commitReminder: (UUID, Date?, NativeDocument) -> Void = { _, _, _ in }
    var searchLinks: (String) -> [[String: String]] = { _ in [] }
    var clock: () -> Date = Date.init
    var calendar = Calendar.current

    @MainActor
    static func forTask(_ id: UUID, workspace: TaskWorkspaceModel, environment: AppEnvironment?,
                        createChild: @escaping () -> Void, openTags: @escaping () -> Void,
                        openRelation: @escaping () -> Void) -> Self {
        Self(createChild: createChild, openTags: openTags, openRelation: openRelation,
             openLink: { raw in
                 guard let url = URL(string: raw) else { return false }
                 return environment?.openResourceLink(url) ?? false
             },
             availableTags: { workspace.tagNames },
             addTag: { name in
                 guard let task = workspace.task(for: id), !task.tags.contains(name) else { return }
                 workspace.setTags(id, task.tags + [name])
             },
             availableLists: { workspace.availableListNames.filter { $0 != workspace.task(for: id)?.list.name } },
             moveToList: { name in
                 guard workspace.availableListNames.contains(name) else { return }
                 _ = workspace.moveToList(id, TaskList(name: name))
             },
             pasteFiles: { urls in
                 guard let task = workspace.task(for: id), task.deletedAt == nil else { return }
                 do {
                     let attachments = try NativeAttachmentFiles.importFiles(urls)
                     if !attachments.isEmpty { workspace.setAttachments(id, task.attachments + attachments) }
                 } catch { environment?.feedback.show(FeedbackEvent(kind: .error, message: error.localizedDescription)) }
             },
             checklistReminderNotice: { environment?.reminders.checklistReminderNotice },
             commitReminder: { blockID, date, document in
                 _ = workspace.setChecklistItemReminder(id, blockID: blockID, at: date, editorDocument: document)
             },
             searchLinks: { query in
                 TaskRelationProjection.targets(sourceTaskID: id, tasks: workspace.allTasks,
                     notes: environment?.notesWorkspace.notes ?? [], query: query).prefix(12).map {
                         ["href": $0.reference.target, "title": $0.title, "location": $0.subtitle,
                          "kind": $0.id.hasPrefix("task:") ? "task" : "note"]
                     }
             }, clock: workspace.clock, calendar: workspace.calendar)
    }
}
