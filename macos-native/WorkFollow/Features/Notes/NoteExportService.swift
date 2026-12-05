import AppKit
import UniformTypeIdentifiers

enum NoteExportFormat: String, CaseIterable, Hashable {
    case markdown, pdf

    var fileExtension: String {
        switch self {
        case .markdown: "md"
        case .pdf: "pdf"
        }
    }
    var contentType: UTType {
        switch self {
        case .markdown: UTType(filenameExtension: "md") ?? .plainText
        case .pdf: .pdf
        }
    }
    var menuTitle: String {
        switch self {
        case .markdown: "Markdown (.md)"
        case .pdf: "PDF (.pdf)"
        }
    }
}

enum NoteExportError: LocalizedError, Equatable {
    case emptyDocument

    var errorDescription: String? {
        switch self {
        case .emptyDocument: "笔记为空，暂无可导出的内容"
        }
    }
}

/// 笔记「导出为」：Markdown 与 PDF。渲染复用摘要导出的同一套块级映射，
/// 笔记标题作为一级标题前置，导出的文件脱离应用也能读懂归属。
enum NoteExportService {
    static func exportDocument(for note: Note) throws -> NativeDocument {
        let body = try note.document.materialized()
        let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let heading = note.titleHeading, body.blocks.first?.id == heading.id { return note.editorDocument }
        guard !title.isEmpty else { return body }
        var blocks = body.blocks
        blocks.insert(note.titleHeading.map(note.headingWithCurrentTitle)
            ?? DocumentBlock(kind: .heading(1), runs: [DocumentRun(text: title)]), at: 0)
        return NativeDocument(blocks: blocks)
    }

    @MainActor
    static func data(for note: Note, format: NoteExportFormat) throws -> Data {
        let document = try exportDocument(for: note)
        guard !document.isEmpty else { throw NoteExportError.emptyDocument }
        switch format {
        case .markdown:
            return Data(SummaryExportService.markdown(document).utf8)
        case .pdf:
            return try SummaryExportService.pdfData(document)
        }
    }

    static func suggestedFileName(for title: String, format: NoteExportFormat) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let stem = title.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (stem.isEmpty ? "未命名笔记" : stem) + "." + format.fileExtension
    }

    /// - Parameter refreshed: 保存确认时重新取最新笔记（编辑器可能刚 flush），nil 用传入快照。
    @MainActor
    static func export(_ note: Note, as format: NoteExportFormat,
                       feedback: FeedbackCenter, refreshed: (() -> Note?)? = nil) {
        let panel = NSSavePanel()
        panel.title = "导出笔记"
        panel.prompt = "导出"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [format.contentType]
        panel.nameFieldStringValue = suggestedFileName(for: note.title, format: format)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            _Concurrency.Task { @MainActor in
                do {
                    let data = try data(for: refreshed?() ?? note, format: format)
                    try data.write(to: url, options: .atomic)
                    feedback.show(FeedbackEvent(
                        kind: .success,
                        message: "已导出 " + url.lastPathComponent,
                        destinationTitle: "在访达中显示",
                        destinationAction: { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    ))
                } catch {
                    feedback.show(FeedbackEvent(kind: .error, message: "导出失败：" + error.localizedDescription))
                }
            }
        }
    }
}
