import AppKit
import SwiftUI

struct NotesWorkspaceView: View {
    @ObservedObject var notes: NotesWorkspaceModel
    @ObservedObject var navigation: AppNavigation
    @ObservedObject private var floatingNotes = FloatingNoteWindowController.shared
    @ObservedObject private var visits: NoteVisitHistory
    @EnvironmentObject private var environment: AppEnvironment
    @State private var query = ""
    @State private var detailOnly = false
    @State private var dragOrigin: CGFloat?
    @State private var purgeID: UUID?
    @State private var editorIssue: String?
    @AppStorage("notes.outline.mode") private var outlineMode = NoteOutlineMode.mini
    @AppStorage("notes.reading.width") private var readingWidth = "standard"
    @AppStorage("notes.reading.size") private var readingSize = "standard"
    @AppStorage("notes.reading.font") private var readingFont = "system"
    @AppStorage("notes.reading.focusMode") private var focusMode = false
    @AppStorage("notes.reading.typewriter") private var typewriter = false
    @AppStorage(TipTapFormattingToolbarPreference.note) private var formatToolbarVisible = true
    @State private var readingSettingsVisible = false
    @State private var linkedTasksVisible = false

    private var trash: Bool { navigation.destination == .notesTrash }

    init(notes: NotesWorkspaceModel, navigation: AppNavigation) {
        self.notes = notes
        self.navigation = navigation
        _visits = ObservedObject(wrappedValue: notes.visitHistory)
    }

    var body: some View {
        let note = notes.visibleNote(trash: trash)
        let activeHub = !trash && notes.canvasMode != .editor
        let hasDetail = note != nil || activeHub
        let immersive = environment.notesImmersive && !trash && !activeHub && note != nil
        GeometryReader { geometry in
            let wide = geometry.size.width >= WFMetrics.splitMinimum
            let maximum = max(WFMetrics.notesTreeMinimum, min(WFMetrics.notesTreeMaximum,
                geometry.size.width - WFMetrics.inspectorMinimum - WFMetrics.divider))
            let width = min(maximum, notes.effectiveTreePaneWidth)
            HStack(spacing: 0) {
                if !immersive && (wide || !detailOnly || !hasDetail) {
                    NotesFolderTreeListView(notes: notes, query: $query, detailOnly: $detailOnly,
                                            trash: trash,
                                            selectedNoteID: activeHub ? nil : note?.id,
                                            selectedNoteFolder: note?.folder,
                                            floatingNoteIDs: floatingNotes.openNoteIDs, workspaceWidth: geometry.size.width)
                        .frame(width: wide ? width : nil)
                        .frame(maxWidth: wide ? nil : .infinity)
                    if wide { listDivider(width: width, maximum: maximum) }
                }
                if immersive || wide || (detailOnly && hasDetail) {
                    inspector(note, compact: !wide && !immersive)
                        .noteSwipeNavigation(
                            enabled: !trash,
                            canNavigate: { notes.canStepVisit(by: $0.visitOffset) },
                            targetTitle: { notes.visitTargetTitle(by: $0.visitOffset) },
                            onNavigate: { direction in
                                environment.moveNoteVisit(by: direction.visitOffset)
                            }
                        )
                }
            }
            .coordinateSpace(name: PlanningCoordinateSpace.name)
            .sheet(item: $environment.noteHistoryRequest) { request in
                NoteHistorySheet(noteID: request.id, availableWidth: geometry.size.width).environmentObject(environment)
            }
        }
        .workfollowPageSurface()
        .onChange(of: navigation.destination) { _, _ in
            detailOnly = false
            query = ""
            if navigation.destination == .notesTrash {
                notes.clearReturnHub()
                notes.canvasMode = .editor
            }
        }
        .onChange(of: notes.folderFilter) { _, _ in detailOnly = false; query = "" }
        .onChange(of: notes.directoryTag) { _, tag in if tag != nil { detailOnly = false } }
        .onChange(of: notes.revealRequest) { _, _ in query = ""; detailOnly = true }
        .onChange(of: notes.searchRevealRequest) { _, _ in revealSearch() }
        .onKeyPress(.escape) {
            guard !trash, notes.canvasMode != .editor else { return .ignored }
            notes.canvasMode = .editor
            return .handled
        }
        .onChange(of: note?.id) { _, _ in
            linkedTasksVisible = false
            if notes.canvasMode == .editor {
                recordVisibleNoteVisit(note)
            }
        }
        .onChange(of: notes.canvasMode) { _, mode in
            guard !trash else { return }
            switch mode {
            case .editor:
                recordVisibleNoteVisit(note)
            case .activity, .checklists:
                notes.visitHistory.selectHub(mode)
            }
        }
        .onAppear {
            if !trash && notes.canvasMode != .editor {
                notes.visitHistory.selectHub(notes.canvasMode)
            } else {
                recordVisibleNoteVisit(note)
            }
            revealSearch()
        }
        .workfollowAlert(
            "永久删除笔记？",
            isPresented: Binding(get: { purgeID != nil }, set: { if !$0 { purgeID = nil } }),
            width: 316,
            actions: [.cancel(), .destructive("删除") {
                if let id = purgeID { notes.purge(id) }
                purgeID = nil
                detailOnly = false
            }])
    }

    private func revealSearch() {
        guard !trash, let pending = notes.searchRevealRequest, notes.note(pending.targetID) != nil,
              let request = notes.consumeSearchReveal(for: pending.targetID) else { return }
        query = ""
        if floatingNotes.revealSearchMatch(request, in: environment) { return }
        detailOnly = true
        environment.tipTapNoteEditor.queueReveal(request)
    }

    @ViewBuilder
    private func inspector(_ note: Note?, compact: Bool) -> some View {
        if !trash, notes.canvasMode == .activity {
            NoteActivityFeedView(
                notes: notes,
                compact: compact,
                onBack: { detailOnly = false },
                onOpenNote: { id in openNoteFromHub(.activity, id: id) },
                onRevealSnippet: { noteID, blockID, text in
                    revealNoteSnippetFromHub(.activity, noteID: noteID, blockID: blockID, text: text)
                }
            )
        } else if !trash, notes.canvasMode == .checklists {
            NoteChecklistHubView(
                notes: notes,
                compact: compact,
                onBack: { detailOnly = false },
                onOpenNote: { id in openNoteFromHub(.checklists, id: id) },
                onRevealItem: { noteID, blockID, text in
                    revealNoteSnippetFromHub(.checklists, noteID: noteID, blockID: blockID, text: text)
                }
            )
        } else if let note {
            let host = environment.tipTapNoteEditor
            TipTapNoteDetail(commandState: host.commandState) { sourceModeActive in
                noteDetail(note, host: host, compact: compact, sourceModeActive: sourceModeActive)
            }
        } else {
            WorkspaceEmptyState(symbol: navigation.destination.symbol, title: trash ? "垃圾桶为空" : "选择一篇笔记")
        }
    }

    private func openNoteFromHub(_ hub: NoteWorkspaceCanvasMode, id: UUID) {
        if floatingNotes.isOpen(id) {
            floatingNotes.bringToFront(noteID: id)
            return
        }
        notes.openFromHub(hub, noteID: id)
        detailOnly = true
    }

    private func revealNoteSnippetFromHub(_ hub: NoteWorkspaceCanvasMode, noteID: UUID, blockID: UUID?, text: String) {
        let query = String(text.prefix(40))
        if environment.revealFloatingNote(noteID, query: query, blockID: blockID) { return }
        notes.openFromHub(hub, noteID: noteID, query: query, blockID: blockID)
        detailOnly = true
    }

    private func noteDetail(_ note: Note, host: TipTapNoteWebView, compact: Bool,
                            sourceModeActive: Bool) -> some View {
        let mirrored = floatingNotes.isOpen(note.id)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                if compact {
                    Button { detailOnly = false } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(WFColors.secondaryText)
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                            .rowHoverBackground(selected: false, cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    .hoverTip("返回笔记列表")
                }
                if trash {
                    Label("已删除", systemImage: "trash").foregroundStyle(.secondary)
                } else {
                    if environment.notesImmersive {
                        Button {
                            withAnimation(.easeOut(duration: 0.16)) {
                                environment.notesImmersive = false
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.down.right.and.arrow.up.left")
                                    .font(.system(size: 11, weight: .medium))
                                Text("退出沉浸")
                                    .font(WFType.caption)
                            }
                            .foregroundStyle(WFColors.accent)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(WFColors.selection, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .hoverTip("退出沉浸写作（⌘⇧F）")
                        .accessibilityLabel("退出沉浸写作")
                    }
                    if let hub = notes.returnHub {
                        Button {
                            withAnimation(.easeOut(duration: 0.14)) {
                                _ = notes.returnToHub()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 10, weight: .semibold))
                                Text("返回\(hub.shortTitle)")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundStyle(WFColors.accent)
                            .padding(.horizontal, 9)
                            .frame(height: 24)
                            .background(WFColors.selection, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .hoverTip("返回\(hub.fullTitle)（⌘[）")
                        .accessibilityLabel("返回\(hub.fullTitle)")
                        .accessibilityIdentifier("note.returnToHub")
                    }
                    NoteHistoryNavButtons(notes: notes) { offset in
                        environment.moveNoteVisit(by: offset)
                    }
                    BusinessMenu(title: "移动到文件夹") {
                        BusinessMenuOption(NoteFolderTree.unfiledName,
                                           selected: note.folder == NoteFolderTree.unfiledName,
                                           symbol: "tray") {
                            notes.moveNoteToFolder(note.id, named: NoteFolderTree.unfiledName)
                        }
                        if !notes.folderNodes.isEmpty { Divider() }
                        ForEach(notes.folderNodes) { folder in
                            BusinessMenuOption(folder.name,
                                               selected: note.folder == folder.name,
                                               symbol: "folder",
                                               indent: folder.depth) {
                                notes.moveNoteToFolder(note.id, named: folder.name)
                                notes.expandAncestors(ofFolderNamed: folder.name)
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(notes.folderPath(named: note.folder).joined(separator: " › "))
                                .font(WFType.supporting)
                                .foregroundStyle(WFColors.secondaryText)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(WFColors.tertiaryText)
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                        .rowHoverBackground(selected: false, cornerRadius: 6)
                    }
                    .fixedSize()
                    .hoverTip("点击切换所属文件夹")
                    .accessibilityLabel("所属文件夹：\(notes.folderPath(named: note.folder).joined(separator: " › "))")
                }
                Spacer()
                if trash {
                    Button {
                        notes.restore(note.id)
                        detailOnly = false
                    } label: { Image(systemName: "arrow.uturn.backward") }.hoverTip("恢复笔记")
                    Button(role: .destructive) { purgeID = note.id } label: { Image(systemName: "trash.slash") }
                        .hoverTip("永久删除笔记")
                } else {
                    if sourceModeActive {
                        Button { host.performEditorCommand("source") } label: {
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
                        .hidesSystemFocusEffect()
                        .hoverTip("退出 Markdown 源码模式（⌘/）")
                        .accessibilityLabel("返回笔记编辑")
                    }
                    NoteLinkedTasksPill(noteID: note.id, tasks: environment.taskWorkspace, isPresented: $linkedTasksVisible)
                    HStack(spacing: 4) {
                        NoteStarButton(note: note)
                        Button {
                            if mirrored { floatingNotes.bringToFront(noteID: note.id) }
                            else { floatingNotes.open(noteID: note.id) }
                        } label: {
                            Image(systemName: "rectangle.on.rectangle")
                                .font(.system(size: 13.5, weight: .regular))
                                .foregroundStyle(mirrored ? WFColors.accent : WFColors.secondaryText)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                                .rowHoverBackground(selected: mirrored, cornerRadius: 7)
                        }
                        .buttonStyle(.plain)
                        .hidesSystemFocusEffect()
                        .hoverTip(mirrored ? "切到独立浮窗" : "打开独立浮窗")
                        .accessibilityLabel(mirrored ? "切到独立浮窗" : "打开独立浮窗")
                        Button { notes.aiPaneVisible.toggle() } label: {
                            Image(systemName: "sparkles")
                                .font(.system(size: 13.5, weight: .regular))
                                .foregroundStyle(notes.aiPaneVisible && !mirrored ? WFColors.accent : WFColors.secondaryText)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                                .rowHoverBackground(selected: notes.aiPaneVisible && !mirrored, cornerRadius: 7)
                        }
                        .buttonStyle(.plain)
                        .hidesSystemFocusEffect()
                        .hoverTip(notes.aiPaneVisible ? "关闭 AI 助手" : "打开 AI 助手")
                        .accessibilityIdentifier("note.ai")
                        .workflowActionAnchor("note.ai")
                        .disabled(mirrored)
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
                            BusinessMenuOption(sourceModeActive ? "返回笔记编辑" : "Markdown 源码", symbol: "chevron.left.forwardslash.chevron.right") {
                                host.performEditorCommand("source")
                            }.disabled(mirrored)
                            Divider()
                            BusinessMenuOption("复制笔记正文", symbol: "doc.on.doc") {
                                environment.copyTipTapNoteBody(note, from: host)
                            }
                            BusinessMenu("导出笔记", systemImage: "square.and.arrow.up") {
                                ForEach(TipTapNoteExportFormat.allCases, id: \.self) { format in
                                    BusinessMenuOption(format.menuTitle) { environment.exportTipTapNote(note, as: format, from: host) }
                                }
                            }
                            Divider()
                            BusinessMenuOption("版本历史…", symbol: "clock.arrow.circlepath") { environment.showNoteHistory(note.id) }
                            BusinessMenuOption("保存快照", symbol: "bookmark") { environment.saveManualNoteSnapshot(note.id) }
                            Divider()
                            BusinessMenuOption("移到垃圾桶", symbol: "trash", destructive: true) {
                                environment.trashTipTapNote(note.id); detailOnly = false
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
                        .workflowActionAnchor("note.readingSettings")
                        .propertyPanelTrigger("note.readingSettings")
                    }
                }
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 14)
            .frame(height: 43)
            Divider()
            if mirrored {
                HStack {
                    Label("正在独立浮窗中编辑", systemImage: "rectangle.on.rectangle")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("切到浮窗") { floatingNotes.bringToFront(noteID: note.id) }
                        .buttonStyle(.link)
                }
                .font(WFType.caption)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                Divider()
            }
            if let editorIssue {
                Label(editorIssue, systemImage: "exclamationmark.circle")
                    .font(WFType.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                Divider()
            }
            if formatToolbarVisible && !environment.notesImmersive && !trash && !mirrored && !sourceModeActive {
                TipTapCompactFormattingToolbarRow(formatting: host.formatting, documentID: note.id,
                    perform: { host.performFormatting($0, for: note.id) })
            }
            HStack(spacing: 0) {
                TipTapNoteEditor(webView: host, note: note, outline: outlineMode != .off && !trash,
                    readingStyle: NoteReadingStyle(width: readingWidth, size: readingSize, font: readingFont,
                                                   outlineMode: outlineMode, focusMode: focusMode, typewriter: typewriter,
                                                   toolbar: false, nativeToolbar: true),
                    readOnlyOverride: mirrored)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onAppear {
                        host.onIssue = { editorIssue = $0 }
                        host.onWritingSelection = { [weak host, weak environment] message in
                            guard let host, let environment else { return }
                            host.inlineWriting.begin(message) { conversation in
                                environment.conversationClient().generator(for: conversation)
                            }
                        }
                        host.onOpenWritingConversation = { [weak environment] in environment?.notesWorkspace.aiPaneVisible = true }
                    }
                    .onDisappear {
                        host.onIssue = nil
                        host.onWritingSelection = nil
                        host.onOpenWritingConversation = nil
                        host.dismissInlineWriting()
                    }
                if notes.aiPaneVisible && !trash && !mirrored {
                    Divider()
                    TipTapNoteAIPane(note: note, editor: host, sourceModeActive: sourceModeActive) {
                        notes.aiPaneVisible = false
                    }
                    .frame(width: compact ? 285 : NoteAIPaneMetrics.defaultWidth)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .anchoredPropertyPanel(isPresented: $readingSettingsVisible, trigger: "note.readingSettings",
                               width: PopupMetrics.noteReadingSettingsWidth, title: "阅读排版") {
            NoteReadingSettingsPanel(readingWidth: $readingWidth, readingSize: $readingSize,
                                     readingFont: $readingFont, formatToolbarVisible: $formatToolbarVisible,
                                     immersive: $environment.notesImmersive, focusMode: $focusMode,
                                     typewriter: $typewriter, showsWidthAndImmersive: true)
        }
        .anchoredPropertyPanel(isPresented: $linkedTasksVisible, trigger: "note.linkedTasks",
                               width: PopupMetrics.noteLinkedTasksWidth, title: "关联待办") {
            NoteLinkedTasksPanel(noteID: note.id, tasks: environment.taskWorkspace) { taskID in
                linkedTasksVisible = false
                environment.openTask(taskID)
            }
        }
        .background { WorkfollowReadingSurface() }
    }

    private func recordVisibleNoteVisit(_ note: Note?) {
        guard !trash, let note, note.deletedAt == nil else { return }
        notes.visitHistory.select(note.id)
    }



    private func listDivider(width: CGFloat, maximum: CGFloat) -> some View {
        Rectangle().fill(WFColors.border).frame(width: WFMetrics.divider)
            .overlay {
                Color.clear.frame(width: WFSpace.sm).contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                        if dragOrigin == nil { dragOrigin = width }
                        let origin = dragOrigin ?? width
                        notes.setTreePaneWidth(min(max(origin + value.translation.width, WFMetrics.notesTreeMinimum), maximum))
                    }.onEnded { _ in dragOrigin = nil })
            }
    }
}

private struct TipTapNoteDetail<Content: View>: View {
    @ObservedObject var commandState: TipTapNoteCommandState
    @ViewBuilder let content: (Bool) -> Content

    var body: some View { content(commandState.value.source) }
}

struct NoteReadingSettingsPanel: View {
    @Binding var readingWidth: String
    @Binding var readingSize: String
    @Binding var readingFont: String
    @Binding var formatToolbarVisible: Bool
    @Binding var immersive: Bool
    @Binding var focusMode: Bool
    @Binding var typewriter: Bool
    var showsWidthAndImmersive: Bool = true

    private struct ReadingSegmentChoice: Identifiable {
        let id: String
        let title: String
        var fontDesign: Font.Design = .default
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                Text("页面排版")
                    .font(WFType.captionStrong)
                    .foregroundStyle(WFColors.tertiaryText)
                    .padding(.horizontal, 4)
                if showsWidthAndImmersive {
                    readingSegmentRow("画布宽度", selection: $readingWidth, choices: [
                        .init(id: "standard", title: "标准"),
                        .init(id: "wide", title: "宽屏"),
                        .init(id: "full", title: "撑满"),
                    ])
                }
                readingSegmentRow("正文字号", selection: $readingSize, choices: [
                    .init(id: "compact", title: "紧凑"),
                    .init(id: "standard", title: "标准"),
                    .init(id: "comfortable", title: "舒适"),
                ])
                readingSegmentRow("字体", selection: $readingFont, choices: [
                    .init(id: "system", title: "系统", fontDesign: .default),
                    .init(id: "serif", title: "衬线", fontDesign: .serif),
                    .init(id: "mono", title: "等宽", fontDesign: .monospaced),
                ])
            }
            Divider()
            VStack(alignment: .leading, spacing: 2) {
                Text("写作模式")
                    .font(WFType.captionStrong)
                    .foregroundStyle(WFColors.tertiaryText)
                    .padding(.horizontal, 4)
                    .padding(.bottom, 4)
                readingToggle("格式工具栏", icon: "textformat", isOn: $formatToolbarVisible)
                if showsWidthAndImmersive {
                    readingToggle("沉浸写作", icon: "rectangle.center.inset.filled", isOn: $immersive)
                }
                readingToggle("段落聚焦", icon: "scope", isOn: $focusMode)
                readingToggle("打字机居中", icon: "text.aligncenter", isOn: $typewriter)
            }
        }
        .padding(14)
    }

    private func readingSegmentRow(_ title: String, selection: Binding<String>,
                                   choices: [ReadingSegmentChoice]) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(WFType.supporting)
                .foregroundStyle(WFColors.secondaryText)
                .frame(width: 56, alignment: .leading)
                .padding(.leading, 4)
                .accessibilityHidden(true)
            HStack(spacing: 2) {
                ForEach(choices) { choice in
                    let active = selection.wrappedValue == choice.id
                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            selection.wrappedValue = choice.id
                        }
                    } label: {
                        Text(choice.title)
                            .font(.system(size: 12, weight: active ? .medium : .regular, design: choice.fontDesign))
                            .foregroundStyle(active ? WFColors.accent : WFColors.secondaryText)
                            .frame(maxWidth: .infinity)
                            .frame(height: 24)
                            .background {
                                if active {
                                    RoundedRectangle(cornerRadius: 5.5)
                                        .fill(WFColors.segmentedThumbFill)
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 5.5)
                                                .strokeBorder(WFColors.border, lineWidth: 0.5)
                                        }
                                        .shadow(color: Color.black.opacity(0.06), radius: 1.5, y: 0.5)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hidesSystemFocusEffect()
                    .accessibilityLabel("\(title)：\(choice.title)")
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(2)
            .background(WFColors.quickAddIdleFill, in: RoundedRectangle(cornerRadius: 7.5))
        }
    }

    private func readingToggle(_ title: String, icon: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(isOn.wrappedValue ? WFColors.accent : WFColors.secondaryText)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(title)
                .font(WFType.supporting)
                .foregroundStyle(WFColors.text)
                .accessibilityHidden(true)
            Spacer()
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 6)
        .frame(height: 30)
        .rowHoverBackground(selected: false, cornerRadius: 6)
    }
}

struct NoteLinkedTasksPill: View {
    let noteID: UUID
    @ObservedObject var tasks: TaskWorkspaceModel
    @Binding var isPresented: Bool

    private var linked: [Task] {
        tasks.tasks(fromNote: noteID)
            .filter { $0.deletedAt == nil && !$0.isNoteTask && !$0.isConverted }
    }

    var body: some View {
        let items = linked
        if !items.isEmpty {
            let doneCount = items.filter(\.isClosed).count
            let allDone = doneCount == items.count
            Button { isPresented.toggle() } label: {
                HStack(spacing: 4) {
                    Image(systemName: allDone ? "checkmark.circle.fill" : "checklist")
                        .font(.system(size: 11, weight: .medium))
                    Text("\(doneCount)/\(items.count)")
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                }
                .foregroundStyle(isPresented || allDone ? WFColors.accent : WFColors.secondaryText)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(isPresented ? WFColors.selection : WFColors.quickAddIdleFill, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .propertyPanelTrigger("note.linkedTasks")
            .hoverTip("关联待办（已完成 \(doneCount)/\(items.count)）")
            .accessibilityLabel("关联待办，已完成 \(doneCount) / \(items.count)")
        }
    }
}

struct NoteLinkedTasksPanel: View {
    let noteID: UUID
    @ObservedObject var tasks: TaskWorkspaceModel
    let onOpenTask: (UUID) -> Void

    private var linked: [Task] {
        tasks.tasks(fromNote: noteID)
            .filter { $0.deletedAt == nil && !$0.isNoteTask && !$0.isConverted }
    }

    var body: some View {
        let items = linked
        let doneCount = items.filter(\.isClosed).count
        let now = tasks.clock()
        let calendar = tasks.calendar
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("关联待办")
                    .font(WFType.captionStrong)
                    .foregroundStyle(WFColors.text)
                Spacer()
                Text("已完成 \(doneCount)/\(items.count)")
                    .font(WFType.caption)
                    .foregroundStyle(WFColors.tertiaryText)
                    .monospacedDigit()
            }
            .padding(.horizontal, 4)
            Divider()
            if items.isEmpty {
                Text("暂无关联待办")
                    .font(WFType.supporting)
                    .foregroundStyle(WFColors.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(items) { task in
                            HStack(spacing: 8) {
                                Button {
                                    _ = tasks.changeStatus(task)
                                } label: {
                                    Image(systemName: task.isClosed ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 14))
                                        .foregroundStyle(task.isClosed ? WFColors.accent : WFColors.tertiaryText)
                                        .frame(width: 20, height: 20)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .hidesSystemFocusEffect()
                                .hoverTip(task.isClosed ? "标为未完成" : "完成待办")

                                Button {
                                    onOpenTask(task.id)
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(task.title.isEmpty ? "无标题待办" : task.title)
                                            .font(WFType.supporting)
                                            .foregroundStyle(task.isClosed ? WFColors.tertiaryText : WFColors.text)
                                            .strikethrough(task.isClosed)
                                            .lineLimit(1)
                                        Spacer(minLength: 4)
                                        if let due = task.schedule.dueAt {
                                            let overdue = !task.isClosed
                                                && calendar.startOfDay(for: due) < calendar.startOfDay(for: now)
                                            Text(TaskDateLabel.text(due, hasTime: task.schedule.hasTime, now: now, calendar: calendar))
                                                .font(.system(size: 11))
                                                .foregroundStyle(overdue ? WFColors.danger : WFColors.tertiaryText)
                                                .lineLimit(1)
                                        }
                                        Image(systemName: "arrow.up.right")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(WFColors.tertiaryText)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .hidesSystemFocusEffect()
                            }
                            .padding(.horizontal, 6)
                            .rowHoverBackground(selected: false, cornerRadius: 6)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(12)
    }
}
