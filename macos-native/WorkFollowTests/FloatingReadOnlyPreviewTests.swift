import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

/// 浮窗接管编辑权后，原编辑栏应保留同一套富文本排版，但不能再编辑。
@MainActor
final class FloatingReadOnlyPreviewTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StickyNoteWindowController.shared.closeAll()
        FloatingNoteWindowController.shared.closeAll()
    }

    override func tearDown() {
        StickyNoteWindowController.shared.closeAll()
        FloatingNoteWindowController.shared.closeAll()
        super.tearDown()
    }

    private func fixture() throws -> AppEnvironment {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("floating-readonly-preview-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        FloatingNoteWindowController.shared.attach(environment: environment)
        StickyNoteWindowController.shared.attach(environment: environment)
        return environment
    }

    private func editors(in view: NSView) -> [TipTapCompactWebView] {
        ([view as? TipTapCompactWebView].compactMap { $0 }) + view.subviews.flatMap { editors(in: $0) }
    }

    private func textFields(in view: NSView) -> [NSTextField] {
        ([view as? NSTextField].compactMap { $0 }) + view.subviews.flatMap { textFields(in: $0) }
    }

    func testFloatingTaskLeavesRichReadOnlyPreviewAndFreezesTitle() throws {
        let environment = try fixture()
        let workspace = environment.taskWorkspace
        let id = try XCTUnwrap(workspace.createTask(title: "浮窗只读", in: .inbox).taskID)
        _ = workspace.setDocument(id, NativeDocument(blocks: [
            DocumentBlock(kind: .heading(1), runs: [DocumentRun(text: "标题")]),
            DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "正文")]),
        ]))
        workspace.select(id)
        let host = InspectorPanelTestSupport.inspectorHost(workspace: workspace, environment: environment)
        let owner = InspectorPanelTestSupport.ownerWindow(for: host)
        defer { StickyNoteWindowController.shared.close(taskID: id); owner.close() }
        InspectorPanelTestSupport.settle(owner)
        let editableTitle = try XCTUnwrap(textFields(in: host).first { $0.accessibilityLabel() == "任务标题" })
        XCTAssertTrue(editableTitle.isEditable)

        StickyNoteWindowController.shared.open(taskID: id)
        InspectorPanelTestSupport.settle(owner)
        let preview = try TipTapTaskTestSupport.editor(in: host, readOnly: true)
        XCTAssertEqual(preview.document.plainText, "标题\n正文")
        XCTAssertEqual(try TipTapTaskTestSupport.script(preview, "document.querySelector('.note-body > h1').textContent") as? String, "标题")
        let readOnlyTitle = try XCTUnwrap(textFields(in: host).first { $0.accessibilityLabel() == "任务标题" })
        XCTAssertFalse(readOnlyTitle.isEditable, "浮窗接管期间标题也不能编辑")
        XCTAssertEqual(readOnlyTitle.stringValue, "浮窗只读")

        StickyNoteWindowController.shared.close(taskID: id)
        InspectorPanelTestSupport.settle(owner)
        _ = try TipTapTaskTestSupport.editor(in: host, id: id, readOnly: false)
        let restoredTitle = try XCTUnwrap(textFields(in: host).first { $0.accessibilityLabel() == "任务标题" })
        XCTAssertTrue(restoredTitle.isEditable)
        XCTAssertTrue(editors(in: host).contains { !$0.isReadOnly && $0.documentIdentity == id })
    }
}
