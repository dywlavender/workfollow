import AppKit
import SwiftUI

/// Esc 的注册名次：同一个窗口里"更具体"的处理者先拿到 Esc。
///
/// 注意这个数字**不是层数**，而是同窗口内的竞争排序——子卡是独立 `NSPanel`，
/// 各自在自己的窗口注册，不参与父窗口的排名。以前这里散着裸数字（1 / 2 / 4），
/// 谁也说不清为什么是 4；现在改成有名字的名次。
enum PopupEscapeRank {
    /// 呈现壳自己的兜底关闭。
    static let shell = 1
    /// 嵌在壳里的面板（标签选择、属性面板等）。
    static let embedded = 2
    /// 日程面板的状态机：它知道"先弹哪一层"，必须压过壳的兜底关闭。
    static let schedule = 4
}

/// 注册表只报告"为什么要求收起"，关不关由注册方按自己的窗口语义决定。
/// 瞬态弹层通常一律关闭；有持续状态的会话窗可以忽略应用失焦。
enum PopupDismissReason {
    case outsideClick       // 本应用内点击弹层以外
    case keyWindowChanged   // key window 转到别的窗口族
    case appDeactivated     // 应用失焦 / 点击其它 App
    case siblingOpened      // 同窗口族里打开了另一条分支
}

/// Presentation-only ownership. Outside clicks are observed; a matching context
/// target consumes its right-click before normal view dispatch.
/// A child taking key focus is still inside its owner's window family.
@MainActor
final class PopupInteractionRegistry {
    static let shared = PopupInteractionRegistry()
    private struct Entry {
        weak var window: NSWindow?
        let contains: (NSEvent) -> Bool
        let dismiss: (PopupDismissReason) -> Void
    }
    private var entries: [UUID: Entry] = [:]
    private struct ContextEntry {
        weak var view: NSView?
        let contains: (CGPoint) -> Bool
        let show: (CGPoint) -> Void
    }
    private var contextEntries: [UUID: ContextEntry] = [:]
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var observers: [NSObjectProtocol] = []

    func register(window: NSWindow, contains: @escaping (NSEvent) -> Bool,
                  dismiss: @escaping (PopupDismissReason) -> Void) -> UUID {
        let id = UUID()
        entries[id] = Entry(window: window, contains: contains, dismiss: dismiss)
        startObservingIfNeeded()
        return id
    }

    func registerContext(view: NSView, contains: @escaping (CGPoint) -> Bool = { _ in true },
                         show: @escaping (CGPoint) -> Void) -> UUID {
        let id = UUID()
        contextEntries[id] = ContextEntry(view: view, contains: contains, show: show)
        startObservingIfNeeded()
        return id
    }

    func unregisterContext(_ id: UUID) {
        contextEntries.removeValue(forKey: id)
        stopObservingIfUnused()
    }

    private func startObservingIfNeeded() {
        if localMonitor == nil {
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard let self else { return event }
                _ = self.routeMouseDown(event)
                return self.showContextMenu(for: event) ? nil : event
            }
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
                self?.dismissAll(reason: .appDeactivated)
            }
            observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                object: NSApp, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismissAll(reason: .appDeactivated) }
            })
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                object: nil, queue: .main) { [weak self] notification in
                MainActor.assumeIsolated {
                    self?.dismissOutsideFamily(of: notification.object as? NSWindow)
                }
            })
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                object: nil, queue: .main) { [weak self] _ in
                // Key transfer is not complete during didResignKey. Inspect the
                // resulting key window, not the transient nil between siblings.
                DispatchQueue.main.async { self?.dismissOutsideFamily(of: NSApp.keyWindow) }
            })
        }
    }

    func unregister(_ id: UUID) {
        entries.removeValue(forKey: id)
        stopObservingIfUnused()
    }

    private func stopObservingIfUnused() {
        guard entries.isEmpty, contextEntries.isEmpty else { return }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        localMonitor = nil; globalMonitor = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    /// Keep ancestors of a nested picker; close sibling branches, including
    /// programmatic/keyboard openings which have no outside mouse-down event.
    func dismissOtherBranches(presentingFrom source: NSWindow?) {
        let outside = entries.values.filter { entry in
            guard let candidate = entry.window else { return false }
            var ancestor = source
            while let window = ancestor {
                if candidate === window { return false }
                ancestor = window.parent
            }
            return true
        }
        outside.forEach { $0.dismiss(.siblingOpened) }
    }

    @discardableResult
    func showContextMenu(for event: NSEvent) -> Bool {
        guard event.type == .rightMouseDown else { return false }
        let targets = contextEntries.values.filter { entry in
            guard let view = entry.view, view.window === event.window,
                  !view.isHiddenOrHasHiddenAncestor, view.window?.isVisible == true else { return false }
            // An unclipped AppKit view can report an ancestor-sized visibleRect.
            // Visibility alone is not a hit region: a sidebar row must not claim
            // right-clicks in the task list or elsewhere in the same window.
            let point = view.convert(event.locationInWindow, from: nil)
            return view.bounds.intersection(view.visibleRect).contains(point) && entry.contains(point)
        }
        // Nested rows win over their containing group; only one menu opens.
        let target = targets.min {
            let lhs = $0.view.map { $0.bounds.intersection($0.visibleRect).size } ?? .zero
            let rhs = $1.view.map { $0.bounds.intersection($0.visibleRect).size } ?? .zero
            return lhs.width * lhs.height < rhs.width * rhs.height
        }
        guard let target, let view = target.view else { return false }
        dismissOtherBranches(presentingFrom: view.window)
        target.show(view.convert(event.locationInWindow, from: nil))
        return true
    }

    func routeMouseDown(_ event: NSEvent) -> NSEvent {
        let outside = entries.values.filter { $0.window != nil && !$0.contains(event) }
        outside.forEach { $0.dismiss(.outsideClick) }
        return event
    }

    /// 把收起原因报给每个注册方；默认用于应用失焦 / 点击其它 App。
    func dismissAll(reason: PopupDismissReason = .appDeactivated) {
        let current = Array(entries.values)
        current.forEach { $0.dismiss(reason) }
    }

    func dismissOutsideFamily(of keyWindow: NSWindow?) {
        func root(_ window: NSWindow) -> NSWindow {
            var result = window
            while let parent = result.parent { result = parent }
            return result
        }
        // 没有 key window 通常是应用失焦，与 didResignActive 同一类原因。
        let reason: PopupDismissReason = keyWindow == nil ? .appDeactivated : .keyWindowChanged
        let outside = entries.values.filter { entry in
            guard let window = entry.window else { return true }
            guard let keyWindow else { return true }
            return root(window) !== root(keyWindow)
        }
        outside.forEach { $0.dismiss(reason) }
    }
}

/// One event monitor, explicit window ownership, and deepest layer first.
/// This routes presentation only; drafts and commit decisions remain in the caller.
@MainActor
final class PopupEscapeRegistry {
    static let shared = PopupEscapeRegistry()
    private struct Entry {
        weak var view: NSView?
        let depth: Int
        let presentingWindow: () -> NSWindow?
        let action: () -> Void
    }
    private var entries: [(UUID, Entry)] = []
    private var monitor: Any?

    func register(view: NSView, depth: Int, presentingWindow: @escaping () -> NSWindow? = { nil }, action: @escaping () -> Void) -> UUID {
        let id = UUID()
        entries.append((id, Entry(view: view, depth: depth, presentingWindow: presentingWindow, action: action)))
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53, self?.route(eventWindow: event.window) == true else { return event }
                return nil
            }
        }
        return id
    }

    func unregister(_ id: UUID) {
        entries.removeAll { $0.0 == id || $0.1.view == nil }
        if entries.isEmpty, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    @discardableResult
    func route(eventWindow: NSWindow?) -> Bool {
        guard let eventWindow, NSApp.modalWindow == nil,
              eventWindow.attachedSheet == nil else { return false }
        // A local event monitor runs before NSTextView.cancelOperation. Do not
        // close a child picker while its presenter input method owns Escape.
        if let input = eventWindow.firstResponder as? NSTextInputClient, input.hasMarkedText() {
            return false
        }
        let candidates = entries.enumerated().filter { _, pair in
            guard let view = pair.1.view, let owner = view.window,
                  owner.isVisible, owner.attachedSheet == nil,
                  !view.isHiddenOrHasHiddenAncestor else { return false }
            var ancestor: NSWindow? = owner
            while let window = ancestor {
                if eventWindow === window { return true }
                ancestor = window.parent
            }
            return eventWindow === pair.1.presentingWindow()
        }
        func windowDepth(_ view: NSView?) -> Int {
            var depth = 0
            var window = view?.window?.parent
            while let owner = window { depth += 1; window = owner.parent }
            return depth
        }
        let winner = candidates.max {
            let lhsWindowDepth = windowDepth($0.element.1.view)
            let rhsWindowDepth = windowDepth($1.element.1.view)
            if lhsWindowDepth != rhsWindowDepth { return lhsWindowDepth < rhsWindowDepth }
            return $0.element.1.depth == $1.element.1.depth
                ? $0.offset < $1.offset : $0.element.1.depth < $1.element.1.depth
        }
        guard let winner else { return false }
        winner.element.1.action()
        return true
    }
}

struct PopupEscapeRouter: NSViewRepresentable {
    @Environment(\.popupPresentingWindow) private var presentingWindow
    var depth = 1
    let onEscape: () -> Void
    final class Coordinator {
        var action: () -> Void
        var registration: UUID?
        init(action: @escaping () -> Void) { self.action = action }
    }
    func makeCoordinator() -> Coordinator { Coordinator(action: onEscape) }
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.registration = PopupEscapeRegistry.shared.register(view: view, depth: depth, presentingWindow: { [weak presentingWindow] in presentingWindow?.window }) { [weak coordinator] in
            coordinator?.action()
        }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.action = onEscape }
    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let id = coordinator.registration { PopupEscapeRegistry.shared.unregister(id) }
        coordinator.registration = nil
    }
}

/// A native Popover is not guaranteed to expose its presenter via NSWindow.parent.
/// Capture that relationship at the presentation boundary instead of guessing from keyWindow.
final class PopupPresentingWindow: ObservableObject {
    weak var window: NSWindow?
}

private struct PopupPresentingWindowKey: EnvironmentKey {
    static let defaultValue: PopupPresentingWindow? = nil
}

extension EnvironmentValues {
    var popupPresentingWindow: PopupPresentingWindow? {
        get { self[PopupPresentingWindowKey.self] }
        set { self[PopupPresentingWindowKey.self] = newValue }
    }
}

struct PopupPresentingWindowReader: NSViewRepresentable {
    let owner: PopupPresentingWindow
    final class Reader: NSView {
        weak var owner: PopupPresentingWindow?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            owner?.window = window
        }
    }
    func makeNSView(context: Context) -> Reader {
        let view = Reader()
        view.owner = owner
        return view
    }
    func updateNSView(_ nsView: Reader, context: Context) { owner.window = nsView.window }
}
