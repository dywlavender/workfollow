import Foundation

struct NativeDocument: Equatable, Codable {
    private var storedBlocks: [DocumentBlock]
    private var storedNoteBlocks: TipTapNoteNode? = nil
    private var deferred: DeferredDocument?
    var blocks: [DocumentBlock] {
        get { deferred?.displayBlocks() ?? storedBlocks }
        set {
            if let deferred, (try? deferred.resolve()) == nil { return }
            storedBlocks = newValue; storedNoteBlocks = nil; deferred = nil
        }
    }
    var isLoaded: Bool { deferred?.isLoaded ?? true }
    var pendingResolutionID: ObjectIdentifier? {
        guard let deferred, !deferred.hasResolved else { return nil }
        return ObjectIdentifier(deferred)
    }
    var loadError: Error? { deferred?.loadError }
    var firstLinePreview: String? {
        if let deferred { return deferred.summary.firstLine }
        return storedBlocks.lazy.compactMap { block in
            block.plainText.split(whereSeparator: \.isNewline).lazy
                .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
                .map { String($0.prefix(160)) }
        }.first
    }
    var previewText: String { deferred?.summary.head ?? String(plainText.prefix(160)) }

    /// 未水合时的正文摘要（head / tail / firstLine）。
    /// 读它**不会**触发正文加载，适合搜索、列表这类高频路径。
    /// 已水合或本来就是内存文档时为 nil。
    var deferredSummary: DocumentSummary? { deferred?.summary }

    /// 清单进度/提醒的快路径：延迟文档只读摘要；内存文档才从块计算。
    /// 不得为了拿摘要而调用 `materialized()`，否则列表会逐条水合正文。
    /// 纯段落但带提醒的正文也要产出摘要——提醒排程读的就是它。
    var checklistSummary: ChecklistSummary? {
        if let deferred { return deferred.summary.checklist }
        let summary = ChecklistSummary(blocks: storedBlocks)
        return summary.total > 0 || !summary.reminders.isEmpty ? summary : nil
    }

    init(deferred: DeferredDocument) { storedBlocks = []; self.deferred = deferred }
    func materialized() throws -> NativeDocument { try deferred?.resolve() ?? self }
    var noteBlocks: TipTapNoteNode? { (try? materialized())?.storedNoteBlocks }
    /// 持久化形态（2026-10-24 内核切换决策）：`{ops, plainText}`——Delta 是真源，
    /// 块模型只是内存投影。**旧档 `{blocks}` 仍可读**（读入即转换，下次保存落新形态）。
    private enum CodingKeys: String, CodingKey { case blocks, ops, plainText, noteBlocks }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let ops = try? values.decode([QuillDeltaOp].self, forKey: .ops) {
            storedBlocks = QuillDeltaCodec.document(from: ops).blocks
        } else {
            storedBlocks = try values.decode([DocumentBlock].self, forKey: .blocks)
        }
        storedNoteBlocks = try values.decodeIfPresent(TipTapNoteNode.self, forKey: .noteBlocks)
    }
    func encode(to encoder: Encoder) throws {
        let document = try materialized()
        var values = encoder.container(keyedBy: CodingKeys.self)
        if let noteBlocks = document.storedNoteBlocks {
            try values.encode(document.storedBlocks, forKey: .blocks)
            try values.encode(noteBlocks, forKey: .noteBlocks)
        } else {
            try values.encode(QuillDeltaCodec.delta(from: document), forKey: .ops)
        }
        try values.encode(document.plainText, forKey: .plainText)
    }
    static func == (lhs: NativeDocument, rhs: NativeDocument) -> Bool {
        if let left = lhs.deferred, left === rhs.deferred { return true }
        guard let left = try? lhs.materialized(), let right = try? rhs.materialized() else { return false }
        return left.storedBlocks == right.storedBlocks && left.storedNoteBlocks == right.storedNoteBlocks
    }
    func matches(_ query: String, prefix: String = "", suffix: String = "", lowercase: Bool = false) -> Bool {
        func contains(_ text: String) -> Bool {
            lowercase ? text.localizedLowercase.contains(query) : text.localizedCaseInsensitiveContains(query)
        }
        guard let deferred, !deferred.isLoaded, query.count <= 160 else {
            return contains(prefix + plainText + suffix)
        }
        let summary = deferred.summary
        if summary.length <= 160 { return contains(prefix + summary.head + suffix) }
        return contains(prefix + summary.head) || contains(summary.tail + suffix) || deferred.matches(query, lowercase: lowercase)
    }

    static var empty: NativeDocument { NativeDocument(plainText: "") }

    init(blocks: [DocumentBlock], noteBlocks: TipTapNoteNode? = nil) {
        self.storedBlocks = blocks.isEmpty ? [DocumentBlock(kind: .paragraph)] : blocks
        storedNoteBlocks = noteBlocks
    }

    init(plainText: String) {
        let normalized = plainText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        self.storedBlocks = normalized.components(separatedBy: "\n").map {
            DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: $0)])
        }
    }

    var plainText: String { blocks.map(\.plainText).joined(separator: "\n") }

    func updatingChecklistRows(_ newRows: [DocumentBlock]) -> NativeDocument {
        let oldRows = blocks
        guard oldRows != newRows else { return self }
        let updates = zip(oldRows, newRows).compactMap { old, new -> (UUID, DocumentBlock)? in
            guard old.id == new.id, old.checklist != new.checklist || old.kind != new.kind,
                  case .checklist = new.kind else { return nil }
            return (new.id, new)
        }
        let changed = Dictionary(updates, uniquingKeysWith: { first, _ in first })
        return NativeDocument(blocks: newRows, noteBlocks: noteBlocks?.updatingChecklistItems(changed))
    }
    var isEmpty: Bool { deferred?.summary.isEmpty ?? (blocks.count == 1 && blocks[0].plainText.isEmpty) }

    /// Rebuilds the first-version paragraph model while retaining IDs for lines
    /// that stayed in place or moved outside the edited span.
    func replacingPlainText(_ text: String) -> NativeDocument {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let newLines = normalized.components(separatedBy: "\n")
        let oldLines = blocks.map(\.plainText)
        var ids = Array<UUID?>(repeating: nil, count: newLines.count)

        var prefix = 0
        while prefix < min(oldLines.count, newLines.count),
              oldLines[prefix] == newLines[prefix] {
            ids[prefix] = blocks[prefix].id
            prefix += 1
        }

        var oldSuffix = oldLines.count
        var newSuffix = newLines.count
        while oldSuffix > prefix, newSuffix > prefix,
              oldLines[oldSuffix - 1] == newLines[newSuffix - 1] {
            oldSuffix -= 1
            newSuffix -= 1
            ids[newSuffix] = blocks[oldSuffix].id
        }

        let oldEditedCount = oldSuffix - prefix
        let newEditedCount = newSuffix - prefix
        for offset in 0..<min(oldEditedCount, newEditedCount) {
            ids[prefix + offset] = blocks[prefix + offset].id
        }

        let metadataByID = Dictionary(blocks.compactMap { block in
            block.checklist.map { (block.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let newBlocks = newLines.enumerated().map { index, line in
            let id = ids[index] ?? UUID()
            return DocumentBlock(id: id, kind: .paragraph,
                                 runs: [DocumentRun(text: line)],
                                 checklist: metadataByID[id])
        }
        return NativeDocument(blocks: newBlocks)
    }
}

/// 检查事项的业务元数据。正文仍由 `DocumentBlock` 持有，这里只存完成时间
/// 与项级提醒；随 Delta 行属性 `wf-checklist-*` 往返，旧档缺键即 nil。
struct ChecklistItemMeta: Equatable, Codable {
    var completedAt: Date?
    var reminderAt: Date?
    var allDay: Bool
    /// 行内日期提醒的关联待办任务；nil = 纯文档提醒（正文扫描排程通知）。
    /// 有链接时提醒由任务侧排程，正文投影跳过该行避免双响。
    var reminderTaskID: UUID?

    init(completedAt: Date? = nil, reminderAt: Date? = nil, allDay: Bool = false,
         reminderTaskID: UUID? = nil) {
        self.completedAt = completedAt
        self.reminderAt = reminderAt
        self.allDay = allDay
        self.reminderTaskID = reminderTaskID
    }

    var isEmpty: Bool { completedAt == nil && reminderAt == nil && reminderTaskID == nil }

    private enum CodingKeys: String, CodingKey { case completedAt, reminderAt, allDay, reminderTaskID }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        completedAt = try values.decodeIfPresent(Date.self, forKey: .completedAt)
        reminderAt = try values.decodeIfPresent(Date.self, forKey: .reminderAt)
        allDay = try values.decodeIfPresent(Bool.self, forKey: .allDay) ?? false
        reminderTaskID = try values.decodeIfPresent(UUID.self, forKey: .reminderTaskID)
    }
}

struct DocumentCodeMetadata: Equatable, Codable {
    var groupID: UUID
    var language: String?
}

struct DocumentBlock: Identifiable, Equatable, Codable {
    let id: UUID
    var kind: DocumentBlockKind {
        didSet {
            // Quill 的 indent 属于行属性，不随段落类型切换丢失（列表 ↔ 正文同理）。
            if kind != .ordered { listStart = nil }
            // 正文字号只属于正文段；切到标题/列表/引用/代码时清掉。
            if kind != .paragraph { bodySize = nil }
            if kind != .code { code = nil }
        }
    }
    var runs: [DocumentRun]
    var indentLevel: Int
    var listStart: Int?
    /// 段落对齐；nil = 默认左对齐（与 Quill 缺省口径一致）。
    var align: DocumentAlignment?
    /// 正文字号档位（正文 1/2/3）；nil = 默认 14pt。只对 `.paragraph` 生效。
    var bodySize: DocumentBodySize?
    /// 检查项元数据。块换成普通段落/标题时保留，供切回清单时恢复。
    var checklist: ChecklistItemMeta?
    var code: DocumentCodeMetadata?

    init(id: UUID = UUID(), kind: DocumentBlockKind, runs: [DocumentRun] = [],
         indentLevel: Int = 0, listStart: Int? = nil, align: DocumentAlignment? = nil,
         bodySize: DocumentBodySize? = nil, checklist: ChecklistItemMeta? = nil,
         code: DocumentCodeMetadata? = nil) {
        self.id = id
        self.kind = kind
        self.runs = runs
        self.indentLevel = min(8, max(0, indentLevel))
        self.listStart = kind == .ordered ? listStart.map { max(1, $0) } : nil
        self.align = align == .left ? nil : align
        self.bodySize = kind == .paragraph ? bodySize : nil
        self.checklist = checklist?.isEmpty == true ? nil : checklist
        self.code = kind == .code ? code : nil
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, runs, indentLevel, listStart, align, bodySize, checklist, code
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try values.decode(UUID.self, forKey: .id),
                  kind: try values.decode(DocumentBlockKind.self, forKey: .kind),
                  runs: try values.decode([DocumentRun].self, forKey: .runs),
                  indentLevel: try values.decodeIfPresent(Int.self, forKey: .indentLevel) ?? 0,
                  listStart: try values.decodeIfPresent(Int.self, forKey: .listStart),
                  align: try values.decodeIfPresent(DocumentAlignment.self, forKey: .align),
                  bodySize: try values.decodeIfPresent(DocumentBodySize.self, forKey: .bodySize),
                  checklist: try values.decodeIfPresent(ChecklistItemMeta.self, forKey: .checklist),
                  code: try values.decodeIfPresent(DocumentCodeMetadata.self, forKey: .code))
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(kind, forKey: .kind)
        try values.encode(runs, forKey: .runs)
        if indentLevel > 0 { try values.encode(indentLevel, forKey: .indentLevel) }
        try values.encodeIfPresent(listStart, forKey: .listStart)
        try values.encodeIfPresent(align, forKey: .align)
        try values.encodeIfPresent(bodySize, forKey: .bodySize)
        try values.encodeIfPresent(checklist, forKey: .checklist)
        try values.encodeIfPresent(code, forKey: .code)
    }

    var plainText: String { runs.map(\.text).joined() }
}

/// 「正文」字号档位：默认正文 14pt 之外的三个可选正文字号。
/// 标题有独立字阶，字号档位只作用于 `.paragraph`。
enum DocumentBodySize: String, Codable, CaseIterable {
    case small = "12"
    case medium = "16"
    case large = "18"

    var pointSize: CGFloat { CGFloat(Int(rawValue) ?? 14) }

    var title: String {
        switch self {
        case .small: "正文 1"
        case .medium: "正文 2"
        case .large: "正文 3"
        }
    }
}

/// 段落对齐。`left` 与 Quill 缺省一致，编码时不落键。
enum DocumentAlignment: String, Codable, CaseIterable {
    case left, center, right, justify

    var title: String {
        switch self {
        case .left: "左对齐"
        case .center: "居中"
        case .right: "右对齐"
        case .justify: "两端对齐"
        }
    }

    var symbol: String {
        switch self {
        case .left: "text.alignleft"
        case .center: "text.aligncenter"
        case .right: "text.alignright"
        case .justify: "text.justify"
        }
    }
}

enum DocumentBlockKind: Equatable, Codable {
    case paragraph
    case heading(Int)
    case bullet
    case ordered
    case checklist(Bool)
    case quote
    case code
    case divider

    var isList: Bool {
        switch self {
        case .bullet, .ordered, .checklist: true
        default: false
        }
    }

    var isChecklist: Bool {
        if case .checklist = self { return true }
        return false
    }
}

struct DocumentRun: Equatable, Codable {
    var text: String
    var marks: Set<DocumentMark>
    var attachment: NativeAttachment?
    var diagram: NativeDiagram?
    var table: NativeTable?
    var formula: NativeFormula?

    init(text: String, marks: Set<DocumentMark> = [], attachment: NativeAttachment? = nil,
         diagram: NativeDiagram? = nil, table: NativeTable? = nil,
         formula: NativeFormula? = nil) {
        self.text = text
        self.marks = marks
        self.attachment = attachment
        self.diagram = diagram
        self.table = table
        self.formula = formula
    }
}

enum DocumentMark: Hashable, Codable {
    case bold
    case italic
    case underline
    case highlight
    case strikethrough
    case code
    case link(String)
    /// 摘要等生成内容里的次级元信息（清单、标签、日期）；只影响展示，不参与编辑器工具栏。
    case muted
    /// Secondary annotation rows in generated documents; no toolbar command.
    case caption
    case symbol(DocumentInlineSymbol)
    case ink(DocumentInk)
    /// 用户选择的文字颜色（`#RRGGBB`）；与 Quill `color` 属性一一对应。
    case textColor(String)
    /// 用户选择的高亮色（`#RRGGBB`）；`.highlight` 保留为旧档/默认黄色。
    case highlightColor(String)
}

extension Set where Element == DocumentMark {
    var textColorHex: String? {
        for mark in self { if case .textColor(let hex) = mark { return hex } }
        return nil
    }

    /// 默认高亮（旧 `highlight` 布尔标记）折算成固定黄色。
    var highlightHex: String? {
        for mark in self { if case .highlightColor(let hex) = mark { return hex } }
        return contains(.highlight) ? "#ffe98a" : nil
    }

    var hasAnyHighlight: Bool { contains(.highlight) || highlightHex != nil }
}
