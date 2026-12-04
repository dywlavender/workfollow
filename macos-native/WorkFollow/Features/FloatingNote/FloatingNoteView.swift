import AppKit
import SwiftUI

struct FloatingNoteView: View {
    let noteID: UUID
    @ObservedObject var notes: NotesWorkspaceModel
    let editor: TipTapNoteWebView
    @ObservedObject var commandState: TipTapNoteCommandState
    let onClose: () -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @AppStorage("notes.ai.paneWidth") private var aiPaneWidth = Double(NoteAIPaneMetrics.defaultWidth)
    @AppStorage("notes.reading.size") private var readingSize = "standard"
    @AppStorage("notes.reading.font") private var readingFont = "system"
    @StateObject private var aiExpansion = AIPaneWindowExpansion()
    @State private var aiOpen = false
    @AppStorage("notes.floating.outline.mode") private var outlineMode = NoteOutlineMode.mini
    @AppStorage("notes.floating.toolbar") private var formatToolbarVisible = false
    @AppStorage("notes.reading.focusMode") private var focusMode = false
    @AppStorage("notes.reading.typewriter") private var typewriter = false
    @State private var editorIssue: String?

    var body: some View {
        if let note = notes.note(noteID), note.deletedAt == nil {
            VStack(spacing: 0) {
                topBar(note)
                Divider()
                if let editorIssue {
                    Label(editorIssue, systemImage: "exclamationmark.circle")
                        .font(WFType.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    Divider()
                }
                if formatToolbarVisible && !commandState.value.source {
                    TipTapCompactFormattingToolbarRow(formatting: editor.formatting, documentID: note.id,
                        leadingPadding: 12,
                        perform: { editor.performFormatting($0, for: note.id) })
                        .id(note.id)
                }
                GeometryReader { geometry in
                    HStack(spacing: 0) {
                        TipTapNoteEditor(webView: editor, note: note, outline: outlineMode != .off,
                            readingStyle: NoteReadingStyle(size: readingSize, font: readingFont, outlineMode: outlineMode,
                                                           focusMode: focusMode, typewriter: typewriter,
                                                           toolbar: false, nativeToolbar: true))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        if aiOpen, aiExpansion.isExpanded {
                            Divider()
                            aiPane(note).frame(width: aiExpansion.expandedWidth)
                        }
                    }
                    .overlay(alignment: .trailing) {
                        if aiOpen, !aiExpansion.isExpanded {
                            aiPane(note)
                                .frame(width: min(CGFloat(aiPaneWidth), max(240, geometry.size.width - 40)))
                                .background {
                                    WFGlassSurface(shape: Rectangle(), fallback: WFColors.panelFill)
                                }
                                .shadow(color: .black.opacity(0.18), radius: 18, x: -6, y: 0)
                        }
                    }
                }
            }
            .coordinateSpace(name: PlanningCoordinateSpace.name)
            .ignoresSafeArea(.container, edges: .top)
            .background { WorkfollowStandalonePageBackground().ignoresSafeArea() }
            .overlay(alignment: .bottom) { FeedbackHostView(center: editor.noteFeedback) }
            .sheet(item: $commandState.historyRequest) { request in
                NoteHistorySheet(noteID: request.id).environmentObject(environment)
            }
            .environment(\.workfollowBackgroundTheme, environment.backgroundTheme)
            .environment(\.workfollowBackgroundIntensity, environment.backgroundIntensity)
            .environment(\.workfollowMaterial, environment.appearanceMaterial)
            .onAppear {
                editor.onIssue = { editorIssue = $0 }
                editor.onWritingSelection = { [weak editor, weak environment] packet in
                    guard let editor, let environment else { return }
                    editor.inlineWriting.begin(packet) { conversation in
                        environment.conversationClient().generator(for: conversation)
                    }
                }
                editor.onOpenWritingConversation = openAI
            }
            .onDisappear {
                editor.onIssue = nil
                editor.onWritingSelection = nil
                editor.onOpenWritingConversation = nil
                editor.dismissInlineWriting()
                aiExpansion.collapse()
            }
        }
    }

    private func topBar(_ note: Note) -> some View {
        HStack(spacing: 12) {
            Text(NoteDateLabel.tickStyle(note.updatedAt))
                .font(WFType.supporting)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            NoteStarButton(note: note)
            TipTapNoteSourceButton(editor: editor, active: commandState.value.source)
            NoteOutlineMenu(mode: $outlineMode)
            TipTapNoteExportMenu(note: note, editor: editor)
            Button { if aiOpen { closeAI() } else { openAI() } } label: {
                Label("AI", systemImage: "sparkles")
                    .foregroundStyle(aiOpen ? WFColors.accent : WFColors.secondaryText)
            }
            .hoverTip(aiOpen ? "关闭 AI 助手" : "打开 AI 助手")
            .accessibilityIdentifier("floating.note.ai")
            Menu {
                Button(formatToolbarVisible ? "隐藏格式工具栏" : "显示格式工具栏") { formatToolbarVisible.toggle() }
                Divider()
                Button("版本历史…") { environment.showNoteHistory(note.id, from: editor) }
                Button("保存快照") { environment.saveManualNoteSnapshot(note.id, feedback: editor.noteFeedback) }
            } label: { Image(systemName: "ellipsis").foregroundStyle(WFColors.secondaryText) }
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("更多笔记操作")
            FloatingEditorCloseButton(action: onClose)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, FloatingEditorMetrics.contentHorizontalPadding)
        .frame(height: FloatingEditorMetrics.topBarHeight)
        .background { WFGlassSurface(shape: Rectangle(), fallback: .clear) }
    }

    private func aiPane(_ note: Note) -> some View {
        TipTapNoteAIPane(note: note, editor: editor, sourceModeActive: commandState.value.source, onClose: closeAI)
    }

    private func openAI() {
        guard !aiOpen else { return }
        if let panel = editor.window as? FloatingEditorPanel {
            _ = aiExpansion.expand(panel, by: CGFloat(aiPaneWidth))
            panel.onWillClose = { [weak aiExpansion] in aiExpansion?.collapse() }
        }
        aiOpen = true
    }

    private func closeAI() {
        aiOpen = false
        NoteAIConversationStore.shared.model(for: noteID).clearSelectionTargets()
        aiExpansion.collapse()
    }
}
