import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class EditorBodyScrollTests: XCTestCase {
    final class Wheel: NSEvent {
        let owner: NSWindow
        let point: NSPoint
        let amount: CGFloat
        let gesturePhase: NSEvent.Phase
        let precise: Bool
        init(owner: NSWindow, point: NSPoint, amount: CGFloat, phase: NSEvent.Phase, precise: Bool = true) {
            self.owner = owner; self.point = point; self.amount = amount; gesturePhase = phase
            self.precise = precise
            super.init()
        }
        required init?(coder: NSCoder) { fatalError("not intended") }
        override var type: NSEvent.EventType { .scrollWheel }
        override var window: NSWindow? { owner }
        override var locationInWindow: NSPoint { point }
        override var scrollingDeltaX: CGFloat { 0 }
        override var scrollingDeltaY: CGFloat { amount }
        override var deltaY: CGFloat { amount }
        override var hasPreciseScrollingDeltas: Bool { precise }
        override var phase: NSEvent.Phase { gesturePhase }
        override var momentumPhase: NSEvent.Phase { [] }
        override var modifierFlags: NSEvent.ModifierFlags { [] }
    }

    private func assertScrolling(in host: NSView, window: NSWindow, body: String) throws {
        let editor = try TipTapTaskTestSupport.editor(in: host)
        try TipTapTaskTestSupport.wait("长正文没有生成外层滚动范围") {
            host.layoutSubtreeIfNeeded()
            return editor.document.plainText == body && editor.frame.height > (editor.enclosingScrollView?.contentSize.height ?? 0) * 2
        }
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        XCTAssertEqual(try TipTapTaskTestSupport.script(editor, "document.documentElement.dataset.contentSized") as? String, "true")
        XCTAssertFalse(scroll.documentView === editor)
        scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView)
        InspectorPanelTestSupport.settle(window)
        let visible = editor.bounds.intersection(editor.visibleRect)
        XCTAssertGreaterThan(visible.height, 50)
        let point = editor.convert(NSPoint(x: visible.midX, y: visible.midY), to: nil)
        let hit = window.contentView?.hitTest(window.contentView!.convert(point, from: nil))
        XCTAssertTrue(hit === editor || hit?.isDescendant(of: editor) == true)
        func wheel(_ amount: CGFloat, precise: Bool) {
            for phase: NSEvent.Phase in [.began, .changed, .changed, .ended] {
                NSApp.sendEvent(Wheel(owner: window, point: point, amount: phase == .ended ? 0 : amount,
                    phase: precise ? phase : [], precise: precise))
                InspectorPanelTestSupport.settle(window, duration: 0.04)
            }
        }
        let before = scroll.contentView.bounds.minY
        wheel(-80, precise: true)
        let after = scroll.contentView.bounds.minY
        XCTAssertGreaterThan(after, before + 10, "正文上的触控板滚动应传给外层视口")
        wheel(80, precise: true)
        XCTAssertLessThan(scroll.contentView.bounds.minY, after - 10)
        let beforeMouse = scroll.contentView.bounds.minY
        wheel(-3, precise: false)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, beforeMouse + 5, "正文上的鼠标滚轮应传给外层视口")
        XCTAssertEqual(editor.document.plainText, body)
    }

    func testLoadedLongTaskScrollsAfterMouseHoverInFullShell() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("task-body-scroll-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = (1...100).map { "第\($0)段：虚构任务的长正文滚动。" }.joined(separator: "\n")
        let seed = TaskWorkspaceModel(seedDemoData: false)
        let id = try XCTUnwrap(seed.createTask(title: "虚构长任务", in: .inbox).taskID)
        _ = seed.setDocument(id, NativeDocument(plainText: body))
        try NativePreviewRepository(directory: directory).save(.init(tasks: seed.allTasks, notes: []))
        let environment = AppEnvironment(directory: directory)
        environment.companionEnabled = false; environment.navigation.destination = .inbox
        environment.taskWorkspace.select(id)
        let host = NSHostingView(rootView: RootShellView(workspace: environment.taskWorkspace, navigation: environment.navigation).environmentObject(environment))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1280, height: 800)
        defer { window.contentView = nil; window.close() }
        try assertScrolling(in: host, window: window, body: body)
    }

    func testAttachmentKeepsItsTooltipAndDocumentWhenHovered() throws {
        let file = NativeAttachment(id: UUID(), name: "虚构附件.pdf", storedName: "fixture.pdf")
        let document = NativeDocument(blocks: [.init(kind: .paragraph, runs: [.init(text: "正文 "), .init(text: "\u{FFFC}", attachment: file)])])
        let host = NSHostingView(rootView: ScrollView {
            TipTapCompactEditorView(documentID: UUID(), document: document, options: .init(contentSized: true),
                onDocumentChange: { _ in }).padding(28)
        })
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 600, height: 400)
        defer { window.contentView = nil; window.close() }
        let editor = try TipTapTaskTestSupport.editor(in: host)
        XCTAssertEqual(try TipTapTaskTestSupport.script(editor, "document.querySelector('.legacy-asset').title") as? String, file.name)
        try TipTapTaskTestSupport.script(editor, "document.querySelector('.legacy-asset').dispatchEvent(new MouseEvent('mouseover',{bubbles:true}))")
        XCTAssertEqual(editor.document, document)
    }
}
