import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class DocumentListHierarchyTests: XCTestCase {
    private func block(_ text: String, kind: DocumentBlockKind = .bullet,
                       depth: Int = 0, start: Int? = nil) -> DocumentBlock {
        DocumentBlock(kind: kind, runs: [DocumentRun(text: text)], indentLevel: depth, listStart: start)
    }

    func testLegacyBlocksAndDeltaRetainListDepthAndNumbering() throws {
        let legacy = block("旧列表")
        let decoded = try JSONDecoder().decode(DocumentBlock.self, from: JSONEncoder().encode(legacy))
        XCTAssertEqual(decoded.indentLevel, 0)
        XCTAssertNil(decoded.listStart)
        let document = NativeDocument(blocks: [
            block("父项", kind: .ordered, start: 7), block("子项", depth: 1),
            block("子编号", kind: .ordered, depth: 2, start: 3), block("下一父项", kind: .ordered)
        ])
        let restored = try JSONDecoder().decode(NativeDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(restored, document)
        XCTAssertEqual(DocumentListStructure.ordinal(at: 3, in: restored.blocks), 8)
    }

    func testFullTaskShellRoutesPhysicalTabToFocusedBody() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("list-shell-key-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        let workspace = environment.taskWorkspace
        let id = try XCTUnwrap(workspace.createTask(title: "正文按键路由", in: .inbox).taskID)
        workspace.setDocument(id, NativeDocument(blocks: [block("父项"), block("第二项"), block("同级")]))
        workspace.select(id)
        environment.navigation.destination = .inbox
        let host = NSHostingView(rootView: RootShellView(workspace: workspace, navigation: environment.navigation)
            .environmentObject(environment))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1100, height: 760)
        defer { window.close() }
        let body = try TipTapTaskTestSupport.editor(in: host, id: id)
        _ = try TipTapTaskTestSupport.inputClient(body)
        try TipTapTaskTestSupport.run(body, """
            const e = document.querySelector('.note-body').editor;
            e.state.doc.descendants((node,pos) => {
              if (node.isTextblock && node.textContent === '第二项') e.commands.setTextSelection(pos + 1);
            });
            return true;
            """)
        func tab(_ shift: Bool) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: shift ? [.shift] : [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                characters: shift ? "\u{19}" : "\t", charactersIgnoringModifiers: "\t",
                isARepeat: false, keyCode: 48))
            NSApp.sendEvent(event)
            InspectorPanelTestSupport.settle(window)
        }
        XCTAssertTrue(TipTapTaskTestSupport.isFocused(body))
        try tab(false)
        try TipTapTaskTestSupport.wait("Tab 未缩进第二项") { workspace.task(for: id)?.document.blocks.map(\.indentLevel) == [0, 1, 0] }
        XCTAssertEqual(environment.navigation.destination, .inbox)
        XCTAssertTrue(TipTapTaskTestSupport.isFocused(body))
        try tab(true)
        try TipTapTaskTestSupport.wait("Shift Tab 未恢复同级") { workspace.task(for: id)?.document.blocks.map(\.indentLevel) == [0, 0, 0] }
        XCTAssertEqual(environment.navigation.destination, .inbox)
        XCTAssertFalse(body.document.plainText.contains("\t"))
    }
}
