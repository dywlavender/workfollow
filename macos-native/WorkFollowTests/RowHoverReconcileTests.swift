import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

/// 回归：指针停在侧栏上滚动时，AppKit 不给滚走的行补发 mouseExited，
/// 悬停底色曾留在每一行路过的行上，整列看起来像被选中。
/// RowHoverView 现在在布局/追踪区重建时按指针位置核对并清掉滞留悬停。
@MainActor
final class RowHoverReconcileTests: XCTestCase {
    func testScrollMovingRowAwayFromPointerClearsHover() throws {
        var hoverStates: [Bool] = []
        let host = NSHostingView(rootView: Text("滚动行")
            .frame(width: 200, height: 28)
            .rowHoverBackground(onHoverChanged: { hoverStates.append($0) }))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 240, height: 60)
        defer { window.close() }
        InspectorPanelTestSupport.settle(window)

        let row = try XCTUnwrap(hoverRows(in: host).first)
        row.mouseEntered(with: try trackingEvent(.mouseEntered, window: window))
        XCTAssertTrue(row.hovered)
        XCTAssertGreaterThan(row.layer?.backgroundColor?.alpha ?? 0, 0)

        // 行被滚到指针下方之外：核对必须清底色，并通知行内操作收起。
        row.clearHoverIfPointerOutside(NSPoint(x: row.bounds.midX, y: row.bounds.maxY + 40))
        XCTAssertFalse(row.hovered)
        XCTAssertEqual(row.layer?.backgroundColor?.alpha, 0)
        XCTAssertEqual(hoverStates.last, false)
    }

    func testPointerStillInsideKeepsHover() throws {
        let host = NSHostingView(rootView: Text("静止行")
            .frame(width: 200, height: 28)
            .rowHoverBackground())
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 240, height: 60)
        defer { window.close() }
        InspectorPanelTestSupport.settle(window)

        let row = try XCTUnwrap(hoverRows(in: host).first)
        row.mouseEntered(with: try trackingEvent(.mouseEntered, window: window))
        row.clearHoverIfPointerOutside(NSPoint(x: row.bounds.midX, y: row.bounds.midY))
        XCTAssertTrue(row.hovered, "指针仍在行内时，布局核对不得误清悬停")
        XCTAssertGreaterThan(row.layer?.backgroundColor?.alpha ?? 0, 0)
    }

    func testReconcileWithoutHoverDoesNotFireCallback() throws {
        var hoverStates: [Bool] = []
        let host = NSHostingView(rootView: Text("未悬停行")
            .frame(width: 200, height: 28)
            .rowHoverBackground(onHoverChanged: { hoverStates.append($0) }))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 240, height: 60)
        defer { window.close() }
        InspectorPanelTestSupport.settle(window)

        let row = try XCTUnwrap(hoverRows(in: host).first)
        let before = hoverStates.count
        row.clearHoverIfPointerOutside(NSPoint(x: -100, y: -100))
        XCTAssertFalse(row.hovered)
        XCTAssertEqual(hoverStates.count, before, "本来就没悬停，不应多发一次离开回调")
    }

    private func hoverRows(in host: NSView) -> [RowHoverView] {
        descendants(host).compactMap { $0 as? RowHoverView }
    }

    private func trackingEvent(_ type: NSEvent.EventType, window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.enterExitEvent(with: type, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, trackingNumber: 0, userData: nil))
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}