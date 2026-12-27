import AppKit
import SwiftUI

enum NoteSwipeDirection: Equatable {
    case back
    case forward

    var visitOffset: Int {
        switch self {
        case .back: return -1
        case .forward: return 1
        }
    }
}

struct NoteSwipeVisualState: Equatable {
    let direction: NoteSwipeDirection
    let progress: CGFloat
    let armed: Bool
    let targetTitle: String
}

/// 纯状态机：负责区分垂直滚动与水平翻页滑动、方向归一化、阈值提交与防抖。
final class NoteSwipeGestureMachine {
    struct StepResult: Equatable {
        let consumeEvent: Bool
        let visual: NoteSwipeVisualState?
        let crossedArmThreshold: Bool
    }

    private enum Axis {
        case undecided
        case horizontal
        case vertical
    }

    static let axisLockDistance: CGFloat = 10
    static let horizontalRatio: CGFloat = 1.75
    static let commitThreshold: CGFloat = 68
    static let cooldownInterval: TimeInterval = 0.28

    private var axis: Axis = .undecided
    private var accumulatedX: CGFloat = 0
    private var accumulatedY: CGFloat = 0
    private var armed = false
    private var activeDirection: NoteSwipeDirection?
    private var lastCommitTime: TimeInterval = -.infinity

    func reset() {
        axis = .undecided
        accumulatedX = 0
        accumulatedY = 0
        armed = false
        activeDirection = nil
    }

    func handleBegan(now: TimeInterval) {
        reset()
        if now - lastCommitTime < Self.cooldownInterval {
            axis = .vertical
        }
    }

    /// 将 macOS 的 `scrollingDeltaX` 统一映射为物理手指水平位移：
    /// 手指向右滑（`> 0`）= 返回上一页（与 Safari / Finder 保持一致）；
    /// 手指向左滑（`< 0`）= 前进下一页。
    static func normalizedFingerDeltaX(deltaX: CGFloat, isDirectionInvertedFromDevice: Bool) -> CGFloat {
        isDirectionInvertedFromDevice ? deltaX : -deltaX
    }

    func handleChanged(
        deltaX: CGFloat,
        deltaY: CGFloat,
        isDirectionInvertedFromDevice: Bool,
        canNavigate: (NoteSwipeDirection) -> Bool,
        targetTitle: (NoteSwipeDirection) -> String?,
        now: TimeInterval
    ) -> StepResult {
        if now - lastCommitTime < Self.cooldownInterval {
            return StepResult(consumeEvent: false, visual: nil, crossedArmThreshold: false)
        }
        if axis == .vertical {
            return StepResult(consumeEvent: false, visual: nil, crossedArmThreshold: false)
        }

        let fingerX = Self.normalizedFingerDeltaX(
            deltaX: deltaX,
            isDirectionInvertedFromDevice: isDirectionInvertedFromDevice
        )
        accumulatedX += fingerX
        accumulatedY += deltaY

        if axis == .undecided {
            let absX = abs(accumulatedX)
            let absY = abs(accumulatedY)
            guard absX + absY >= Self.axisLockDistance else {
                return StepResult(consumeEvent: false, visual: nil, crossedArmThreshold: false)
            }
            if absX > absY * Self.horizontalRatio {
                axis = .horizontal
            } else {
                axis = .vertical
                return StepResult(consumeEvent: false, visual: nil, crossedArmThreshold: false)
            }
        }

        guard abs(accumulatedX) > 2 else {
            armed = false
            activeDirection = nil
            return StepResult(consumeEvent: true, visual: nil, crossedArmThreshold: false)
        }

        let direction: NoteSwipeDirection = accumulatedX > 0 ? .back : .forward
        guard canNavigate(direction) else {
            armed = false
            activeDirection = nil
            return StepResult(consumeEvent: false, visual: nil, crossedArmThreshold: false)
        }

        activeDirection = direction
        let rawProgress = abs(accumulatedX) / Self.commitThreshold
        let progress = min(1.12, max(0, rawProgress))
        let nextArmed = rawProgress >= 1.0
        let crossed = nextArmed && !armed
        armed = nextArmed
        let title = targetTitle(direction) ?? (direction == .back ? "上一页" : "下一页")
        return StepResult(
            consumeEvent: true,
            visual: NoteSwipeVisualState(
                direction: direction,
                progress: progress,
                armed: nextArmed,
                targetTitle: title
            ),
            crossedArmThreshold: crossed
        )
    }

    func handleEnded(cancelled: Bool, now: TimeInterval) -> NoteSwipeDirection? {
        defer { reset() }
        guard !cancelled, axis == .horizontal, armed, let direction = activeDirection else {
            return nil
        }
        lastCommitTime = now
        return direction
    }
}

/// 笔记页专用的左右滑动前进/后退覆盖层（支持双指轻扫、三指轻扫、鼠标侧键，并自动避让横向可滚动内容）。
struct NoteSwipeNavigationModifier: ViewModifier {
    let enabled: Bool
    let canNavigate: (NoteSwipeDirection) -> Bool
    let targetTitle: (NoteSwipeDirection) -> String?
    let onNavigate: (NoteSwipeDirection) -> Void

    @State private var visualState: NoteSwipeVisualState?

    func body(content: Content) -> some View {
        content
            .background {
                NoteSwipeEventBridge(
                    enabled: enabled,
                    canNavigate: canNavigate,
                    targetTitle: targetTitle,
                    onVisualChange: { next in
                        if visualState != next {
                            visualState = next
                        }
                    },
                    onNavigate: onNavigate
                )
            }
            .overlay {
                if let visual = visualState {
                    NoteSwipeEdgeIndicator(state: visual)
                        .allowsHitTesting(false)
                }
            }
    }
}

extension View {
    func noteSwipeNavigation(
        enabled: Bool,
        canNavigate: @escaping (NoteSwipeDirection) -> Bool,
        targetTitle: @escaping (NoteSwipeDirection) -> String?,
        onNavigate: @escaping (NoteSwipeDirection) -> Void
    ) -> some View {
        modifier(NoteSwipeNavigationModifier(
            enabled: enabled,
            canNavigate: canNavigate,
            targetTitle: targetTitle,
            onNavigate: onNavigate
        ))
    }
}

/// 笔记正文、笔记动态、散落检查项共用的顶栏「‹ / ›」前后导航按钮。
struct NoteHistoryNavButtons: View {
    @ObservedObject var notes: NotesWorkspaceModel
    @ObservedObject private var visits: NoteVisitHistory
    let onMove: (Int) -> Void

    init(notes: NotesWorkspaceModel, onMove: @escaping (Int) -> Void) {
        self.notes = notes
        _visits = ObservedObject(wrappedValue: notes.visitHistory)
        self.onMove = onMove
    }

    var body: some View {
        let canBack = notes.canStepVisit(by: -1)
        let canForward = notes.canStepVisit(by: 1)
        let backTarget = notes.visitTargetTitle(by: -1)
        let forwardTarget = notes.visitTargetTitle(by: 1)
        HStack(spacing: 2) {
            Button { onMove(-1) } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(canBack ? WFColors.secondaryText : WFColors.tertiaryText.opacity(0.42))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
                    .rowHoverBackground(selected: false, cornerRadius: 6)
            }
            .buttonStyle(.plain)
            .hidesSystemFocusEffect()
            .disabled(!canBack)
            .hoverTip(backTarget.map { "返回：\($0)（⌘[ 或双指右滑）" } ?? "上一篇笔记（⌘[ 或双指右滑）")
            .accessibilityLabel("上一篇笔记")

            Button { onMove(1) } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(canForward ? WFColors.secondaryText : WFColors.tertiaryText.opacity(0.42))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
                    .rowHoverBackground(selected: false, cornerRadius: 6)
            }
            .buttonStyle(.plain)
            .hidesSystemFocusEffect()
            .disabled(!canForward)
            .hoverTip(forwardTarget.map { "前进：\($0)（⌘] 或双指左滑）" } ?? "下一篇笔记（⌘] 或双指左滑）")
            .accessibilityLabel("下一篇笔记")
        }
        .fixedSize()
    }
}

/// 边缘滑出毛玻璃指示胶囊：随手势进度平滑滑出，达阈值时主色高亮并触觉确认。
struct NoteSwipeEdgeIndicator: View {
    let state: NoteSwipeVisualState

    private var clamped: CGFloat { min(1, max(0, state.progress)) }
    private var isBack: Bool { state.direction == .back }
    private var slideOffset: CGFloat {
        let base: CGFloat = -28 + clamped * 44
        return isBack ? base : -base
    }

    var body: some View {
        HStack {
            if !isBack { Spacer(minLength: 0) }
            pill
                .offset(x: slideOffset)
                .opacity(Double(min(1, clamped * 1.45)))
                .scaleEffect(state.armed ? 1.03 : 0.96 + clamped * 0.04)
                .animation(.interactiveSpring(response: 0.16, dampingFraction: 0.82), value: state.armed)
            if isBack { Spacer(minLength: 0) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isBack ? "返回：\(state.targetTitle)" : "前进：\(state.targetTitle)")
    }

    private var pill: some View {
        HStack(spacing: 8) {
            if isBack {
                chevronBadge
                labelText
            } else {
                labelText
                chevronBadge
            }
        }
        .padding(.vertical, 7)
        .padding(.leading, isBack ? 7 : 12)
        .padding(.trailing, isBack ? 12 : 7)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(WFColors.panelFill)
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(
                            state.armed ? WFColors.accent.opacity(0.45) : WFColors.border,
                            lineWidth: state.armed ? 1 : 0.5
                        )
                }
                .shadow(color: Color.black.opacity(0.14), radius: 14, y: 4)
        }
    }

    private var chevronBadge: some View {
        Image(systemName: isBack ? "chevron.left" : "chevron.right")
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(state.armed ? WFColors.onAccent : WFColors.secondaryText)
            .frame(width: 24, height: 24)
            .background(
                state.armed ? WFColors.accent : WFColors.quickAddIdleFill,
                in: Circle()
            )
    }

    private var displayTitle: String {
        let trimmed = state.targetTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 14 else { return trimmed }
        return String(trimmed.prefix(13)) + "…"
    }

    private var labelText: some View {
        VStack(alignment: isBack ? .leading : .trailing, spacing: 1) {
            Text(isBack ? "上一页" : "下一页")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(state.armed ? WFColors.accent : WFColors.tertiaryText)
            Text(displayTitle)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(WFColors.text)
                .lineLimit(1)
        }
        .fixedSize()
    }
}

private struct NoteSwipeEventBridge: NSViewRepresentable {
    let enabled: Bool
    let canNavigate: (NoteSwipeDirection) -> Bool
    let targetTitle: (NoteSwipeDirection) -> String?
    let onVisualChange: (NoteSwipeVisualState?) -> Void
    let onNavigate: (NoteSwipeDirection) -> Void

    func makeNSView(context: Context) -> NoteSwipeHostView {
        let view = NoteSwipeHostView()
        apply(to: view)
        return view
    }

    func updateNSView(_ view: NoteSwipeHostView, context: Context) {
        apply(to: view)
    }

    static func dismantleNSView(_ view: NoteSwipeHostView, coordinator: ()) {
        view.teardown()
    }

    private func apply(to view: NoteSwipeHostView) {
        view.enabled = enabled
        view.canNavigate = canNavigate
        view.targetTitle = targetTitle
        view.onVisualChange = onVisualChange
        view.onNavigate = onNavigate
        view.syncMonitor()
    }
}

@MainActor
private final class NoteSwipeHostView: NSView {
    var enabled = true
    var canNavigate: (NoteSwipeDirection) -> Bool = { _ in false }
    var targetTitle: (NoteSwipeDirection) -> String? = { _ in nil }
    var onVisualChange: (NoteSwipeVisualState?) -> Void = { _ in }
    var onNavigate: (NoteSwipeDirection) -> Void = { _ in }

    private let machine = NoteSwipeGestureMachine()
    private var monitor: Any?
    private var trackingHorizontal = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncMonitor()
    }

    func teardown() {
        removeMonitor()
        machine.reset()
        trackingHorizontal = false
    }

    func syncMonitor() {
        guard enabled, window != nil else {
            removeMonitor()
            return
        }
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .swipe, .otherMouseUp]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        onVisualChange(nil)
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard enabled, let window, event.window === window, !isHiddenOrHasHiddenAncestor else {
            return event
        }
        guard window.attachedSheet == nil else { return event }
        let localPoint = convert(event.locationInWindow, from: nil)
        guard bounds.contains(localPoint) else {
            if trackingHorizontal && (event.phase == .ended || event.phase == .cancelled) {
                trackingHorizontal = false
                machine.reset()
                onVisualChange(nil)
            }
            return event
        }

        switch event.type {
        case .otherMouseUp:
            if event.buttonNumber == 3, canNavigate(.back) {
                onNavigate(.back)
                return nil
            }
            if event.buttonNumber == 4, canNavigate(.forward) {
                onNavigate(.forward)
                return nil
            }
            return event

        case .swipe:
            if event.deltaX > 0, canNavigate(.back) {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
                onNavigate(.back)
                return nil
            }
            if event.deltaX < 0, canNavigate(.forward) {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
                onNavigate(.forward)
                return nil
            }
            return event

        case .scrollWheel:
            return handleScrollWheel(event)

        default:
            return event
        }
    }

    private func handleScrollWheel(_ event: NSEvent) -> NSEvent? {
        guard event.hasPreciseScrollingDeltas else { return event }
        guard event.momentumPhase.isEmpty else {
            if trackingHorizontal {
                trackingHorizontal = false
                machine.reset()
                onVisualChange(nil)
            }
            return event
        }

        let now = ProcessInfo.processInfo.systemUptime
        switch event.phase {
        case .mayBegin:
            machine.reset()
            trackingHorizontal = false
            return event

        case .began:
            machine.handleBegan(now: now)
            trackingHorizontal = false
            return event

        case .changed:
            let fingerX = NoteSwipeGestureMachine.normalizedFingerDeltaX(
                deltaX: event.scrollingDeltaX,
                isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice
            )
            if !trackingHorizontal, shouldDeferToHorizontalScroll(atWindowPoint: event.locationInWindow, fingerDeltaX: fingerX) {
                machine.reset()
                onVisualChange(nil)
                return event
            }
            let result = machine.handleChanged(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
                canNavigate: canNavigate,
                targetTitle: targetTitle,
                now: now
            )
            if result.crossedArmThreshold {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
            }
            trackingHorizontal = result.consumeEvent
            onVisualChange(result.visual)
            return result.consumeEvent ? nil : event

        case .ended, .cancelled:
            let wasTracking = trackingHorizontal
            trackingHorizontal = false
            let committed = machine.handleEnded(cancelled: event.phase == .cancelled, now: now)
            onVisualChange(nil)
            if let committed {
                onNavigate(committed)
                return nil
            }
            return wasTracking ? nil : event

        default:
            return event
        }
    }

    /// 如果指针下方的控件本身就能沿当前方向水平滚动（如宽表格、宽代码块、横向工具栏），
    /// 让控件优先滚动，不抢占手势。
    private func shouldDeferToHorizontalScroll(atWindowPoint windowPoint: NSPoint, fingerDeltaX: CGFloat) -> Bool {
        guard abs(fingerDeltaX) > 0.25, let hit = window?.contentView?.hitTest(windowPoint) else {
            return false
        }
        var cursor: NSView? = hit
        while let current = cursor {
            if let webView = current as? TipTapNoteWebView {
                return webView.canScrollHorizontally(atWindowPoint: windowPoint, fingerDeltaX: fingerDeltaX)
            }
            if let scroll = current as? NSScrollView, let document = scroll.documentView {
                let overflow = document.bounds.width - scroll.contentView.bounds.width
                if overflow > 2 {
                    let originX = scroll.contentView.bounds.origin.x
                    let canScrollLeft = originX > 1
                    let canScrollRight = originX < overflow - 1
                    // fingerDeltaX > 0: 手指向右滑，试图向左看内容（减小 originX）
                    if fingerDeltaX > 0 && canScrollLeft { return true }
                    if fingerDeltaX < 0 && canScrollRight { return true }
                }
            }
            cursor = current.superview
        }
        return false
    }
}
