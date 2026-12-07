import AppKit
import SwiftUI

struct FloatingNoteView: View {
    @ObservedObject var session: FloatingNoteSession
    @ObservedObject var notes: NotesWorkspaceModel
    let editor: TipTapNoteWebView
    @ObservedObject var commandState: TipTapNoteCommandState
    let onSwitchNote: (UUID) -> Void
    let onCreateNote: (String?) -> Void
    let onClose: () -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @ObservedObject private var floatingNotes = FloatingNoteWindowController.shared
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

    // 左侧悬浮切换目录状态
    @State private var drawerOpen = false
    @State private var drawerPinned = false
    @State private var drawerSearchFocused = false
    @State private var edgeHovering = false
    @State private var drawerHovering = false
    @State private var drawerHoverTask: _Concurrency.Task<Void, Never>?

    private var noteID: UUID { session.noteID }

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
                    ZStack(alignment: .leading) {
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

                        // 左侧边缘 10pt 悬停热区：不拦截鼠标点击，非激活浮窗也可悬停呼出
                        if !drawerOpen {
                            FloatingHoverTrackingView(passesClicksThrough: true) { inside in
                                handleEdgeHover(inside)
                            }
                            .frame(width: 10)
                            .frame(maxHeight: .infinity)
                        }

                        if drawerOpen {
                            Color.black.opacity(drawerPinned ? 0.05 : 0.001)
                                .contentShape(Rectangle())
                                .onTapGesture { closeDrawer() }

                            let drawerWidth = min(244, max(206, geometry.size.width - 68))
                            FloatingNoteSwitcherDrawer(
                                notes: notes,
                                currentNoteID: note.id,
                                currentFolder: note.folder,
                                openFloatingNoteIDs: floatingNotes.openNoteIDs,
                                isSearchFocused: $drawerSearchFocused,
                                onSelectNote: { targetID in
                                    closeDrawer()
                                    if targetID != note.id {
                                        onSwitchNote(targetID)
                                    }
                                },
                                onCreateNote: { folder in
                                    closeDrawer()
                                    onCreateNote(folder)
                                },
                                onClose: { closeDrawer() }
                            )
                            .frame(width: drawerWidth)
                            .frame(maxHeight: .infinity)
                            .background {
                                WFGlassSurface(shape: Rectangle(), fallback: WFColors.panelFill)
                            }
                            .overlay(alignment: .trailing) {
                                Rectangle()
                                    .fill(WFColors.border.opacity(0.75))
                                    .frame(width: 0.5)
                            }
                            .overlay {
                                FloatingHoverTrackingView(passesClicksThrough: true) { inside in
                                    handleDrawerHover(inside)
                                }
                            }
                            .shadow(color: .black.opacity(0.16), radius: 16, x: 5, y: 0)
                            .transition(.move(edge: .leading).combined(with: .opacity))
                        }
                    }
                    .animation(.easeOut(duration: 0.18), value: drawerOpen)
                    .sheet(item: $commandState.historyRequest) { request in
                        NoteHistorySheet(noteID: request.id, availableWidth: geometry.size.width).environmentObject(environment)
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
                                   width: PopupMetrics.floatingNoteReadingSettingsWidth, title: "阅读排版") {
                NoteReadingSettingsPanel(readingWidth: .constant("standard"), readingSize: $readingSize,
                                         readingFont: $readingFont, formatToolbarVisible: $formatToolbarVisible,
                                         immersive: .constant(false), focusMode: $focusMode,
                                         typewriter: $typewriter, showsWidthAndImmersive: false)
            }
            .environment(\.workfollowBackgroundTheme, environment.backgroundTheme)
            .environment(\.workfollowBackgroundIntensity, environment.backgroundIntensity)
            .environment(\.workfollowMaterial, environment.appearanceMaterial)
            .onChange(of: session.noteID) { _, _ in
                editorIssue = nil
                linkedTasksVisible = false
            }
            .onChange(of: drawerSearchFocused) { _, focused in
                if !focused && drawerOpen && !drawerPinned && !drawerHovering && !edgeHovering {
                    scheduleDrawerClose()
                }
            }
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
                drawerHoverTask?.cancel()
                drawerHoverTask = nil
                editor.onIssue = nil
                editor.onWritingSelection = nil
                editor.onOpenWritingConversation = nil
                editor.dismissInlineWriting()
                aiExpansion.collapse()
            }
        }
    }

    // MARK: - 悬浮目录悬停与开关控制

    private func handleEdgeHover(_ inside: Bool) {
        edgeHovering = inside
        if inside {
            guard !drawerOpen else {
                drawerHoverTask?.cancel()
                return
            }
            drawerHoverTask?.cancel()
            drawerHoverTask = _Concurrency.Task { @MainActor in
                try? await _Concurrency.Task.sleep(for: .milliseconds(160))
                guard !_Concurrency.Task.isCancelled, edgeHovering, !drawerOpen else { return }
                drawerPinned = false
                withAnimation(.easeOut(duration: 0.18)) { drawerOpen = true }
            }
        } else {
            if !drawerOpen {
                drawerHoverTask?.cancel()
            } else if !drawerPinned && !drawerHovering && !drawerSearchFocused {
                scheduleDrawerClose()
            }
        }
    }

    private func handleDrawerHover(_ inside: Bool) {
        drawerHovering = inside
        if inside {
            drawerHoverTask?.cancel()
        } else if drawerOpen && !drawerPinned && !edgeHovering && !drawerSearchFocused {
            scheduleDrawerClose()
        }
    }

    private func scheduleDrawerClose() {
        drawerHoverTask?.cancel()
        drawerHoverTask = _Concurrency.Task { @MainActor in
            try? await _Concurrency.Task.sleep(for: .milliseconds(280))
            guard !_Concurrency.Task.isCancelled, !drawerPinned, !drawerHovering, !edgeHovering, !drawerSearchFocused else { return }
            withAnimation(.easeOut(duration: 0.18)) { drawerOpen = false }
        }
    }

    private func toggleDrawerButton() {
        drawerHoverTask?.cancel()
        if drawerOpen {
            closeDrawer()
        } else {
            drawerPinned = true
            withAnimation(.easeOut(duration: 0.18)) { drawerOpen = true }
        }
    }

    private func closeDrawer() {
        drawerHoverTask?.cancel()
        drawerPinned = false
        drawerHovering = false
        drawerSearchFocused = false
        withAnimation(.easeOut(duration: 0.16)) { drawerOpen = false }
    }

    // MARK: - 顶栏

    private func topBar(_ note: Note) -> some View {
        HStack(spacing: 8) {
            Button(action: toggleDrawerButton) {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(drawerOpen ? WFColors.accent : WFColors.secondaryText)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
                    .rowHoverBackground(selected: drawerOpen, cornerRadius: 6)
            }
            .buttonStyle(.plain)
            .onHover { handleEdgeHover($0) }
            .hoverTip(drawerOpen ? "收起笔记目录" : "切换笔记（悬停左边缘亦可呼出）")
            .accessibilityLabel(drawerOpen ? "收起笔记目录" : "切换笔记")
            .accessibilityIdentifier("floating.note.switcher")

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
                    BusinessMenuOption("移到垃圾桶", symbol: "trash", destructive: true) {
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

// MARK: - 非激活态也响应的悬停追踪视图

private struct FloatingHoverTrackingView: NSViewRepresentable {
    var passesClicksThrough: Bool = true
    let onHoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingNSView {
        let view = TrackingNSView()
        view.passesClicksThrough = passesClicksThrough
        view.onHoverChanged = onHoverChanged
        return view
    }

    func updateNSView(_ nsView: TrackingNSView, context: Context) {
        nsView.passesClicksThrough = passesClicksThrough
        nsView.onHoverChanged = onHoverChanged
    }

    final class TrackingNSView: NSView {
        var passesClicksThrough = true
        var onHoverChanged: ((Bool) -> Void)?
        private var trackingArea: NSTrackingArea?

        override func hitTest(_ point: NSPoint) -> NSView? {
            passesClicksThrough ? nil : super.hitTest(point)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            onHoverChanged?(true)
        }

        override func mouseExited(with event: NSEvent) {
            onHoverChanged?(false)
        }
    }
}

// MARK: - 浮窗左侧笔记切换抽屉

private struct FloatingNoteSwitcherDrawer: View {
    @ObservedObject var notes: NotesWorkspaceModel
    let currentNoteID: UUID
    let currentFolder: String
    let openFloatingNoteIDs: Set<UUID>
    @Binding var isSearchFocused: Bool
    let onSelectNote: (UUID) -> Void
    let onCreateNote: (String?) -> Void
    let onClose: () -> Void

    @State private var query = ""
    @State private var filter: NoteDirectoryFilter = .all
    @State private var expandedFolders: Set<String> = [NoteFolderTree.unfiledNodeID]
    @FocusState private var searchFieldFocused: Bool

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var orderedAllNotes: [NotesWorkspaceModel.DirectoryNote] {
        notes.orderedDirectoryRows(NoteDirectoryOptions(filter: .all, tag: nil, order: .recentlyEdited, starsFirst: true, density: .tree))
    }

    private var filteredNotes: [NotesWorkspaceModel.DirectoryNote] {
        let base = notes.orderedDirectoryRows(NoteDirectoryOptions(filter: filter, tag: nil, order: .recentlyEdited, starsFirst: true, density: .tree))
        guard !trimmedQuery.isEmpty else { return base }
        return base.filter { row in
            row.title.localizedCaseInsensitiveContains(trimmedQuery)
                || row.folder.localizedCaseInsensitiveContains(trimmedQuery)
                || notes.directoryPreview(for: row.id).localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            filterTabs
            Divider().opacity(0.6)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if !trimmedQuery.isEmpty || filter != .all {
                        flatList(filteredNotes)
                    } else {
                        folderTreeList
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 12)
            }
            .compactScrollbars()
        }
        .padding(.top, 8)
        .onAppear { expandCurrentFolderPath() }
        .onChange(of: currentNoteID) { _, _ in expandCurrentFolderPath() }
        .onChange(of: searchFieldFocused) { _, focused in isSearchFocused = focused }
    }

    private var header: some View {
        HStack(spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(searchFieldFocused ? WFColors.accent : WFColors.tertiaryText)
                TextField("搜索笔记…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($searchFieldFocused)
                    .onKeyPress(.escape) {
                        if !query.isEmpty {
                            query = ""
                        } else {
                            onClose()
                        }
                        return .handled
                    }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(WFColors.tertiaryText)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 26)
            .background(WFColors.quickAddIdleFill, in: RoundedRectangle(cornerRadius: 7))

            Button {
                onCreateNote(currentFolder)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WFColors.secondaryText)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
                    .rowHoverBackground(selected: false, cornerRadius: 6)
            }
            .buttonStyle(.plain)
            .hoverTip("在当前文件夹新建笔记")
            .accessibilityLabel("新建笔记")
        }
        .padding(.horizontal, 8)
    }

    private var filterTabs: some View {
        HStack(spacing: 12) {
            ForEach(NoteDirectoryFilter.allCases, id: \.self) { item in
                let active = filter == item
                Button {
                    withAnimation(.easeOut(duration: 0.14)) { filter = item }
                } label: {
                    VStack(spacing: 2) {
                        Text(item.rawValue)
                            .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? WFColors.text : WFColors.secondaryText)
                        Capsule()
                            .fill(active ? WFColors.accent : .clear)
                            .frame(width: 16, height: 2)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
    }

    @ViewBuilder
    private func flatList(_ rows: [NotesWorkspaceModel.DirectoryNote]) -> some View {
        if rows.isEmpty {
            Text(trimmedQuery.isEmpty ? "暂无笔记" : "没有匹配的笔记")
                .font(WFType.supporting)
                .foregroundStyle(WFColors.tertiaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 14)
        } else {
            ForEach(rows, id: \.id) { row in
                noteRow(row, indent: 0, showFolder: true)
            }
        }
    }

    @ViewBuilder
    private var folderTreeList: some View {
        let byFolder = Dictionary(grouping: orderedAllNotes, by: \.folder)
        let unfiledNotes = byFolder[NoteFolderTree.unfiledName] ?? []
        let nodes = notes.folderNodes

        if !unfiledNotes.isEmpty || nodes.isEmpty {
            let expanded = expandedFolders.contains(NoteFolderTree.unfiledNodeID)
            folderRow(
                id: NoteFolderTree.unfiledNodeID,
                title: NoteFolderTree.unfiledName,
                depth: 0,
                icon: nil,
                symbol: "tray",
                colorHex: nil,
                count: unfiledNotes.count,
                expanded: expanded
            )
            if expanded {
                ForEach(unfiledNotes, id: \.id) { row in
                    noteRow(row, indent: 1, showFolder: false)
                }
            }
        }

        let visibleFolders = visibleFolderNodes(nodes)
        let subtreeCounts = recursiveCounts(nodes: nodes, directByFolder: byFolder)
        ForEach(visibleFolders) { folder in
            let expanded = expandedFolders.contains(folder.id)
            let directNotes = byFolder[folder.name] ?? []
            folderRow(
                id: folder.id,
                title: folder.name,
                depth: folder.depth,
                icon: NoteDirectoryIcon.resolve(folder.icon),
                symbol: "folder",
                colorHex: folder.nameColorHex,
                count: subtreeCounts[folder.id, default: directNotes.count],
                expanded: expanded
            )
            if expanded {
                ForEach(directNotes, id: \.id) { row in
                    noteRow(row, indent: folder.depth + 1, showFolder: false)
                }
            }
        }
    }

    private func folderRow(id: String, title: String, depth: Int, icon: NoteDirectoryIcon?,
                           symbol: String, colorHex: String?, count: Int, expanded: Bool) -> some View {
        let nameColor = colorHex.flatMap { NSColor(documentHex: $0) }.map { Color(nsColor: $0) }
        return Button {
            withAnimation(.easeOut(duration: 0.14)) {
                if expanded { expandedFolders.remove(id) }
                else { expandedFolders.insert(id) }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(WFColors.tertiaryText)
                    .frame(width: 11)
                NoteDirectoryGlyph(icon: icon, symbol: symbol, size: 14)
                    .foregroundStyle(nameColor ?? WFColors.secondaryText)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(nameColor ?? WFColors.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(WFColors.tertiaryText)
                }
            }
            .padding(.leading, 6 + CGFloat(min(depth, 4)) * 12)
            .padding(.trailing, 8)
            .frame(height: 26)
            .contentShape(Rectangle())
            .rowHoverBackground(selected: false, cornerRadius: 6)
        }
        .buttonStyle(.plain)
    }

    private func noteRow(_ row: NotesWorkspaceModel.DirectoryNote, indent: Int, showFolder: Bool) -> some View {
        let isCurrent = row.id == currentNoteID
        let inOtherFloating = !isCurrent && openFloatingNoteIDs.contains(row.id)
        let customIcon = NoteDirectoryIcon.resolve(row.icon)
        return Button {
            onSelectNote(row.id)
        } label: {
            HStack(spacing: 5) {
                if let customIcon {
                    NoteDirectoryGlyph(icon: customIcon, symbol: customIcon.rawValue, size: 13.5)
                        .foregroundStyle(isCurrent ? WFColors.accent : WFColors.secondaryText)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.title.isEmpty ? "未命名笔记" : row.title)
                        .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                        .foregroundStyle(isCurrent ? WFColors.accent : WFColors.text)
                        .lineLimit(1)
                    if showFolder {
                        Text(row.folder)
                            .font(.system(size: 10.5))
                            .foregroundStyle(WFColors.tertiaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if row.favorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                }
                if inOtherFloating {
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.system(size: 9.5))
                        .foregroundStyle(WFColors.tertiaryText)
                        .help("已在另一个浮窗打开，点击切换至该浮窗")
                }
            }
            .padding(.leading, showFolder ? 8 : (18 + CGFloat(min(indent, 5)) * 12))
            .padding(.trailing, 8)
            .frame(height: showFolder ? 34 : 26)
            .contentShape(Rectangle())
            .rowHoverBackground(selected: isCurrent, cornerRadius: 6)
        }
        .buttonStyle(.plain)
    }

    private func visibleFolderNodes(_ nodes: [NoteFolderNode]) -> [NoteFolderNode] {
        var hidden = Set<String>()
        var visible: [NoteFolderNode] = []
        for node in nodes {
            if let parent = node.parentID, hidden.contains(parent) {
                hidden.insert(node.id)
                continue
            }
            visible.append(node)
            if !expandedFolders.contains(node.id) {
                hidden.insert(node.id)
            }
        }
        return visible
    }

    private func recursiveCounts(nodes: [NoteFolderNode],
                                 directByFolder: [String: [NotesWorkspaceModel.DirectoryNote]]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for node in nodes {
            counts[node.id] = directByFolder[node.name]?.count ?? 0
        }
        for node in nodes.reversed() {
            if let parent = node.parentID {
                counts[parent, default: 0] += counts[node.id, default: 0]
            }
        }
        return counts
    }

    private func expandCurrentFolderPath() {
        if currentFolder == NoteFolderTree.unfiledName {
            expandedFolders.insert(NoteFolderTree.unfiledNodeID)
            return
        }
        let byID = Dictionary(notes.folderNodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard let current = notes.folderNodes.first(where: { $0.name == currentFolder }) else { return }
        var cursor: NoteFolderNode? = current
        var seen = Set<String>()
        while let node = cursor, seen.insert(node.id).inserted {
            expandedFolders.insert(node.id)
            cursor = node.parentID.flatMap { byID[$0] }
        }
    }
}
