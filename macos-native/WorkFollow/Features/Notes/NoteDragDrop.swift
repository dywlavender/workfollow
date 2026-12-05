import Foundation

/// 笔记行拖拽负载。用独立前缀而不是裸 UUID：任务侧只认 UUID / `wf-list:`，
/// 笔记掉进任务清单会被忽略；反过来任务也进不了笔记文件夹，两个域不会互相误收。
enum NoteDragPayload {
    static let prefix = "wf-note:"

    static func encode(_ id: UUID) -> String { prefix + id.uuidString }

    static func decode(_ raw: String?) -> UUID? {
        guard let raw, raw.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(raw.dropFirst(prefix.count)))
    }
}

/// 拖放意图（纯函数，可单测）：只有真实的文件夹行接收笔记。
enum NoteFolderDrop {
    /// 只有文件夹（含未归档）能接收拖放的笔记。
    static func target(folder: String?, trash: Bool) -> String? {
        trash ? nil : folder
    }

    @MainActor
    @discardableResult
    static func move(payload: String?, to folder: String, notes: NotesWorkspaceModel) -> Bool {
        guard let id = NoteDragPayload.decode(payload) else { return false }
        return move(ids: [id], to: folder, notes: notes)
    }

    @MainActor
    @discardableResult
    static func move(ids: [UUID], to folder: String, notes: NotesWorkspaceModel) -> Bool {
        guard let folder = target(folder: folder, trash: false), !ids.isEmpty else { return false }
        var moved = false
        for id in ids {
            guard let note = notes.note(id), note.deletedAt == nil else { continue }
            notes.moveNoteToFolder(id, named: folder)
            moved = true
        }
        return moved
    }
}
