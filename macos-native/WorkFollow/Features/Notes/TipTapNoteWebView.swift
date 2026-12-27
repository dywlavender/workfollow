import AppKit
import Combine
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WebKit

@MainActor
final class TipTapNoteCommandState: ObservableObject {
    struct Value: Equatable {
        var canUndo = false
        var canRedo = false
        var source = false
    }
    @Published private(set) var value = Value()
    @Published var historyRequest: NoteHistoryRequest?
    func update(_ change: (inout Value) -> Void) {
        var next = value
        change(&next)
        if next != value { value = next }
    }
}

@MainActor
final class TipTapNoteCommandRouter: ObservableObject {
    private let resolve: () -> TipTapNoteWebView?
    private var active: ObjectIdentifier?
    private var history: AnyCancellable?
    private var subscriptions: Set<AnyCancellable> = []
    private var focused = false
    private var editable = false
    private(set) var value = TipTapNoteCommandState.Value()

    init(navigation: AppNavigation, resolve: @escaping () -> TipTapNoteWebView?) {
        self.resolve = resolve
        let center = NotificationCenter.default
        center.publisher(for: NSWindow.didBecomeKeyNotification)
            .merge(with: center.publisher(for: NSWindow.didResignKeyNotification))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &subscriptions)
        navigation.$destination.receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &subscriptions)
        refresh()
    }

    func refresh() {
        let editor = resolve()
        let nextFocused = editor?.hasEditorFocus == true
        let nextEditable = editor?.permitsEditing == true
        let identity = editor.map(ObjectIdentifier.init)
        let changedEditor = identity != active
        guard changedEditor || nextFocused != focused || nextEditable != editable else { return }
        objectWillChange.send()
        focused = nextFocused
        editable = nextEditable
        if changedEditor {
            active = identity
            value = editor?.commandState.value ?? .init()
            history = editor?.commandState.$value.sink { [weak self] next in
                guard let self, value != next else { return }
                objectWillChange.send()
                value = next
            }
        }
    }

    @discardableResult
    func perform(_ command: String, requiresEditorFocus: Bool = false) -> Bool {
        guard let editor = resolve(), !requiresEditorFocus || editor.hasEditorFocus else { return false }
        if command == "find" || command == "findReplace" { editor.focusEditor() }
        editor.performEditorCommand(command)
        return true
    }
}

struct NoteReadingStyle: Equatable {
    var width = "standard"
    var size = "standard"
    var font = "system"
    var outlineMode = NoteOutlineMode.fixed
    var focusMode = false
    var typewriter = false
    var toolbar = true
    var nativeToolbar = false
}

enum NoteOutlineMode: String, CaseIterable {
    case off, mini, fixed

    var label: String {
        switch self {
        case .off: "关闭大纲"
        case .mini: "极简悬浮"
        case .fixed: "固定展开"
        }
    }

    var symbol: String {
        switch self {
        case .off: "eye.slash"
        case .mini: "line.3.horizontal"
        case .fixed: "sidebar.right"
        }
    }
}

enum TipTapNoteSurface: String {
    case main, floating
}

struct TipTapNoteEditor: NSViewRepresentable {
    let webView: TipTapNoteWebView
    let note: Note
    let outline: Bool
    var readingStyle = NoteReadingStyle()
    var readOnlyOverride = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.workfollowBackgroundTheme) private var backgroundTheme

    func makeNSView(context: Context) -> TipTapNoteWebView { webView }

    func updateNSView(_ view: TipTapNoteWebView, context: Context) {
        view.display(note, dark: colorScheme == .dark, outline: outline,
                     themed: backgroundTheme.isThemed, readingStyle: readingStyle,
                     readOnlyOverride: readOnlyOverride)
    }
}

@MainActor
final class TipTapNoteWebView: WKWebView, WKNavigationDelegate {
    private struct Session {
        let id: UUID
        let token = UUID().uuidString
        let readOnly: Bool
        var body: NativeDocument
        var title: String
        var revision = 0
    }

    private struct Snapshot: Decodable {
        let token: String
        let revision: Int
        let document: TipTapNoteNode
    }

    private final class Bridge: NSObject, WKScriptMessageHandler {
        weak var editor: TipTapNoteWebView?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            editor?.receive(message)
        }
    }

    private static let channel = "tipTapNotes"
    private let entry = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "TipTapNotesRuntime")
    private weak var notes: NotesWorkspaceModel?
    private let files: TipTapNoteAssets
    private let links: TipTapNoteLinks?
    private lazy var filePreview = TipTapNoteFilePreview()
    private var desired: Note?
    private var session: Session?
    private var ready = false
    private(set) var isTornDown = false
    private var paletteSubscription: AnyCancellable?
    private var dark = false
    private var outline = false
    private var presentation: Presentation?
    private var transition: _Concurrency.Task<Void, Never>?
    private var pendingCapture: _Concurrency.Task<Void, Error>?
    private var relinquishedNotes: Set<UUID> = []
    private var yieldingEditing = false
    private var switchingNote = false
    private var readOnlyOverride = false
    private var backlinkLoad: _Concurrency.Task<Void, Never>?
    private var search: SearchRevealRequest?
    private var writesSuspended = false
    private var focusedBodyToken: String?
    private struct HorizontalScrollRegion {
        let rect: CGRect
        let canScrollLeft: Bool
        let canScrollRight: Bool
    }
    private var horizontalScrollRegions: [HorizontalScrollRegion] = []
    var onIssue: ((String?) -> Void)?
    var openLink: ((URL) -> Bool)?
    var openLinkFloating: ((URL) -> Bool)?
    var onWritingSelection: (([String: Any]) -> Void)?
    var onOpenWritingConversation: (() -> Void)?
    lazy var inlineWriting = TipTapInlineAI(editor: self)
    var makeTagPicker: ((UUID, @escaping () -> Void) -> AnyView?)?
    var makeSelectionTaskPopover: ((String, @escaping (TaskQuickComposer.Draft) -> Void, @escaping () -> Void) -> AnyView)?
    var onFilterTag: ((String, UUID) -> Void)?
    var onCreateTasks: ((String, UUID, UUID?, TaskQuickComposer.Draft?) -> [String: String]?)?
    var checklistReminderNotice: (() -> String?)?
    let noteFeedback = FeedbackCenter()
    private let tagPicker = AnchoredPropertyPanel<AnyView>.Coordinator()
    private let tagPickerAnchor = AnchoredPropertyPanel<AnyView>.AnchorView(frame: .zero)
    private let selectionTaskPopover = AnchoredPropertyPanel<AnyView>.Coordinator()
    private let selectionTaskAnchor = AnchoredPropertyPanel<AnyView>.AnchorView(frame: .zero)
    private var checklistReminderPanel: ChecklistItemReminderPanel?
    var onCommandContextChanged: (() -> Void)?
    var onLeaveNote: ((UUID) -> Void)?
    let commandState: TipTapNoteCommandState
    let formatting = TipTapFormattingState()
    private let surface: TipTapNoteSurface

    private struct Presentation: Equatable {
        var surface: TipTapNoteSurface
        var themed: Bool
        var accent: String
        var style: NoteReadingStyle
        var icon: String
        var cover: String
        var coverSource: String
        var coverPosition: Double
        var tags: [[String: String]]
        var updatedAt: Date
        var payload: [String: Any] {
            ["surface": surface.rawValue, "themed": themed, "accent": accent, "width": style.width, "size": style.size, "font": style.font,
             "outlineMode": style.outlineMode.rawValue, "focusMode": style.focusMode, "typewriter": style.typewriter,
             "toolbar": style.toolbar, "nativeToolbar": style.nativeToolbar,
             "icon": icon, "cover": cover, "coverSource": coverSource, "coverPosition": coverPosition,
             "tags": tags, "updatedAt": updatedAt.timeIntervalSince1970 * 1000]
        }
    }

    var presentedNoteID: UUID? { (isHidden || switchingNote) ? nil : session?.id }
    var activeToken: String? { (isHidden || switchingNote) ? nil : session?.token }
    var permitsEditing: Bool {
        guard let id = presentedNoteID else { return false }
        return session?.readOnly == false && !writesSuspended && !yieldingEditing
            && !relinquishedNotes.contains(id) && !(desired?.id == id && readOnlyOverride)
    }
    var hasEditorFocus: Bool {
        guard !isHidden, window?.isKeyWindow == true, let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }

    func performEditorCommand(_ command: String) {
        guard let token = activeToken else { return }
        callLater("command", ["name": command, "token": token])
    }
    func focusEditor() {
        guard presentedNoteID != nil else { return }
        window?.makeFirstResponder(self)
        performEditorCommand("focus")
    }
    func performFormatting(_ action: TipTapFormattingAction, for id: UUID) {
        guard presentedNoteID == id, presentation?.style.nativeToolbar == true,
              let token = activeToken, let window else { return }
        if action.focusesBody {
            guard permitsEditing, !commandState.value.source else { return }
            if !hasEditorFocus { window.makeFirstResponder(self) }
        }
        callLater("toolbarAction", action.packet(token: token))
    }
    func canScrollHorizontally(atWindowPoint windowPoint: NSPoint, fingerDeltaX: CGFloat) -> Bool {
        guard !isTornDown, !horizontalScrollRegions.isEmpty else { return false }
        let local = convert(windowPoint, from: nil)
        guard bounds.contains(local) else { return false }
        let viewportPoint = CGPoint(x: local.x, y: isFlipped ? local.y : bounds.height - local.y)
        for region in horizontalScrollRegions where region.rect.contains(viewportPoint) {
            if fingerDeltaX > 0 && region.canScrollLeft { return true }
            if fingerDeltaX < 0 && region.canScrollRight { return true }
        }
        return false
    }

    func pasteMatchingStyle() {
        guard permitsEditing, let token = activeToken, let text = NSPasteboard.general.string(forType: .string) else { return }
        callLater("command", ["name": "pasteMatchingStyle", "text": text, "token": token])
    }

    init(notes: NotesWorkspaceModel, directory: URL, commandState: TipTapNoteCommandState,
         links: TipTapNoteLinks? = nil, surface: TipTapNoteSurface = .main) {
        self.notes = notes
        self.commandState = commandState
        self.links = links
        self.surface = surface
        files = TipTapNoteAssets(directory: directory.appendingPathComponent("Attachments", isDirectory: true))
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(TipTapNoteImageSchemeHandler(files: files), forURLScheme: TipTapNoteAssets.scheme)
        configuration.userContentController.addUserScript(TipTapSymbolAssets.userScript)
        let bridge = Bridge()
        configuration.userContentController.add(bridge, name: Self.channel)
        super.init(frame: .zero, configuration: configuration)
        bridge.editor = self
        navigationDelegate = self
        setValue(false, forKey: "drawsBackground")
        underPageBackgroundColor = .clear
        setAccessibilityIdentifier(surface == .floating ? "floating.note.tiptap.editor" : "notes.tiptap.editor")
        isHidden = true
        if let entry { loadFileURL(entry, allowingReadAccessTo: entry.deletingLastPathComponent()) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        commandContextChanged()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { commandContextChanged() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { commandContextChanged() }
        return accepted
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if hasEditorFocus, permitsEditing, presentation?.style.nativeToolbar == true,
           TipTapFormattingToolbarPreference.matches(event) {
            let key = surface == .floating ? TipTapFormattingToolbarPreference.floatingNote : TipTapFormattingToolbarPreference.note
            TipTapFormattingToolbarPreference.toggle(key, defaultVisible: surface != .floating)
            return true
        }
        let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
        if hasEditorFocus, permitsEditing, !commandState.value.source, focusedBodyToken == activeToken,
           let shortcut = NoteFormattingShortcut.matching(event) {
            performEditorCommand(shortcut.rawValue)
            return true
        }
        if hasEditorFocus, permitsEditing, modifiers == [.command, .option, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "v" {
            pasteMatchingStyle()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func display(_ note: Note, dark: Bool, outline: Bool, themed: Bool = false,
                 readingStyle: NoteReadingStyle = .init(), readOnlyOverride: Bool = false) {
        let darkChanged = self.dark != dark, outlineChanged = self.outline != outline
        self.dark = dark
        self.outline = outline
        if darkChanged {
            appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            if ready { callLater("appearance", ["dark": dark]) }
        }
        if outlineChanged, ready { callLater("outline", ["visible": outline]) }
        let currentAppearance = NSAppearance(named: dark ? .darkAqua : .aqua) ?? effectiveAppearance
        var accent = "#3864bd"
        currentAppearance.performAsCurrentDrawingAppearance {
            if let color = NSColor(WFColors.accent).usingColorSpace(.sRGB) {
                accent = String(format: "#%02x%02x%02x", Int((color.redComponent * 255).rounded()),
                                Int((color.greenComponent * 255).rounded()), Int((color.blueComponent * 255).rounded()))
            }
        }
        let cover = note.cover ?? ""
        let coverSource = cover.hasPrefix("file:") ? files.source(for: String(cover.dropFirst(5))) : ""
        let next = Presentation(surface: surface, themed: themed, accent: accent, style: readingStyle,
                                icon: NoteDirectoryIcon.resolve(note.icon)?.rawValue ?? "",
                                cover: cover, coverSource: coverSource, coverPosition: note.coverPosition ?? 50,
                                tags: note.tags.map { notes?.tagChip($0) ?? ["name": $0] }, updatedAt: note.updatedAt)
        if next != presentation {
            presentation = next
            if ready, session?.id == note.id { callLater("presentation", next.payload) }
        }
        if desired?.id != note.id { closeTagPicker(); closeSelectionTaskPopover(); checklistReminderPanel?.dismiss() }
        desired = note
        self.readOnlyOverride = readOnlyOverride
        guard entry != nil else { issue("找不到笔记编辑器资源。"); return }

        let changedNote = session?.id != note.id
        if changedNote, let responder = window?.firstResponder as? NSView,
           responder === self || responder.isDescendant(of: self) {
            window?.makeFirstResponder(nil)
        }
        if changedNote {
            switchingNote = true
            if session == nil { isHidden = true }
            backlinkLoad?.cancel()
            commandState.update { $0 = .init() }
        }
        reconcile()
    }

    func queueReveal(_ request: SearchRevealRequest) {
        search = request
        revealIfReady()
    }

    func suspendWrites(_ suspended: Bool) {
        writesSuspended = suspended
        commandContextChanged()
    }

    func captureLatest() async throws {
        try await drainEdits()
    }

    /// Commit pending rich text and source, then take the web editor out of write mode
    /// before another window can open the same note for editing.
    func relinquishEditing(of noteID: UUID) async throws {
        try await drainEdits(yielding: noteID)
    }

    func resumeEditing(of noteID: UUID) {
        if relinquishedNotes.remove(noteID) != nil { reconcile() }
    }

    private func drainEdits(yielding noteID: UUID? = nil) async throws {
        while true {
            if let transition { await transition.value }
            else if let pendingCapture { try await pendingCapture.value }
            else { break }
        }
        guard let active = session, ready, !active.readOnly, !writesSuspended,
              noteID == nil || noteID == active.id, !relinquishedNotes.contains(active.id) else {
            if let noteID { relinquishedNotes.insert(noteID); reconcile() }
            return
        }
        yieldingEditing = noteID != nil
        let capture = _Concurrency.Task {
            defer {
                pendingCapture = nil
                yieldingEditing = false
                reconcile()
                if noteID != nil { commandContextChanged() }
            }
            do {
                guard try await self.capture(active, freeze: noteID != nil) else {
                    if session?.token == active.token {
                        session = nil
                        isHidden = true
                        commandContextChanged()
                    }
                    throw Failure.notOpen
                }
                if let noteID { relinquishedNotes.insert(noteID) }
            } catch {
                if noteID != nil { _ = try? await call("resumeEditing", ["token": active.token]) }
                throw error
            }
        }
        pendingCapture = capture
        try await capture.value
    }

    func prepareExport(for noteID: UUID) async throws -> String {
        for _ in 0..<100 where presentedNoteID != noteID {
            try await _Concurrency.Task.sleep(for: .milliseconds(25))
        }
        while let transition { await transition.value }
        guard let session, presentedNoteID == noteID, ready else { throw Failure.notOpen }
        if permitsEditing { try await captureLatest() }
        guard activeToken == session.token else { throw Failure.notOpen }
        return session.token
    }

    func exportAssetURLs(for filenames: [String], includeFiles: Bool = false) -> [String: String] {
        var urls: [String: String] = [:]
        for name in Set(filenames) {
            if let asset = files.exportURL(for: name, includeFiles: includeFiles) {
                urls[asset.source] = asset.dataURL
                urls[asset.legacySource] = asset.dataURL
            }
        }
        return urls
    }

    func markdown(for noteID: UUID) async throws -> String {
        let token = try await prepareExport(for: noteID)
        let assetNames = try await call("imageAssets", ["token": token]) as? [String] ?? []
        let urls = exportAssetURLs(for: assetNames)
        let markdown = try await call("exportMarkdown", ["token": token, "images": urls]) as? String
        guard let markdown else { throw Failure.notOpen }
        return markdown
    }

    private func isReadOnly(_ note: Note) -> Bool {
        note.deletedAt != nil || relinquishedNotes.contains(note.id) || (desired?.id == note.id && readOnlyOverride)
    }

    private func commandContextChanged() {
        _Concurrency.Task { @MainActor [weak self] in self?.onCommandContextChanged?() }
    }

    private func needsReconciliation(_ note: Note) -> Bool {
        guard let active = session else { return true }
        return active.id != note.id || active.readOnly != isReadOnly(note) ||
            active.body != note.document || active.title != note.title
    }

    private func reconcile() {
        guard ready, transition == nil, pendingCapture == nil, let desired else { return }
        guard needsReconciliation(notes?.note(desired.id) ?? desired) else {
            if isHidden || switchingNote {
                switchingNote = false
                isHidden = false
                issue(nil)
                if let token = activeToken { loadBacklinks(token: token) }
                revealIfReady()
                commandContextChanged()
            }
            return
        }
        transition = _Concurrency.Task { [weak self] in
            guard let self else { return }
            let previousToken = session?.token
            defer {
                if !_Concurrency.Task.isCancelled {
                    transition = nil
                    commandContextChanged()
                }
            }
            do {
                while let requested = self.desired {
                    let latest = notes?.note(requested.id) ?? requested
                    if !needsReconciliation(latest) { break }
                    if let outgoing = session, !outgoing.readOnly, !writesSuspended,
                       !relinquishedNotes.contains(outgoing.id) {
                        if try await capture(outgoing) {
                            if self.desired?.id != outgoing.id { onLeaveNote?(outgoing.id) }
                        } else {
                            // The web editor no longer owns this session. Continue from saved notes.
                            session = nil
                        }
                    }
                    guard let requested = self.desired else { break }
                    let target = notes?.note(requested.id) ?? requested
                    let next = Session(id: target.id, readOnly: isReadOnly(target), body: target.document, title: target.title)
                    do {
                        let root = try await _Concurrency.Task.detached(priority: .userInitiated) {
                            try LegacyQuillToTipTapMigrator.document(for: target)
                        }.value
                        try _Concurrency.Task.checkCancellation()
                        guard self.desired?.id == target.id, next.readOnly == isReadOnly(target) else { continue }
                        var packet: [String: Any] = ["id": next.id.uuidString, "token": next.token,
                            "dark": dark, "outline": outline, "readOnly": next.readOnly,
                            "focusTitle": target.title.isEmpty && target.document.isEmpty,
                            "document": try Self.object(root)]
                        packet["presentation"] = presentation?.payload
                        if let legacyMarkdown = LegacyQuillToTipTapMigrator.importedMarkdown(root) {
                            packet["markdown"] = legacyMarkdown
                        }
                        let opened = try await call("open", packet) as? Bool
                        try _Concurrency.Task.checkCancellation()
                        guard opened == true else { throw Failure.invalidDocument }
                    } catch {
                        try _Concurrency.Task.checkCancellation()
                        if self.desired?.id != target.id { continue }
                        throw error
                    }
                    session = next
                    commandState.update { $0.source = false }
                    issue(nil)
                }
                switchingNote = false
                isHidden = session?.id != self.desired?.id
                if let token = activeToken, token != previousToken {
                    loadBacklinks(token: token)
                    if presentation?.style.nativeToolbar == true { callLater("refreshFormatting", ["token": token]) }
                }
                revealIfReady()
                if previousToken == nil, surface == .floating, window?.isKeyWindow == true { focusEditor() }
            } catch {
                guard !_Concurrency.Task.isCancelled else { return }
                switchingNote = false
                isHidden = session?.id != self.desired?.id
                issue(error.localizedDescription)
            }
        }
    }

    private func capture(_ active: Session, freeze: Bool = false) async throws -> Bool {
        if freeze, hasEditorFocus,
           let client = window?.firstResponder as? NSTextInputClient, client.hasMarkedText() {
            client.unmarkText()
        }
        let object = try await call("capture", ["token": active.token, "freeze": freeze])
        try _Concurrency.Task.checkCancellation()
        guard let object, !(object is NSNull) else { return false }
        try accept(object)
        return true
    }

    private func accept(_ object: Any) throws {
        guard !writesSuspended, var active = session, !active.readOnly, !relinquishedNotes.contains(active.id),
              JSONSerialization.isValidJSONObject(object) else { return }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: object))
        guard snapshot.token == active.token, snapshot.revision > active.revision else { return }
        let root = snapshot.document
        guard root.type == "doc", root.children.first?.type == "noteTitle", root.children.count >= 2 else {
            throw Failure.invalidDocument
        }
        guard let current = notes?.note(active.id), current.deletedAt == nil else { return }
        guard current.title == active.title, current.document == active.body else { throw Failure.concurrentChange }
        let document = root.nativeBody()
        let heading = root.nativeTitle
        active.revision = snapshot.revision
        active.body = document
        active.title = root.title
        session = active
        notes?.saveTipTapNote(active.id, title: active.title, heading: heading, document: document)
        issue(nil)
    }

    private func revealIfReady() {
        guard !isHidden, let request = search, let session, session.id == request.targetID else { return }
        search = nil
        callLater("reveal", ["token": session.token, "query": request.query,
                             "blockID": request.blockID?.uuidString ?? ""])
    }

    private func receive(_ message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url == entry,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            ready = true
            paletteSubscription = TipTapRecentFormattingColors.shared.$items.sink { [weak self] items in
                self?.callLater("paletteRecents", ["items": items])
            }
            reconcile()
        case "rememberPalette":
            guard let token = body["token"] as? String, token == activeToken else { return }
            TipTapRecentFormattingColors.shared.remember(body)
        case "formatState", "formatPalette":
            guard let id = presentedNoteID, let token = body["token"] as? String, token == activeToken else { return }
            formatting.receive(body, for: id)
        case "change":
            do { try accept(body) } catch { issue(error.localizedDescription) }
        case "bodyFocus":
            guard let token = body["token"] as? String, token == activeToken else { return }
            focusedBodyToken = body["focused"] as? Bool == true ? token : nil
        case "historyState", "sourceState":
            guard let token = body["token"] as? String, token == session?.token else { return }
            commandState.update { state in
                if let undo = body["canUndo"] as? Bool { state.canUndo = undo }
                if let redo = body["canRedo"] as? Bool { state.canRedo = redo }
                if token == activeToken, let source = body["active"] as? Bool { state.source = source }
            }
        case "setIcon":
            guard let session, permitsEditing, body["token"] as? String == session.token,
                  let icon = body["icon"] as? String else { return }
            notes?.setNoteIcon(icon.isEmpty ? nil : NoteDirectoryIcon.resolve(icon)?.rawValue, for: session.id)
        case "setCover", "chooseCover", "positionCover":
            guard let session, permitsEditing, body["token"] as? String == session.token else { return }
            switch type {
            case "chooseCover": chooseCover(for: session.id, token: session.token)
            case "positionCover":
                guard let cover = notes?.note(session.id)?.cover, cover.hasPrefix("file:"),
                      let position = body["position"] as? Double else { return }
                notes?.setNoteCover(cover, position: position, for: session.id)
            default:
                guard let cover = body["cover"] as? String,
                      cover.isEmpty || Self.coverPresets.contains(cover) else { return }
                notes?.setNoteCover(cover.isEmpty ? nil : cover, for: session.id)
            }
        case "chooseTags", "removeTag", "filterTag", "searchTags":
            guard let session, body["token"] as? String == activeToken else { return }
            switch type {
            case "filterTag":
                if let name = body["name"] as? String { onFilterTag?(name, session.id) }
            case "chooseTags":
                if permitsEditing { showTagPicker(for: session.id, anchor: body["anchor"] as? [String: Double] ?? [:]) }
            case "removeTag":
                if permitsEditing, let name = body["name"] as? String {
                    unwrapInlineTags([name], for: session.id)
                    notes?.removeTag(name, from: session.id)
                }
            default:
                guard permitsEditing, let request = body["request"] as? Int, let query = body["query"] as? String else { return }
                callLater("tagResults", ["token": session.token, "request": request,
                                          "items": notes?.matchingTagChips(query) ?? []])
            }
        case "aiSelection":
            guard let session, permitsEditing, body["token"] as? String == session.token,
                  (body["noteID"] as? String).flatMap(UUID.init(uuidString:)) == session.id else { return }
            onWritingSelection?(body)
        case "aiInlineAction":
            inlineWriting.act(body)
        case "openChecklistReminder":
            guard let session, permitsEditing, body["token"] as? String == session.token else { return }
            showChecklistReminder(body, noteID: session.id, token: session.token)
        case "createTasks":
            guard let session, permitsEditing, body["token"] as? String == session.token,
                  let text = body["text"] as? String, let request = body["request"] as? Int else { return }
            let blockID = (body["blockID"] as? String).flatMap(UUID.init(uuidString:))
            if let rect = body["rect"] as? [String: Double], makeSelectionTaskPopover != nil {
                showSelectionTaskPopover(text: text, noteID: session.id, blockID: blockID, token: session.token, request: request, anchor: rect)
            } else {
                let item = onCreateTasks?(text, session.id, blockID, nil)
                callLater("selectionTaskResult", ["token": session.token, "request": request, "item": item ?? [:]])
            }
        case "searchLinks":
            guard let session, permitsEditing, let token = body["token"] as? String, token == session.token,
                  let request = body["request"] as? Int, let query = body["query"] as? String else { return }
            callLater("linkResults", ["token": token, "request": request,
                                      "items": links?.search(query, from: session.id) ?? []])
        case "previewLink":
            guard let token = body["token"] as? String, token == activeToken,
                  let request = body["request"] as? Int,
                  let raw = body["url"] as? String else { return }
            let preview = links?.preview(for: raw) ?? [:]
            callLater("linkPreviewResult", ["token": token, "request": request, "preview": preview])
        case "horizontalScrollRegions":
            guard let token = body["token"] as? String, token == activeToken else { return }
            let raw = body["regions"] as? [[Double]] ?? []
            horizontalScrollRegions = raw.compactMap { item in
                guard item.count == 6 else { return nil }
                return HorizontalScrollRegion(
                    rect: CGRect(x: item[0], y: item[1], width: item[2], height: item[3]),
                    canScrollLeft: item[4] > 0.5,
                    canScrollRight: item[5] > 0.5
                )
            }
        case "backlinks":
            guard let token = body["token"] as? String, token == activeToken else { return }
            loadBacklinks(token: token)
        case "copy":
            guard let text = body["text"] as? String else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case "pastePlain":
            guard body["token"] as? String == activeToken, permitsEditing else { return }
            pasteMatchingStyle()
        case "openLink":
            guard let raw = body["url"] as? String, let url = URL(string: raw) else { return }
            let scheme = url.scheme?.lowercased() ?? ""
            if body["floating"] as? Bool == true, openLinkFloating?(url) == true { return }
            if openLink?(url) == true { return }
            if ["https", "http", "mailto"].contains(scheme) {
                NSWorkspace.shared.open(url)
            } else if scheme == "file" {
                let path = url.path
                if FileManager.default.fileExists(atPath: path) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                } else {
                    issue("找不到本地文件：\(url.lastPathComponent)")
                }
            }
        case "chooseImage", "importImages":
            guard permitsEditing, let request = body["request"] as? String, let token = body["token"] as? String,
                  token == session?.token else { return }
            if type == "chooseImage" { chooseImages(request: request, token: token) }
            else {
                let images = body["images"] as? [[String: String]] ?? []
                finishImages(request: request, token: token, result: Result {
                    let payloads = images.compactMap { item -> (Data, String)? in
                        guard let raw = item["data"], let data = Data(base64Encoded: raw) else { return nil }
                        return (data, item["name"] ?? "图片")
                    }
                    guard !payloads.isEmpty else { throw TipTapNoteAssets.Failure.invalidImage }
                    return try payloads.map { try files.saveImage($0.0, name: $0.1) }
                })
            }
        case "chooseFiles", "importFiles":
            guard permitsEditing, let request = body["request"] as? String,
                  let token = body["token"] as? String, token == activeToken else { return }
            if type == "chooseFiles" {
                chooseFiles(request: request, token: token)
            } else {
                let payloads = body["files"] as? [[String: String]] ?? []
                guard TipTapNoteAssets.fileTransferFits(payloads) else {
                    callLater("filesImported", ["token": token, "request": request, "files": [Any]()])
                    issue(TipTapNoteAssets.Failure.fileTransferTooLarge.localizedDescription)
                    return
                }
                importFileCards(request: request, token: token) { files in
                    payloads.map { item in
                        guard let raw = item["data"], let data = Data(base64Encoded: raw) else { return nil }
                        return try? files.saveFile(data, name: item["name"] ?? "附件")
                    }
                }
            }
        case "fileTransferTooLarge":
            guard permitsEditing, let token = body["token"] as? String, token == activeToken else { return }
            issue(TipTapNoteAssets.Failure.fileTransferTooLarge.localizedDescription)
        case "previewFile", "revealFile":
            guard let token = body["token"] as? String, token == activeToken,
                  let name = body["storedName"] as? String else { return }
            guard let url = files.attachmentURL(for: name) else { issue("找不到本地附件。"); return }
            if type == "previewFile" { filePreview.show(url, title: body["name"] as? String) }
            else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        case "fetchBookmark":
            guard permitsEditing, let token = body["token"] as? String, token == activeToken,
                  let id = body["id"] as? String, let raw = body["url"] as? String,
                  let url = URL(string: raw), TipTapBookmarkMetadata.accepts(url) else { return }
            fetchBookmark(url, raw: raw, id: id, token: token)
        case "copyPNG", "saveSVG":
            guard let token = body["token"] as? String, token == activeToken, let data = body["data"] as? String else { return }
            if type == "copyPNG" { copyDiagramPNG(data) }
            else { saveDiagramSVG(data, name: body["filename"] as? String) }
        default: break
        }
    }

    private func loadBacklinks(token: String) {
        guard let id = presentedNoteID, let links else { return }
        backlinkLoad?.cancel()
        backlinkLoad = _Concurrency.Task { [weak self] in
            try? await _Concurrency.Task.sleep(for: .milliseconds(100))
            guard !_Concurrency.Task.isCancelled else { return }
            let items = (try? await links.backlinks(to: id)) ?? []
            guard let self, !_Concurrency.Task.isCancelled, activeToken == token else { return }
            callLater("backlinks", ["token": token, "items": items])
        }
    }

    private func chooseFiles(request: String, token: String) {
        let panel = NSOpenPanel()
        panel.prompt = "插入"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        let selected: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, permitsEditing, activeToken == token else { return }
            let urls = response == .OK ? panel.urls : []
            importFileCards(request: request, token: token) { files in
                urls.map { try? files.saveFile(from: $0) }
            }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: selected) }
        else { panel.begin(completionHandler: selected) }
    }

    private func importFileCards(request: String, token: String,
                                 operation: @escaping @Sendable (TipTapNoteAssets) -> [TipTapNoteAssets.Card?]) {
        let store = files
        _Concurrency.Task { [weak self] in
            let results = await _Concurrency.Task.detached(priority: .userInitiated) { operation(store) }.value
            let cards = results.compactMap { $0 }
            guard let self, permitsEditing, activeToken == token else {
                store.discard(cards)
                return
            }
            do {
                let inserted = try await call("filesImported", ["request": request, "token": token,
                                                                "files": cards.map(\.payload)]) as? Bool
                if inserted == false, !cards.isEmpty {
                    store.discard(cards)
                    if activeToken == token { issue("附件无法插入当前位置。") }
                } else if results.count != cards.count, activeToken == token {
                    issue("有附件未能导入。")
                }
            } catch {
                if activeToken == token { issue(error.localizedDescription) }
            }
        }
    }

    private func fetchBookmark(_ url: URL, raw: String, id: String, token: String) {
        _Concurrency.Task { [weak self] in
            let metadata = await TipTapBookmarkMetadata.fetch(url)
            guard let self, permitsEditing, activeToken == token else { return }
            callLater("bookmarkMetadata", ["token": token, "id": id, "url": raw, "title": metadata.title,
                                          "description": metadata.description, "favicon": metadata.favicon])
        }
    }

    private func copyDiagramPNG(_ base64: String) {
        guard let data = Data(base64Encoded: base64), let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source), UTType(type as String) == .png else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: .png)
    }

    private func saveDiagramSVG(_ svg: String, name: String?) {
        guard svg.hasPrefix("<svg") else { return }
        let panel = NSSavePanel()
        panel.title = "导出 SVG"
        panel.prompt = "导出"
        panel.allowedContentTypes = [.svg]
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let filename = (trimmed as NSString).lastPathComponent
        panel.nameFieldStringValue = filename.isEmpty ? "流程图.svg" : filename + (filename.lowercased().hasSuffix(".svg") ? "" : ".svg")
        let selected: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do { try Data(svg.utf8).write(to: url, options: .atomic) }
            catch { self?.issue(error.localizedDescription) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: selected) }
        else { panel.begin(completionHandler: selected) }
    }

    private func chooseImages(request: String, token: String) {
        let panel = NSOpenPanel()
        panel.prompt = "插入"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        let selected: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            let result = Result { () throws -> [[String: String]] in
                guard response == .OK, self.permitsEditing, self.activeToken == token else { return [] }
                return try panel.urls.map { url in
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    return try self.files.saveImage(Data(contentsOf: url, options: .mappedIfSafe), name: url.lastPathComponent)
                }
            }
            finishImages(request: request, token: token, result: result)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: selected) }
        else { panel.begin(completionHandler: selected) }
    }

    private static let coverPresets: Set<String> = ["mist", "sand", "moss", "dusk", "slate", "amber"]
        .reduce(into: []) { $0.insert("gradient:" + $1) }

    private func chooseCover(for id: UUID, token: String) {
        let panel = NSOpenPanel()
        panel.prompt = "设为封面"
        panel.allowedContentTypes = [.image]
        let selected: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, self.activeToken == token, self.permitsEditing, let url = panel.url else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let image = try self.files.saveImage(Data(contentsOf: url, options: .mappedIfSafe), name: url.lastPathComponent)
                guard let source = image["src"].flatMap(URL.init(string:)) else { return }
                self.notes?.setNoteCover("file:" + source.lastPathComponent, position: 50, for: id)
            } catch { self.issue(error.localizedDescription) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: selected) }
        else { panel.begin(completionHandler: selected) }
    }

    private func showTagPicker(for id: UUID, anchor: [String: Double]) {
        guard window != nil else { return }
        closeTagPicker()
        let close: () -> Void = { [weak self] in self?.closeTagPicker() }
        guard let content = makeTagPicker?(id, close) else { return }
        let top = anchor["y"] ?? 24
        let height = anchor["height"] ?? 24
        let rect = CGRect(x: anchor["x"] ?? 32, y: isFlipped ? top : bounds.height - top - height,
                          width: anchor["width"] ?? 48, height: height).intersection(bounds)
        tagPickerAnchor.frame = rect.isEmpty ? bounds : rect
        addSubview(tagPickerAnchor)
        tagPicker.anchor = tagPickerAnchor
        tagPicker.root = content
        tagPicker.width = PopupMetrics.tagPickerWidth
        tagPicker.title = "笔记标签"
        tagPicker.focusPolicy = .panelWindow
        tagPicker.dismiss = close
        tagPicker.presented = true
        tagPicker.update()
    }

    private func closeTagPicker() {
        tagPicker.presented = false
        tagPicker.close()
        tagPicker.root = AnyView(EmptyView())
        tagPickerAnchor.removeFromSuperview()
    }

    private func showSelectionTaskPopover(text: String, noteID: UUID, blockID: UUID?, token: String, request: Int, anchor: [String: Double]) {
        guard window != nil else { return }
        closeSelectionTaskPopover()
        let close: () -> Void = { [weak self] in self?.closeSelectionTaskPopover() }
        guard let content = makeSelectionTaskPopover?(text, { [weak self] draft in
            close()
            guard let self, self.activeToken == token else { return }
            let item = self.onCreateTasks?(draft.title, noteID, blockID, draft)
            self.callLater("selectionTaskResult", ["token": token, "request": request, "item": item ?? [:]])
        }, close) else { return }
        let top = anchor["y"] ?? 24
        let height = anchor["height"] ?? 20
        let rect = CGRect(x: anchor["x"] ?? 32, y: isFlipped ? top : bounds.height - top - height, width: max(anchor["width"] ?? 24, 16), height: height).intersection(bounds)
        if hasEditorFocus { window?.makeFirstResponder(nil) }
        selectionTaskAnchor.frame = rect.isEmpty ? bounds : rect
        addSubview(selectionTaskAnchor)
        selectionTaskPopover.anchor = selectionTaskAnchor
        selectionTaskPopover.root = content
        selectionTaskPopover.width = WFPlanningOverlayMetrics.composerWidth
        selectionTaskPopover.title = "新建待办"
        selectionTaskPopover.focusPolicy = .panel
        selectionTaskPopover.dismiss = close
        selectionTaskPopover.presented = true
        selectionTaskPopover.update()
        selectionTaskPopover.panel?.becomesKeyOnlyIfNeeded = false
    }

    private func closeSelectionTaskPopover() {
        selectionTaskPopover.presented = false
        selectionTaskPopover.close()
        selectionTaskPopover.root = AnyView(EmptyView())
        selectionTaskAnchor.removeFromSuperview()
    }

    private func showChecklistReminder(_ body: [String: Any], noteID: UUID, token: String) {
        guard let id = (body["id"] as? String).flatMap(UUID.init(uuidString:)), let window,
              let rect = body["rect"] as? [String: CGFloat], let x = rect["x"], let top = rect["y"],
              let width = rect["width"], let height = rect["height"] else { return }
        let anchor = window.convertToScreen(convert(NSRect(x: x, y: isFlipped ? top : bounds.height - top - height, width: width, height: height), to: nil))
        _Concurrency.Task { @MainActor [weak self, weak window] in
            guard let self, let window else { return }
            try? await self.captureLatest()
            guard self.activeToken == token, self.permitsEditing,
                  let note = self.notes?.note(noteID),
                  let document = try? note.document.materialized(),
                  let block = document.blocks.first(where: { $0.id == id }) else { return }
            self.checklistReminderPanel?.dismiss()
            self.checklistReminderPanel = ChecklistItemReminderPanel(
                anchor: anchor, owner: window, now: Date(), calendar: .current,
                current: block.checklist?.reminderAt, notice: self.checklistReminderNotice?(),
                onSelect: { [weak self] date in
                    self?.applyChecklistReminder(id, date: date, token: token)
                },
                onDismiss: { [weak self] in self?.checklistReminderPanel = nil })
        }
    }

    private func applyChecklistReminder(_ id: UUID, date: Date?, token: String) {
        _Concurrency.Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.captureLatest()
                guard self.activeToken == token, self.permitsEditing else { return }
                let value: Any = date.map { $0.timeIntervalSinceReferenceDate as Any } ?? NSNull()
                guard let updated = try await self.call("setTaskReminder", ["token": token, "id": id.uuidString, "reminderAt": value]) as? [String: Any] else { return }
                try self.accept(updated)
            } catch {
                self.issue(error.localizedDescription)
            }
        }
    }

    func unwrapInlineTags(_ names: Set<String>, for id: UUID) {
        guard !names.isEmpty, permitsEditing, presentedNoteID == id, let token = activeToken else { return }
        callLater("unlinkInlineTags", ["token": token, "names": names.sorted()])
    }

    func dismissTaskLinkOffer(for id: UUID) {
        guard presentedNoteID == id, let token = activeToken else { return }
        callLater("dismissTaskLinkOffer", ["token": token])
    }

    private func finishImages(request: String, token: String, result: Result<[[String: String]], Error>) {
        guard session?.token == token else { return }
        let images: [[String: String]]
        switch result {
        case .success(let value): images = value
        case .failure(let error): issue(error.localizedDescription); images = []
        }
        _Concurrency.Task { [weak self] in
            guard let self else { return }
            do {
                let inserted = try await call("imagesImported", ["request": request, "token": token, "images": images]) as? Bool
                if inserted != true, !images.isEmpty, session?.token == token { issue("图片无法插入当前选区。") }
            } catch { issue(error.localizedDescription) }
        }
    }

    private func issue(_ message: String?) { onIssue?(message) }

    func call(_ name: String, _ payload: [String: Any]) async throws -> Any? {
        try await callAsyncJavaScript("return await window.tipTapNotes[name](payload);",
            arguments: ["name": name, "payload": payload], in: nil, contentWorld: .page)
    }

    func sendInlineWritingState(_ payload: [String: Any]) {
        callLater("inlineWritingState", payload)
    }

    func dismissInlineWriting() {
        inlineWriting.reset()
        if ready && !isTornDown { callLater("dismissInlineWriting", [:]) }
    }

    /// Release delegates, message handlers, timers, and WebContent DOM memory when
    /// a floating note window closes so repeated opens do not retain idle processes.
    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        ready = false
        desired = nil
        session = nil
        horizontalScrollRegions = []
        transition?.cancel()
        transition = nil
        pendingCapture?.cancel()
        pendingCapture = nil
        backlinkLoad?.cancel()
        backlinkLoad = nil
        paletteSubscription?.cancel()
        paletteSubscription = nil
        inlineWriting.reset()
        closeTagPicker()
        closeSelectionTaskPopover()
        checklistReminderPanel?.dismiss()
        checklistReminderPanel = nil
        onIssue = nil
        openLink = nil
        openLinkFloating = nil
        onWritingSelection = nil
        onOpenWritingConversation = nil
        makeTagPicker = nil
        makeSelectionTaskPopover = nil
        onFilterTag = nil
        onCreateTasks = nil
        checklistReminderNotice = nil
        onCommandContextChanged = nil
        onLeaveNote = nil
        stopLoading()
        configuration.userContentController.removeScriptMessageHandler(forName: Self.channel)
        configuration.userContentController.removeAllUserScripts()
        navigationDelegate = nil
        loadHTMLString("", baseURL: nil)
    }

    private func callLater(_ name: String, _ payload: [String: Any]) {
        guard !isTornDown else { return }
        callAsyncJavaScript("window.tipTapNotes[name](payload);",
            arguments: ["name": name, "payload": payload], in: nil, in: .page, completionHandler: nil)
    }

    private static func object<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url
        if isTornDown, url?.absoluteString == "about:blank" {
            decisionHandler(.allow)
            return
        }
        decisionHandler(url == entry ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { issue(error.localizedDescription) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { issue(error.localizedDescription) }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        inlineWriting.reset()
        transition?.cancel()
        backlinkLoad?.cancel()
        transition = nil
        ready = false
        session = nil
        isHidden = true
        commandContextChanged()
        reload()
    }

    enum Failure: LocalizedError {
        case notOpen, invalidDocument, concurrentChange
        var errorDescription: String? {
            switch self {
            case .notOpen: "请先打开这篇笔记。"
            case .invalidDocument: "笔记正文无法解析。"
            case .concurrentChange: "这篇笔记刚从另一个入口更新。本次编辑尚未保存。"
            }
        }
    }
}
