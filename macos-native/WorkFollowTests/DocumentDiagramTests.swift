import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
final class DocumentDiagramTests: XCTestCase {
    static let drawingXML = """
    <mxfile host="WorkFollow"><diagram name="流程"><mxGraphModel grid="1" page="0"><root><mxCell id="0"/><mxCell id="1" parent="0"/><mxCell id="step" value="需求评审" style="rounded=1;whiteSpace=wrap;html=1;fillColor=#dae8fc;strokeColor=#6c8ebf;" vertex="1" parent="1"><mxGeometry x="40" y="40" width="160" height="70" as="geometry"/></mxCell></root></mxGraphModel></diagram></mxfile>
    """

    private func diagram(title: String = "交付流程") throws -> NativeDiagram {
        let image = NSImage(size: NSSize(width: 320, height: 160))
        image.lockFocus()
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 320, height: 160).fill()
        NSColor.systemBlue.setFill(); NSRect(x: 20, y: 20, width: 140, height: 80).fill()
        image.unlockFocus()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        return NativeDiagram(title: title, xml: Self.drawingXML,
                             previewPNG: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])))
    }

    func testDiagramSourcePreviewAndIDRoundTripInNativeDocument() throws {
        let diagram = try diagram()
        let original = NativeDocument(blocks: [DocumentBlock(kind: .paragraph, runs: [
            DocumentRun(text: "\u{FFFC}", diagram: diagram)
        ])])
        let decoded = try JSONDecoder().decode(NativeDocument.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
    }

    func testOlderDocumentWithoutDiagramFieldStillDecodes() throws {
        let old = """
        {"blocks":[{"id":"00000000-0000-0000-0000-000000000001","kind":{"paragraph":{}},"runs":[{"text":"原有正文","marks":[]}]}]}
        """
        let document = try JSONDecoder().decode(NativeDocument.self, from: Data(old.utf8))
        XCTAssertEqual(document.plainText, "原有正文")
        XCTAssertNil(document.blocks[0].runs[0].diagram)
    }

    func testSourceAndPreviewSurviveSQLiteAndDeferredDocumentLoad() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("drawio-persistence-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let id = try XCTUnwrap(workspace.createTask(title: "图表持久化", in: .inbox).taskID)
        let document = NativeDocument(blocks: [DocumentBlock(kind: .paragraph, runs: [
            DocumentRun(text: "\u{FFFC}", diagram: try diagram())
        ])])
        _ = workspace.setDocument(id, document)
        let repository = NativePreviewRepository(directory: directory)
        try repository.save(NativeWorkspaceSnapshot(tasks: workspace.allTasks, notes: []))
        let reloaded = try XCTUnwrap(repository.loadDeferred()?.tasks.first { $0.id == id })
        XCTAssertFalse(reloaded.document.isLoaded)
        XCTAssertEqual(try reloaded.document.materialized(), try TipTapTaskTestSupport.compactBody(document))
    }

    func testActualDrawioRepeatedSaveAndFinalSaveKeepOneDiagramInTaskInspector() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("drawio-repeat-save-" + UUID().uuidString)
        let seed = TaskWorkspaceModel(seedDemoData: false)
        let taskID = try XCTUnwrap(seed.createTask(title: "连续保存验收", in: .inbox).taskID)
        try NativePreviewRepository(directory: directory).save(NativeWorkspaceSnapshot(tasks: seed.allTasks, notes: []))
        let environment = AppEnvironment(directory: directory)
        environment.focusStore.notifier = nil
        let workspace = environment.taskWorkspace
        workspace.select(taskID)
        let host = InspectorPanelTestSupport.inspectorHost(workspace: workspace, environment: environment)
        let parent = InspectorPanelTestSupport.ownerWindow(for: host)
        defer { parent.close(); try? FileManager.default.removeItem(at: directory) }
        let editor = try await taskInspectorEditor(in: host, id: taskID)
        editor.presentDiagram()
        let controller = try XCTUnwrap(editor.diagramEditor)
        defer { controller.close() }
        try await waitUntil(seconds: 25) { controller.isReady || controller.lastError != nil }
        XCTAssertNil(controller.lastError)
        var savedID: UUID?
        for label in ["第一次保存", "第二次保存", "第三次保存"] {
            let xml = Self.drawingXML.replacingOccurrences(of: "需求评审", with: label)
            controller.send(["action": "load", "xml": xml, "autosave": 1])
            try await _Concurrency.Task.sleep(nanoseconds: 400_000_000)
            // The actual vendor Save action emits the same event as its save shortcut.
            controller.send(["action": "invokeAction", "actionName": "save"])
            try await waitUntil(seconds: 25) {
                workspace.task(for: taskID)?.document.blocks.flatMap(\.runs).compactMap(\.diagram)
                    .contains { $0.xml.contains(label) } == true || controller.lastError != nil
            }
            XCTAssertNil(controller.lastError)
            let drawings = try XCTUnwrap(workspace.task(for: taskID)?.document).blocks.flatMap(\.runs).compactMap(\.diagram)
            XCTAssertEqual(drawings.count, 1, "同一绘图窗口每次保存只能更新当前图表")
            XCTAssertTrue(drawings.first?.xml.contains(label) == true)
            if let savedID { XCTAssertEqual(drawings.first?.id, savedID) }
            else { savedID = drawings.first?.id }
            XCTAssertNotNil(editor.diagramEditor, "绘图中的保存应保留当前编辑窗口")
        }
        let save = try XCTUnwrap(button(named: "保存并关闭", in: try XCTUnwrap(controller.window?.contentView)))
        save.performClick(nil)
        try await waitUntil(seconds: 25) { editor.diagramEditor == nil || controller.lastError != nil }
        XCTAssertNil(controller.lastError)
        let drawings = try XCTUnwrap(workspace.task(for: taskID)?.document).blocks.flatMap(\.runs).compactMap(\.diagram)
        XCTAssertEqual(drawings.count, 1)
        XCTAssertEqual(drawings.first?.id, savedID)
        XCTAssertTrue(drawings.first?.xml.contains("第三次保存") == true)
    }

    func testOfflineResourcesLoadAndNativeSaveProducesEditableSourceAndPNG() async throws {
        let parent = InspectorPanelTestSupport.ownerWindow(for: NSView(), width: 1100, height: 780)
        var saved: NativeDiagram?
        var closed = false
        let controller = DrawioEditorWindowController(diagram: nil, onSave: { saved = $0; return true }, onClose: { closed = true })
        defer { controller.close(); parent.close() }
        controller.present(asSheetOf: parent)
        try await waitUntil(seconds: 35) { controller.isReady || controller.lastError != nil }
        XCTAssertNil(controller.lastError)
        guard controller.isReady else { XCTFail("Real bundled draw.io did not initialize"); return }
        XCTAssertEqual(controller.webView.url?.scheme, DrawioSchemeHandler.scheme)
        controller.send(["action": "load", "xml": Self.drawingXML, "autosave": 1])
        try await _Concurrency.Task.sleep(nanoseconds: 600_000_000)
        let canvas: NSImage = try await withCheckedThrowingContinuation { continuation in
            controller.webView.takeSnapshot(with: nil) { image, error in
                if let image { continuation.resume(returning: image) }
                else { continuation.resume(throwing: error ?? NSError(domain: "DrawioSnapshot", code: 1)) }
            }
        }
        try writePNG(canvas, to: "/private/tmp/workfollow-drawio-20261023-canvas.png")
        let saveButton = try XCTUnwrap(button(named: "保存并关闭", in: try XCTUnwrap(controller.window?.contentView)))
        saveButton.performClick(nil)
        try await waitUntil(seconds: 25) { saved != nil || controller.lastError != nil }
        XCTAssertNil(controller.lastError)
        let drawing = try XCTUnwrap(saved)
        XCTAssertNotNil(NSImage(data: drawing.previewPNG))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(NSBitmapImageRep(data: drawing.previewPNG)).pixelsWide, 880)
        try drawing.previewPNG.write(to: URL(fileURLWithPath: "/private/tmp/workfollow-drawio-20261023-export.png"))
        XCTAssertTrue(drawing.xml.contains("需求评审"))
        XCTAssertTrue(closed)
        // Reopen the actual persisted result with the same diagram identity.
        var reopened: NativeDiagram?
        let again = DrawioEditorWindowController(diagram: drawing, onSave: { reopened = $0; return true }, onClose: {})
        defer { again.close() }
        again.present(asSheetOf: parent)
        try await waitUntil(seconds: 25) { again.isReady || again.lastError != nil }
        XCTAssertNil(again.lastError)
        let saveAgain = try XCTUnwrap(button(named: "保存并关闭", in: try XCTUnwrap(again.window?.contentView)))
        saveAgain.performClick(nil)
        try await waitUntil(seconds: 25) { reopened != nil || again.lastError != nil }
        XCTAssertEqual(reopened?.id, drawing.id)
        XCTAssertTrue(reopened?.xml.contains("需求评审") == true)
    }

    func testCancellingBlankDrawingDoesNotInsertContent() async throws {
        let parent = InspectorPanelTestSupport.ownerWindow(for: NSView(), width: 1100, height: 780)
        var saved = false
        var closed = false
        let controller = DrawioEditorWindowController(diagram: nil, onSave: { _ in saved = true; return true }, onClose: { closed = true })
        defer { controller.close(); parent.close() }
        controller.present(asSheetOf: parent)
        try await waitUntil(seconds: 25) { controller.isReady || controller.lastError != nil }
        XCTAssertNil(controller.lastError)
        let cancel = try XCTUnwrap(button(named: "取消", in: try XCTUnwrap(controller.window?.contentView)))
        cancel.performClick(nil)
        XCTAssertTrue(closed)
        XCTAssertFalse(saved)
    }

    func testTaskInspectorSlashSaveAndDoubleClickReopen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("drawio-inspector-" + UUID().uuidString)
        let seed = TaskWorkspaceModel(seedDemoData: false)
        let taskID = try XCTUnwrap(seed.createTask(title: "流程图入口验收", in: .inbox).taskID)
        try NativePreviewRepository(directory: directory).save(NativeWorkspaceSnapshot(tasks: seed.allTasks, notes: []))
        let environment = AppEnvironment(directory: directory)
        environment.focusStore.notifier = nil
        let workspace = environment.taskWorkspace
        workspace.select(taskID)
        let host = InspectorPanelTestSupport.inspectorHost(workspace: workspace, width: 390, height: 700, environment: environment)
        let parent = InspectorPanelTestSupport.ownerWindow(for: host, width: 390, height: 700)
        defer { parent.close(); try? FileManager.default.removeItem(at: directory) }
        let editor = try await taskInspectorEditor(in: host, id: taskID)
        _ = try TipTapTaskTestSupport.inputClient(editor)
        try TipTapTaskTestSupport.command(editor, "insertText", ["text": "/"])
        try await waitUntil(seconds: 3) {
            (try? TipTapTaskTestSupport.script(editor, "!!document.querySelector('.slash-menu:not([hidden])')")) as? Bool == true
        }
        try TipTapTaskTestSupport.script(editor, "document.querySelector('[data-format=\"task.diagram\"]').click()")
        try await waitUntil(seconds: 5) { editor.diagramEditor != nil }
        let controller = try XCTUnwrap(editor.diagramEditor)
        defer { controller.close(); editor.diagramEditor?.close() }
        try await waitUntil(seconds: 25) { controller.isReady || controller.lastError != nil }
        XCTAssertNil(controller.lastError)
        controller.send(["action": "load", "xml": Self.drawingXML, "autosave": 1])
        try await _Concurrency.Task.sleep(nanoseconds: 500_000_000)
        let save = try XCTUnwrap(button(named: "保存并关闭", in: try XCTUnwrap(controller.window?.contentView)))
        save.performClick(nil)
        try await waitUntil(seconds: 25) { editor.diagramEditor == nil || controller.lastError != nil }
        XCTAssertNil(controller.lastError)
        let document = try XCTUnwrap(workspace.task(for: taskID)?.document)
        let saved = try XCTUnwrap(document.blocks.flatMap(\.runs).compactMap(\.diagram).first)
        XCTAssertEqual(workspace.selectedTaskID, taskID)
        XCTAssertFalse(editor.document.plainText.contains("/"))
        XCTAssertEqual(saved.xml.contains("需求评审"), true)
        InspectorPanelTestSupport.settle(parent)
        let right = try XCTUnwrap(TipTapTaskTestSupport.script(editor, "document.querySelector('.legacy-asset img').getBoundingClientRect().right") as? CGFloat)
        XCTAssertLessThanOrEqual(right, editor.bounds.width)
        try TipTapTaskTestSupport.script(editor, "document.querySelector('.legacy-asset img').dispatchEvent(new MouseEvent('dblclick',{bubbles:true}))")
        try await waitUntil(seconds: 5) { editor.diagramEditor != nil }
        let reopened = try XCTUnwrap(editor.diagramEditor)
        reopened.close()
        try TipTapTaskTestSupport.command(editor, "undo")
        try await waitUntil(seconds: 3) { workspace.task(for: taskID)?.document.blocks.flatMap(\.runs).compactMap(\.diagram).isEmpty == true }
        try TipTapTaskTestSupport.command(editor, "redo")
        try await waitUntil(seconds: 3) { workspace.task(for: taskID)?.document.blocks.flatMap(\.runs).compactMap(\.diagram).first == saved }
    }

    private func taskInspectorEditor(in host: NSView, id: UUID) async throws -> TipTapCompactWebView {
        try await waitUntil(seconds: 8) { TipTapTaskTestSupport.editors(in: host).contains { $0.presentedID == id } }
        return try XCTUnwrap(TipTapTaskTestSupport.editors(in: host).first { $0.presentedID == id })
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func writePNG(_ image: NSImage, to path: String) throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }

    private func waitUntil(seconds: TimeInterval, condition: () -> Bool) async throws {
        let until = Date().addingTimeInterval(seconds)
        while !condition(), Date() < until { try await _Concurrency.Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertTrue(condition(), "Timed out waiting for the real drawing editor")
    }

    private func button(named title: String, in root: NSView) -> NSButton? {
        if let button = root as? NSButton, button.title == title { return button }
        for child in root.subviews { if let result = button(named: title, in: child) { return result } }
        return nil
    }
}
