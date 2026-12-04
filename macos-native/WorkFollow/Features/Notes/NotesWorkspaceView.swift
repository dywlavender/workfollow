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

    private var trash: Bool { navigation.destination == .notesTrash }

    init(notes: NotesWorkspaceModel, navigation: AppNavigation) {
        self.notes = notes
        self.navigation = navigation
        _visits = ObservedObject(wrappedValue: notes.visitHistory)
    }

    var body: some View {
        let note = notes.visibleNote(trash: trash)
        let immersive = environment.notesImmersive && !trash && note != nil
        GeometryReader { geometry in
            let wide = geometry.size.width >= WFMetrics.splitMinimum
            let maximum = max(WFMetrics.notesTreeMinimum, min(WFMetrics.notesTreeMaximum,
                geometry.size.width - WFMetrics.inspectorMinimum - WFMetrics.divider))
            let width = min(maximum, notes.effectiveTreePaneWidth)
            HStack(spacing: 0) {
                if !immersive && (wide || !detailOnly || note == nil) {
                    NotesFolderTreeListView(notes: notes, query: $query, detailOnly: $detailOnly,
                                            trash: trash, selectedNoteID: note?.id, selectedNoteFolder: note?.folder,
                                            floatingNoteIDs: floatingNotes.openNoteIDs)
                        .frame(width: wide ? width : nil)
                        .frame(maxWidth: wide ? nil : .infinity)
                    if wide { listDivider(width: width, maximum: maximum) }
                }
                if immersive || wide || (detailOnly && note != nil) { inspector(note, compact: !wide && !immersive) }
            }
            .coordinateSpace(name: PlanningCoordinateSpace.name)
        }
        .workfollowPageSurface()
        .onChange(of: navigation.destination) { _, _ in detailOnly = false; query = "" }
        .onChange(of: notes.folderFilter) { _, _ in detailOnly = false; query = "" }
        .onChange(of: notes.directoryTag) { _, tag in if tag != nil { detailOnly = false } }
        .onChange(of: notes.revealRequest) { _, _ in query = ""; detailOnly = true }
        .onChange(of: notes.searchRevealRequest) { _, _ in revealSearch() }
        .onAppear { revealSearch() }
        .sheet(item: $environment.noteHistoryRequest) { request in
            NoteHistorySheet(noteID: request.id).environmentObject(environment)
        }
        .workfollowAlert(
            "永久删除笔记？",
            isPresented: Binding(get: { purgeID != nil }, set: { if !$0 { purgeID = nil } }),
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
        if let note {
            let host = environment.tipTapNoteEditor
            TipTapNoteDetail(commandState: host.commandState) { sourceModeActive in
                noteDetail(note, host: host, compact: compact, sourceModeActive: sourceModeActive)
            }
        } else {
            WorkspaceEmptyState(symbol: navigation.destination.symbol, title: trash ? "垃圾桶为空" : "选择一篇笔记")
        }
    }

    private func noteDetail(_ note: Note, host: TipTapNoteWebView, compact: Bool,
                            sourceModeActive: Bool) -> some View {
        let mirrored = floatingNotes.isOpen(note.id)
        return VStack(spacing: 0) {
            HStack(spacing: 14) {
                if compact {
                    Button { detailOnly = false } label: { Image(systemName: "chevron.left").foregroundStyle(WFColors.secondaryText) }
                        .hoverTip("返回笔记列表")
                }
                if trash {
                    Label("已删除", systemImage: "trash").foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 8) {
                        Button { environment.moveNoteVisit(by: -1) } label: {
                            Image(systemName: "chevron.left").foregroundStyle(WFColors.secondaryText)
                        }
                            .disabled(!visits.canGoBack).hoverTip("上一篇笔记").accessibilityLabel("上一篇笔记")
                        Button { environment.moveNoteVisit(by: 1) } label: {
                            Image(systemName: "chevron.right").foregroundStyle(WFColors.secondaryText)
                        }
                            .disabled(!visits.canGoForward).hoverTip("下一篇笔记").accessibilityLabel("下一篇笔记")
                    }
                    .fixedSize()
                    Text(notes.folderPath(named: note.folder).joined(separator: " › "))
                        .font(WFType.supporting).foregroundStyle(.secondary).lineLimit(1)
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
                    NoteStarButton(note: note)
                    let toggleReadingSettings = { readingSettingsVisible.toggle() }
                    Button(action: toggleReadingSettings) {
                        Text("Aa").foregroundStyle(WFColors.secondaryText)
                            .frame(minWidth: 24, minHeight: 26)
                            .contentShape(Rectangle())
                    }
                        .buttonStyle(.plain)
                        .firstMouseAction(toggleReadingSettings)
                        .hoverTip("阅读排版")
                        .accessibilityLabel("阅读排版")
                        .workflowActionAnchor("note.readingSettings")
                        .propertyPanelTrigger("note.readingSettings")
                    NoteOutlineMenu(mode: $outlineMode)
                    Button { notes.aiPaneVisible.toggle() } label: {
                        Image(systemName: "sparkles")
                            .foregroundStyle(notes.aiPaneVisible && !mirrored ? WFColors.accent : WFColors.secondaryText)
                    }
                    .hoverTip(notes.aiPaneVisible ? "关闭 AI 助手" : "打开 AI 助手")
                    .accessibilityIdentifier("note.ai")
                    .workflowActionAnchor("note.ai")
                    .disabled(mirrored)
                    BusinessMenu(title: "更多笔记操作") {
                        BusinessMenuOption(sourceModeActive ? "返回笔记编辑" : "Markdown 源码", symbol: "chevron.left.forwardslash.chevron.right") {
                            host.performEditorCommand("source")
                        }.disabled(mirrored)
                        BusinessMenuOption("打开独立浮窗", symbol: "rectangle.on.rectangle") { floatingNotes.open(noteID: note.id) }
                            .disabled(mirrored)
                        BusinessMenu("导出笔记", systemImage: "square.and.arrow.up") {
                            ForEach(TipTapNoteExportFormat.allCases, id: \.self) { format in
                                BusinessMenuOption(format.menuTitle) { environment.exportTipTapNote(note, as: format, from: host) }
                            }
                        }
                        Divider()
                        BusinessMenuOption("版本历史…", symbol: "clock.arrow.circlepath") { environment.showNoteHistory(note.id) }
                        BusinessMenuOption("保存快照") { environment.saveManualNoteSnapshot(note.id) }
                        Divider()
                        BusinessMenuOption("复制笔记正文") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(notePlainTextBody(note.document), forType: .string)
                        }
                        Divider()
                        BusinessMenuOption("移到垃圾桶", symbol: "trash", color: .red) {
                            environment.trashTipTapNote(note.id); detailOnly = false
                        }
                    } label: {
                        Image(systemName: "ellipsis").foregroundStyle(WFColors.secondaryText).frame(width: 24, height: 24)
                    }
                        .fixedSize()
                        .accessibilityLabel("更多笔记操作")
                }
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 16)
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
                    .id(note.id)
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
            readingSettings
        }
        .background { WorkfollowReadingSurface() }
    }

    private var readingSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text("页面排版").font(WFType.supporting.weight(.semibold))
                readingPicker("画布宽度", selection: $readingWidth) {
                    Text("标准").tag("standard")
                    Text("宽屏").tag("wide")
                    Text("撑满").tag("full")
                }
                readingPicker("正文字号", selection: $readingSize) {
                    Text("紧凑").tag("compact")
                    Text("标准").tag("standard")
                    Text("舒适").tag("comfortable")
                }
                readingPicker("字体", selection: $readingFont) {
                    Text("系统").tag("system")
                    Text("衬线").tag("serif")
                    Text("等宽").tag("mono")
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                Text("写作模式").font(WFType.supporting.weight(.semibold))
                readingToggle("格式工具栏", icon: "textformat", isOn: $formatToolbarVisible)
                readingToggle("沉浸写作", icon: "rectangle.center.inset.filled", isOn: $environment.notesImmersive)
                readingToggle("段落聚焦", icon: "scope", isOn: $focusMode)
                readingToggle("打字机居中", icon: "text.aligncenter", isOn: $typewriter)
            }
        }
        .padding(15)
    }

    private func readingPicker<Options: View>(_ title: String, selection: Binding<String>,
                                              @ViewBuilder options: () -> Options) -> some View {
        HStack(spacing: 10) {
            Text(title).font(WFType.supporting).foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
                .accessibilityHidden(true)
            Picker(title, selection: selection, content: options)
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)
        }
    }

    private func readingToggle(_ title: String, icon: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 16)
                .accessibilityHidden(true)
            Text(title).font(WFType.supporting).accessibilityHidden(true)
            Spacer()
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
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
