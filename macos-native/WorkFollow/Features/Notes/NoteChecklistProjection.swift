import Foundation

enum NoteChecklistFilter: String, CaseIterable, Identifiable {
    case pending = "待完成"
    case stale = "沉淀 >7天"
    case completed = "已完成"

    var id: String { rawValue }
}

enum NoteChecklistGrouping: String, CaseIterable, Identifiable {
    case byNote = "按笔记"
    case byTime = "按时间"

    var id: String { rawValue }
}

struct NoteChecklistItem: Identifiable, Equatable {
    var id: String { "\(noteID.uuidString)-\(blockID.uuidString)" }
    let noteID: UUID
    let blockID: UUID
    let noteTitle: String
    let folderPath: [String]
    let noteIcon: String?
    let text: String
    let checked: Bool
    let reminderAt: Date?
    let noteUpdatedAt: Date
    let staleDays: Int

    var isStale: Bool { !checked && staleDays >= 7 }
}

struct NoteChecklistNoteGroup: Identifiable, Equatable {
    var id: UUID { noteID }
    let noteID: UUID
    let title: String
    let folderPath: [String]
    let icon: String?
    let updatedAt: Date
    let items: [NoteChecklistItem]
    let pendingCount: Int
    let totalCount: Int
}

struct NoteChecklistSnapshot: Equatable {
    let allItems: [NoteChecklistItem]
    let pendingCount: Int
    let staleCount: Int
    let completedCount: Int

    func filteredItems(for filter: NoteChecklistFilter) -> [NoteChecklistItem] {
        switch filter {
        case .pending:
            allItems.filter { !$0.checked }
        case .stale:
            allItems.filter { $0.isStale }
                .sorted { $0.staleDays != $1.staleDays ? $0.staleDays > $1.staleDays : $0.noteUpdatedAt < $1.noteUpdatedAt }
        case .completed:
            allItems.filter { $0.checked }
        }
    }

    func groups(for filter: NoteChecklistFilter) -> [NoteChecklistNoteGroup] {
        let matched = filteredItems(for: filter)
        let byNoteAll = Dictionary(grouping: allItems, by: \.noteID)
        let byNoteMatched = Dictionary(grouping: matched, by: \.noteID)
        return byNoteMatched.compactMap { noteID, items -> NoteChecklistNoteGroup? in
            guard let first = items.first else { return nil }
            let total = byNoteAll[noteID]?.count ?? items.count
            let pending = byNoteAll[noteID]?.filter { !$0.checked }.count ?? items.filter { !$0.checked }.count
            return NoteChecklistNoteGroup(
                noteID: noteID,
                title: first.noteTitle,
                folderPath: first.folderPath,
                icon: first.noteIcon,
                updatedAt: first.noteUpdatedAt,
                items: items,
                pendingCount: pending,
                totalCount: total
            )
        }.sorted { lhs, rhs in
            if filter == .stale {
                return lhs.updatedAt < rhs.updatedAt
            }
            return lhs.updatedAt > rhs.updatedAt
        }
    }
}

enum NoteChecklistScanner {
    static func scan(
        notes: [Note],
        folderPath: (String) -> [String],
        now: Date,
        calendar: Calendar
    ) -> NoteChecklistSnapshot {
        let todayStart = calendar.startOfDay(for: now)
        var collected: [NoteChecklistItem] = []

        for note in notes where note.deletedAt == nil {
            let trimmedTitle = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = trimmedTitle.isEmpty ? "未命名笔记" : trimmedTitle
            let path = folderPath(note.folder)
            let updatedDay = calendar.startOfDay(for: note.updatedAt)
            let staleDays = max(0, calendar.dateComponents([.day], from: updatedDay, to: todayStart).day ?? 0)

            let rows = checklistBlocks(from: note.document)
            for row in rows {
                guard case .checklist(let checked) = row.kind else { continue }
                let text = row.plainText
                    .replacingOccurrences(of: "\u{FFFC}", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                collected.append(NoteChecklistItem(
                    noteID: note.id,
                    blockID: row.id,
                    noteTitle: displayTitle,
                    folderPath: path,
                    noteIcon: note.icon,
                    text: text,
                    checked: checked,
                    reminderAt: row.checklist?.reminderAt,
                    noteUpdatedAt: note.updatedAt,
                    staleDays: staleDays
                ))
            }
        }

        collected.sort { lhs, rhs in
            if lhs.noteUpdatedAt != rhs.noteUpdatedAt { return lhs.noteUpdatedAt > rhs.noteUpdatedAt }
            return lhs.id < rhs.id
        }

        let pending = collected.filter { !$0.checked }.count
        let stale = collected.filter { $0.isStale }.count
        let completed = collected.count - pending
        return NoteChecklistSnapshot(
            allItems: collected,
            pendingCount: pending,
            staleCount: stale,
            completedCount: completed
        )
    }

    private static func checklistBlocks(from document: NativeDocument) -> [DocumentBlock] {
        let source = (try? document.materialized()) ?? document
        return source.blocks.filter {
            if case .checklist = $0.kind { return true }
            return false
        }
    }
}

/// 按 `noteID` 维护的增量检查项索引：首次建立后，编辑单篇笔记仅重扫该篇文档，
/// 避免 500–1000 篇笔记规模下每次打字都全库反序列化扫描。
final class NoteChecklistIndex {
    struct CachedRow: Equatable, Sendable {
        let blockID: UUID
        let text: String
        let checked: Bool
        let reminderAt: Date?
    }

    struct CachedNote: Equatable, Sendable {
        let noteID: UUID
        let title: String
        let folder: String
        let icon: String?
        let updatedAt: Date
        let rows: [CachedRow]
    }

    private var notesByID: [UUID: CachedNote] = [:]
    private(set) var fullBuildCount = 0
    private(set) var incrementalUpdateCount = 0

    /// 纯后台可执行的检查项条目构建，供首帧异步预热调用，避免主线程同步读 SQLite。
    nonisolated static func buildEntries(from notes: [Note]) -> [UUID: CachedNote] {
        var result: [UUID: CachedNote] = [:]
        result.reserveCapacity(notes.count / 3)
        for note in notes {
            if let entry = extractCachedNote(from: note) {
                result[note.id] = entry
            }
        }
        return result
    }

    nonisolated static func extractCachedNote(from note: Note) -> CachedNote? {
        guard note.deletedAt == nil else { return nil }
        let source = (try? note.document.materialized()) ?? note.document
        let rows: [CachedRow] = source.blocks.compactMap { block in
            guard case .checklist(let checked) = block.kind else { return nil }
            let text = block.plainText
                .replacingOccurrences(of: "\u{FFFC}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return CachedRow(blockID: block.id, text: text, checked: checked, reminderAt: block.checklist?.reminderAt)
        }
        guard !rows.isEmpty else { return nil }
        let trimmedTitle = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return CachedNote(
            noteID: note.id,
            title: trimmedTitle.isEmpty ? "未命名笔记" : trimmedTitle,
            folder: note.folder,
            icon: note.icon,
            updatedAt: note.updatedAt,
            rows: rows
        )
    }

    func installBuiltEntries(_ entries: [UUID: CachedNote], dirtyIDs: Set<UUID>, resolveNote: (UUID) -> Note?) {
        notesByID = entries
        fullBuildCount += 1
        for id in dirtyIDs {
            if let note = resolveNote(id) {
                upsert(note, countAsIncremental: false)
            } else {
                notesByID.removeValue(forKey: id)
            }
        }
    }

    func rebuild(from notes: [Note]) {
        notesByID = Self.buildEntries(from: notes)
        fullBuildCount += 1
    }

    func update(note: Note?) {
        guard let note else { return }
        upsert(note, countAsIncremental: true)
    }

    func remove(noteID: UUID) {
        if notesByID.removeValue(forKey: noteID) != nil {
            incrementalUpdateCount += 1
        }
    }

    func snapshot(
        folderPath: (String) -> [String],
        now: Date,
        calendar: Calendar
    ) -> NoteChecklistSnapshot {
        let todayStart = calendar.startOfDay(for: now)
        var collected: [NoteChecklistItem] = []

        for cached in notesByID.values where !cached.rows.isEmpty {
            let path = folderPath(cached.folder)
            let updatedDay = calendar.startOfDay(for: cached.updatedAt)
            let staleDays = max(0, calendar.dateComponents([.day], from: updatedDay, to: todayStart).day ?? 0)
            for row in cached.rows {
                collected.append(NoteChecklistItem(
                    noteID: cached.noteID,
                    blockID: row.blockID,
                    noteTitle: cached.title,
                    folderPath: path,
                    noteIcon: cached.icon,
                    text: row.text,
                    checked: row.checked,
                    reminderAt: row.reminderAt,
                    noteUpdatedAt: cached.updatedAt,
                    staleDays: staleDays
                ))
            }
        }

        collected.sort { lhs, rhs in
            if lhs.noteUpdatedAt != rhs.noteUpdatedAt { return lhs.noteUpdatedAt > rhs.noteUpdatedAt }
            return lhs.id < rhs.id
        }

        let pending = collected.filter { !$0.checked }.count
        let stale = collected.filter { $0.isStale }.count
        return NoteChecklistSnapshot(
            allItems: collected,
            pendingCount: pending,
            staleCount: stale,
            completedCount: collected.count - pending
        )
    }

    func counts(now: Date, calendar: Calendar) -> (pending: Int, stale: Int) {
        let todayStart = calendar.startOfDay(for: now)
        var pending = 0
        var stale = 0
        for cached in notesByID.values where !cached.rows.isEmpty {
            let updatedDay = calendar.startOfDay(for: cached.updatedAt)
            let isOld = (calendar.dateComponents([.day], from: updatedDay, to: todayStart).day ?? 0) >= 7
            for row in cached.rows where !row.checked {
                pending += 1
                if isOld { stale += 1 }
            }
        }
        return (pending, stale)
    }

    private func upsert(_ note: Note, countAsIncremental: Bool) {
        if let entry = Self.extractCachedNote(from: note) {
            notesByID[note.id] = entry
            if countAsIncremental { incrementalUpdateCount += 1 }
        } else if notesByID.removeValue(forKey: note.id) != nil, countAsIncremental {
            incrementalUpdateCount += 1
        }
    }
}
