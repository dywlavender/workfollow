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
    @State private var linkedTasksVisible = false
    @State private var readingSettingsVisible = false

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
            .anchoredPropertyPanel(isPresented: $linkedTasksVisible, trigger: "note.linkedTasks",
                                   width: 296, title: "关联待办") {
                NoteLinkedTasksPanel(noteID: note.id, tasks: environment.taskWorkspace) { taskID in
                    linkedTasksVisible = false
                    environment.openTask(taskID)
                    NativeMainWindowPresenter.activate()
                }
            }
            .anchoredPropertyPanel(isPresented: $readingSettingsVisible, trigger: "floating.note.readingSettings",
                                   width: PopupMetrics.noteReadingSettingsWidth, title: "阅读排版") {
                NoteReadingSettingsPanel(readingWidth: .constant("standard"), readingSize: $readingSize,
                                         readingFont: $readingFont, formatToolbarVisible: $formatToolbarVisible,
                                         immersive: .constant(false), focusMode: $focusMode,
                                         typewriter: $typewriter, showsWidthAndImmersive: false)
            }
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
        HStack(spacing: 8) {
            Text(NoteDateLabel.tickStyle(note.updatedAt))
                .font(WFType.supporting)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if commandState.value.source {
                Button { editor.performEditorCommand("source") } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.richtext")
                            .font(.system(size: 11, weight: .medium))
                        Text("返回编辑")
                            .font(WFType.caption)
                    }
                    .foregroundStyle(WFColors.accent)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(WFColors.selection, in: Capsule())
                }
                .buttonStyle(.plain)
                .hoverTip("退出 Markdown 源码模式（⌘/）")
                .accessibilityLabel("返回笔记编辑")
            }
            NoteLinkedTasksPill(noteID: note.id, tasks: environment.taskWorkspace, isPresented: $linkedTasksVisible)
            HStack(spacing: 4) {
                NoteStarButton(note: note)
                Button { if aiOpen { closeAI() } else { openAI() } } label: {
                    Image(systemName: "sparkles")
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(aiOpen ? WFColors.accent : WFColors.secondaryText)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                        .rowHoverBackground(selected: aiOpen, cornerRadius: 7)
                }
                .buttonStyle(.plain)
                .hoverTip(aiOpen ? "关闭 AI 助手" : "打开 AI 助手")
                .accessibilityLabel(aiOpen ? "关闭 AI 助手" : "打开 AI 助手")
                .accessibilityIdentifier("floating.note.ai")
                BusinessMenu(title: "更多笔记操作") {
                    BusinessMenuOption("阅读排版…", symbol: "textformat.size") {
                        readingSettingsVisible = true
                    }
                    BusinessMenu("大纲", systemImage: "list.bullet.indent") {
                        ForEach(NoteOutlineMode.allCases, id: \.self) { item in
                            BusinessMenuOption(item.label, selected: outlineMode == item, symbol: item.symbol) {
                                outlineMode = item
                            }
                        }
                    }
                    BusinessMenuOption(commandState.value.source ? "返回笔记编辑" : "Markdown 源码",
                                       symbol: "chevron.left.forwardslash.chevron.right") {
                        editor.performEditorCommand("source")
                    }
                    Divider()
                    BusinessMenuOption("复制笔记正文", symbol: "doc.on.doc") {
                        environment.copyTipTapNoteBody(note, from: editor)
                    }
                    BusinessMenu("导出笔记", systemImage: "square.and.arrow.up") {
                        ForEach(TipTapNoteExportFormat.allCases, id: \.self) { format in
                            BusinessMenuOption(format.menuTitle) {
                                environment.exportTipTapNote(note, as: format, from: editor)
                            }
                        }
                    }
                    Divider()
                    BusinessMenuOption("版本历史…", symbol: "clock.arrow.circlepath") {
                        environment.showNoteHistory(note.id, from: editor)
                    }
                    BusinessMenuOption("保存快照", symbol: "bookmark") {
                        environment.saveManualNoteSnapshot(note.id, feedback: editor.noteFeedback)
                    }
                    Divider()
                    BusinessMenuOption("切回主窗口", symbol: "macwindow") {
                        returnToMainWindow(note.id)
                    }
                    BusinessMenuOption("移到垃圾桶", symbol: "trash", color: .red) {
                        onClose()
                        environment.trashTipTapNote(note.id)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(readingSettingsVisible ? WFColors.accent : WFColors.secondaryText)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                        .rowHoverBackground(selected: readingSettingsVisible, cornerRadius: 7)
                }
                .fixedSize()
                .hoverTip("更多笔记操作")
                .accessibilityLabel("更多笔记操作")
                .propertyPanelTrigger("floating.note.readingSettings")
                FloatingEditorCloseButton(action: onClose)
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, FloatingEditorMetrics.contentHorizontalPadding)
        .frame(height: FloatingEditorMetrics.topBarHeight)
        .background { WFGlassSurface(shape: Rectangle(), fallback: .clear) }
    }

    private func returnToMainWindow(_ id: UUID) {
        onClose()
        if environment.navigation.destination != .notes {
            environment.navigate(to: .notes)
        }
        environment.notesWorkspace.reveal(id)
        NativeMainWindowPresenter.activate()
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
