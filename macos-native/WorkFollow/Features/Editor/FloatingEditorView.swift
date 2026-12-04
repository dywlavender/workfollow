import AppKit
import SwiftUI

enum FloatingEditorMetrics {
    /// 顶栏与标题行都压在标题栏区域内，避免两行之间出现大段空白。
    static let topBarHeight: CGFloat = 44
    static let titleRowHeight: CGFloat = 36
    /// 与任务详情同一内容原点：顶栏、标题、正文左缘统一 20pt。
    static let contentHorizontalPadding: CGFloat = TaskInspectorMetrics.horizontalPadding
    static let footerHeight: CGFloat = 48
}

/// The same top-level entry is used by task and note inspectors.
struct FloatingEditorButton: View {
    let action: () -> Void

    var body: some View {
        AppKitIconButton(symbol: "rectangle.on.rectangle", pointSize: 13,
                         tint: .inspectorSecondary, accessibilityLabel: "打开浮窗", action: action)
            .frame(width: 24, height: WFMetrics.controlHeight)
            .inspectorRenderAnchor(.detach)
    }
}

/// Floating task title, TipTap canvas and business actions.
struct FloatingEditorView<Actions: View, TopBar: View>: View {
    let documentID: UUID
    let title: Binding<String>
    let document: NativeDocument
    let options: TipTapCompactOptions
    let directory: URL
    let onDocumentChange: (NativeDocument) -> Void
    let taskActions: TaskEditorHostActions
    let editorHandle: TipTapCompactHandle
    let onIssue: (String) -> Void
    let onClose: () -> Void
    let actions: Actions
    @ViewBuilder let topBar: () -> TopBar
    @AppStorage(TipTapFormattingToolbarPreference.floatingTask) private var formatToolbarVisible = true
    @State private var titleEditing = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                topBar()
                    .frame(maxWidth: .infinity)
                FloatingEditorCloseButton(action: onClose)
                    .padding(.trailing, FloatingEditorMetrics.contentHorizontalPadding)
            }
            .frame(height: FloatingEditorMetrics.topBarHeight)
            .background {
                WFGlassSurface(shape: Rectangle(), fallback: .clear)
            }
            Divider()
            if formatToolbarVisible {
                TipTapCompactFormattingToolbarRow(formatting: editorHandle.formatting, documentID: documentID,
                    taskMode: true, leadingPadding: 14,
                    perform: { editorHandle.performFormatting($0, for: documentID) })
                    .id(documentID)
            }
            AppKitTaskTitleField(text: title, isEditing: $titleEditing, placeholder: "未命名任务",
                                 font: .systemFont(ofSize: 15, weight: .semibold), singleLine: true,
                                 onSubmit: editorHandle.focusFirstLine, onArrowRightAtEnd: editorHandle.focusFirstLineStart)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, FloatingEditorMetrics.contentHorizontalPadding)
                .frame(height: FloatingEditorMetrics.titleRowHeight)
            TipTapCompactEditorView(documentID: documentID, document: document, options: options, directory: directory,
                handle: editorHandle, onDocumentChange: onDocumentChange, onEscape: editorHandle.endEditing,
                onLeftEdge: { titleEditing = true }, onIssue: onIssue, taskActions: taskActions)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 10) {
                Text("\(noteWordCount(document.plainText)) 字")
                    .font(WFType.supporting).foregroundStyle(WFColors.secondaryText)
                Spacer()
                actions
            }
            .padding(.horizontal, FloatingEditorMetrics.contentHorizontalPadding)
            .frame(height: FloatingEditorMetrics.footerHeight)
            .background {
                WFGlassSurface(shape: Rectangle(), fallback: .clear)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        // 悬浮编辑窗也铺主页面同一套主题背景；主题关闭时仍是 WFColors.content。
        .background { WorkfollowStandalonePageBackground().ignoresSafeArea() }
        .hidesSystemFocusEffect()
        .task {
            for _ in 0..<10 {
                if editorHandle.hasAttachedEditor {
                    editorHandle.focusEditor()
                    return
                }
                try? await _Concurrency.Task.sleep(nanoseconds: 20_000_000)
                if _Concurrency.Task.isCancelled { return }
            }
        }
    }
}

struct FloatingEditorCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
                .foregroundStyle(WFColors.secondaryText)
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverTip("关闭浮窗")
        .accessibilityLabel("关闭浮窗")
    }
}
