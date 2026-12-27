import AppKit
import Combine
import SwiftUI

/// A document keeps its own editor even when the main workspace changes selection.
enum FloatingEditorID: Hashable {
    case task(UUID)
    case note(UUID)

    var documentID: UUID {
        switch self {
        case .task(let id), .note(let id): return id
        }
    }

    var frameAutosaveName: String {
        switch self {
        case .task: return "WorkFollowFloatingTask"
        case .note: return "WorkFollowFloatingNote"
        }
    }
}

/// Window policy shared by task and note adapters. Stores retain responsibility
/// for document transactions, undo and persistence.
@MainActor
final class FloatingEditorWindowController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = FloatingEditorWindowController()
    static let defaultSize = NSSize(width: 440, height: 600)
    static let minimumSize = NSSize(width: 340, height: 380)

    @Published private(set) var openIDs: Set<FloatingEditorID> = []
    private var panels: [FloatingEditorID: FloatingEditorPanel] = [:]
    private var closeActions: [FloatingEditorID: () -> Void] = [:]
    private var closingIDs: Set<FloatingEditorID> = []

    func panel(for id: FloatingEditorID) -> FloatingEditorPanel? { panels[id] }

    func open<Content: View>(id: FloatingEditorID, title: String,
                             appearance: NativeAppearance = .system,
                             onClose: @escaping () -> Void = {},
                             @ViewBuilder content: (FloatingEditorPanel) -> Content) {
        if panels[id] != nil {
            bringToFront(id)
            return
        }
        let panel = FloatingEditorPanel(id: id, title: title)
        panel.delegate = self
        installFrame(for: panel)
        panel.appearance = resolve(appearance)
        let hosting = NSHostingView(rootView: AnyView(content(panel).workfollowNativeTheme()))
        hosting.sizingOptions = []
        panel.contentView = hosting
        panels[id] = panel
        closeActions[id] = onClose
        openIDs.insert(id)
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func bringToFront(_ id: FloatingEditorID) {
        guard let panel = panels[id] else { return }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if case .task = id { panel.editorHandle.focusEditor() }
    }

    func close(_ id: FloatingEditorID) {
        guard !closingIDs.contains(id) else { return }
        panels[id]?.close()
    }

    @discardableResult
    func rekey(from oldID: FloatingEditorID, to newID: FloatingEditorID) -> Bool {
        guard oldID != newID, !closingIDs.contains(oldID),
              let panel = panels[oldID], panels[newID] == nil else { return false }
        panels.removeValue(forKey: oldID)
        panels[newID] = panel
        if let action = closeActions.removeValue(forKey: oldID) {
            closeActions[newID] = action
        }
        panel.editorID = newID
        openIDs.remove(oldID)
        openIDs.insert(newID)
        return true
    }

    func closeAll() {
        for id in Array(panels.keys) { close(id) }
    }

    func applyAppearance(_ appearance: NativeAppearance, to ids: Set<FloatingEditorID>) {
        for id in ids { panels[id]?.appearance = resolve(appearance) }
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? FloatingEditorPanel,
              panels[panel.editorID] === panel,
              closingIDs.insert(panel.editorID).inserted else { return }
        let id = panel.editorID
        panel.makeFirstResponder(nil)
        // 适配层在这里收回临时撑开的宽度（如笔记浮窗的 AI 右扩），
        // 否则 Cmd+W 关窗会把撑宽后的尺寸写进窗口位置记忆。
        panel.onWillClose?()
        panel.onWillClose = nil
        panel.saveBeforeClose = nil
        panel.saveOnResignKey = nil
        panel.saveFrame(usingName: id.frameAutosaveName)
        panels[id] = nil
        let onClose = closeActions.removeValue(forKey: id)
        openIDs.remove(id)
        closingIDs.remove(id)
        // Release the hosting tree immediately so NSViewRepresentable.dismantleNSView
        // tears down any embedded WKWebView and reclaims WebContent memory right away.
        panel.editorHandle.webView = nil
        panel.contentView = nil
        panel.delegate = nil
        // A callback can mutate the store and publish a revision; unregister the
        // editor first so that the revision cannot re-enter a closing window.
        onClose?()
    }

    private func resolve(_ appearance: NativeAppearance) -> NSAppearance? {
        switch appearance {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    private func installFrame(for panel: FloatingEditorPanel) {
        let name = panel.editorID.frameAutosaveName
        panel.setFrameAutosaveName(name)
        if !panel.setFrameUsingName(name) {
            let size = Self.defaultSize
            let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            let visible = screen?.visibleFrame ?? NSRect(origin: .zero, size: size)
            panel.setFrame(NSRect(x: visible.midX - size.width / 2,
                                  y: visible.midY - size.height / 2 + 40,
                                  width: size.width, height: size.height), display: false)
        }
        var origin = panel.frame.origin
        while panels.values.contains(where: {
            abs($0.frame.minX - origin.x) < 1 && abs($0.frame.minY - origin.y) < 1
        }) {
            origin.x += 26
            origin.y -= 26
        }
        panel.setFrameOrigin(origin)
        guard let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(panel.frame) })
                ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        var frame = panel.frame
        frame.size.width = min(max(frame.width, Self.minimumSize.width), visible.width)
        frame.size.height = min(max(frame.height, Self.minimumSize.height), visible.height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        panel.setFrame(frame, display: false)
        // 位置在关闭时手动保存；关掉 AppKit 的自动保存，AI 右扩这类临时尺寸
        // 才不会在下次打开时被当成用户设置的窗口大小。
        panel.setFrameAutosaveName("")
    }
}

final class FloatingEditorPanel: NSPanel {
    fileprivate(set) var editorID: FloatingEditorID
    lazy var editorHandle = TipTapCompactHandle()
    /// 关闭前由适配层收回临时窗口尺寸。
    var onWillClose: (() -> Void)?
    var saveBeforeClose: (() async -> Bool)?
    var saveOnResignKey: (() async -> Void)?
    private var resignSave: _Concurrency.Task<Void, Never>?
    private var waitingToClose = false

    init(id: FloatingEditorID, title: String) {
        self.editorID = id
        super.init(contentRect: NSRect(origin: .zero, size: FloatingEditorWindowController.defaultSize),
                   styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        self.title = title
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        becomesKeyOnlyIfNeeded = false
        minSize = FloatingEditorWindowController.minimumSize
        backgroundColor = NSColor(WFColors.content)
        hasShadow = true
        animationBehavior = .utilityWindow
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not intended") }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func resignKey() {
        super.resignKey()
        guard let saveOnResignKey, !waitingToClose else { return }
        resignSave?.cancel()
        resignSave = _Concurrency.Task {
            do { try await _Concurrency.Task.sleep(for: .milliseconds(120)) }
            catch { return }
            await saveOnResignKey()
        }
    }

    override func close() {
        guard let saveBeforeClose else { super.close(); return }
        guard !waitingToClose else { return }
        waitingToClose = true
        resignSave?.cancel()
        _Concurrency.Task { [weak self] in
            let saved = await saveBeforeClose()
            guard let self else { return }
            if saved { finishClose() }
            waitingToClose = false
        }
    }

    private func finishClose() { super.close() }

    override func performClose(_ sender: Any?) { close() }
}
