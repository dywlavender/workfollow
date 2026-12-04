import AppKit
import SwiftUI

struct NoteStarButton: View {
    let note: Note
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        let label = note.favorite ? "取消星标" : "加星标"
        Button { environment.notesWorkspace.toggleFavorite(note.id) } label: {
            Image(systemName: note.favorite ? "star.fill" : "star")
                .foregroundStyle(note.favorite ? WFColors.accent : WFColors.secondaryText)
        }
        .hoverTip(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("note.star")
    }
}

@MainActor
extension AppEnvironment {
    func makeNoteTagPicker(for id: UUID, close: @escaping () -> Void) -> AnyView? {
        guard let note = notesWorkspace.note(id) else { return nil }
        return AnyView(TaskTagPickerPopover(initialTags: note.tags, workspace: taskWorkspace,
            onCancel: close,
            onApply: { [weak self] tags in
                if let self, let current = notesWorkspace.note(id) {
                    let removed = Set(current.tags).subtracting(tags)
                    let editor = floatingTipTapEditors[id] ?? visibleTipTapNoteEditor
                    editor?.unwrapInlineTags(removed, for: id)
                    notesWorkspace.setTags(tags, for: id)
                }
                close()
            }))
    }

    func filterNotes(by tag: String, from id: UUID, floating: Bool) {
        guard notesWorkspace.noteTagCounts[tag] != nil, let note = notesWorkspace.note(id) else { return }
        notesImmersive = false
        notesWorkspace.directoryTag = tag
        notesWorkspace.expandAncestors(ofFolderNamed: note.folder)
        if floating {
            if navigation.destination != .notes { navigate(to: .notes) }
            NativeMainWindowPresenter.activate()
        }
    }
}
