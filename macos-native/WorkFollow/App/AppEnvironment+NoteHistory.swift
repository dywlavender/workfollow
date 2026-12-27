import Foundation

struct NoteHistoryRequest: Identifiable {
    let id: UUID
}

extension AppEnvironment {
    func showNoteHistory(_ id: UUID, from editor: TipTapNoteWebView? = nil) {
        guard let note = notesWorkspace.note(id), note.deletedAt == nil else { return }
        if let editor, editor === floatingTipTapEditors[id] {
            editor.commandState.historyRequest = NoteHistoryRequest(id: id)
        } else {
            noteHistoryRequest = NoteHistoryRequest(id: id)
        }
    }

    func currentNoteForComparison(_ id: UUID) async throws -> TipTapNoteNode {
        try await noteHistoryEditor(for: id)?.captureLatest()
        let note = try noteForHistory(id)
        return try await _Concurrency.Task.detached(priority: .userInitiated) {
            try LegacyQuillToTipTapMigrator.document(for: note)
        }.value
    }

    func observeNoteHistory(_ changes: TaskChangeSet) {
        for change in changes.entries {
            guard let previous = change.before, previous.isNoteTask else { continue }
            if change.operation == .delete {
                if previous.deletedAt != nil {
                    let store = noteHistoryStore
                    _Concurrency.Task { try? await store.purge(noteID: previous.id) }
                }
                continue
            }
            guard let current = change.after, current.isNoteTask, current.deletedAt == nil,
                  !change.changedFields.isDisjoint(with: [.title, .document]) else { continue }
            let store = noteHistoryStore
            let date = taskWorkspace.clock()
            if notesWorkspace.isSavingTipTapNote {
                let note = Note(task: current)
                let beforeNote = (!previous.title.isEmpty || !previous.document.isEmpty) ? Note(task: previous) : nil
                _Concurrency.Task {
                    if let beforeNote { try? await store.recordDailyBaselineIfNeeded(beforeNote, at: date) }
                    try? await store.edited(note, at: date)
                }
            } else if !previous.title.isEmpty || !previous.document.isEmpty {
                let note = Note(task: previous)
                _Concurrency.Task { try? await store.record(note, reason: .automatic, at: date) }
            }
        }
    }

    func scheduleNoteSnapshot(_ id: UUID) {
        guard let note = nonemptyNoteForSnapshot(id) else { return }
        let store = noteHistoryStore
        let date = taskWorkspace.clock()
        _Concurrency.Task { try? await store.record(note, reason: .automatic, at: date) }
    }

    func saveAutomaticNoteSnapshot(_ id: UUID) async {
        guard let note = nonemptyNoteForSnapshot(id) else { return }
        try? await noteHistoryStore.record(note, reason: .automatic, at: taskWorkspace.clock())
    }

    func saveNoteSnapshot(_ id: UUID, reason: NoteRevision.Reason) async throws {
        try await noteHistoryEditor(for: id)?.captureLatest()
        let note = try noteForHistory(id)
        try await noteHistoryStore.record(note, reason: reason, at: taskWorkspace.clock())
    }

    func saveManualNoteSnapshot(_ id: UUID, feedback center: FeedbackCenter? = nil) {
        let center = center ?? feedback
        _Concurrency.Task {
            do {
                try await saveNoteSnapshot(id, reason: .manual)
                center.show(FeedbackEvent(kind: .success, message: "已保存笔记快照"))
            } catch {
                center.show(FeedbackEvent(kind: .error, message: error.localizedDescription))
            }
        }
    }

    func applyNoteAIRewrite(_ text: String, version: TipTapAIEditorVersion,
                            in editor: TipTapNoteWebView) async throws -> Bool {
        guard !editor.commandState.value.source, version.matches(editor),
              let packet = try await editor.call("aiBodySnapshot", [:]) as? [String: Any],
              TipTapAIEditorVersion(packet: packet) == version else { return false }
        try await saveNoteSnapshot(version.noteID, reason: .beforeAI)
        guard version.matches(editor) else { return false }
        var request = version.packet
        request["text"] = text
        guard (try await editor.call("aiWriteBody", request) as? Int) != nil else { return false }
        if editor.window?.isKeyWindow == true, version.matches(editor) { editor.focusEditor() }
        return true
    }

    func restoreNoteVersion(_ revision: NoteRevision) async throws {
        let document = try await noteHistoryStore.document(at: revision)
        let id = revision.noteID
        let editor = noteHistoryEditor(for: id)
        try await editor?.relinquishEditing(of: id)
        defer { editor?.resumeEditing(of: id) }

        let original = try noteForHistory(id)
        try await noteHistoryStore.record(original, reason: .beforeRestore, at: taskWorkspace.clock())
        let latest = try noteForHistory(id)
        guard latest.title == original.title, latest.document == original.document else {
            throw TipTapNoteWebView.Failure.concurrentChange
        }
        notesWorkspace.saveTipTapNote(id, title: document.title, heading: document.nativeTitle,
                                      document: document.nativeBody())
        try await flushWorkspaceChanges()
    }

    @discardableResult
    func copyNoteVersion(_ revision: NoteRevision) async throws -> UUID {
        let source = try noteForHistory(revision.noteID)
        let document = try await noteHistoryStore.document(at: revision)
        let title = document.title.isEmpty ? "未命名笔记（历史副本）" : document.title + "（历史副本）"
        let id = notesWorkspace.create(folder: source.folder, title: title, document: document.nativeBody())
        notesWorkspace.reveal(id)
        try await flushWorkspaceChanges()
        return id
    }

    private func noteHistoryEditor(for id: UUID) -> TipTapNoteWebView? {
        if let floating = floatingTipTapEditors[id] { return floating }
        guard let editor = visibleTipTapNoteEditor, editor.presentedNoteID == id else { return nil }
        return editor
    }

    private func noteForHistory(_ id: UUID) throws -> Note {
        guard canSeedWelcomeGuide, let note = notesWorkspace.note(id), note.deletedAt == nil else {
            throw TipTapNoteWebView.Failure.notOpen
        }
        return note
    }

    private func nonemptyNoteForSnapshot(_ id: UUID) -> Note? {
        guard let note = try? noteForHistory(id), !note.title.isEmpty || !note.document.isEmpty else { return nil }
        return note
    }
}
