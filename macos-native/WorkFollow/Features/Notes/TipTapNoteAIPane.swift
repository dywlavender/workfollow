import SwiftUI

struct TipTapNoteAIPane: View {
    let note: Note
    let editor: TipTapNoteWebView
    let sourceModeActive: Bool
    let onClose: () -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @State private var destination = TaskList.inbox.name
    @State private var sectionID: String?
    @State private var draftEdit: NoteAIDraftEditTarget?
    @StateObject private var draftEditor = TipTapCompactHandle()

    private var tasks: TaskWorkspaceModel { environment.taskWorkspace }
    private var model: NoteAIConversationModel { NoteAIConversationStore.shared.model(for: note.id) }

    var body: some View {
        NoteAIPaneView(model: model, tasks: tasks, noteID: note.id,
            noteTitle: note.title.isEmpty ? "未命名笔记" : note.title,
            noteContentIsEmpty: note.document.isEmpty,
            canReplaceBody: note.deletedAt == nil,
            sourceModeActive: sourceModeActive,
            destination: $destination, sectionID: $sectionID,
            makeContext: makeContext,
            onReplaceBody: replaceBody,
            onEditDraft: { exchangeID, draftID, rect in
                let anchor = PlanningAnchorRef()
                anchor.rect = rect
                draftEdit = NoteAIDraftEditTarget(exchangeID: exchangeID, draftID: draftID, anchor: anchor)
            },
            onRevealTasks: { ids in
                if let id = ids.first { _ = environment.openResourceLink(NativeResourceLink.task(id).url) }
            },
            onOpenNote: { id in _ = environment.openResourceLink(NativeResourceLink.note(id).url) },
            onClose: onClose)
            .overlay { draftOverlay }
    }

    @ViewBuilder
    private var draftOverlay: some View {
        if let draftEdit, let exchange = model.exchange(id: draftEdit.exchangeID),
           let session = exchange.taskSession, let request = exchange.taskRequest {
            PlanningOverlayLayer(anchor: draftEdit.anchor,
                placement: WFOverlayPlacement(preferredSide: .left, alignment: .center),
                size: NoteAIPaneMetrics.draftEditorSize, onDismiss: closeDraftEditor) {
                NoteAITaskDraftEditorHost(session: session, draftID: draftEdit.draftID,
                    request: request, destination: destination, tasks: tasks, editorHandle: draftEditor, onClose: closeDraftEditor)
                    .environmentObject(environment)
            }
        }
    }

    private func closeDraftEditor() {
        let id = draftEdit?.draftID
        _Concurrency.Task { @MainActor in
            do {
                try await draftEditor.flush()
                if draftEdit?.draftID == id { draftEdit = nil }
            } catch {
                environment.feedback.show(FeedbackEvent(kind: .error, message: error.localizedDescription))
            }
        }
    }

    private func makeContext() async -> NoteAIContext? {
        guard editor.presentedNoteID == note.id, editor.permitsEditing,
              !editor.commandState.value.source,
              let packet = try? await editor.call("aiBodySnapshot", [:]) as? [String: Any],
              let version = TipTapAIEditorVersion(packet: packet), version.noteID == note.id, version.matches(editor),
              !editor.commandState.value.source,
              let title = packet["title"] as? String, let body = packet["content"] as? String else { return nil }
        let titles = tasks.allTasks.filter {
            $0.deletedAt == nil && ($0.sourceNoteID == note.id || note.linkedTaskIDs.contains($0.id))
        }.map(\.title)
        return NoteAIContext(noteID: note.id, title: title.isEmpty ? "未命名笔记" : title,
            content: body, referenceDate: note.updatedAt, existingTitles: titles, editorVersion: version)
    }

    private func replaceBody(_ context: NoteAIContext, _ text: String) async -> Bool {
        guard let version = context.editorVersion, version.noteID == note.id else { return false }
        do { return try await environment.applyNoteAIRewrite(text, version: version, in: editor) }
        catch {
            environment.feedback.show(FeedbackEvent(kind: .error, message: error.localizedDescription))
            return false
        }
    }

}

