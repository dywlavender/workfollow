import AppKit

extension AppEnvironment {
    func trashTipTapNote(_ id: UUID) {
        _Concurrency.Task { @MainActor in
            do {
                if let editor = floatingTipTapEditors[id] ?? visibleTipTapNoteEditor, editor.presentedNoteID == id {
                    try await editor.captureLatest()
                }
                notesWorkspace.delete(id)
            } catch {
                feedback.show(FeedbackEvent(kind: .error, message: error.localizedDescription))
            }
        }
    }

    func exportTipTapNote(_ note: Note, as format: TipTapNoteExportFormat = .markdown,
                          from origin: TipTapNoteWebView? = nil) {
        let floating = floatingTipTapEditors[note.id]
        let editor = floating ?? origin ?? tipTapNoteEditor
        let originWindow = origin?.window
        if floating == nil && editor.presentedNoteID != note.id { notesWorkspace.reveal(note.id) }
        _Concurrency.Task { @MainActor in
            do {
                let snapshot = try await TipTapNoteExport.snapshot(of: note.id, from: editor, as: format)
                let title = notesWorkspace.note(note.id)?.title ?? note.title
                let panel = NSSavePanel()
                panel.title = "导出笔记"
                panel.prompt = "导出"
                panel.allowedContentTypes = [format.contentType]
                panel.nameFieldStringValue = format.filename(title: title)
                let response: NSApplication.ModalResponse
                if let window = originWindow ?? editor.window, window.isVisible {
                    response = await panel.beginSheetModal(for: window)
                } else {
                    response = await panel.begin()
                }
                guard response == .OK, let url = panel.url else { return }
                let data = try await snapshot.data(title: title, as: format)
                try data.write(to: url, options: .atomic)
                feedback.show(FeedbackEvent(kind: .success, message: "已导出 " + url.lastPathComponent))
            } catch {
                feedback.show(FeedbackEvent(kind: .error, message: "导出失败：\(error.localizedDescription)"))
            }
        }
    }
}
