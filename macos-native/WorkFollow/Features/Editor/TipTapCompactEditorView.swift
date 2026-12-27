import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct TipTapCompactOptions: Equatable {
    var label = "正文"
    var placeholder = "添加描述…"
    var contentSized = false
    var toolbar = false
    var nativeToolbar = false
    var toolbarPreferenceKey: String = TipTapFormattingToolbarPreference.taskDetail
    var paragraphSpacing: CGFloat = 0
    var taskMode = false
    var checklistReminders = false
    var aiSelection = false
    var title = ""

    static func task(_ task: Task, floating: Bool = false, aiSelection: Bool) -> Self {
        .init(label: "任务正文", placeholder: floating ? "随手记下…" : "添加描述…",
              contentSized: !floating, toolbar: false, nativeToolbar: true,
              toolbarPreferenceKey: floating ? TipTapFormattingToolbarPreference.floatingTask : TipTapFormattingToolbarPreference.taskDetail,
              taskMode: true, checklistReminders: task.kind == .checklist, aiSelection: aiSelection, title: task.title)
    }

    func payload(dismissOnEscape: Bool, titleHandoff: Bool) -> [String: Any] {
        ["label": label, "placeholder": placeholder, "contentSized": contentSized, "toolbar": toolbar, "nativeToolbar": nativeToolbar,
         "paragraphSpacing": paragraphSpacing, "dismissOnEscape": dismissOnEscape, "titleHandoff": titleHandoff,
         "taskMode": taskMode, "checklistReminders": checklistReminders, "aiSelection": aiSelection, "title": title]
    }
}

@MainActor
final class TipTapCompactHandle: ObservableObject {
    weak var webView: TipTapCompactWebView?
    let formatting = TipTapFormattingState()
    var documentIdentity: UUID? { webView?.presentedID }
    var hasAttachedEditor: Bool { webView?.window != nil }

    func focusEditor() { webView?.focus(.current) }
    func focusEnd() { webView?.focus(.end) }
    func focusFirstLine() { webView?.focus(.firstLineEnd) }
    func focusFirstLineStart() { webView?.focus(.firstLineStart) }
    func flush() async throws { try await webView?.flush() }
    func selection() async throws -> String? { try await webView?.selection() }
    func endEditing() { webView?.endEditing() }
    func insertDiagram() { webView?.presentDiagram() }

    func performFormatting(_ action: TipTapFormattingAction, for id: UUID) {
        guard let webView, webView.presentedID == id, webView.permitsEditing else { return }
        webView.performFormatting(action)
    }

    func reveal(query: String, documentID: UUID, blockID: UUID?) async -> Bool? {
        guard let webView, webView.presentedID == documentID, let token = webView.activeToken else { return nil }
        return try? await webView.call("reveal", ["token": token, "query": query,
                                                 "blockID": blockID?.uuidString ?? ""]) as? Bool
    }

    func insertReference(_ reference: EditorReference, commit: @escaping (NativeDocument) -> Void,
                         undoCommit: @escaping (NativeDocument) -> Void) -> Bool {
        webView?.insertReference(reference, commit: commit, undoCommit: undoCommit) ?? false
    }

    @discardableResult
    func insertLink(_ url: URL, label: String = "") async throws -> Bool {
        try await webView?.insertLink(url, label: label) ?? false
    }

    func replaceDocument(_ document: NativeDocument) async throws -> Bool {
        try await webView?.replaceDocument(document) ?? false
    }
}

@MainActor
final class TipTapCompactEditorRegistry: ObservableObject {
    static let shared = TipTapCompactEditorRegistry()
    private let editors = NSHashTable<TipTapCompactWebView>.weakObjects()

    var focusedEditor: TipTapCompactWebView? { editors.allObjects.first(where: \.hasEditorFocus) }
    var nativeToolbarEditor: TipTapCompactWebView? {
        guard let window = NSApp.keyWindow else { return nil }
        return editors.allObjects.first {
            $0.usesNativeToolbar && $0.permitsEditing && $0.window === window && !$0.isHiddenOrHasHiddenAncestor
        }
    }
    func register(_ editor: TipTapCompactWebView) { editors.add(editor) }
    func changed() { objectWillChange.send() }

    func taskInspector(for id: UUID) -> TipTapCompactWebView? {
        editors.allObjects.first { $0.isTaskInspector && $0.presentedID == id && $0.permitsEditing }
    }

    func editingTask(_ id: UUID) -> TipTapCompactWebView? {
        editors.allObjects.first { $0.editsTasks && $0.presentedID == id && $0.permitsEditing }
    }

    func flushAll() async throws {
        var firstError: Error?
        for editor in editors.allObjects {
            do { try await editor.flush() }
            catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }
}

struct TipTapCompactEditorView: View {
    let documentID: UUID
    let document: NativeDocument
    var options = TipTapCompactOptions()
    var readOnly = false
    var directory = NativePreviewRepository.directory
    var minimumHeight: CGFloat = 0
    var handle: TipTapCompactHandle? = nil
    var onDocumentChange: (NativeDocument) -> Void = { _ in }
    var onEscape: (() -> Void)? = nil
    var onLeftEdge: (() -> Void)? = nil
    var onEditingChanged: ((Bool) -> Void)? = nil
    var onOpenLink: ((URL) -> Bool)? = nil
    var onIssue: ((String) -> Void)? = nil
    var taskActions: TaskEditorHostActions? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var contentHeight: CGFloat = 30

    var body: some View {
        Surface(surface: self, dark: colorScheme == .dark, onHeight: { contentHeight = $0 })
            .frame(height: options.contentSized ? max(minimumHeight, contentHeight) : nil)
    }

    private struct Surface: NSViewRepresentable {
        let surface: TipTapCompactEditorView
        let dark: Bool
        let onHeight: (CGFloat) -> Void

        func makeNSView(context: Context) -> TipTapCompactWebView {
            TipTapCompactWebView(directory: surface.directory, label: surface.options.label)
        }

        func updateNSView(_ view: TipTapCompactWebView, context: Context) {
            surface.handle?.webView = view
            view.formatting = surface.handle?.formatting
            view.onChange = surface.onDocumentChange
            view.onEscape = surface.onEscape
            view.onLeftEdge = surface.onLeftEdge
            view.onEditingChanged = surface.onEditingChanged
            view.onOpenLink = surface.onOpenLink
            view.onIssue = surface.onIssue
            view.onHeight = onHeight
            view.taskActions = surface.taskActions
            view.display(.init(id: surface.documentID, document: surface.document, options: surface.options,
                               dark: dark, readOnly: surface.readOnly, dismissOnEscape: surface.onEscape != nil,
                               titleHandoff: surface.onLeftEdge != nil))
        }

        static func dismantleNSView(_ view: TipTapCompactWebView, coordinator: ()) {
            view.finishOnRemoval()
        }
    }
}

@MainActor
final class TipTapCompactWebView: WKWebView, WKNavigationDelegate, TipTapAISelectionEditor {
    enum Focus: String {
        case current = "focus"
        case end = "focusEnd"
        case firstLineStart = "focusFirst"
        case firstLineEnd = "focusFirstEnd"
    }

    struct Display: Equatable {
        let id: UUID
        var document: NativeDocument
        let options: TipTapCompactOptions
        let dark: Bool
        let readOnly: Bool
        let dismissOnEscape: Bool
        let titleHandoff: Bool

        var appearance: [String: Any] {
            ["dark": dark, "readOnly": readOnly,
             "options": options.payload(dismissOnEscape: dismissOnEscape, titleHandoff: titleHandoff)]
        }
    }

    private struct Snapshot: Decodable {
        let revision: Int
        let document: TipTapNoteNode
    }

    private final class Bridge: NSObject, WKScriptMessageHandler {
        weak var editor: TipTapCompactWebView?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
            editor?.receive(body)
        }
    }

    private let entry = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "TipTapNotesRuntime")
    private let files: TipTapNoteAssets
    private lazy var filePreview = TipTapNoteFilePreview()
    private var desired: Display?
    private var displayed: Display?
    private var token: String?
    private var ready = false
    private(set) var isTornDown = false
    private var paletteSubscription: AnyCancellable?
    private var opening = false
    private var opened = false
    private var revision = 0
    private var scrollMonitor: Any?
    private var internalScrollRegions: [CGRect] = []
    private var pendingCaret: CGRect?
    private var focusRequest: (id: UUID, position: Focus)?
    private var bodyFocused = false
    private var writingPaused = false
    private var displayedChange: (NativeDocument) -> Void = { _ in }
    private var referenceActions: [UUID: (commit: (NativeDocument) -> Void, undo: (NativeDocument) -> Void)] = [:]
    private var reminderPanel: ChecklistItemReminderPanel?
    private(set) var diagramEditor: DrawioEditorWindowController?
    private(set) var canUndo = false
    private(set) var canRedo = false
    var onChange: (NativeDocument) -> Void = { _ in }
    var onEscape: (() -> Void)?
    var onLeftEdge: (() -> Void)?
    var onEditingChanged: ((Bool) -> Void)?
    var onOpenLink: ((URL) -> Bool)?
    var onHeight: ((CGFloat) -> Void)?
    var onIssue: ((String) -> Void)?
    var taskActions: TaskEditorHostActions?
    weak var formatting: TipTapFormattingState?

    var presentedID: UUID? { opened ? displayed?.id : nil }
    var presentedDocument: NativeDocument? { opened ? displayed?.document : nil }
    var activeToken: String? { opened ? token : nil }
    var selectionDocumentID: UUID? { presentedID }
    var isTaskInspector: Bool { displayed?.options.taskMode == true && displayed?.options.contentSized == true }
    var usesNativeToolbar: Bool { displayed?.options.nativeToolbar == true }
    var editsTasks: Bool { displayed?.options.taskMode == true }
    var permitsEditing: Bool { opened && !writingPaused && displayed?.readOnly == false && displayed?.id == desired?.id }
    var hasEditorFocus: Bool { opened && window?.isKeyWindow == true && ownsFirstResponder }
    private var ownsFirstResponder: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }

    init(directory: URL, label: String) {
        let files = TipTapNoteAssets(directory: directory.appendingPathComponent("Attachments", isDirectory: true))
        self.files = files
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(TipTapNoteImageSchemeHandler(files: files), forURLScheme: TipTapNoteAssets.scheme)
        config.userContentController.addUserScript(TipTapSymbolAssets.userScript)
        let bridge = Bridge()
        config.userContentController.add(bridge, name: "tipTapNotes")
        super.init(frame: .zero, configuration: config)
        bridge.editor = self
        navigationDelegate = self
        setValue(false, forKey: "drawsBackground")
        underPageBackgroundColor = .clear
        setAccessibilityIdentifier("tiptap.compact.editor")
        setAccessibilityLabel(label)
        TipTapCompactEditorRegistry.shared.register(self)
        if let entry { loadFileURL(entry, allowingReadAccessTo: entry.deletingLastPathComponent()) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            return EditorHostScrollRouting.forward(event, over: self, enabled: displayed?.options.contentSized == true,
                                                   internalScrollRegions: internalScrollRegions) ? nil : event
        }
        if let focusRequest, focusRequest.id == presentedID { focus(focusRequest.position) }
    }

    override func layout() {
        super.layout()
        revealCaret()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if hasEditorFocus, permitsEditing, usesNativeToolbar, TipTapFormattingToolbarPreference.matches(event) {
            perform("toggleToolbar")
            return true
        }
        if hasEditorFocus, permitsEditing, bodyFocused {
            if let shortcut = NoteFormattingShortcut.matching(event) {
                perform(shortcut.rawValue)
                return true
            }
            let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
            if modifiers == [.command, .option, .shift], event.charactersIgnoringModifiers?.lowercased() == "v" {
                pasteMatchingStyle()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    func display(_ next: Display) {
        desired = next
        if displayed?.id == next.id { displayedChange = onChange }
        synchronize()
    }

    private func synchronize() {
        guard ready, !opening, let next = desired else { return }
        if opened, let current = displayed, current.options.taskMode, current.id != next.id, !current.readOnly, !writingPaused, let token {
            captureBeforeSwitch(token)
            return
        }
        if let current = displayed, opened, current.id == next.id, let token {
            if current.document == next.document {
                guard current != next else { return }
                configure(next, token: token)
                return
            }
            if current.options.taskMode, let updates = checklistUpdates(from: current.document, to: next.document) {
                configure(next, token: token)
                send("syncTaskChecklist", ["token": token, "rows": updates])
                return
            }
        }
        do {
            let document = try object(LegacyQuillToTipTapMigrator.compactDocument(next.document))
            let token = UUID().uuidString
            self.token = token
            displayed = next
            displayedChange = onChange
            referenceActions.removeAll()
            writingPaused = next.readOnly
            revision = 0
            opening = true
            opened = false
            bodyFocused = false
            canUndo = false
            canRedo = false
            internalScrollRegions = []
            pendingCaret = nil
            let packet: [String: Any] = ["mode": "compact", "id": next.id.uuidString, "token": token,
                "document": document, "dark": next.dark, "readOnly": next.readOnly,
                "compact": next.options.payload(dismissOnEscape: next.dismissOnEscape, titleHandoff: next.titleHandoff)]
            _Concurrency.Task { [weak self] in
                guard let self else { return }
                do {
                    let result = try await call("open", packet) as? Bool
                    guard self.token == token else { return }
                    opened = result == true
                    if !opened { onIssue?("正文暂时无法打开。") }
                } catch {
                    guard self.token == token else { return }
                    onIssue?(error.localizedDescription)
                }
                opening = false
                TipTapCompactEditorRegistry.shared.changed()
                if desired != next { synchronize() }
                if let focusRequest, focusRequest.id == presentedID { focus(focusRequest.position) }
            }
        } catch { onIssue?(error.localizedDescription) }
    }

    private func configure(_ next: Display, token: String) {
        displayed = next
        writingPaused = next.readOnly
        send("configureCompact", next.appearance.merging(["token": token]) { current, _ in current })
    }

    private func checklistUpdates(from current: NativeDocument, to next: NativeDocument) -> [[String: Any]]? {
        guard let rich = next.noteBlocks, current.noteBlocks != nil,
              current.updatingChecklistRows(next.blocks).noteBlocks == rich else { return nil }
        return zip(current.blocks, next.blocks).compactMap { old, row in
            guard old != row, case .checklist(let checked) = row.kind else { return nil }
            let metadata: Any = row.checklist.flatMap { value in
                try? JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
            } ?? NSNull()
            return ["id": row.id.uuidString.lowercased(), "checked": checked, "metadata": metadata]
        }
    }

    private func captureBeforeSwitch(_ token: String) {
        opening = true
        reminderPanel?.dismiss()
        endEditing()
        _Concurrency.Task { [self] in
            do {
                try await capture(token: token, freeze: true)
                guard self.token == token else { return }
                opened = false
                opening = false
                synchronize()
            } catch {
                guard self.token == token else { return }
                opening = false
                onIssue?(error.localizedDescription)
            }
        }
    }

    func finishOnRemoval() {
        guard !isTornDown else { return }
        guard let token, opened, displayed?.options.taskMode == true,
              displayed?.readOnly == false, !writingPaused, !opening else {
            teardown()
            return
        }
        _Concurrency.Task { [self] in
            defer { teardown() }
            do { try await capture(token: token, freeze: true) }
            catch { onIssue?(error.localizedDescription) }
        }
    }

    /// Release message handlers, monitors, closures, and WebContent DOM memory
    /// when a compact TipTap editor is dismantled from the view hierarchy.
    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        ready = false
        opened = false
        opening = false
        token = nil
        desired = nil
        displayed = nil
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
            self.scrollMonitor = nil
        }
        paletteSubscription?.cancel()
        paletteSubscription = nil
        reminderPanel?.dismiss()
        reminderPanel = nil
        referenceActions.removeAll()
        onChange = { _ in }
        displayedChange = { _ in }
        onEscape = nil
        onLeftEdge = nil
        onEditingChanged = nil
        onOpenLink = nil
        onHeight = nil
        onIssue = nil
        taskActions = nil
        formatting = nil
        stopLoading()
        configuration.userContentController.removeScriptMessageHandler(forName: "tipTapNotes")
        configuration.userContentController.removeAllUserScripts()
        navigationDelegate = nil
        loadHTMLString("", baseURL: nil)
        TipTapCompactEditorRegistry.shared.changed()
    }

    func endEditing() {
        if ownsFirstResponder { window?.makeFirstResponder(nil) }
    }

    func pauseForHandoff() async throws {
        guard permitsEditing, let token else { return }
        try await capture(token: token, freeze: true)
        if self.token == token { writingPaused = true; endEditing() }
    }

    func resumeAfterHandoff() {
        guard opened, writingPaused, displayed?.readOnly == false, let token else { return }
        writingPaused = false
        send("resumeEditing", ["token": token])
    }

    func focus(_ position: Focus) {
        guard let id = desired?.id else { return }
        guard id == presentedID, let window else {
            focusRequest = (id, position)
            return
        }
        focusRequest = nil
        window.makeFirstResponder(self)
        perform(position.rawValue)
    }

    func focusEditor() { focus(.current) }

    func perform(_ command: String) {
        guard let token, opened else { return }
        if command == "toggleToolbar", usesNativeToolbar {
            if permitsEditing, let key = displayed?.options.toolbarPreferenceKey {
                TipTapFormattingToolbarPreference.toggle(key)
            }
            return
        }
        send("command", ["name": command, "token": token])
    }

    func performFormatting(_ action: TipTapFormattingAction) {
        guard permitsEditing, usesNativeToolbar, let token, let window else { return }
        if action.focusesBody && !hasEditorFocus { window.makeFirstResponder(self) }
        send("toolbarAction", action.packet(token: token))
    }

    func pasteMatchingStyle() {
        guard permitsEditing, let token, let text = NSPasteboard.general.string(forType: .string) else { return }
        send("command", ["name": "pasteMatchingStyle", "token": token, "text": text])
    }

    func selection() async throws -> String? {
        guard opened, let token else { return nil }
        let text = try await call("compactSelection", ["token": token]) as? String
        return self.token == token ? text : nil
    }

    func insertLink(_ url: URL, label: String) async throws -> Bool {
        guard permitsEditing, let token else { return false }
        return try await call("insertCompactLink", ["token": token, "href": url.absoluteString, "label": label]) as? Bool == true
    }

    func flush() async throws {
        guard permitsEditing, let token else { return }
        try await capture(token: token, freeze: false)
    }

    private func capture(token: String, freeze: Bool) async throws {
        let snapshot = try await call("capture", ["token": token, "freeze": freeze])
        if let snapshot = snapshot as? [String: Any] { try accept(snapshot, outgoing: freeze) }
    }

    func replaceDocument(_ document: NativeDocument) async throws -> Bool {
        let originalToken = token
        try await flush()
        guard permitsEditing, let token, token == originalToken else { return false }
        let body = try object(LegacyQuillToTipTapMigrator.compactDocument(document))
        guard let updated = try await call("replaceCompact", ["token": token, "expectedRevision": revision, "document": body])
            as? [String: Any], self.token == token else { return false }
        try accept(updated)
        return true
    }

    private func object(_ node: TipTapNoteNode) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(node))
    }

    private func accept(_ body: [String: Any], outgoing: Bool = false, commit: ((NativeDocument) -> Void)? = nil) throws {
        guard body["token"] as? String == token, let displayed, displayed.readOnly == false,
              outgoing || permitsEditing && displayed.document == desired?.document,
              (body["revision"] as? Int ?? 0) > revision else { return }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: body))
        revision = snapshot.revision
        let document = snapshot.document.nativeBody()
        guard document != displayed.document else { return }
        self.displayed?.document = document
        if desired?.id == displayed.id && desired?.document == displayed.document { desired?.document = document }
        if let commit { commit(document) }
        else { displayedChange(document) }
    }

    private func receive(_ body: [String: Any]) {
        guard let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            ready = true
            paletteSubscription = TipTapRecentFormattingColors.shared.$items.sink { [weak self] items in
                self?.send("paletteRecents", ["items": items])
            }
            synchronize()
        case "copy":
            if let text = body["text"] as? String {
                NSPasteboard.general.clearContents()
                _ = NSPasteboard.general.setString(text, forType: .string)
            }
        case "openLink":
            if let raw = body["url"] as? String, let url = URL(string: raw) { openLink(url) }
        default:
            guard let token, body["token"] as? String == token, displayed?.id == desired?.id else { return }
            receive(type, body: body, token: token)
        }
    }

    private func receive(_ type: String, body: [String: Any], token: String) {
        switch type {
        case "change":
            do { try accept(body) }
            catch { onIssue?(error.localizedDescription) }
        case "height":
            if let height = body["height"] as? Double, height > 0 { onHeight?(height) }
        case "caret":
            if let top = body["top"] as? Double, let bottom = body["bottom"] as? Double, bottom > top {
                pendingCaret = CGRect(x: 0, y: top, width: 1, height: bottom - top)
                revealCaret()
            }
        case "scrollRegions":
            internalScrollRegions = (body["rects"] as? [[Double]] ?? []).compactMap { rect in
                guard rect.count == 4 else { return nil }
                return CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3])
            }
        case "escape":
            onEscape?()
        case "leftEdge":
            onLeftEdge?()
        case "historyState":
            canUndo = body["canUndo"] as? Bool == true
            canRedo = body["canRedo"] as? Bool == true
            TipTapCompactEditorRegistry.shared.changed()
        case "formatState", "formatPalette":
            if usesNativeToolbar, let id = displayed?.id { formatting?.receive(body, for: id) }
        case "rememberPalette":
            TipTapRecentFormattingColors.shared.remember(body)
        case "bodyFocus":
            bodyFocused = body["focused"] as? Bool == true
            onEditingChanged?(bodyFocused)
            TipTapCompactEditorRegistry.shared.changed()
        case "pastePlain":
            pasteMatchingStyle()
        case "chooseImage", "chooseFiles", "importImages", "importFiles":
            if permitsEditing { importMedia(type, body: body, token: token) }
        case "previewFile", "revealFile":
            guard let name = body["storedName"] as? String, let url = files.attachmentURL(for: name) else { return }
            if type == "previewFile" { filePreview.show(url, title: body["name"] as? String) }
            else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        case "fileTransferTooLarge":
            onIssue?(TipTapNoteAssets.Failure.fileTransferTooLarge.localizedDescription)
        default:
            receiveTask(type, body: body, token: token)
        }
    }

    private func openLink(_ url: URL) {
        if onOpenLink?(url) == true { return }
        if taskActions?.openLink(url.absoluteString) == true { return }
        if let scheme = url.scheme?.lowercased(), ["http", "https", "mailto", "file"].contains(scheme) {
            NSWorkspace.shared.open(url)
        }
    }

    private func receiveTask(_ type: String, body: [String: Any], token: String) {
        guard permitsEditing, displayed?.options.taskMode == true, let actions = taskActions else { return }
        switch type {
        case "taskCommand":
            switch body["command"] as? String {
            case "task.child": withTaskEdit(token) { $0.createChild() }
            case "task.tags": withTaskEdit(token) { $0.openTags() }
            case "task.relation": withTaskEdit(token) { $0.openRelation() }
            case "task.diagram": withTaskEdit(token) { [weak self] _ in self?.presentDiagram() }
            default: break
            }
        case "taskTags", "taskLists", "searchLinks":
            guard let request = body["request"] as? Int, let query = body["query"] as? String else { return }
            let items: [[String: String]]
            if type == "searchLinks" { items = actions.searchLinks(query) }
            else {
                let names = type == "taskTags" ? actions.availableTags() : actions.availableLists()
                items = names.lazy.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
                    .prefix(12).map { ["name": $0] }
            }
            send("linkResults", ["token": token, "request": request, "items": items])
        case "taskAddTag", "taskMoveList":
            guard let name = body["name"] as? String else { return }
            withTaskEdit(token) { if type == "taskAddTag" { $0.addTag(name) } else { $0.moveToList(name) } }
        case "openChecklistReminder":
            showReminder(body, token: token, actions: actions)
        case "taskChooseFiles":
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = true
            if let window {
                panel.beginSheetModal(for: window) { [weak self] result in
                    guard result == .OK, self?.token == token, self?.permitsEditing == true else { return }
                    actions.pasteFiles(panel.urls)
                }
            }
        case "taskPasteFiles":
            importTaskFiles(body["files"] as? [[String: String]] ?? [], actions: actions)
        case "referenceHistory":
            let edits = (body["references"] as? [[String: Any]] ?? []).compactMap { value -> ((NativeDocument) -> Void)? in
                guard let id = (value["id"] as? String).flatMap(UUID.init(uuidString:)), let pair = referenceActions[id] else { return nil }
                return value["present"] as? Bool == true ? pair.commit : pair.undo
            }
            do { try accept(body, commit: edits.last) }
            catch { onIssue?(error.localizedDescription) }
        case "aiSelection":
            if displayed?.options.aiSelection == true { AISelectionWindowController.shared.present(editor: self, packet: body) }
        case "editDiagram":
            if let id = (body["id"] as? String).flatMap(UUID.init(uuidString:)) { presentDiagram(id: id) }
        default: break
        }
    }

    private func withTaskEdit(_ token: String, action: @escaping (TaskEditorHostActions) -> Void) {
        _Concurrency.Task { [weak self] in
            guard let self else { return }
            do {
                try await flush()
                if self.token == token, permitsEditing, let taskActions { action(taskActions) }
            } catch { onIssue?(error.localizedDescription) }
        }
    }

    private func showReminder(_ body: [String: Any], token: String, actions: TaskEditorHostActions) {
        guard displayed?.options.checklistReminders == true,
              let id = (body["id"] as? String).flatMap(UUID.init(uuidString:)), let window,
              let rect = body["rect"] as? [String: CGFloat], let x = rect["x"], let top = rect["y"],
              let width = rect["width"], let height = rect["height"] else { return }
        let anchor = window.convertToScreen(convert(NSRect(x: x, y: isFlipped ? top : bounds.height - top - height,
                                                           width: width, height: height), to: nil))
        withTaskEdit(token) { [weak self, weak window] _ in
            guard let self, let window, let block = displayed?.document.blocks.first(where: { $0.id == id }) else { return }
            reminderPanel?.dismiss()
            reminderPanel = ChecklistItemReminderPanel(anchor: anchor, owner: window, now: actions.clock(), calendar: actions.calendar,
                current: block.checklist?.reminderAt, notice: actions.checklistReminderNotice(), onSelect: { [weak self] date in
                    self?.setReminder(id, date: date, token: token, actions: actions)
                }, onDismiss: { [weak self] in self?.reminderPanel = nil })
        }
    }

    private func setReminder(_ id: UUID, date: Date?, token: String, actions: TaskEditorHostActions) {
        _Concurrency.Task { [weak self] in
            guard let self else { return }
            do {
                try await flush()
                guard self.token == token, permitsEditing else { return }
                let value: Any = date.map { $0.timeIntervalSinceReferenceDate as Any } ?? NSNull()
                guard let updated = try await call("setTaskReminder", ["token": token, "id": id.uuidString, "reminderAt": value])
                        as? [String: Any] else { return }
                try accept(updated, commit: { actions.commitReminder(id, date, $0) })
            } catch { onIssue?(error.localizedDescription) }
        }
    }

    private func importTaskFiles(_ payloads: [[String: String]], actions: TaskEditorHostActions) {
        guard !payloads.isEmpty else { return }
        guard TipTapNoteAssets.fileTransferFits(payloads) else {
            onIssue?(TipTapNoteAssets.Failure.fileTransferTooLarge.localizedDescription)
            return
        }
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("workfollow-task-paste-\(UUID())", isDirectory: true)
        defer { try? fm.removeItem(at: directory) }
        do {
            let urls = try payloads.enumerated().map { index, item -> URL in
                let name = ((item["name"] ?? "附件") as NSString).lastPathComponent
                guard !name.isEmpty, name != ".", name != "..",
                      let encoded = item["data"], let data = Data(base64Encoded: encoded) else { throw TipTapNoteAssets.Failure.invalidFile }
                let folder = directory.appendingPathComponent(String(index), isDirectory: true)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let path = folder.appendingPathComponent(name)
                try data.write(to: path, options: .atomic)
                return path
            }
            actions.pasteFiles(urls)
        } catch { onIssue?(error.localizedDescription) }
    }

    func insertReference(_ reference: EditorReference, commit: @escaping (NativeDocument) -> Void,
                         undoCommit: @escaping (NativeDocument) -> Void) -> Bool {
        guard permitsEditing, displayed?.options.taskMode == true, let token else { return false }
        let id = UUID()
        referenceActions[id] = (commit, undoCommit)
        _Concurrency.Task { [weak self] in
            guard let self else { return }
            do {
                try await flush()
                guard permitsEditing, self.token == token,
                      let updated = try await call("insertTaskReference", ["token": token, "id": id.uuidString,
                          "href": reference.target, "label": reference.title]) as? [String: Any] else {
                    referenceActions[id] = nil
                    return
                }
                try accept(updated, commit: commit)
                if self.token == token { focus(.current) }
            } catch {
                referenceActions[id] = nil
                onIssue?(error.localizedDescription)
            }
        }
        return true
    }

    func presentDiagram(id: UUID? = nil) {
        guard permitsEditing, let token, let window else { return }
        if let diagramEditor { diagramEditor.window?.makeKeyAndOrderFront(nil); return }
        let drawing = id.flatMap { id in displayed?.document.blocks.flatMap(\.runs).compactMap(\.diagram).first { $0.id == id } }
        var updating = drawing != nil
        let controller = DrawioEditorWindowController(diagram: drawing, onSave: { [weak self] diagram in
            guard let self, self.token == token, permitsEditing else { return false }
            do {
                let data = try JSONSerialization.jsonObject(with: JSONEncoder().encode(diagram))
                guard let updated = try await call("saveTaskDiagram", ["token": token, "drawing": data, "id": diagram.id.uuidString,
                                                                       "title": diagram.title, "updating": updating]) as? [String: Any] else { return false }
                try accept(updated)
                updating = true
                return true
            } catch { onIssue?(error.localizedDescription); return false }
        }, onClose: { [weak self] in self?.diagramEditor = nil })
        diagramEditor = controller
        controller.present(asSheetOf: window)
    }

    private func revealCaret() {
        guard let caret = pendingCaret, caret.maxY <= bounds.height, let scroll = enclosingScrollView else { return }
        pendingCaret = nil
        let y = isFlipped ? caret.minY : bounds.height - caret.maxY
        let target = CGRect(x: 0, y: y, width: 1, height: caret.height).insetBy(dx: 0, dy: -6)
        if target.minY < visibleRect.minY || target.maxY > visibleRect.maxY {
            let clip = scroll.contentView
            clip.scrollToVisible(convert(target, to: clip))
        }
    }

    private func importMedia(_ type: String, body: [String: Any], token: String) {
        guard let request = body["request"] as? String else { return }
        let image = type == "chooseImage" || type == "importImages"
        let key = image ? "images" : "files"
        let finish: ([URL]) -> Void = { [weak self] urls in
            guard let self, self.token == token, permitsEditing else { return }
            var result: [[String: Any]] = []
            do {
                if type.hasPrefix("choose") {
                    for url in urls {
                        if image { result.append(try files.saveImage(Data(contentsOf: url), name: url.lastPathComponent)) }
                        else { result.append(try files.saveFile(from: url).payload) }
                    }
                } else {
                    let payloads = body[key] as? [[String: String]] ?? []
                    if !image, !TipTapNoteAssets.fileTransferFits(payloads) { throw TipTapNoteAssets.Failure.fileTransferTooLarge }
                    for item in payloads {
                        guard let encoded = item["data"], let data = Data(base64Encoded: encoded) else { continue }
                        if image { result.append(try files.saveImage(data, name: item["name"] ?? "图片")) }
                        else { result.append(try files.saveFile(data, name: item["name"] ?? "附件").payload) }
                    }
                }
            } catch { onIssue?(error.localizedDescription) }
            send(image ? "imagesImported" : "filesImported", ["token": token, "request": request, key: result])
        }
        if type.hasPrefix("choose") {
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = true
            if image { panel.allowedContentTypes = [.image] }
            if let window { panel.beginSheetModal(for: window) { finish($0 == .OK ? panel.urls : []) } }
            else { panel.begin { finish($0 == .OK ? panel.urls : []) } }
        } else { finish([]) }
    }

    func call(_ name: String, _ payload: [String: Any] = [:]) async throws -> Any? {
        try await callAsyncJavaScript("return await window.tipTapNotes[name](payload);",
            arguments: ["name": name, "payload": payload], in: nil, contentWorld: .page)
    }

    private func send(_ name: String, _ payload: [String: Any]) {
        guard !isTornDown else { return }
        callAsyncJavaScript("window.tipTapNotes[name](payload);", arguments: ["name": name, "payload": payload],
                            in: nil, in: .page, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if isTornDown, action.request.url?.absoluteString == "about:blank" {
            decisionHandler(.allow)
            return
        }
        decisionHandler(action.request.url == entry ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        token = nil
        opened = false
        opening = false
        ready = false
        TipTapCompactEditorRegistry.shared.changed()
        reload()
    }
}
