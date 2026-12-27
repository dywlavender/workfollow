import Foundation

enum NoteActivityRange: String, CaseIterable, Identifiable {
    case today = "今天"
    case lastSevenDays = "近 7 天"
    case thisWeek = "本周"
    case lastThirtyDays = "近 30 天"

    var id: String { rawValue }

    func startDate(relativeTo now: Date, calendar: Calendar) -> Date {
        let dayStart = calendar.startOfDay(for: now)
        switch self {
        case .today:
            return dayStart
        case .lastSevenDays:
            return calendar.date(byAdding: .day, value: -6, to: dayStart) ?? dayStart
        case .thisWeek:
            return SummaryReviewBuilder.weekStart(of: now, calendar: calendar)
        case .lastThirtyDays:
            return calendar.date(byAdding: .day, value: -29, to: dayStart) ?? dayStart
        }
    }
}

struct NoteActivitySnippet: Identifiable, Equatable {
    enum Kind: Equatable {
        case heading(Int)
        case bullet
        case ordered
        case checklist(Bool)
        case quote
        case code
        case paragraph

        var symbol: String {
            switch self {
            case .heading: "textformat.size"
            case .bullet: "list.bullet"
            case .ordered: "list.number"
            case .checklist(true): "checkmark.square.fill"
            case .checklist(false): "square"
            case .quote: "text.quote"
            case .code: "chevron.left.forwardslash.chevron.right"
            case .paragraph: "text.alignleft"
            }
        }

        var markdownPrefix: String {
            switch self {
            case .heading: ""
            case .bullet: "- "
            case .ordered: "- "
            case .checklist(true): "- [x] "
            case .checklist(false): "- [ ] "
            case .quote: "> "
            case .code: ""
            case .paragraph: ""
            }
        }
    }

    let id: String
    let blockID: UUID?
    let kind: Kind
    let text: String
}

struct NoteActivityEntry: Identifiable, Equatable {
    var id: UUID { noteID }
    let noteID: UUID
    let title: String
    let folderPath: [String]
    let icon: String?
    let updatedAt: Date
    let createdAt: Date
    let isCreatedInRange: Bool
    let snippets: [NoteActivitySnippet]
    let isFallbackSummary: Bool
}

struct NoteActivityDayGroup: Identifiable, Equatable {
    var id: Date { dayStart }
    let dayStart: Date
    let title: String
    let subtitle: String
    let entries: [NoteActivityEntry]
}

enum NoteActivityBuilder {
    struct BlockLine: Equatable {
        let blockID: UUID?
        let kind: NoteActivitySnippet.Kind
        let text: String
    }

    /// 异步构建「笔记动态」分组，结合 `NoteHistoryStore` 精确提取每篇笔记在指定时间段内净新增/改动的段落。
    /// 重度正文物化与 Myers Diff 全程在后台线程执行，不阻塞主线程交互与滑动。
    static func build(
        notes: [Note],
        folderPath: (String) -> [String],
        createdAt: (UUID) -> Date? = { _ in nil },
        range: NoteActivityRange,
        now: Date,
        calendar: Calendar,
        historyStore: NoteHistoryStore
    ) async -> [NoteActivityDayGroup] {
        let cutoff = range.startDate(relativeTo: now, calendar: calendar)
        let active = notes
            .filter { $0.deletedAt == nil && $0.updatedAt >= cutoff }
            .sorted { $0.updatedAt > $1.updatedAt }
        var folderPathsByName: [String: [String]] = [:]
        var createdDatesByID: [UUID: Date] = [:]
        for note in active {
            if folderPathsByName[note.folder] == nil {
                folderPathsByName[note.folder] = folderPath(note.folder)
            }
            if let date = createdAt(note.id) {
                createdDatesByID[note.id] = date
            }
        }
        let resolvedFolderPaths = folderPathsByName
        let resolvedCreatedDates = createdDatesByID

        return await _Concurrency.Task.detached(priority: .userInitiated) {
            var entries: [NoteActivityEntry] = []
            entries.reserveCapacity(active.count)

            for note in active {
                if _Concurrency.Task.isCancelled { return [] }
                let currentDoc = (try? LegacyQuillToTipTapMigrator.document(for: note))
                    ?? note.document.noteBlocks
                let currentLines = currentDoc.map(extractLines) ?? fallbackLines(from: note.document)
                let noteCreatedAt = resolvedCreatedDates[note.id] ?? note.updatedAt
                let isCreatedInRange = noteCreatedAt >= cutoff
                let snippets: [NoteActivitySnippet]
                let isFallback: Bool

                if isCreatedInRange {
                    snippets = makeSnippets(from: currentLines)
                    isFallback = false
                } else if let currentDoc,
                          let baseline = try? await historyStore.baselineDocument(noteID: note.id, before: cutoff) {
                    let previousLines = extractLines(baseline)
                    let inserted = diffInsertedLines(previous: previousLines, current: currentLines)
                    if !inserted.isEmpty {
                        snippets = makeSnippets(from: inserted)
                        isFallback = false
                    } else {
                        // 若基线与当前文本一致（例如仅改了样式或刚升级尚无旧基线），降级展示最新有效摘要。
                        snippets = makeSnippets(from: Array(currentLines.prefix(3)))
                        isFallback = true
                    }
                } else {
                    snippets = makeSnippets(from: Array(currentLines.prefix(3)))
                    isFallback = true
                }

                let trimmedTitle = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
                entries.append(NoteActivityEntry(
                    noteID: note.id,
                    title: trimmedTitle.isEmpty ? "未命名笔记" : trimmedTitle,
                    folderPath: resolvedFolderPaths[note.folder] ?? [note.folder],
                    icon: note.icon,
                    updatedAt: note.updatedAt,
                    createdAt: noteCreatedAt,
                    isCreatedInRange: isCreatedInRange,
                    snippets: snippets,
                    isFallbackSummary: isFallback
                ))
            }

            return groupByDay(entries, now: now, calendar: calendar)
        }.value
    }

    /// 精确计算 `current` 相对 `previous` 新增或修改后的行（保留 `blockID` 与块语义）。
    static func diffInsertedLines(previous: [BlockLine], current: [BlockLine]) -> [BlockLine] {
        let oldTexts = previous.map(\.text)
        let newTexts = current.map(\.text)
        let diff = newTexts.difference(from: oldTexts)
        let insertedOffsets = Set(diff.insertions.compactMap { change -> Int? in
            if case let .insert(offset, _, _) = change { return offset }
            return nil
        })
        return current.enumerated().compactMap { offset, line in
            insertedOffsets.contains(offset) ? line : nil
        }
    }

    static func extractLines(_ document: TipTapNoteNode) -> [BlockLine] {
        var result: [BlockLine] = []
        func visit(_ node: TipTapNoteNode, inheritedKind: NoteActivitySnippet.Kind? = nil) {
            switch node.type {
            case "doc":
                for child in node.bodyChildren { visit(child) }
            case "noteTitle":
                break
            case "columns", "column", "blockquote", "callout", "toggle":
                let kind: NoteActivitySnippet.Kind? = node.type == "blockquote" ? .quote : inheritedKind
                for child in node.children { visit(child, inheritedKind: kind) }
            case "bulletList":
                for item in node.children { visitListItem(item, kind: .bullet) }
            case "orderedList":
                for item in node.children { visitListItem(item, kind: .ordered) }
            case "taskList":
                for item in node.children {
                    let checked = item.attrs?["checked"]?.boolValue == true
                    visitListItem(item, kind: .checklist(checked))
                }
            case "heading":
                let level = node.attrs?["level"]?.intValue ?? 2
                append(node.string, blockID: node.id, kind: .heading(level))
            case "codeBlock":
                let snippet = node.string
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .first { !$0.isEmpty } ?? ""
                append(snippet, blockID: node.id, kind: .code)
            case "table":
                let preview = node.children.prefix(2).map { row in
                    row.children.map { $0.string.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")
                }.filter { !$0.isEmpty }.joined(separator: " / ")
                append(preview, blockID: node.id, kind: .paragraph)
            default:
                append(node.string, blockID: node.id, kind: inheritedKind ?? .paragraph)
            }
        }

        func visitListItem(_ item: TipTapNoteNode, kind: NoteActivitySnippet.Kind) {
            for (index, child) in item.children.enumerated() {
                if index == 0, child.type == "paragraph" {
                    append(child.string, blockID: child.id ?? item.id, kind: kind)
                } else {
                    visit(child)
                }
            }
        }

        func append(_ raw: String, blockID: UUID?, kind: NoteActivitySnippet.Kind) {
            let cleaned = raw
                .replacingOccurrences(of: "\u{FFFC}", with: "")
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            guard !cleaned.isEmpty else { return }
            result.append(BlockLine(blockID: blockID, kind: kind, text: cleaned))
        }

        visit(document)
        return result
    }

    static func markdownExport(groups: [NoteActivityDayGroup], range: NoteActivityRange) -> String {
        var lines: [String] = ["# 笔记动态（\(range.rawValue)）", ""]
        for group in groups {
            lines.append("## \(group.title)（\(group.subtitle)）")
            lines.append("")
            for entry in group.entries {
                let path = entry.folderPath.joined(separator: " / ")
                let tag = entry.isCreatedInRange ? "新建" : "更新"
                lines.append("### \(entry.title)（\(path) · \(tag)）")
                if entry.snippets.isEmpty {
                    lines.append("- （暂无文字内容）")
                } else {
                    for snippet in entry.snippets {
                        let prefix = snippet.kind.markdownPrefix
                        lines.append(prefix.isEmpty ? "- \(snippet.text)" : "\(prefix)\(snippet.text)")
                    }
                }
                lines.append("")
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func summaryNoteTitle(range: NoteActivityRange, now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        let dateText = formatter.string(from: now)
        switch range {
        case .today:
            return "\(dateText) 工作记录"
        case .thisWeek, .lastSevenDays:
            return "\(dateText) 工作总结"
        case .lastThirtyDays:
            return "\(dateText) 阶段总结（近 30 天）"
        }
    }

    static func preferredSummaryFolder(in folders: [String]) -> String {
        for candidate in ["工作总结", "周报", "每周"] where folders.contains(candidate) {
            return candidate
        }
        return NoteFolderTree.unfiledName
    }

    /// 直接生成可编辑的原生富文本总结笔记：包含来源笔记双链、新增核心要点与未完成待跟进项。
    static func summaryDocument(groups: [NoteActivityDayGroup], range: NoteActivityRange) -> NativeDocument {
        var blocks: [DocumentBlock] = [
            DocumentBlock(kind: .heading(2), runs: [DocumentRun(text: "一、\(range.rawValue)核心进展")])
        ]
        var pendingFollowUps: [String] = []

        for group in groups {
            for entry in group.entries {
                let noteURL = NativeResourceLink.note(entry.noteID).url.absoluteString
                var titleRuns: [DocumentRun] = [
                    DocumentRun(text: entry.title, marks: [.link(noteURL)])
                ]
                let path = entry.folderPath.joined(separator: " › ")
                if !path.isEmpty {
                    titleRuns.append(DocumentRun(text: "（\(path)）"))
                }
                blocks.append(DocumentBlock(kind: .heading(3), runs: titleRuns))

                if entry.snippets.isEmpty {
                    blocks.append(DocumentBlock(kind: .bullet, runs: [DocumentRun(text: "已更新内容")]))
                } else {
                    for snippet in entry.snippets {
                        if case .checklist(let checked) = snippet.kind {
                            blocks.append(DocumentBlock(kind: .checklist(checked), runs: [DocumentRun(text: snippet.text)]))
                            if !checked { pendingFollowUps.append("\(snippet.text)（\(entry.title)）") }
                        } else {
                            blocks.append(DocumentBlock(kind: .bullet, runs: [DocumentRun(text: snippet.text)]))
                        }
                    }
                }
            }
        }

        blocks.append(DocumentBlock(kind: .heading(2), runs: [DocumentRun(text: "二、待跟进与下步计划")]))
        if pendingFollowUps.isEmpty {
            blocks.append(DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "")]))
        } else {
            for followUp in pendingFollowUps {
                blocks.append(DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: followUp)]))
            }
        }
        return NativeDocument(blocks: blocks)
    }

    private static func fallbackLines(from document: NativeDocument) -> [BlockLine] {
        document.blocks.compactMap { block in
            let text = block.plainText
                .replacingOccurrences(of: "\u{FFFC}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let kind: NoteActivitySnippet.Kind = switch block.kind {
            case .heading(let level): .heading(level)
            case .bullet: .bullet
            case .ordered: .ordered
            case .checklist(let checked): .checklist(checked)
            case .quote: .quote
            case .code: .code
            default: .paragraph
            }
            return BlockLine(blockID: block.id, kind: kind, text: text)
        }
    }

    private static func makeSnippets(from lines: [BlockLine]) -> [NoteActivitySnippet] {
        lines.enumerated().map { index, line in
            NoteActivitySnippet(
                id: "\(line.blockID?.uuidString ?? "line")-\(index)",
                blockID: line.blockID,
                kind: line.kind,
                text: line.text
            )
        }
    }

    private static func groupByDay(
        _ entries: [NoteActivityEntry],
        now: Date,
        calendar: Calendar
    ) -> [NoteActivityDayGroup] {
        let grouped = Dictionary(grouping: entries) { calendar.startOfDay(for: $0.updatedAt) }
        let todayStart = calendar.startOfDay(for: now)
        let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "zh_CN")
        dateFormatter.dateFormat = "M月d日 EEEE"

        return grouped.keys.sorted(by: >).map { day in
            let title: String
            if day == todayStart { title = "今天" }
            else if day == yesterdayStart { title = "昨天" }
            else {
                let short = DateFormatter()
                short.locale = Locale(identifier: "zh_CN")
                short.dateFormat = "M月d日"
                title = short.string(from: day)
            }
            let subtitle = dateFormatter.string(from: day)
            let dayEntries = (grouped[day] ?? []).sorted { $0.updatedAt > $1.updatedAt }
            return NoteActivityDayGroup(dayStart: day, title: title, subtitle: subtitle, entries: dayEntries)
        }
    }
}
