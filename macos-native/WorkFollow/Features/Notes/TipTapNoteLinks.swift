import Foundation

@MainActor
final class TipTapNoteLinks {
    private weak var tasks: TaskWorkspaceModel?
    private weak var notes: NotesWorkspaceModel?
    private let databaseURL: URL

    init(tasks: TaskWorkspaceModel, notes: NotesWorkspaceModel, directory: URL) {
        self.tasks = tasks
        self.notes = notes
        databaseURL = directory.appendingPathComponent(SQLiteWorkspaceRepository.filename)
    }

    func search(_ query: String, from noteID: UUID) -> [[String: String]] {
        guard let tasks else { return [] }
        let terms = normalized(query).split(whereSeparator: \.isWhitespace).map(String.init)
        return tasks.allTasks.compactMap { task -> (Task, Int)? in
            guard isAvailable(task), task.id != noteID || !terms.isEmpty else { return nil }
            if terms.isEmpty { return (task, 0) }
            let title = normalized(title(for: task))
            let location = normalized(location(for: task))
            var score = 0
            for term in terms {
                if title == term { score += 5 }
                else if title.hasPrefix(term) { score += 4 }
                else if title.contains(term) { score += 3 }
                else if location.contains(term) { score += 2 }
                else if fuzzyMatch(term, in: title) || fuzzyMatch(term, in: location) { score += 1 }
                else { return nil }
            }
            return (task, score)
        }.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            return recentFirst(lhs.0, rhs.0)
        }.prefix(20).compactMap { item(for: $0.0) }
    }

    func backlinks(to noteID: UUID) async throws -> [[String: String]] {
        guard let tasks else { return [] }
        // Recently edited bodies may still be queued for SQLite. Resolve their
        // references from the live snapshot and read all other bodies off-thread.
        let live = tasks.allTasks.filter { $0.id != noteID && isAvailable($0) && $0.document.pendingResolutionID == nil }
        let url = databaseURL
        let scan = _Concurrency.Task.detached(priority: .utility) {
            try TipTapBacklinkScan.references(to: noteID, databaseURL: url, live: live)
        }
        let references = try await withTaskCancellationHandler {
            try await scan.value
        } onCancel: {
            scan.cancel()
        }
        let groups = Dictionary(grouping: references, by: \.sourceID)
        let sources = groups.keys.compactMap { tasks.task(for: $0) }.sorted(by: recentFirst)
        return sources.flatMap { source in
            (groups[source.id] ?? []).compactMap { reference in
                item(for: source, blockID: reference.blockID)
            }
        }
    }

    private func item(for task: Task, blockID: UUID? = nil) -> [String: String]? {
        guard isAvailable(task) else { return nil }
        let kind = task.isNoteTask ? "note" : "task"
        let resource: NativeResourceLink = task.isNoteTask ? .note(task.id) : .task(task.id)
        let url = blockID.map { resource.url.appending(queryItems: [URLQueryItem(name: "block", value: $0.uuidString)]) } ?? resource.url
        return ["href": url.absoluteString, "title": title(for: task), "kind": kind, "location": location(for: task)]
    }

    private func title(for task: Task) -> String {
        let title = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        return task.isNoteTask ? "未命名笔记" : "未命名任务"
    }

    private func location(for task: Task) -> String {
        guard task.isNoteTask else { return task.list.name }
        let folder = task.note?.folder ?? "未归档"
        return notes?.folderPath(named: folder).joined(separator: " / ") ?? folder
    }

    private func isAvailable(_ task: Task) -> Bool {
        guard task.deletedAt == nil, task.skippedAt == nil, !task.isConverted else { return false }
        guard !task.isNoteTask, let parentID = task.parentID else { return true }
        guard let parent = tasks?.task(for: parentID) else { return false }
        return parent.deletedAt == nil && parent.skippedAt == nil && !parent.isConverted
    }

    private func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    private func fuzzyMatch(_ term: String, in text: String) -> Bool {
        guard term.count > 1 else { return false }
        var position = text.startIndex
        for character in term {
            guard let match = text[position...].firstIndex(of: character) else { return false }
            position = text.index(after: match)
        }
        return true
    }

    private func recentFirst(_ lhs: Task, _ rhs: Task) -> Bool {
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}

enum TipTapBacklinkScan {
    struct Reference: Hashable, Sendable {
        let sourceID: UUID
        let blockID: UUID?
    }

    static func references(to noteID: UUID, databaseURL: URL, live: [Task]) throws -> [Reference] {
        var results: [Reference] = []
        var seen: Set<Reference> = []
        func record(_ sourceID: UUID, _ blockID: UUID?) {
            let reference = Reference(sourceID: sourceID, blockID: blockID)
            if seen.insert(reference).inserted { results.append(reference) }
        }
        func scan(_ sourceID: UUID, _ document: NativeDocument, _ titleHeading: DocumentBlock? = nil) {
            if let root = document.noteBlocks {
                Self.scan(root, containing: nil, target: noteID) { record(sourceID, $0) }
            } else {
                let blocks = (titleHeading.map { [$0] } ?? []) + document.blocks
                for block in blocks where block.kind != .code && containsLink(to: noteID, in: block.runs) {
                    record(sourceID, block.id)
                }
            }
        }
        for task in live {
            try _Concurrency.Task.checkCancellation()
            if let document = try? task.document.materialized() { scan(task.id, document, task.note?.titleHeading) }
        }
        guard FileManager.default.fileExists(atPath: databaseURL.path) else { return results }
        let db = try SQLiteDatabase(url: databaseURL, readOnly: true)
        let rows = try db.rows("""
            SELECT t.id, d.block_doc,
                   CASE WHEN d.block_doc IS NULL THEN COALESCE(d.block_projection, d.document) END,
                   t.metadata
            FROM tasks t JOIN task_documents d ON t.id = d.id
            WHERE t.deleted_at IS NULL AND t.id <> ? COLLATE NOCASE
              AND (instr(lower(CAST(COALESCE(d.block_doc, d.block_projection, d.document) AS TEXT)), lower(?)) > 0
                   OR instr(lower(CAST(t.metadata AS TEXT)), lower(?)) > 0)
            """, Array(repeating: .text(noteID.uuidString), count: 3))
        let loadedIDs = Set(live.map(\.id))
        let decoder = JSONDecoder()
        for row in rows {
            try _Concurrency.Task.checkCancellation()
            guard let data = row[0], let raw = String(data: data, encoding: .utf8),
                  let id = UUID(uuidString: raw), !loadedIDs.contains(id) else { continue }
            if let data = row[1], let root = try? decoder.decode(TipTapNoteNode.self, from: data) {
                Self.scan(root, containing: nil, target: noteID) { record(id, $0) }
            } else if let data = row[2], let body = try? decoder.decode(NativeDocument.self, from: data) {
                let heading = row[3].flatMap { try? decoder.decode(Task.self, from: $0).note?.titleHeading }
                scan(id, body, heading)
            }
        }
        return results
    }

    private static func scan(_ node: TipTapNoteNode, containing parentID: UUID?, target: UUID, record: (UUID?) -> Void) {
        guard node.type != "codeBlock" else { return }
        let blockID = node.id ?? parentID
        if (node.type == "wikiLink" && linksTo(node.attrs?["href"]?.stringValue, target)) ||
            (node.marks ?? []).contains(where: { $0.type == "link" && linksTo($0.attrs?["href"]?.stringValue, target) }) {
            record(parentID ?? blockID)
        }
        for child in node.children { scan(child, containing: blockID, target: target, record: record) }
    }

    private static func containsLink(to target: UUID, in runs: [DocumentRun]) -> Bool {
        for run in runs {
            for mark in run.marks {
                if case .link(let url) = mark, linksTo(url, target) { return true }
            }
            if let rows = run.table?.formattedRows {
                for row in rows {
                    for cell in row where containsLink(to: target, in: cell) { return true }
                }
            }
        }
        return false
    }

    private static func linksTo(_ url: String?, _ target: UUID) -> Bool {
        guard let url, let parsed = URL(string: url), let link = NativeResourceLink(url: parsed) else { return false }
        return link == .note(target) || link == .task(target)
    }
}
