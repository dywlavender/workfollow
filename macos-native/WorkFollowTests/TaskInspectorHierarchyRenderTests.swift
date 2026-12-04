import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class TaskInspectorHierarchyRenderTests: XCTestCase {
    func testFocusedChildInspectorKeepsSlashMenuAndHeadingsInsidePane() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let parent = workspace.createTask(title: "父任务", in: .inbox).taskID!
        let child = workspace.createChild(parent, title: "归纳高频问题").taskID!
        workspace.select(child)
        let host = NSHostingView(rootView: TaskInspectorShell(workspace: workspace, showBack: false)
            .environmentObject(AppEnvironment())
            .frame(width: 320, height: 600))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 320, height: 600),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hasShadow = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        let text = try TipTapTaskTestSupport.editor(in: host, id: child)
        func left(_ selector: String) throws -> CGFloat {
            let data = try XCTUnwrap(TipTapTaskTestSupport.script(text, "document.querySelector('\(selector)').getBoundingClientRect().left") as? CGFloat)
            return host.convert(.zero, from: text).x + data
        }
        let initialX = try left(".note-body p")
        XCTAssertGreaterThanOrEqual(initialX, TaskInspectorMetrics.horizontalPadding - 1)
        for level in 1...3 {
            _ = try TipTapTaskTestSupport.inputClient(text)
            try TipTapTaskTestSupport.command(text, "insertText", ["text": "/"])
            try TipTapTaskTestSupport.wait("当前任务未打开斜杠菜单") {
                (try? TipTapTaskTestSupport.script(text, "!!document.querySelector('.slash-menu:not([hidden])')")) as? Bool == true
            }
            XCTAssertGreaterThanOrEqual(try left(".slash-menu"), 0)
            try TipTapTaskTestSupport.script(text, "document.querySelector('[data-format=h\(level)]').click()")
            XCTAssertEqual(try left(".note-body h\(level)"), initialX, accuracy: 1)
        }
    }

    func testParentWithoutChildrenHasNoChildSectionAndKeepsFooterEdges() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let parent = workspace.createTask(title: "父任务", in: .inbox).taskID!
        _ = workspace.setDocument(parent, NativeDocument(plainText: "正文"))
        workspace.select(parent)
        let frames = try render(workspace, name: "parent-no-child")
        XCTAssertNil(frames[.childSection])
        XCTAssertNil(frames[.addChild])
        XCTAssertNil(frames[.breadcrumb])
        try assertFooter(frames)
    }

    func testChildrenFollowNaturalDocumentHeightForEmptySingleAndMultilineBody() throws {
        var heights: [CGFloat] = []
        for (name, text) in [("empty", ""), ("single", "单行正文"),
                              ("multiline", "第一行\n第二行\n第三行\n第四行\n第五行\n第六行")] {
            let workspace = TaskWorkspaceModel(seedDemoData: false)
            let parent = workspace.createTask(title: "父任务", in: .inbox).taskID!
            _ = workspace.setDocument(parent, NativeDocument(plainText: text))
            let child = workspace.createChild(parent, title: "1231 2").taskID!
            workspace.select(parent)
            let frames = try render(workspace, name: "parent-with-child-\(name)")
            let document = try XCTUnwrap(frames[.document])
            let section = try XCTUnwrap(frames[.childSection])
            let add = try XCTUnwrap(frames[.addChild])
            XCTAssertEqual(section.minY - document.maxY, TaskInspectorMetrics.childSectionTopGap, accuracy: 0.5)
            // NSOutlineView 行紧贴（无行间 gap），单行 = childRowMinHeight；
            // 子任务区 = 1 行 + 添加行 gap。
            XCTAssertEqual(add.minY - section.minY,
                           TaskInspectorMetrics.childRowMinHeight + TaskInspectorMetrics.childAddGap,
                           accuracy: 0.5)
            XCTAssertLessThan(document.height, 400, "Body must not fill the inspector viewport")
            XCTAssertLessThan(section.maxY, 600, "Children stay near the body, not the footer")
            heights.append(document.height)
            try assertFooter(frames)
        }
        XCTAssertGreaterThan(heights[2], heights[1], "Multiline content must grow naturally")
    }

    func testSelectedChildRendersBreadcrumbBeforeTitleAndNormalReadonlyList() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let parent = workspace.createTask(title: "1", in: .inbox).taskID!
        let child = workspace.createChild(parent, title: "1231 2").taskID!
        _ = workspace.setDocument(child, NativeDocument(plainText: "asd as da"))
        workspace.select(child)
        let frames = try render(workspace, name: "selected-child")
        let breadcrumb = try XCTUnwrap(frames[.breadcrumb])
        let title = try XCTUnwrap(frames[.title])
        XCTAssertLessThan(breadcrumb.maxY, title.minY)
        XCTAssertNil(frames[.childSection])
        XCTAssertFalse(workspace.canMoveToList(child), "Read-only display must not change Domain rules")
        try assertFooter(frames)
    }

    func testMultipleChildSurfacesUseSmallGapsWithoutDividers() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let parent = workspace.createTask(title: "父任务", in: .inbox).taskID!
        _ = workspace.createChild(parent, title: "子任务 A")
        _ = workspace.createChild(parent, title: "子任务 B")
        workspace.select(parent)
        let frames = try render(workspace, name: "parent-multiple-children")
        let section = try XCTUnwrap(frames[.childSection])
        let add = try XCTUnwrap(frames[.addChild])
        // NSOutlineView 内两行紧贴（无行间 gap）：子任务区 = 2 行 + 添加行 gap。
        XCTAssertEqual(add.minY - section.minY,
                       2 * TaskInspectorMetrics.childRowMinHeight + TaskInspectorMetrics.childAddGap,
                       accuracy: 0.5)
    }

    private func assertFooter(_ frames: [InspectorRenderAnchor: CGRect]) throws {
        let list = try XCTUnwrap(frames[.footerList])
        let more = try XCTUnwrap(frames[.footerMore])
        XCTAssertEqual(list.minX, TaskInspectorMetrics.horizontalPadding, accuracy: 0.5)
        XCTAssertEqual(more.maxX, 880 - TaskInspectorMetrics.horizontalPadding, accuracy: 0.5)
        XCTAssertLessThan(list.maxX, more.minX)
        XCTAssertEqual(list.midY, more.midY, accuracy: 0.5)
        XCTAssertNil(frames[.formattingToolbar], "任务详情默认收起格式工具栏")
    }

    private func render(_ workspace: TaskWorkspaceModel, name: String) throws -> [InspectorRenderAnchor: CGRect] {
        var frames: [InspectorRenderAnchor: CGRect] = [:]
        let root = TaskInspectorShell(workspace: workspace, showBack: false)
            .environmentObject(AppEnvironment())
            .frame(width: 880, height: 900)
            .environment(\.colorScheme, .light)
            .coordinateSpace(name: "inspector-render")
            .onPreferenceChange(InspectorFramesKey.self) { frames = $0 }
        let host = NSHostingView(rootView: root)
        host.appearance = NSAppearance(named: .aqua)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 900),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        _ = try TipTapTaskTestSupport.editor(in: host)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let directory = URL(fileURLWithPath: "/tmp/workfollow-inspector-hierarchy-renders", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("\(name).png"))
        return frames
    }
}
