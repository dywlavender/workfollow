import AppKit
import XCTest
@testable import WorkFollow

@MainActor
final class EditorPopupPresentationTests: XCTestCase {
    func testCaretAtWindowBottomFlipsAboveAndStaysInsideContent() {
        let bounds = CGRect(x: 100, y: 100, width: 400, height: 300)
        let caret = CGRect(x: 470, y: 116, width: 1, height: 18)
        let frame = EditorPopupGeometry.frame(anchor: caret,
            size: CGSize(width: 160, height: 176), bounds: bounds)
        XCTAssertGreaterThanOrEqual(frame.minY, caret.maxY + PopupMetrics.scheduleGap)
        XCTAssertEqual(frame.width, 160)
        XCTAssertEqual(frame.height, 176)
        XCTAssertTrue(bounds.insetBy(dx: PopupMetrics.screenInset,
                                    dy: PopupMetrics.screenInset).contains(frame))
    }

    func testShortDetailWindowConstrainsViewportInsteadOfImposingMinimumHeight() {
        let bounds = CGRect(x: 100, y: 100, width: 280, height: 180)
        let caret = CGRect(x: 130, y: 130, width: 1, height: 18)
        let frame = EditorPopupGeometry.frame(anchor: caret,
            size: CGSize(width: 160, height: 510), bounds: bounds)
        XCTAssertEqual(frame.height, bounds.maxY - PopupMetrics.screenInset
                       - caret.maxY - PopupMetrics.scheduleGap)
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertTrue(bounds.insetBy(dx: PopupMetrics.screenInset,
                                    dy: PopupMetrics.screenInset).contains(frame))
    }

    func testTimePickerTrailingAlignmentAndTooltipClampingUseRealAnchor() {
        let bounds = CGRect(x: 100, y: 100, width: 600, height: 500)
        let anchor = CGRect(x: 450, y: 120, width: 26, height: 28)
        let frame = EditorPopupGeometry.frame(anchor: anchor,
            size: CGSize(width: 222, height: 156), bounds: bounds,
            preferredSide: .above, alignment: .trailing)
        XCTAssertEqual(frame.maxX, anchor.maxX)
        XCTAssertEqual(frame.minY, anchor.maxY + PopupMetrics.scheduleGap)
        XCTAssertEqual(EditorPopupGeometry.tooltipX(anchor: .init(x: 0, y: 0, width: 26, height: 28),
            width: 100, containerWidth: 444), 0)
        XCTAssertEqual(EditorPopupGeometry.tooltipX(anchor: .init(x: 418, y: 0, width: 26, height: 28),
            width: 100, containerWidth: 444), 344)
    }
}
