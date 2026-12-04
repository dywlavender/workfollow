import Foundation

/// Stable folder identity and migration ordering, retained independently from
/// the flat folder-name presentation used by the current Native notes UI.
struct NoteFolderMeta: Identifiable, Equatable, Codable {
    var id: String
    var parentID: String?
    var name: String
    var sortOrder: Int
    var createdAt: String?
    var updatedAt: String?
    var icon: String? = nil
    /// 文件夹名称的字体颜色（#rrggbb，与编辑器文字颜色同一张色板）。
    /// nil = 跟随主题默认墨色。additive Codable：旧快照无此键解码为 nil。
    var nameColorHex: String? = nil
}

struct Note: Identifiable, Equatable, Codable {
    let id: UUID
    var title: String
    var document: NativeDocument
    var folder: String
    var folderID: String? = nil
    var icon: String? = nil
    var cover: String? = nil
    var coverPosition: Double? = nil
    var titleHeading: DocumentBlock? = nil
    var favorite: Bool
    var tags: [String]
    var linkedTaskIDs: [UUID] = []
    var attachments: [NativeAttachment] = []
    var updatedAt: Date
    var deletedAt: Date?
    /// 导入富文本笔记时保留的原始文档 JSON（对齐 Flutter originalContentJson）。
    /// additive Codable：旧快照没有该键时解码为 nil；写入后原文受保护，
    /// 只有显式“创建纯文本副本”才产生可自由编辑的新笔记。
    private var originalContent: String? = nil
    private var deferredOriginal: DeferredOriginalContent?
    var originalContentJson: String? {
        get { if let deferredOriginal { return try? deferredOriginal.resolve() }; return originalContent }
        set { originalContent = newValue; deferredOriginal = nil }
    }
    mutating func deferOriginalContent(_ reference: DeferredOriginalContent) { deferredOriginal = reference }
    func originalContentValue() throws -> String? { try deferredOriginal?.resolve() ?? originalContent }
    func sameOriginalContent(as other: Note) -> Bool {
        if let reference = deferredOriginal, reference === other.deferredOriginal { return true }
        return originalContentJson == other.originalContentJson
    }
    init(id: UUID, title: String, document: NativeDocument, folder: String, folderID: String? = nil,
         favorite: Bool = false, tags: [String] = [], linkedTaskIDs: [UUID] = [], attachments: [NativeAttachment] = [],
         updatedAt: Date, deletedAt: Date? = nil, originalContentJson: String? = nil, icon: String? = nil) {
        self.id = id; self.title = title; self.document = document; self.folder = folder; self.folderID = folderID
        self.favorite = favorite; self.tags = tags; self.linkedTaskIDs = linkedTaskIDs; self.attachments = attachments
        self.updatedAt = updatedAt; self.deletedAt = deletedAt; self.originalContent = originalContentJson
        self.icon = icon
    }
    private enum CodingKeys: String, CodingKey {
        case id, title, document, folder, folderID, favorite, tags, linkedTaskIDs, attachments, updatedAt, deletedAt, originalContentJson, icon, titleHeading
        case cover, coverPosition
    }
    init(from decoder: Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        id = try v.decode(UUID.self, forKey: .id); title = try v.decode(String.self, forKey: .title)
        document = try v.decode(NativeDocument.self, forKey: .document); folder = try v.decode(String.self, forKey: .folder)
        folderID = try v.decodeIfPresent(String.self, forKey: .folderID)
        favorite = try v.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        tags = try v.decodeIfPresent([String].self, forKey: .tags) ?? []
        linkedTaskIDs = try v.decode([UUID].self, forKey: .linkedTaskIDs)
        attachments = try v.decode([NativeAttachment].self, forKey: .attachments)
        updatedAt = try v.decode(Date.self, forKey: .updatedAt); deletedAt = try v.decodeIfPresent(Date.self, forKey: .deletedAt)
        originalContent = try v.decodeIfPresent(String.self, forKey: .originalContentJson)
        icon = try v.decodeIfPresent(String.self, forKey: .icon)
        cover = try v.decodeIfPresent(String.self, forKey: .cover)
        coverPosition = try v.decodeIfPresent(Double.self, forKey: .coverPosition)
        titleHeading = try v.decodeIfPresent(DocumentBlock.self, forKey: .titleHeading)
    }
    func encode(to encoder: Encoder) throws {
        var v = encoder.container(keyedBy: CodingKeys.self)
        try v.encode(id, forKey: .id); try v.encode(title, forKey: .title); try v.encode(document, forKey: .document)
        try v.encode(folder, forKey: .folder); try v.encodeIfPresent(folderID, forKey: .folderID)
        try v.encode(favorite, forKey: .favorite); try v.encode(linkedTaskIDs, forKey: .linkedTaskIDs)
        if !tags.isEmpty { try v.encode(tags, forKey: .tags) }
        try v.encode(attachments, forKey: .attachments); try v.encode(updatedAt, forKey: .updatedAt)
        try v.encodeIfPresent(deletedAt, forKey: .deletedAt)
        let original = try originalContentValue()
        try v.encodeIfPresent(original, forKey: .originalContentJson)
        try v.encodeIfPresent(icon, forKey: .icon)
        try v.encodeIfPresent(cover, forKey: .cover)
        try v.encodeIfPresent(coverPosition, forKey: .coverPosition)
        try v.encodeIfPresent(titleHeading, forKey: .titleHeading)
    }
    static func == (a: Note, b: Note) -> Bool {
        a.id == b.id && a.title == b.title && a.document == b.document && a.folder == b.folder && a.folderID == b.folderID &&
        a.favorite == b.favorite && a.tags == b.tags && a.linkedTaskIDs == b.linkedTaskIDs && a.attachments == b.attachments &&
        a.updatedAt == b.updatedAt && a.deletedAt == b.deletedAt && a.icon == b.icon &&
        a.cover == b.cover && a.coverPosition == b.coverPosition &&
        a.titleHeading == b.titleHeading && a.sameOriginalContent(as: b)
    }

    /// Flutter hasPreservedRichContent 语义：存在保留的原始内容即视为受保护。
    var hasPreservedRichContent: Bool { deferredOriginal?.isPresent ?? (originalContentJson != nil) }
    var storedOriginalContentForMigration: String? { originalContent }
    var deferredOriginalReference: DeferredOriginalContent? { deferredOriginal }
    mutating func adoptDeferredOriginal(_ reference: DeferredOriginalContent?) { deferredOriginal = reference }

    func usesBodyHeadingAsTitle(_ first: DocumentBlock?) -> Bool {
        first?.kind == .heading(1) && (titleHeading == nil || first?.id == titleHeading?.id)
    }

    func headingWithCurrentTitle(_ original: DocumentBlock) -> DocumentBlock {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard original.plainText.trimmingCharacters(in: .whitespacesAndNewlines) != name else { return original }
        var heading = original
        heading.runs = name.isEmpty ? [] : [DocumentRun(text: name)]
        return heading
    }
}

// MARK: - Task projection

/// Notes are tasks with `kind == .note`. These adapters keep the existing
/// note UI/test surface while the authoritative entity becomes `Task`.
extension Note {
    init(task: Task) {
        let meta = task.note ?? TaskNoteMetadata(folder: "未归档")
        self.init(id: task.id, title: task.title, document: task.document,
                  folder: meta.folder, folderID: meta.folderID,
                  favorite: meta.isFavorite, tags: task.tags, linkedTaskIDs: meta.linkedTaskIDs,
                  attachments: task.attachments, updatedAt: task.updatedAt,
                  deletedAt: task.deletedAt,
                  originalContentJson: meta.storedOriginalContentForMigration, icon: meta.icon)
        deferredOriginal = meta.deferredOriginalReference
        titleHeading = meta.titleHeading
        cover = meta.cover
        coverPosition = meta.coverPosition
    }

    /// Migration path: preserve the note id so floating windows, links and
    /// search history keep pointing at the same object.
    func migratedTask() -> Task {
        var task = Task(id: id, title: title, document: document, attachments: attachments,
                        list: .notes, priority: .none, schedule: TaskSchedule(),
                        parentID: nil, childOrder: 0, createdAt: updatedAt, updatedAt: updatedAt,
                        deletedAt: deletedAt)
        task.kind = .note
        task.tags = tags
        var meta = TaskNoteMetadata(folder: folder, folderID: folderID, isFavorite: favorite,
                                    linkedTaskIDs: linkedTaskIDs,
                                    originalContentJson: storedOriginalContentForMigration, icon: icon)
        meta.titleHeading = titleHeading
        meta.cover = cover
        meta.coverPosition = coverPosition
        if storedOriginalContentForMigration == nil, let reference = deferredOriginal {
            meta.deferOriginalContent(reference)
        }
        task.note = meta
        return task
    }

    /// The editor combines the title and body without changing the stored body.
    var editorDocument: NativeDocument {
        guard let body = try? document.materialized() else { return document }
        let blocks = body.blocks
        if let first = blocks.first, usesBodyHeadingAsTitle(first) {
            guard titleHeading != nil else { return body }
            let heading = headingWithCurrentTitle(first)
            return heading == first ? body : NativeDocument(blocks: [heading] + blocks.dropFirst())
        }
        let heading = titleHeading.map(headingWithCurrentTitle) ?? DocumentBlock(id: id, kind: .heading(1),
            runs: title.isEmpty ? [] : [DocumentRun(text: title)])
        return NativeDocument(blocks: [heading] + blocks)
    }
}
