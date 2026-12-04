import AppKit
import Combine

/// Each floating note owns a TipTap editor for the lifetime of its panel.
@MainActor
final class FloatingNoteWindowController: ObservableObject {
    static let shared = FloatingNoteWindowController()
    @Published private(set) var openNoteIDs: Set<UUID> = []
    private let windows: FloatingEditorWindowController
    private weak var environment: AppEnvironment?
    private var createdNoteIDs: Set<UUID> = []
    private var openingNoteIDs: Set<UUID> = []
    private var windowSubscription: AnyCancellable?
    private var revisionSubscription: AnyCancellable?
    private var appearanceSubscription: AnyCancellable?
    #if DEBUG
    var actionObservation: ((String, NSView) -> Void)?
    #endif

    init(windows: FloatingEditorWindowController = .shared) {
        self.windows = windows
        windowSubscription = windows.$openIDs.sink { [weak self] ids in
            self?.openNoteIDs = Set(ids.compactMap {
                if case .note(let id) = $0 { return id }
                return nil
            })
        }
    }

    func attach(environment: AppEnvironment) {
        guard self.environment !== environment else { return }
        closeAll()
        self.environment = environment
        revisionSubscription = environment.notesWorkspace.$revision.dropFirst()
            .sink { [weak self] _ in self?.pruneClosedNotes() }
        appearanceSubscription = environment.$appearance.dropFirst()
            .sink { [weak self] appearance in
                guard let self else { return }
                self.windows.applyAppearance(appearance, to: Set(self.openNoteIDs.map(FloatingEditorID.note)))
            }
    }

    func isOpen(_ noteID: UUID) -> Bool { openNoteIDs.contains(noteID) }

    @discardableResult
    func openNewFloatingNote(folder: String? = nil) -> UUID? {
        guard let environment else { return nil }
        let id = environment.notesWorkspace.create(folder: folder, select: false)
        createdNoteIDs.insert(id)
        open(noteID: id)
        return id
    }

    func open(noteID: UUID) {
        guard let environment,
              let note = environment.notesWorkspace.note(noteID), note.deletedAt == nil,
              !environment.storageNeedsReload
        else { return }
        if isOpen(noteID) { bringToFront(noteID: noteID); return }
        guard openingNoteIDs.insert(noteID).inserted else { return }
        _Concurrency.Task {
            defer { openingNoteIDs.remove(noteID) }
            do {
                try await environment.prepareMainNoteHandoff(noteID)
                guard self.environment === environment,
                      let note = environment.notesWorkspace.note(noteID), note.deletedAt == nil else {
                    environment.resumeMainNoteEditing(noteID)
                    return
                }
                show(noteID, environment: environment)
            } catch {
                environment.resumeMainNoteEditing(noteID)
                environment.feedback.show(FeedbackEvent(kind: .error, message: error.localizedDescription))
            }
        }
    }

    private func show(_ noteID: UUID, environment: AppEnvironment) {
        let editor = environment.makeTipTapNoteEditor(commandState: TipTapNoteCommandState(), surface: .floating)
        environment.floatingTipTapEditors[noteID] = editor
        windows.open(id: .note(noteID), title: "笔记浮窗", appearance: environment.appearance,
            onClose: { [weak self, weak environment] in
                guard let environment else { return }
                let closedEditor = environment.floatingTipTapEditors.removeValue(forKey: noteID)
                closedEditor?.onIssue = nil
                closedEditor?.onWritingSelection = nil
                closedEditor?.onOpenWritingConversation = nil
                closedEditor?.dismissInlineWriting()
                environment.resumeMainNoteEditing(noteID)
                self?.discardIfUntouched(noteID, environment: environment)
                NoteAIConversationStore.shared.model(for: noteID).clearSelectionTargets()
            }) { panel in
                panel.saveBeforeClose = { [weak environment, weak editor] in
                    guard let environment, let editor else { return true }
                    do {
                        do {
                            try await editor.relinquishEditing(of: noteID)
                        } catch TipTapNoteWebView.Failure.notOpen {
                            // No live web session remains for this note; flush persisted changes and allow closing.
                        }
                        await environment.saveAutomaticNoteSnapshot(noteID)
                        try await environment.flushWorkspaceChanges()
                        return true
                    } catch {
                        editor.resumeEditing(of: noteID)
                        editor.onIssue?(error.localizedDescription)
                        return false
                    }
                }
                panel.saveOnResignKey = { [weak editor, weak panel] in
                    guard let editor, panel?.isKeyWindow == false else { return }
                    do { try await editor.captureLatest() }
                    catch { editor.onIssue?(error.localizedDescription) }
                }
                let content = FloatingNoteView(noteID: noteID, notes: environment.notesWorkspace, editor: editor,
                    commandState: editor.commandState, onClose: { [weak self] in self?.close(noteID: noteID) })
                    .environmentObject(environment)
                #if DEBUG
                return content.environment(\.workflowActionObservation, actionObservation)
                #else
                return content
                #endif
            }
    }

    func bringToFront(noteID: UUID) {
        windows.bringToFront(.note(noteID))
        environment?.floatingTipTapEditors[noteID]?.focusEditor()
    }

    @discardableResult
    func revealSearchMatch(_ request: SearchRevealRequest, in environment: AppEnvironment) -> Bool {
        guard self.environment === environment, let editor = environment.floatingTipTapEditors[request.targetID],
              let note = environment.notesWorkspace.note(request.targetID), note.deletedAt == nil else { return false }
        bringToFront(noteID: request.targetID)
        if !request.query.isEmpty || request.blockID != nil { editor.queueReveal(request) }
        return true
    }

    func close(noteID: UUID) { windows.close(.note(noteID)) }
    func closeAll() { for id in Array(openNoteIDs) { close(noteID: id) } }

    func discardUntouchedNotes(in environment: AppEnvironment) {
        for id in Array(createdNoteIDs) where environment.floatingTipTapEditors[id] != nil {
            discardIfUntouched(id, environment: environment)
        }
    }

    private func discardIfUntouched(_ id: UUID, environment: AppEnvironment) {
        if createdNoteIDs.remove(id) != nil { environment.notesWorkspace.discardEmptyNote(id) }
    }

    private func pruneClosedNotes() {
        guard let environment else { return }
        for id in Array(openNoteIDs) where !environment.notesWorkspace.notes.contains(where: {
            $0.id == id && $0.deletedAt == nil
        }) { close(noteID: id) }
    }
}
