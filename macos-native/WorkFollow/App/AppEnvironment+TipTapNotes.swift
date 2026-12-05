import AppKit

extension AppEnvironment {
    func trashTipTapNote(_ id: UUID) {
        trashTipTapNotes([id])
    }

    func trashTipTapNotes(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        _Concurrency.Task { @MainActor in
            do {
                for id in ids {
                    if let editor = floatingTipTapEditors[id] ?? visibleTipTapNoteEditor, editor.presentedNoteID == id {
                        try await editor.captureLatest()
                    }
                    notesWorkspace.delete(id)
                }
                if ids.count > 1 {
                    feedback.show(FeedbackEvent(kind: .success, message: "已将 \(ids.count) 篇笔记移到垃圾桶"))
                }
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
                feedback.show(FeedbackEvent(
                    kind: .success,
                    message: "已导出 " + url.lastPathComponent,
                    destinationTitle: "在访达中显示",
                    destinationAction: { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                ))
            } catch {
                feedback.show(FeedbackEvent(kind: .error, message: "导出失败：\(error.localizedDescription)"))
            }
        }
    }

    func copyTipTapNoteBody(_ note: Note, from origin: TipTapNoteWebView? = nil) {
        let floating = floatingTipTapEditors[note.id]
        let editor = floating ?? origin ?? tipTapNoteEditor
        if floating == nil && editor.presentedNoteID != note.id { notesWorkspace.reveal(note.id) }
        _Concurrency.Task { @MainActor in
            let latest = notesWorkspace.note(note.id) ?? note
            let plainText = notePlainTextBody(latest.document)
            do {
                let token = try await editor.prepareExport(for: note.id)
                let bodyHTML = try await editor.call("copyBodyHTML", ["token": token]) as? String
                let styledHTML = try? await TipTapNoteExport.styledHTML(of: note.id, title: latest.title, from: editor)
                guard let html = bodyHTML ?? styledHTML, !html.isEmpty else { throw TipTapNoteWebView.Failure.notOpen }
                writeStyledNoteBodyToPasteboard(html: html, rtfSourceHTML: styledHTML ?? html, plainText: plainText)
                feedback.show(FeedbackEvent(kind: .success, message: "已复制带样式的笔记正文"))
            } catch {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(plainText, forType: .string)
                feedback.show(FeedbackEvent(kind: .info, message: "已复制笔记纯文本"))
            }
        }
    }

    private func writeStyledNoteBodyToPasteboard(html: String, rtfSourceHTML: String, plainText: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        if let htmlData = html.data(using: .utf8) {
            item.setData(htmlData, forType: .html)
        }
        if let rtfHTMLData = rtfSourceHTML.data(using: .utf8),
           let attributed = try? NSAttributedString(
            data: rtfHTMLData,
            options: [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue,
            ],
            documentAttributes: nil),
           let rtfData = try? attributed.data(
            from: NSRange(location: 0, length: attributed.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) {
            item.setData(rtfData, forType: .rtf)
        }
        item.setString(plainText, forType: .string)
        pasteboard.writeObjects([item])
    }
}
