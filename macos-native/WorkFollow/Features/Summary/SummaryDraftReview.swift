import Foundation

struct SummaryDraftReview {
    struct Section: Identifiable {
        let id: Int
        let title: String
        let before: [DocumentBlock]
        let after: [DocumentBlock]
        fileprivate var originalNodes: [TipTapNoteNode] = []
        var changed: Bool {
            before.map { $0.runs } != after.map { $0.runs }
                || before.map { $0.kind } != after.map { $0.kind }
        }
    }
    private struct Group {
        let title: String
        var blocks: [DocumentBlock] = []
        var nodes: [TipTapNoteNode] = []
    }

    private let original: NativeDocument
    let sections: [Section]
    var changedIDs: Set<Int> { Set(sections.filter(\.changed).map(\.id)) }

    init(original: NativeDocument, candidate: NativeDocument) {
        self.original = original
        let before = Self.split(original), after = Self.split(Self.restoringLinks(in: candidate, from: original))
        var used: Set<Int> = []
        var values: [Section] = []
        for group in before {
            let match = after.indices.first { !used.contains($0) && after[$0].title == group.title }
            if let match { used.insert(match) }
            values.append(.init(id: values.count, title: group.title, before: group.blocks,
                                after: match.map { after[$0].blocks } ?? [], originalNodes: group.nodes))
        }
        for index in after.indices where !used.contains(index) {
            values.append(.init(id: values.count, title: after[index].title, before: [], after: after[index].blocks))
        }
        sections = values
    }

    private static func split(_ document: NativeDocument) -> [Group] {
        let blocks = document.blocks
        var groups: [Group] = []
        func append(_ rows: ArraySlice<DocumentBlock>, node: TipTapNoteNode? = nil) {
            guard let first = rows.first else { return }
            if (node == nil || node?.type == "heading"), case .heading(let level) = first.kind, level <= 2 {
                groups.append(Group(title: first.plainText))
            } else if groups.isEmpty { groups.append(Group(title: "正文")) }
            groups[groups.count - 1].blocks.append(contentsOf: rows)
            if let node { groups[groups.count - 1].nodes.append(node) }
        }
        if let rich = document.noteBlocks {
            var remaining = blocks[...]
            for node in rich.bodyChildren {
                let count = node.nativeRows.count
                guard count <= remaining.count else { break }
                append(remaining.prefix(count), node: node)
                remaining = remaining.dropFirst(count)
            }
            if remaining.isEmpty { return groups }
            groups.removeAll()
        }
        for index in blocks.indices { append(blocks[index...index]) }
        return groups
    }
    /// Exact task titles retain their existing resource links in rewritten text.
    /// Existing links in the candidate remain authoritative.
    private static func restoringLinks(in candidate: NativeDocument, from original: NativeDocument) -> NativeDocument {
        let linked = original.blocks.flatMap(\.runs).filter { run in
            !run.text.isEmpty && run.marks.contains { if case .link = $0 { return true }; return false }
        }
        let known = Dictionary(grouping: linked, by: \.text).compactMap { title, runs -> DocumentRun? in
            let links = Set(runs.flatMap(\.marks).filter { if case .link = $0 { return true }; return false })
            guard links.count == 1 else { return nil }
            return DocumentRun(text: title, marks: links)
        }
        return NativeDocument(blocks: candidate.blocks.map { block in
            var value = block
            value.runs = block.runs.flatMap { run -> [DocumentRun] in
                guard run.attachment == nil, run.diagram == nil,
                      run.table == nil, run.formula == nil,
                      !run.marks.contains(where: { if case .link = $0 { return true }; return false }) else { return [run] }
                var remainder = run.text[...]
                var parts: [DocumentRun] = []
                while !remainder.isEmpty {
                    let match = known.compactMap { link -> (DocumentRun, Range<String.Index>)? in
                        remainder.range(of: link.text).map { (link, $0) }
                    }.min {
                        $0.1.lowerBound == $1.1.lowerBound ? $0.0.text.count > $1.0.text.count : $0.1.lowerBound < $1.1.lowerBound
                    }
                    guard let (link, range) = match else {
                        parts.append(.init(text: String(remainder), marks: run.marks)); break
                    }
                    if remainder.startIndex < range.lowerBound {
                        parts.append(.init(text: String(remainder[..<range.lowerBound]), marks: run.marks))
                    }
                    parts.append(.init(text: link.text, marks: run.marks.union(link.marks)))
                    remainder = remainder[range.upperBound...]
                }
                return parts.isEmpty ? [run] : parts
            }
            return value
        })
    }

    func applying(_ selected: Set<Int>) -> NativeDocument {
        let replacements = selected.intersection(changedIDs)
        guard !replacements.isEmpty else { return original }
        let blocks = sections.flatMap { replacements.contains($0.id) ? $0.after : $0.before }
        guard original.noteBlocks != nil else { return NativeDocument(blocks: blocks) }
        let nodes = sections.flatMap { section -> [TipTapNoteNode] in
            if !replacements.contains(section.id), !section.originalNodes.isEmpty { return section.originalNodes }
            let rows = replacements.contains(section.id) ? section.after : section.before
            return rows.isEmpty ? [] : LegacyQuillToTipTapMigrator.body(from: rows)
        }
        return NativeDocument(blocks: blocks, noteBlocks: .init(type: "doc", content: nodes.isEmpty ? [.init(type: "paragraph")] : nodes))
    }
}
