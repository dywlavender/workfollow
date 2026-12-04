import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class AIConversationComposerTests: XCTestCase {
    private final class RunningComposer: ObservableObject, AIConversationComposing {
        @Published var input = "准备下一问"
        @Published var isRunning = true
        @Published private(set) var pendingSteerText: String?
        let attachments: AIAttachmentDraft
        var canSend = true
        var stopCount = 0
        var steerCount = 0
        init(directory: URL) { attachments = AIAttachmentDraft(directory: directory) }
        func stop() { stopCount += 1; isRunning = false }
        func queueSteer(_ text: String) { steerCount += 1; pendingSteerText = text }
        func cancelSteer() { pendingSteerText = nil }
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-composer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// 生成中回车 = 引导（steer）：排队、清空输入，不动停止按钮的职责。
    func testReturnDuringGenerationSteersAndButtonStopsForBothSizes() throws {
        for compact in [false, true] {
            let model = RunningComposer(directory: try directory())
            var sent = 0
            var anchors: [String: NSView] = [:]
            let host = NSHostingView(rootView: AIConversationComposer(
                model: model, placeholder: "输入要求",
                submit: { sent += 1 }, compact: compact)
                .environment(\.workflowActionObservation, { anchors[$0] = $1 })
                .padding(20).frame(width: compact ? 360 : 760, height: 230))
            let window = InspectorPanelTestSupport.ownerWindow(for: host, width: compact ? 360 : 760, height: 230)
            defer { window.contentView = nil; window.close() }
            let input = try XCTUnwrap(descendants(host).compactMap { $0 as? AIConversationInput.Input }.first)
            window.makeFirstResponder(input)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            input.keyDown(with: event)
            XCTAssertEqual(sent, 0)
            XCTAssertEqual(model.stopCount, 0)
            XCTAssertEqual(model.steerCount, 1)
            XCTAssertEqual(model.pendingSteerText, "准备下一问")
            XCTAssertEqual(model.input, "")
            let button = try XCTUnwrap(anchors["ai.chat.send"])
            try InspectorPanelTestSupport.click(button.bounds, in: button, window: window)
            XCTAssertEqual(model.stopCount, 1)
            XCTAssertEqual(sent, 0)
        }
    }
}
