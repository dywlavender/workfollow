import Foundation

struct NoteHistoryDifference: Identifiable, Equatable {
    let previousOffset: Int
    let currentOffset: Int
    var removed: [String]
    var inserted: [String]
    var id: Int { previousOffset + currentOffset }

    static func compare(_ previous: TipTapNoteNode, _ current: TipTapNoteNode) -> [Self] {
        let old = previous.children.flatMap(blockLines)
        let new = current.children.flatMap(blockLines)
        let difference = new.difference(from: old)
        let removals = Set(difference.removals.compactMap { change in
            if case let .remove(offset, _, _) = change { return offset }
            return nil
        })
        let insertions = Set(difference.insertions.compactMap { change in
            if case let .insert(offset, _, _) = change { return offset }
            return nil
        })
        var previousIndex = 0, currentIndex = 0, changes: [Self] = []
        while previousIndex < old.count || currentIndex < new.count {
            if !removals.contains(previousIndex), !insertions.contains(currentIndex) {
                previousIndex += 1
                currentIndex += 1
                continue
            }
            var change = Self(previousOffset: previousIndex, currentOffset: currentIndex, removed: [], inserted: [])
            while removals.contains(previousIndex) {
                change.removed.append(old[previousIndex])
                previousIndex += 1
            }
            while insertions.contains(currentIndex) {
                change.inserted.append(new[currentIndex])
                currentIndex += 1
            }
            changes.append(change)
        }
        return changes
    }

    private static func blockLines(_ node: TipTapNoteNode) -> [String] {
        if node.type == "columns" || node.type == "column" { return node.children.flatMap(blockLines) }
        return [blockText(node)]
    }

    private static func blockText(_ node: TipTapNoteNode) -> String {
        switch node.type {
        case "blockquote", "callout", "toggle", "bulletList", "orderedList", "taskList",
             "listItem", "taskItem", "table", "tableRow", "tableCell", "tableHeader", "columns", "column":
            node.children.map(blockText).joined(separator: "\n")
        default:
            node.string
        }
    }
}
