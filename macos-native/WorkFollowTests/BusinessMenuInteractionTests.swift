import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class BusinessMenuInteractionTests: XCTestCase {
    private final class Probe {
        var triggers: [String: CGRect] = [:]
        var popupTriggers: [String: CGRect] = [:]
        var rows: [BusinessMenuRowFrame] = []
        var actions: [DialogActionAnchor: CGRect] = [:]
        var popupActions: [DialogActionAnchor: CGRect] = [:]
    }
    private final class Model: ObservableObject {
        @Published var selection = 0
        @Published var flag = false
        @Published var hovering = true
        @Published var menuPresented = false
        var actions = 0
    }
    private struct KeyboardFixture: View {
        @ObservedObject var model: Model
        var body: some View {
            BusinessMenu(title: "排序") {
                BusinessMenuOption("原顺序", selected: model.selection == 0) { model.selection = 0; model.actions += 1 }
                Button("不可用") { model.actions += 100 }.disabled(true)
                BusinessMenuOption("按日期", selected: model.selection == 2) { model.selection = 2; model.actions += 1 }
            } label: { Text("排序").frame(width: 80, height: 28) }
        }
    }
    private struct NestedFixture: View {
        @ObservedObject var model: Model
        var body: some View {
            BusinessMenu(title: "列表操作") {
                Toggle("隐藏已完成", isOn: $model.flag)
                BusinessMenu("显示设置") {
                    BusinessMenuOption("优先级") { model.actions += 1 }
                }
                Button("编辑") { model.actions += 10 }
            } label: { Text("列表操作").frame(width: 100, height: 28) }
        }
    }
    private struct SearchFixture: View {
        @ObservedObject var model: Model
        var body: some View {
            BusinessPicker("关联任务", selection: $model.selection,
                options: (0..<40).map { BusinessChoice($0, "任务 \($0)", symbol: "checklist") },
                widthRange: PopupMetrics.focusTaskMenuWidthRange).frame(width: 260)
        }
    }
    private final class SummaryModel: ObservableObject {
        @Published var showing = true
        var applied: SummaryFilter?
        var cancelled = false
    }
    private struct SummaryFixture: View {
        @ObservedObject var model: SummaryModel
        var body: some View {
            SummarySettingControl(title: "更多", value: "无", isPresented: $model.showing,
                width: SummaryPopoverMetrics.moreWidth) {
                SummaryMorePopover(filter: .all, tags: ["学习", "工作"], onApply: {
                    model.applied = $0; model.showing = false
                }, onCancel: {
                    model.cancelled = true; model.showing = false
                })
            }.frame(width: 360)
        }
    }

    func testPickerAdaptsToShortOptionsAndLongTaskTitles() throws {
        let cases: [(String, String, ClosedRange<CGFloat>?, CGFloat)] = [
            ("提醒单位", "分钟", nil, PopupMetrics.menuWidthTight),
            ("关联任务", String(repeating: "长任务标题", count: 12),
             PopupMetrics.focusTaskMenuWidthRange, PopupMetrics.relationPickerWidth)
        ]
        for (title, option, range, expectedWidth) in cases {
            let probe = Probe()
            let owner = host(BusinessPicker(title, selection: .constant(1),
                options: [BusinessChoice(1, option), BusinessChoice(2, "其他")],
                widthRange: range), probe: probe)
            defer { owner.close() }
            try open(title, probe: probe, owner: owner)
            XCTAssertEqual(try panel(title, below: owner).frame.width, expectedWidth, accuracy: 0.5)
        }
    }

    func testRangedMenuMeasuresShortAndLongLabelsWithinBounds() throws {
        let cases: [(String, CGFloat)] = [("收集箱", 160), (String(repeating: "长清单名称", count: 12), 280)]
        for (label, expected) in cases {
            let probe = Probe()
            let menuTrigger = BusinessMenu(widthRange: 160...280, title: "移动到清单") {
                BusinessMenuOption(label, symbol: "tray") {}
            } label: { Text("选择清单").padding(6) }
            let owner = host(menuTrigger, probe: probe)
            defer { owner.close() }
            try open("移动到清单", probe: probe, owner: owner)
            XCTAssertEqual(try panel("移动到清单", below: owner).frame.width, expected, accuracy: 1)
        }
    }

    func testKeyboardSelectionSkipsDisabledRowsCommitsOnceAndClosesTheMenu() throws {
        let model = Model(), probe = Probe()
        let owner = host(KeyboardFixture(model: model), probe: probe)
        defer { owner.close() }
        let ownerFrame = owner.frame
        try open("排序", probe: probe, owner: owner)
        let menu = try panel("排序", below: owner)
        // 菜单按内容量宽：三个短词条自然宽 ~104，夹到紧凑下限 132，不再是 224。
        XCTAssertEqual(menu.frame.width, PopupMetrics.menuWidthTight, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(menu.frame.height, 3 * PopupMetrics.menuRowHeight)
        XCTAssertLessThan(menu.frame.height, 150, "短菜单按内容测高")
        XCTAssertEqual(probe.rows.count, 3)
        let first = try XCTUnwrap(probe.rows.first)
        XCTAssertEqual(first.rect.height, PopupMetrics.menuRowHeight, accuracy: 0.5)
        try key(125, to: menu)
        try InspectorPanelTestSupport.sendReturn(to: menu)
        XCTAssertEqual(model.selection, 2)
        XCTAssertEqual(model.actions, 1)
        XCTAssertFalse(menu.isVisible)
        XCTAssertEqual(owner.frame, ownerFrame)
        try open("排序", probe: probe, owner: owner)
        let reopened = try panel("排序", below: owner)
        try InspectorPanelTestSupport.sendEscape(to: reopened)
        XCTAssertFalse(reopened.isVisible)
        XCTAssertEqual(model.actions, 1, "Escape 不执行菜单动作")
    }

    func testToggleKeepsParentOpenAndChildEscapeAndSelectionRespectTheMenuChain() throws {
        let model = Model(), probe = Probe()
        let owner = host(NestedFixture(model: model), probe: probe)
        defer { owner.close() }
        try open("列表操作", probe: probe, owner: owner)
        let parent = try panel("列表操作", below: owner)
        let original = parent.frame
        let parentRows = probe.rows
        XCTAssertEqual(parentRows.count, 3)
        try click(parentRows[0].rect, in: parent)
        XCTAssertTrue(model.flag)
        XCTAssertTrue(parent.isVisible)
        try click(parentRows[1].rect, in: parent)
        let child = try panel("显示设置", below: owner)
        XCTAssertTrue(child.parent === parent)
        XCTAssertEqual(parent.frame, original)
        try InspectorPanelTestSupport.sendEscape(to: child)
        XCTAssertFalse(child.isVisible)
        XCTAssertTrue(parent.isVisible)
        try key(125, to: owner)
        try key(125, to: owner)
        try key(124, to: owner)
        let reopened = try panel("显示设置", below: owner)
        XCTAssertTrue(reopened.isVisible)
        try InspectorPanelTestSupport.sendReturn(to: owner)
        XCTAssertEqual(model.actions, 1)
        XCTAssertTrue(InspectorPanelTestSupport.visibleWindows(below: owner).isEmpty)
    }

    func testLongPickerSearchFiltersWithoutChangingValueAndResetsAfterSelection() throws {
        let model = Model(), probe = Probe()
        let owner = host(SearchFixture(model: model), probe: probe)
        defer { owner.close() }
        let frame = owner.frame
        try open("关联任务", probe: probe, owner: owner)
        let menu = try panel("关联任务", below: owner)
        XCTAssertEqual(menu.frame.width, PopupMetrics.focusTaskMenuWidthRange.lowerBound, accuracy: 0.5)
        XCTAssertLessThanOrEqual(menu.frame.height, PopupMetrics.menuMaximumHeight + 60)
        let field = try XCTUnwrap(textFields(in: try XCTUnwrap(menu.contentView)).first { $0.isEditable })
        menu.makeFirstResponder(field)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("任务 37", replacementRange: editor.selectedRange())
        InspectorPanelTestSupport.settle(owner)
        XCTAssertEqual(model.selection, 0, "搜索不提交选择")
        XCTAssertEqual(menu.frame.width, PopupMetrics.focusTaskMenuWidthRange.lowerBound, accuracy: 0.5)
        XCTAssertEqual(probe.rows.count, 1)
        try key(123, to: menu)
        XCTAssertTrue(menu.isVisible, "在搜索框按左右箭头应移动光标")
        try InspectorPanelTestSupport.sendReturn(to: menu)
        XCTAssertEqual(model.selection, 37)
        XCTAssertFalse(menu.isVisible)
        try open("关联任务", probe: probe, owner: owner)
        let reopened = try panel("关联任务", below: owner)
        XCTAssertEqual(probe.rows.count, 40)
        let selected = probe.rows[37].rect
        XCTAssertTrue(try XCTUnwrap(reopened.contentView).bounds.contains(CGPoint(x: selected.midX, y: selected.midY)),
                      "重开长列表后，当前选项应滚动到可见范围")
        let search = try XCTUnwrap(textFields(in: try XCTUnwrap(reopened.contentView)).first { $0.isEditable })
        XCTAssertEqual(search.stringValue, "")
        XCTAssertEqual(owner.frame, frame)
    }

    func testSummaryNestedTagPickerPreservesCancelAndConfirmDraftSemantics() throws {
        for confirm in [false, true] {
            let probe = Probe(), model = SummaryModel()
            let owner = host(SummaryFixture(model: model), probe: probe)
            defer { owner.close() }
            let parent = try panel("摘要：更多", below: owner)
            let ownerFrame = owner.frame, parentFrame = parent.frame
            try click(try XCTUnwrap(probe.popupTriggers["标签"]), in: parent)
            let tags = try panel("标签", below: owner)
            XCTAssertTrue(tags.parent === parent)
            XCTAssertEqual(probe.rows.count, 3)
            try InspectorPanelTestSupport.sendEscape(to: parent)
            XCTAssertFalse(tags.isVisible)
            XCTAssertTrue(parent.isVisible, "父窗口收到 Escape 时先关闭二级下拉")
            XCTAssertNil(model.applied)
            XCTAssertFalse(model.cancelled)
            try click(try XCTUnwrap(probe.popupTriggers["标签"]), in: parent)
            let reopened = try panel("标签", below: owner)
            try key(125, to: parent)
            try key(125, to: parent)
            try InspectorPanelTestSupport.sendReturn(to: parent)
            XCTAssertFalse(reopened.isVisible)
            XCTAssertTrue(parent.isVisible, "二级选项的回车不能触发父筛选卡确定")
            XCTAssertNil(model.applied)
            try click(try XCTUnwrap(probe.popupTriggers["优先级"]), in: parent)
            let priority = try panel("优先级", below: owner)
            XCTAssertTrue(priority.parent === parent)
            XCTAssertEqual(probe.rows.count, 5)
            try click(probe.rows[1].rect, in: priority)
            XCTAssertFalse(priority.isVisible)
            XCTAssertNil(model.applied, "二级下拉只修改父面板草稿")
            XCTAssertEqual(parent.frame, parentFrame)
            XCTAssertEqual(owner.frame, ownerFrame)
            let action = try XCTUnwrap(probe.popupActions[confirm ? .primary : .cancel])
            try click(action, in: parent)
            XCTAssertTrue(InspectorPanelTestSupport.visibleWindows(below: owner).isEmpty)
            if confirm {
                XCTAssertEqual(model.applied?.tagName, "工作")
                XCTAssertEqual(model.applied?.priority, .high)
                XCTAssertFalse(model.cancelled)
            } else {
                XCTAssertNil(model.applied)
                XCTAssertTrue(model.cancelled)
            }
        }
    }

    func testVisibilityMenuMeasuresCompactWidthWithAnySelection() {
        let options = SmartListVisibility.menuOrder.map { BusinessChoice($0, $0.title) }
        for selection in SmartListVisibility.menuOrder {
            let width = BusinessMenuContent.measureWidth {
                BusinessMenuChoices(selection: .constant(selection), options: options)
            }
            XCTAssertLessThanOrEqual(width, PopupMetrics.menuWidthCompact)
        }
    }

    func testRightClickUsesTheSameRowsAndAnchorsToTheClickLocation() throws {
        let probe = Probe(), model = Model()
        let owner = host(Text("任务区域").frame(width: 240, height: 80)
            .businessContextMenu { Button("打开任务") { model.actions += 1 } }, probe: probe)
        defer { owner.close() }
        let point = CGPoint(x: 80, y: owner.contentView!.bounds.height - 55)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point,
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: owner.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        XCTAssertTrue(PopupInteractionRegistry.shared.showContextMenu(for: event))
        InspectorPanelTestSupport.settle(owner)
        let menu = try panel("操作菜单", below: owner)
        let screen = owner.convertToScreen(CGRect(origin: point, size: .zero))
        XCTAssertEqual(menu.frame.minX, screen.minX, accuracy: 1)
        XCTAssertEqual(menu.frame.maxY, screen.minY, accuracy: 1)
        XCTAssertEqual(menu.frame.width, PopupMetrics.menuWidthTight, accuracy: 0.5,
                       "单项右键菜单按内容收窄，不再铺 224")
        XCTAssertEqual(probe.rows.count, 1)
        try click(probe.rows[0].rect, in: menu)
        XCTAssertEqual(model.actions, 1)
        XCTAssertFalse(menu.isVisible)
    }

    private struct HoverFixture: View {
        @ObservedObject var model: Model
        var body: some View {
            BusinessMenu(title: "侧栏操作", isPresented: $model.menuPresented) {
                Button("编辑清单") { model.actions += 1 }
            } label: { Text("⋯").frame(width: 28, height: 28) }
            .opacity(model.hovering || model.menuPresented ? 1 : 0)
            .disabled(!model.hovering && !model.menuPresented)
        }
    }
    func testHoverOnlyEntryStaysAvailableWhileItsMenuIsOpen() throws {
        let model = Model(), probe = Probe()
        let owner = host(HoverFixture(model: model), probe: probe)
        defer { owner.close() }
        try open("侧栏操作", probe: probe, owner: owner)
        let menu = try panel("侧栏操作", below: owner)
        XCTAssertTrue(model.menuPresented)
        model.hovering = false
        InspectorPanelTestSupport.settle(owner)
        XCTAssertTrue(menu.isVisible, "移入菜单后，来源行失去悬停不能关闭或禁用菜单")
        try click(try XCTUnwrap(probe.rows.first).rect, in: menu)
        XCTAssertEqual(model.actions, 1)
        XCTAssertFalse(model.menuPresented)
        XCTAssertFalse(menu.isVisible)
    }

    func testActualInspectorListMenuMovesTheTaskAndClosesWhenSelectionChanges() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false), probe = Probe()
        XCTAssertTrue(workspace.saveList("工作"))
        let first = try XCTUnwrap(workspace.createTask(title: "待移动", in: .inbox).taskID)
        let second = try XCTUnwrap(workspace.createTask(title: "另一条", in: .inbox).taskID)
        workspace.select(first)
        let owner = host(TaskInspectorShell(workspace: workspace, showBack: false)
            .environmentObject(AppEnvironment()), probe: probe)
        defer { owner.close() }
        try open("移动到清单", probe: probe, owner: owner)
        let menu = try panel("移动到清单", below: owner)
        let index = try XCTUnwrap(workspace.availableListNames.firstIndex(of: "工作"))
        try click(probe.rows[index].rect, in: menu)
        XCTAssertEqual(workspace.task(for: first)?.list.name, "工作")
        XCTAssertFalse(menu.isVisible)
        try open("移动到清单", probe: probe, owner: owner)
        let reopened = try panel("移动到清单", below: owner)
        workspace.select(second)
        InspectorPanelTestSupport.settle(owner)
        XCTAssertFalse(reopened.isVisible, "切换详情后不能保留上一条任务的菜单")
        XCTAssertEqual(workspace.task(for: second)?.list, .inbox)
    }

    func testActualQuickComposerMenusKeepTheDraftUntilReturnCreatesTheTask() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false), probe = Probe()
        XCTAssertTrue(workspace.saveList("工作"))
        var closed = false
        let owner = host(TaskQuickComposer(workspace: workspace, fallbackSchedule: TaskSchedule(),
            presetSchedule: nil, presetPriority: .none, requestClose: { closed = true }), probe: probe)
        defer { owner.close() }
        try open("优先级", probe: probe, owner: owner)
        let priority = try panel("优先级", below: owner)
        XCTAssertEqual(priority.frame.width, PopupMetrics.taskPriorityMenuWidth, accuracy: 0.5)
        // Content measurement resizes the native menu on the next run-loop
        // turn. Wait for all options to fit before dispatching the click.
        let priorityHeight = CGFloat(TaskPriority.menuOrder.count) * PopupMetrics.menuRowHeight
            + CGFloat(TaskPriority.menuOrder.count - 1) * 2 + PopupMetrics.menuInset * 2
        let deadline = Date().addingTimeInterval(1)
        while priority.frame.height < priorityHeight - 0.5, Date() < deadline {
            InspectorPanelTestSupport.settle(owner, duration: 0.02)
        }
        XCTAssertEqual(priority.frame.height, priorityHeight, accuracy: 0.5)
        try click(probe.rows[0].rect, in: priority)
        try open("清单", probe: probe, owner: owner)
        let list = try panel("清单", below: owner)
        let index = try XCTUnwrap(workspace.availableListNames.firstIndex(of: "工作"))
        try click(probe.rows[index].rect, in: list)
        XCTAssertTrue(workspace.allTasks.isEmpty, "选择属性不能提前创建任务")
        let field = try XCTUnwrap(textFields(in: try XCTUnwrap(owner.contentView)).first { $0.isEditable })
        owner.makeFirstResponder(field)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("完成周报", replacementRange: editor.selectedRange())
        InspectorPanelTestSupport.settle(owner)
        // Native text-command dispatch works in the temporary host even when
        // macOS refuses to make that process the active application.
        editor.insertNewline(nil)
        InspectorPanelTestSupport.settle(owner)
        let created = try XCTUnwrap(workspace.allTasks.first)
        XCTAssertEqual(created.title, "完成周报")
        XCTAssertEqual(created.list.name, "工作")
        XCTAssertEqual(created.priority, .high)
        XCTAssertTrue(closed)
    }

    func testMenusRenderWithTheSameGeometryInLightAndDarkAppearance() throws {
        let directory = URL(fileURLWithPath: "/Users/dongyangwei/.codex/visualizations/2026/10/13/01a135b2-f44a-7673-88db-eb71f3dc8cc1/business-popups")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var sizes: [CGSize] = []
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let controller = BusinessMenuController()
            let view = BusinessMenuContent(controller: controller, close: {}, dismissAll: {}) {
                BusinessMenuSection(title: "分组")
                BusinessMenuOption("按清单", selected: true, symbol: "tray") {}
                BusinessMenuOption("按标签", symbol: "tag") {}
                Divider()
                Button("恢复默认排序", systemImage: "arrow.counterclockwise") {}
                Button("删除分组", role: .destructive) {}
                Button("暂不可用") {}.disabled(true)
            }.frame(width: PopupMetrics.menuWidth).background(WFColors.content)
            let host = NSHostingView(rootView: view)
            let owner = InspectorPanelTestSupport.ownerWindow(for: host, width: PopupMetrics.menuWidth, height: 230)
            owner.appearance = NSAppearance(named: appearance)
            InspectorPanelTestSupport.settle(owner)
            let size = host.fittingSize
            sizes.append(size)
            let bounds = host.bounds
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: bounds))
            host.cacheDisplay(in: bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("menu-\(name).png"))
            owner.close()
        }
        XCTAssertEqual(sizes[0].width, sizes[1].width, accuracy: 0.5)
        XCTAssertEqual(sizes[0].height, sizes[1].height, accuracy: 0.5)
    }

    @ViewBuilder
    private func noteContextMenuSample() -> some View {
        BusinessMenuOption("打开笔记", symbol: "doc.text") {}
        BusinessMenuOption("打开独立浮窗", symbol: "rectangle.on.rectangle") {}
        BusinessMenuOption("收藏", symbol: "star") {}
        Divider()
        BusinessMenu("移动到", systemImage: "folder") { EmptyView() }
        BusinessMenu("更换图标", systemImage: "face.smiling", width: 252) { EmptyView() }
        Divider()
        BusinessMenuOption("复制笔记正文", symbol: "doc.on.doc") {}
        BusinessMenu("导出笔记", systemImage: "square.and.arrow.up") { EmptyView() }
        Divider()
        BusinessMenuOption("移到垃圾桶", symbol: "trash", destructive: true) {}
    }

    @ViewBuilder
    private func moveFolderMenuSample() -> some View {
        BusinessMenuOption("未归档", symbol: "tray") {}
        Divider()
        BusinessMenuOption("日常工作", symbol: "folder") {}
        BusinessMenuOption("每周", selected: true, symbol: "folder") {}
        BusinessMenuOption("会议纪要", symbol: "folder") {}
        BusinessMenuOption("周会", symbol: "folder", indent: 1) {}
        BusinessMenuOption("Markdown 笔记", symbol: "folder") {}
        Divider()
        BusinessMenuOption("移到新文件夹…", symbol: "folder.badge.plus") {}
    }

    func testNoteContextMenuMeasuresFullChineseLabelsAndIndentsSubfolders() throws {
        let measuredNote = BusinessMenuContent.measureWidth { self.noteContextMenuSample() }
        XCTAssertGreaterThan(measuredNote, PopupMetrics.menuWidthTight + 10,
                             "六字操作项应按自然宽展开，不再压扁到 132pt 导致打...浮窗")
        XCTAssertLessThanOrEqual(measuredNote, PopupMetrics.menuWidth)

        let measuredMove = BusinessMenuContent.measureWidth { self.moveFolderMenuSample() }
        XCTAssertGreaterThan(measuredMove, PopupMetrics.menuWidthTight + 16,
                             "子文件夹菜单应完整容纳 Markdown 笔记 与 移到新文件夹…")
        XCTAssertLessThanOrEqual(measuredMove, PopupMetrics.menuWidth)

        if let path = ProcessInfo.processInfo.environment["WORKFOLLOW_MENU_CAPTURE_DIR"] {
            let dir = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let leftMenu = BusinessMenuContent(controller: BusinessMenuController(), close: {}, dismissAll: {},
                                               maximumHeight: nil) { self.noteContextMenuSample() }
                .frame(width: measuredNote)
                .background(WFColors.content, in: RoundedRectangle(cornerRadius: PopupMetrics.cornerRadius))
                .overlay(RoundedRectangle(cornerRadius: PopupMetrics.cornerRadius).stroke(WFColors.border, lineWidth: 1))
            let rightMenu = BusinessMenuContent(controller: BusinessMenuController(), close: {}, dismissAll: {},
                                                maximumHeight: nil) { self.moveFolderMenuSample() }
                .frame(width: measuredMove)
                .background(WFColors.content, in: RoundedRectangle(cornerRadius: PopupMetrics.cornerRadius))
                .overlay(RoundedRectangle(cornerRadius: PopupMetrics.cornerRadius).stroke(WFColors.border, lineWidth: 1))
            let preview = HStack(alignment: .top, spacing: 12) { leftMenu; rightMenu }
                .padding(16)
                .background(WFColors.secondarySurface)
            let host = NSHostingView(rootView: preview)
            host.appearance = NSAppearance(named: .aqua)
            let size = host.fittingSize
            let owner = InspectorPanelTestSupport.ownerWindow(for: host, width: size.width, height: size.height)
            InspectorPanelTestSupport.settle(owner)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: dir.appendingPathComponent("note-context-menu-light.png"))
            owner.close()
        }
    }

    private func host<Content: View>(_ content: Content, probe: Probe) -> NSWindow {
        let root = content.padding(24).frame(width: 640, height: 480, alignment: .topLeading)
            .coordinateSpace(name: "business-menu").coordinateSpace(name: "dialog-render")
            .onPreferenceChange(BusinessMenuTriggerFrames.self) { probe.triggers = $0 }
            .onPreferenceChange(DialogActionFrames.self) { probe.actions = $0 }
            .environment(\.popupContentObservation, { content in
                AnyView(content.coordinateSpace(name: "business-menu").coordinateSpace(name: "dialog-render")
                    .onPreferenceChange(BusinessMenuRowFrames.self) { if !$0.isEmpty { probe.rows = $0 } }
                    .onPreferenceChange(BusinessMenuTriggerFrames.self) { if !$0.isEmpty { probe.popupTriggers = $0 } }
                    .onPreferenceChange(DialogActionFrames.self) { if !$0.isEmpty { probe.popupActions = $0 } })
            })
        return InspectorPanelTestSupport.ownerWindow(for: NSHostingView(rootView: root), width: 640, height: 480)
    }
    private func open(_ title: String, probe: Probe, owner: NSWindow) throws {
        try click(try XCTUnwrap(probe.triggers[title]), in: owner)
    }
    private func panel(_ title: String, below owner: NSWindow) throws -> NSPanel {
        try InspectorPanelTestSupport.panel(title: title, below: owner)
    }
    private func click(_ frame: CGRect, in window: NSWindow) throws {
        try InspectorPanelTestSupport.click(frame, in: try XCTUnwrap(window.contentView), window: window)
    }
    private func key(_ code: UInt16, to window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        NSApp.sendEvent(event)
        InspectorPanelTestSupport.settle(window)
    }
    private func textFields(in view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { textFields(in: $0) }
    }
}
