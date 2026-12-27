import Combine
import Foundation

@MainActor
final class NoteVisitHistory: ObservableObject {
    enum Destination: Equatable {
        case note(id: UUID, blockID: UUID? = nil)
        case activity
        case checklists
    }

    struct Visit: Equatable {
        var destination: Destination

        init(destination: Destination) {
            self.destination = destination
        }

        init(noteID: UUID, blockID: UUID? = nil) {
            self.destination = .note(id: noteID, blockID: blockID)
        }

        var noteID: UUID? {
            if case .note(let id, _) = destination { return id }
            return nil
        }

        var blockID: UUID? {
            if case .note(_, let blockID) = destination { return blockID }
            return nil
        }

        var hubMode: NoteWorkspaceCanvasMode? {
            switch destination {
            case .note: return nil
            case .activity: return .activity
            case .checklists: return .checklists
            }
        }
    }

    @Published private(set) var visits: [Visit] = []
    @Published private(set) var position = -1
    var canGoBack: Bool { position > 0 }
    var canGoForward: Bool { position + 1 < visits.count }
    var current: Visit? { visits.indices.contains(position) ? visits[position] : nil }

    func select(_ id: UUID) {
        guard current?.noteID != id else { return }
        append(Visit(noteID: id))
    }

    func selectHub(_ mode: NoteWorkspaceCanvasMode) {
        let destination: Destination
        switch mode {
        case .editor: return
        case .activity: destination = .activity
        case .checklists: destination = .checklists
        }
        guard current?.destination != destination else { return }
        append(Visit(destination: destination))
    }

    func locate(_ blockID: UUID, in noteID: UUID) {
        guard current?.noteID == noteID, current?.blockID != blockID else { return }
        if current?.blockID == nil {
            visits[position].destination = .note(id: noteID, blockID: blockID)
        } else {
            append(Visit(noteID: noteID, blockID: blockID))
        }
    }

    func peek(by offset: Int, available: (UUID) -> Bool) -> Visit? {
        guard offset != 0 else { return nil }
        var target = position + offset
        while visits.indices.contains(target) {
            let visit = visits[target]
            if isAvailable(visit, available: available) {
                return visit
            }
            target += offset
        }
        return nil
    }

    func move(by offset: Int, available: (UUID) -> Bool) -> Visit? {
        guard offset != 0 else { return nil }
        var target = position + offset
        while visits.indices.contains(target) {
            let visit = visits[target]
            if isAvailable(visit, available: available) {
                position = target
                return visit
            }
            target += offset
        }
        return nil
    }

    private func isAvailable(_ visit: Visit, available: (UUID) -> Bool) -> Bool {
        switch visit.destination {
        case .note(let id, _): return available(id)
        case .activity, .checklists: return true
        }
    }

    private func append(_ visit: Visit) {
        visits.removeSubrange((position + 1)..<visits.count)
        visits.append(visit)
        if visits.count > 50 { visits.removeFirst() }
        position = visits.count - 1
    }
}
