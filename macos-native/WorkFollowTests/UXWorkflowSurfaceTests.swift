import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class UXWorkflowSurfaceTests: XCTestCase {
    private final class WeakView {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }
    private final class Probe {
        var actions: [String: [WeakView]] = [:]
        /// 本轮渲染真正在屏幕上的那个锚点。
        ///
        /// 同一 identifier 会有多个实例：`ViewThatFits` 为量测会实例化未选中的分支，
        /// 换页/换状态时 SwiftUI 也会先建新的再拆旧的。取**最后注册且挂在窗口上**
        /// 的那个＝本轮渲染真正在屏幕上的锚点；取第一个会点到待拆除的旧副本
        /// （尤其摘要页这类反复重建的分栏）。
        func attachedView(_ identifier: String) -> NSView? {
            actions[identifier]?.lazy.reversed().compactMap(\.view).first {
                $0.window != nil && !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty
            }
        }
    }
    @MainActor private final class Fixture {
        let probe: Probe
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ux-window-" + UUID().uuidString)
        let environment: AppEnvironment
        let host: NSHostingView<AnyView>
        let window: NSWindow
        init(destination: NativeDestination) {
            let probe = Probe(); self.probe = probe
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 28800)!
            let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 21, hour: 12))!
            environment = AppEnvironment(clock: { now }, calendar: calendar, directory: directory)
            environment.navigation.destination = destination
            let observation: (String, NSView) -> Void = { [weak probe] name, view in
                probe?.actions[name, default: []].append(WeakView(view))
            }
            host = NSHostingView(rootView: AnyView(RootShellView(workspace: environment.taskWorkspace,
                navigation: environment.navigation).environmentObject(environment)
                .environment(\.workflowActionObservation, observation)
                .environment(\.popupContentObservation, { content in AnyView(content.environment(\.workflowActionObservation, observation)) })))
            window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1280, height: 800)
        }
        func click(_ identifier: String) throws {
            let view = try waitForAction(identifier)
            let window = try XCTUnwrap(view.window)
            // 锚点刚注册时所在分支可能还没完成布局：`layout()` 里上报的那一次
            // frame 是 (0,0)，等下一拍才是真位置。先强制布局再取坐标，
            // 否则点击会落到窗口左上角——表现为「点了没反应」，而 anchor 已找到。
            window.contentView?.layoutSubtreeIfNeeded()
            settle()
            let frame = window.convertToScreen(view.convert(view.bounds, to: nil))
            try InspectorPanelTestSupport.click(screenFrame: frame, in: window)
        }
        func waitForAction(_ identifier: String, timeout: TimeInterval = 1) throws -> NSView {
            let deadline = Date().addingTimeInterval(timeout)
            while probe.attachedView(identifier) == nil && Date() < deadline { settle() }
            let view = try XCTUnwrap(probe.attachedView(identifier), "Missing production action anchor: " + identifier)
            return view
        }

        func copySummaryText() throws -> String {
            NSPasteboard.general.clearContents()
            try click("summary.footer.复制")
            _ = try waitForAction("summary.copy.plainText", timeout: 2)
            try click("summary.copy.plainText")
            settle()
            return NSPasteboard.general.string(forType: .string) ?? ""
        }
        func waitForSummary(containing value: String, timeout: TimeInterval = 2) throws -> String {
            let deadline = Date().addingTimeInterval(timeout)
            var text = ""
            repeat {
                text = try copySummaryText()
                if text.contains(value) { return text }
                settle()
            } while Date() < deadline
            return text
        }
        func settle() { InspectorPanelTestSupport.settle(window) }
        func close() {
            window.attachedSheet.map { window.endSheet($0) }
            window.contentView = nil; window.close()
            try? FileManager.default.removeItem(at: directory)
        }
        func screenshot(_ name: String, view: NSView? = nil) throws {
            let view = view ?? host
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "/private/tmp/ux-flow-" + name + ".png"))
        }
    }

    func testFullSearchOpensResultBeyondQuickLimitAndReturnsToRetainedResults() throws {
        let fixture = Fixture(destination: .today)
        defer { fixture.close() }
        let environment = fixture.environment
        var ids: [UUID] = []
        for index in 0..<18 {
            ids.append(try XCTUnwrap(environment.taskWorkspace.createDraft(title: "验收搜索第\(index)项", list: "工作",
                schedule: .init(), priority: .none, tags: [], reminder: nil, repeatFrequency: .never,
                selectCreatedTask: false).taskID))
        }
        environment.searchSession.query = "验收搜索"
        environment.searchSession.showAll = true
        environment.searchSession.content = .tasks
        environment.commandPalettePresented = true
        fixture.settle()
        let sheet = try XCTUnwrap(fixture.window.attachedSheet)
        environment.searchSession.selectedIndex = 17; fixture.settle()
        try fixture.screenshot("search-results", view: try XCTUnwrap(sheet.contentView))
        try fixture.click("search.task-" + ids[17].uuidString)
        fixture.settle()
        XCTAssertEqual(environment.taskWorkspace.selectedTaskID, ids[17])
        try InspectorPanelTestSupport.waitUntil("搜索窗口关闭后才能点击返回搜索") {
            fixture.window.attachedSheet == nil && fixture.window.isKeyWindow
        }
        InspectorPanelTestSupport.settle(fixture.window, duration: 0.20)
        try fixture.click("feedback.destination")
        fixture.settle()
        XCTAssertTrue(environment.commandPalettePresented)
        XCTAssertEqual(environment.searchSession.query, "验收搜索")
        XCTAssertEqual(environment.searchSession.selectedIndex, 17)
    }

    func testSummaryRebuildsImmediatelyWhenTasksChange() throws {
        let fixture = Fixture(destination: .summary)
        defer {
            fixture.close()
            NSPasteboard.general.clearContents()
        }
        let environment = fixture.environment
        let context = environment.weeklyPlanning
        fixture.settle()
        XCTAssertFalse(try fixture.copySummaryText().contains("摘要实时验收成果"))

        let id = try XCTUnwrap(environment.taskWorkspace.createDraft(title: "摘要实时验收成果", list: "工作",
            schedule: .init(dueAt: context.weekStart), priority: .none, tags: [], reminder: nil,
            repeatFrequency: .never, selectCreatedTask: false).taskID)
        _ = environment.taskWorkspace.complete(id)
        fixture.settle()

        let copied = try fixture.waitForSummary(containing: "摘要实时验收成果")
        XCTAssertTrue(copied.contains("摘要实时验收成果"))
        XCTAssertTrue(copied.contains("已完成"))
        XCTAssertTrue(copied.contains("• "))
        try fixture.screenshot("summary-live-rebuild", view: fixture.window.contentView)
    }

    func testSummaryCopyMenuOpensAboveFooterAndCopiesPlainText() throws {
        let fixture = Fixture(destination: .summary)
        defer {
            fixture.close()
            NSPasteboard.general.clearContents()
        }
        let environment = fixture.environment
        let context = environment.weeklyPlanning
        fixture.settle()
        let id = try XCTUnwrap(environment.taskWorkspace.createDraft(title: "摘要复制验收成果", list: "工作",
            schedule: .init(dueAt: context.weekStart), priority: .none, tags: [], reminder: nil,
            repeatFrequency: .never, selectCreatedTask: false).taskID)
        _ = environment.taskWorkspace.complete(id)
        fixture.settle()
        _ = try fixture.waitForSummary(containing: "摘要复制验收成果")

        NSPasteboard.general.clearContents()
        try fixture.click("summary.footer.复制")
        var menuItemView: NSView?
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            menuItemView = fixture.probe.attachedView("summary.copy.plainText")
            if menuItemView?.window != nil { break }
            fixture.settle()
        }
        let menuItem = try XCTUnwrap(menuItemView, "Missing copy menu item")
        let popup = try XCTUnwrap(menuItem.window)
        let trigger = try XCTUnwrap(fixture.probe.attachedView("summary.footer.复制"))
        let triggerWindow = try XCTUnwrap(trigger.window)
        let triggerFrame = triggerWindow.convertToScreen(trigger.convert(trigger.bounds, to: nil))
        XCTAssertGreaterThan(popup.frame.midY, triggerFrame.midY, "复制菜单应向上展开")
        try fixture.screenshot("summary-copy-menu", view: try XCTUnwrap(popup.contentView))
        try fixture.screenshot("summary-footer-copy", view: fixture.window.contentView)

        try fixture.click("summary.copy.plainText")
        fixture.settle()
        let copied = try XCTUnwrap(NSPasteboard.general.string(forType: .string))
        XCTAssertTrue(copied.contains("摘要复制验收成果"))
        XCTAssertTrue(copied.contains("已完成"))
        XCTAssertTrue(copied.contains("• "))

        try fixture.click("summary.footer.保存为")
        var emailItemView: NSView?
        let emailDeadline = Date().addingTimeInterval(1.5)
        while Date() < emailDeadline {
            emailItemView = fixture.probe.attachedView("summary.export.email")
            if emailItemView?.window != nil { break }
            fixture.settle()
        }
        let emailItem = try XCTUnwrap(emailItemView, "Missing email export item")
        let saveMenu = try XCTUnwrap(emailItem.window)
        try fixture.screenshot("summary-save-menu", view: try XCTUnwrap(saveMenu.contentView))
        try InspectorPanelTestSupport.sendEscape(to: saveMenu)
        fixture.settle()
    }

    /// 清单编辑弹框样张：直接宿主弹框内容，出图到
    /// /private/tmp/ux-flow-list-editor.png 供肉眼比对（无动画路径，XCTest 安全）。
    /// 尺寸跟 `SheetDialogMetrics.compactWidth` 走，改版后不要各写各的。
    fileprivate func deepDescendant(in root: NSView, where predicate: (NSView) -> Bool) -> NSView? {
        var stack: [NSView] = [root]
        while let view = stack.popLast() {
            if predicate(view) { return view }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }

    func testListEditorTickTickReplicaRender() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let environment = AppEnvironment(directory: directory)
        environment.companionEnabled = false
        let workspace = environment.taskWorkspace
        _ = workspace.createDraft(title: "样例任务", list: "工作", schedule: .init(dueAt: environment.weeklyPlanning.weekStart),
            priority: .none, tags: [], reminder: nil, repeatFrequency: .never,
            selectCreatedTask: false)
        let host = NSHostingView(rootView: TaskListEditorView(
                workspace: workspace, preferences: environment.viewPreferences, name: "工作")
            .environmentObject(environment)
            // 快照要拍「激活态」：测试宿主拿不到 key window，不设的话
            // 开关、按钮会按系统未激活外观出图（灰底），看起来像改坏了。
            .environment(\.controlActiveState, .key)
            .frame(width: SheetDialogMetrics.compactWidth, height: 560))
        let window = InspectorPanelTestSupport.ownerWindow(
            for: host, width: SheetDialogMetrics.compactWidth, height: 560)
        defer { window.close() }
        InspectorPanelTestSupport.settle(window)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: "/private/tmp/ux-flow-list-editor.png"))
    }

    func testSummaryContentPopoverStylesAutoEnableAndKeepPanelOpen() throws {
        let fixture = Fixture(destination: .summary)
        defer { fixture.close() }
        let environment = fixture.environment
        let context = environment.weeklyPlanning
        fixture.settle()
        let id = try XCTUnwrap(environment.taskWorkspace.createDraft(title: "显示内容验收成果", list: "工作",
            schedule: .init(dueAt: context.weekStart), priority: .none, tags: [], reminder: nil,
            repeatFrequency: .never, selectCreatedTask: false).taskID)
        _ = environment.taskWorkspace.complete(id)
        fixture.settle()

        try fixture.click("summary.setting.content")
        _ = try fixture.waitForAction("summary.content.field.taskName", timeout: 2)
        let field = try XCTUnwrap(fixture.probe.attachedView("summary.content.field.taskName"))
        let popup = try XCTUnwrap(field.window)
        XCTAssertEqual(popup.frame.width, 252, accuracy: 0.5)
        XCTAssertNotNil(fixture.probe.attachedView("summary.content.field.detail")?.window,
                        "详细内容应作为固定槽位显示")

        try fixture.click("summary.content.style.completedTime")
        _ = try fixture.waitForAction("summary.content.style.completedTime.dateTime", timeout: 2)
        try fixture.screenshot("summary-content-style", view: try XCTUnwrap(popup.contentView))
        try fixture.click("summary.content.style.completedTime.dateTime")
        fixture.settle()
        XCTAssertNil(fixture.probe.attachedView("summary.content.style.completedTime.dateTime")?.window,
                     "选择样式后内嵌样式菜单应收起")
        XCTAssertNotNil(fixture.probe.attachedView("summary.content.field.taskName")?.window,
                        "选择完成时间样式后内容弹层应保持打开")

        // 所属清单默认未勾选；选择样式应当直接启用它，而不是只改样式。
        try fixture.click("summary.content.style.list")
        _ = try fixture.waitForAction("summary.content.style.list.listGroup", timeout: 2)
        try fixture.click("summary.content.style.list.listGroup")
        fixture.settle()
        XCTAssertNotNil(fixture.probe.attachedView("summary.content.field.taskName")?.window,
                        "选择所属清单样式后内容弹层应保持打开")
        try fixture.screenshot("summary-content-popover", view: try XCTUnwrap(popup.contentView))
        try fixture.screenshot("summary-content-config", view: fixture.window.contentView)

        try InspectorPanelTestSupport.sendEscape(to: popup)
        fixture.settle()
        let copied = try fixture.waitForSummary(containing: "<工作>")
        // 摘要正文 P0 起走 document：清单段渲染为「图标回退 + 清单名」（▤ 工作）。
        XCTAssertTrue(copied.contains("▤ 工作"))
        XCTAssertTrue(copied.contains("[10月21日]"),
                      "完成时间样式改为日期+时间后仍按任务事实重建")
        try fixture.screenshot("summary-content-adopted", view: fixture.window.contentView)

        let applied = environment.summaryStore.options
        XCTAssertTrue(applied.content.contains(.list))
        XCTAssertEqual(applied.contentStyles.completedTime, .dateTime)
        XCTAssertEqual(applied.contentStyles.list, .listGroup)
    }
}
