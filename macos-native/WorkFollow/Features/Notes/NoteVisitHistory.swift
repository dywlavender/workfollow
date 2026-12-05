import Combine
import Foundation

@MainActor
final class NoteVisitHistory: ObservableObject {
    struct Visit: Equatable {
        var noteID: UUID
        var blockID: UUID? = nil
    }

    @Published private(set) var visits: [Visit] = []
    @Published private(set) var position = -1
    var canGoBack: Bool { position > 0 }
    var canGoForward: Bool { position + 1 < visits.count }
    private var current: Visit? { visits.indices.contains(position) ? visits[position] : nil }

    func select(_ id: UUID) {
        guard current?.noteID != id else { return }
        append(Visit(noteID: id))
    }

    func locate(_ blockID: UUID, in noteID: UUID) {
        guard current?.noteID == noteID, current?.blockID != blockID else { return }
        if current?.blockID == nil { visits[position].blockID = blockID }
        else { append(Visit(noteID: noteID, blockID: blockID)) }
    }

    func move(by offset: Int, available: (UUID) -> Bool) -> Visit? {
        var target = position + offset
        while visits.indices.contains(target) {
            let visit = visits[target]
            if available(visit.noteID) {
                position = target
                return visit
            }
            target += offset
        }
        return nil
    }

    private func append(_ visit: Visit) {
        visits.removeSubrange((position + 1)..<visits.count)
        visits.append(visit)
        if visits.count > 50 { visits.removeFirst() }
        position = visits.count - 1
    }
}
