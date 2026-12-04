import AppKit

enum EditorPopupGeometry {
    enum Side: Equatable { case above, below }
    enum Alignment: Equatable { case leading, trailing, center }

    static let gap: CGFloat = PopupMetrics.scheduleGap
    static let inset: CGFloat = PopupMetrics.screenInset

    static func frame(anchor: CGRect, size: CGSize, bounds: CGRect,
                      preferredSide: Side = .below,
                      alignment: Alignment = .leading,
                      gap: CGFloat = PopupMetrics.scheduleGap,
                      inset: CGFloat = PopupMetrics.screenInset) -> CGRect {
        let safe = bounds.insetBy(dx: min(inset, max(0, bounds.width / 2)),
                                  dy: min(inset, max(0, bounds.height / 2)))
        let width = min(max(0, size.width), max(0, safe.width))
        let desiredHeight = min(max(0, size.height), max(0, safe.height))
        let above = min(max(0, safe.maxY - anchor.maxY - gap), max(0, safe.height))
        let below = min(max(0, anchor.minY - safe.minY - gap), max(0, safe.height))
        let preferred = preferredSide == .above ? above : below
        let alternate = preferredSide == .above ? below : above
        let usePreferred = preferred >= desiredHeight || preferred >= alternate
        let side = usePreferred ? preferredSide : (preferredSide == .above ? .below : .above)
        let height = min(desiredHeight, usePreferred ? preferred : alternate)
        let rawX: CGFloat
        switch alignment {
        case .leading: rawX = anchor.minX
        case .trailing: rawX = anchor.maxX - width
        case .center: rawX = anchor.midX - width / 2
        }
        let rawY = side == .above ? anchor.maxY + gap : anchor.minY - gap - height
        return CGRect(x: min(max(rawX, safe.minX), safe.maxX - width),
                      y: min(max(rawY, safe.minY), safe.maxY - height),
                      width: width, height: height)
    }

    @MainActor
    static func bounds(in owner: NSWindow) -> CGRect {
        let content = owner.convertToScreen(owner.contentLayoutRect)
        return content.intersection(owner.screen?.visibleFrame ?? content)
    }

    @MainActor
    static func visibleFrame(of view: NSView) -> CGRect {
        guard let owner = view.window else { return .zero }
        return owner.convertToScreen(view.convert(view.bounds.intersection(view.visibleRect), to: nil))
    }

    static func tooltipX(anchor: CGRect, width: CGFloat, containerWidth: CGFloat) -> CGFloat {
        min(max(anchor.midX - width / 2, 0), max(0, containerWidth - width))
    }
}

/// Child panels are ordered above their owner, but a child at the default level
/// can still fall behind a floating owner (the floating note). Raise only for
/// floating-or-higher hosts so normal windows keep their existing stacking.
enum EditorPopupWindowLevel {
    static func apply(to panel: NSPanel, owner: NSWindow) {
        guard owner.level.rawValue >= NSWindow.Level.floating.rawValue else { return }
        panel.level = NSWindow.Level(rawValue: owner.level.rawValue + 1)
    }
}
