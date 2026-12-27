import Foundation
import zlib

struct NoteRevision: Identifiable, Equatable {
    enum Reason: String {
        case automatic = "auto"
        case beforeAI = "ai_before_write"
        case beforeRestore = "before_restore"
        case manual

        var label: String {
            switch self {
            case .automatic: "自动保存"
            case .beforeAI: "AI 改写前"
            case .beforeRestore: "恢复前"
            case .manual: "手动快照"
            }
        }
    }

    let id: UUID
    let noteID: UUID
    let createdAt: Date
    let reason: Reason
    let title: String
    let wordCount: Int
}

actor NoteHistoryStore {
    private let url: URL
    private let calendar: Calendar
    private var connection: SQLiteDatabase?
    private var purgedNotes: Set<UUID> = []
    private var editingSince: [UUID: Date] = [:]
    private var dailyBaselineRecorded: [UUID: Date] = [:]

    init(directory: URL, calendar: Calendar = .current) {
        url = directory.appendingPathComponent("NoteHistory.sqlite")
        self.calendar = calendar
    }

    /// Automatic snapshots compare their saved document directly. Explicit saves
    /// record the user's action even if an automatic snapshot already exists.
    func record(_ note: Note, reason: NoteRevision.Reason, at date: Date = Date()) throws {
        guard !purgedNotes.contains(note.id) else { return }
        editingSince[note.id] = nil
        let doc = try LegacyQuillToTipTapMigrator.document(for: note)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let payload = try NoteHistoryCompression.encode(encoder.encode(doc))
        let db = try database()
        try db.transaction {
            let key: SQLiteDatabase.Value = .text(note.id.uuidString)
            if reason == .automatic,
               let latest = try db.rows("""
                    SELECT title, block_doc
                    FROM note_revisions WHERE note_id = ?
                    ORDER BY created_at DESC, rowid DESC LIMIT 1
                    """, [key]).first,
               latest[0] == Data(note.title.utf8), latest[1] == payload {
                return
            }
            try db.execute("""
                INSERT INTO note_revisions (id, note_id, created_at, reason, title, word_count, block_doc)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, [.text(UUID().uuidString), key, .real(date.timeIntervalSince1970),
                      .text(reason.rawValue), .text(note.title),
                      .integer(Int64(noteWordCount(doc.children.dropFirst().map(\.string).joined(separator: "\n")))),
                      .blob(payload)])
            var days: Set<Date> = []
            var weeks: Set<Date> = []
            var kept = 0
            let yesterday = date.addingTimeInterval(-86_400)
            let monthAgo = calendar.date(byAdding: .day, value: -30, to: date) ?? yesterday
            for revision in try revisions(noteID: note.id, db: db) {
                let shouldKeep: Bool
                if revision.createdAt >= yesterday { shouldKeep = true }
                else if revision.createdAt >= monthAgo {
                    shouldKeep = days.insert(calendar.startOfDay(for: revision.createdAt)).inserted
                } else {
                    let week = calendar.dateInterval(of: .weekOfYear, for: revision.createdAt)?.start ?? revision.createdAt
                    shouldKeep = weeks.insert(week).inserted
                }
                if shouldKeep, kept < 40 { kept += 1 }
                else { try db.execute("DELETE FROM note_revisions WHERE id = ?", [.text(revision.id.uuidString)]) }
            }
        }
    }

    func edited(_ note: Note, at date: Date) throws {
        guard !purgedNotes.contains(note.id) else { return }
        guard let start = editingSince[note.id] else {
            editingSince[note.id] = date
            return
        }
        guard date.timeIntervalSince(start) >= 600 else { return }
        defer { editingSince[note.id] = date }
        try record(note, reason: .automatic, at: date)
    }

    /// 当已有笔记在当天首次被修改时，把修改前的旧内容落成一条基线快照，
    /// 让「笔记动态」即使对短时间编辑也能精确抽出今天净新增的段落。
    func recordDailyBaselineIfNeeded(_ previousNote: Note, at date: Date) throws {
        guard !purgedNotes.contains(previousNote.id) else { return }
        guard !previousNote.title.isEmpty || !previousNote.document.isEmpty else { return }
        let dayStart = calendar.startOfDay(for: date)
        guard dailyBaselineRecorded[previousNote.id] != dayStart else { return }
        dailyBaselineRecorded[previousNote.id] = dayStart
        let db = try database()
        let key: SQLiteDatabase.Value = .text(previousNote.id.uuidString)
        let existing = try db.rows("""
            SELECT 1 FROM note_revisions
            WHERE note_id = ? AND created_at < ?
            LIMIT 1
            """, [key, .real(dayStart.timeIntervalSince1970)])
        if !existing.isEmpty { return }
        let baselineDate: Date
        if previousNote.updatedAt < dayStart {
            baselineDate = previousNote.updatedAt
        } else {
            baselineDate = min(previousNote.updatedAt, date.addingTimeInterval(-1))
        }
        try record(previousNote, reason: .automatic, at: baselineDate)
    }

    /// 返回指定时间起点之前最新的一份快照（若无则取起点之后最早的一份基线快照），
    /// 用于计算某段时间内的新增/改动片段。
    func baselineDocument(noteID: UUID, before cutoff: Date) throws -> TipTapNoteNode? {
        guard !purgedNotes.contains(noteID), FileManager.default.fileExists(atPath: url.path) else { return nil }
        let db = try database()
        let key: SQLiteDatabase.Value = .text(noteID.uuidString)
        let cutoffSeconds: SQLiteDatabase.Value = .real(cutoff.timeIntervalSince1970)
        if let beforeRow = try db.rows("""
            SELECT block_doc FROM note_revisions
            WHERE note_id = ? AND created_at < ?
            ORDER BY created_at DESC, rowid DESC LIMIT 1
            """, [key, cutoffSeconds]).first,
           let payload = beforeRow[0] {
            return try JSONDecoder().decode(TipTapNoteNode.self, from: NoteHistoryCompression.decode(payload))
        }
        if let earliestRow = try db.rows("""
            SELECT block_doc FROM note_revisions
            WHERE note_id = ? AND created_at >= ?
            ORDER BY created_at ASC, rowid ASC LIMIT 1
            """, [key, cutoffSeconds]).first,
           let payload = earliestRow[0] {
            return try JSONDecoder().decode(TipTapNoteNode.self, from: NoteHistoryCompression.decode(payload))
        }
        return nil
    }

    func revisions(noteID: UUID) throws -> [NoteRevision] {
        try revisions(noteID: noteID, db: database())
    }

    func document(at revision: NoteRevision) throws -> TipTapNoteNode {
        let db = try database()
        let rows = try db.rows("SELECT block_doc FROM note_revisions WHERE id = ? AND note_id = ?",
                              [.text(revision.id.uuidString), .text(revision.noteID.uuidString)])
        guard let payload = rows.first?[0] else { throw Failure.missingRevision }
        return try JSONDecoder().decode(TipTapNoteNode.self, from: NoteHistoryCompression.decode(payload))
    }

    func purge(noteID: UUID) throws {
        purgedNotes.insert(noteID)
        editingSince[noteID] = nil
        dailyBaselineRecorded[noteID] = nil
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try database().execute("DELETE FROM note_revisions WHERE note_id = ?", [.text(noteID.uuidString)])
    }

    private func database() throws -> SQLiteDatabase {
        if let connection { return connection }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let db = try SQLiteDatabase(url: url)
        try db.execute("""
            CREATE TABLE IF NOT EXISTS note_revisions (
                id TEXT PRIMARY KEY, note_id TEXT NOT NULL, created_at REAL NOT NULL,
                reason TEXT NOT NULL, title TEXT NOT NULL, word_count INTEGER NOT NULL, block_doc BLOB NOT NULL
            )
            """)
        try db.execute("CREATE INDEX IF NOT EXISTS note_revisions_order ON note_revisions(note_id, created_at DESC)")
        connection = db
        return db
    }

    private func revisions(noteID: UUID, db: SQLiteDatabase) throws -> [NoteRevision] {
        let rows = try db.rows("""
            SELECT id, created_at, reason, title, word_count
            FROM note_revisions WHERE note_id = ? ORDER BY created_at DESC, rowid DESC
            """, [.text(noteID.uuidString)])
        return try rows.map { row in
            let fields = row.map { $0.flatMap { String(data: $0, encoding: .utf8) } ?? "" }
            guard let id = UUID(uuidString: fields[0]), let time = Double(fields[1]),
                  let reason = NoteRevision.Reason(rawValue: fields[2]), let count = Int(fields[4])
            else { throw Failure.invalidRevision }
            return NoteRevision(id: id, noteID: noteID, createdAt: Date(timeIntervalSince1970: time),
                                reason: reason, title: fields[3], wordCount: count)
        }
    }

    enum Failure: LocalizedError {
        case missingRevision, invalidRevision, codec
        var errorDescription: String? {
            switch self {
            case .missingRevision: "这个版本已被清理。"
            case .invalidRevision: "无法读取笔记版本。"
            case .codec: "无法处理版本正文。"
            }
        }
    }
}

private enum NoteHistoryCompression {
    static func encode(_ data: Data) throws -> Data {
        var stream = z_stream()
        let status = deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, MAX_WBITS + 16,
                                   8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { throw NoteHistoryStore.Failure.codec }
        defer { deflateEnd(&stream) }
        return try process(data, stream: &stream) { deflate($0, Z_FINISH) }
    }

    static func decode(_ data: Data) throws -> Data {
        var stream = z_stream()
        let status = inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { throw NoteHistoryStore.Failure.codec }
        defer { inflateEnd(&stream) }
        return try process(data, stream: &stream) { inflate($0, Z_NO_FLUSH) }
    }

    private static func process(_ data: Data, stream: inout z_stream,
                                _ step: (UnsafeMutablePointer<z_stream>) -> Int32) throws -> Data {
        try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = uInt(input.count)
            var output = Data()
            var buffer = [UInt8](repeating: 0, count: 32_768)
            let capacity = buffer.count
            while true {
                let status = buffer.withUnsafeMutableBufferPointer { chunk in
                    stream.next_out = chunk.baseAddress
                    stream.avail_out = uInt(capacity)
                    return step(&stream)
                }
                guard status == Z_OK || status == Z_STREAM_END else { throw NoteHistoryStore.Failure.codec }
                output.append(contentsOf: buffer.prefix(capacity - Int(stream.avail_out)))
                if status == Z_STREAM_END { return output }
            }
        }
    }
}
