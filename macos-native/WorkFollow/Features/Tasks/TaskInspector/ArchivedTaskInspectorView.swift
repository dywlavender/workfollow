import AppKit
import SwiftUI

/// Archived tasks remain selectable and copyable, with no editing controls.
struct ArchivedTaskInspectorView: View {
    let task: Task
    let showsBack: Bool
    var directory = NativePreviewRepository.directory
    var onOpenLink: ((URL) -> Bool)? = nil
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if showsBack {
                    Button(action: onClose) { Image(systemName: "chevron.left") }
                        .buttonStyle(.plain).hoverTip("返回列表").accessibilityLabel("返回列表")
                }
                Text(task.list.name).font(WFType.body).foregroundStyle(WFColors.secondaryText)
                Spacer()
                Image(systemName: "archivebox").foregroundStyle(WFColors.secondaryText)
            }.padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(task.title).font(.system(size: 22, weight: .medium)).padding(.top, 20)
                    TipTapCompactEditorView(documentID: task.id, document: task.document,
                        options: .init(label: "归档任务正文", contentSized: true), readOnly: true,
                        directory: directory, onOpenLink: onOpenLink)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
            .compactScrollbars()
        }
    }
}
