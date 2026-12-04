import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class NotesNativeEditorIntegrationTests: XCTestCase {
    private var directories: [ObjectIdentifier: URL] = [:]
    private func fixture() -> AppEnvironment {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notes-native-editor-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        directories[ObjectIdentifier(environment)] = directory
        environment.navigation.destination = .notes
        return environment
    }

    private func host(_ environment: AppEnvironment,
                      onMenuTriggers: @escaping ([String: CGRect]) -> Void = { _ in },
                      onPopupRows: @escaping ([BusinessMenuRowFrame]) -> Void = { _ in }) -> NSHostingView<some View> {
        NSHostingView(rootView: NotesWorkspaceView(notes: environment.notesWorkspace,
            navigation: environment.navigation)
            .environmentObject(environment)
            .coordinateSpace(name: "business-menu")
            .environment(\.popupContentObservation, { content in
                AnyView(content
                    .coordinateSpace(name: "business-menu")
                    .onPreferenceChange(BusinessMenuRowFrames.self, perform: onPopupRows))
            })
            .onPreferenceChange(BusinessMenuTriggerFrames.self, perform: onMenuTriggers))
    }

    private func rightClickNote(_ id: UUID, in window: NSWindow) throws {
        let outline = try NotesDirectoryTestSupport.outline(in: XCTUnwrap(window.contentView))
        let rect = outline.rect(ofRow: try NotesDirectoryTestSupport.row(for: .note(id), in: outline))
        let point = outline.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point,
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
        XCTAssertTrue(PopupInteractionRegistry.shared.showContextMenu(for: event))
        InspectorPanelTestSupport.settle(window)
    }

    func testNoteRowRightClickSelectsRowAndOpensNote() throws {
        let environment = fixture()
        let notes = environment.notesWorkspace
        // 新笔记插在列表最前：先建「另一篇」，再建要右键的那篇。
        let other = notes.create()
        notes.edit(other) { $0.title = "另一篇"; $0.document = NativeDocument(plainText: "另一篇正文") }
        let first = notes.create()
        notes.edit(first) { $0.title = "右键笔记"; $0.document = NativeDocument(plainText: "正文") }
        notes.selectedID = other
        var menuRows: [BusinessMenuRowFrame] = []
        let host = host(environment, onPopupRows: { menuRows = $0 })
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1100, height: 720)
        defer { window.close() }

        let outline = try NotesDirectoryTestSupport.outline(in: host)
        try NotesDirectoryTestSupport.click(.note(first), in: outline, window: window)
        XCTAssertEqual(notes.selectedID, first)
        notes.selectedID = other

        try rightClickNote(first, in: window)
        let menu = try InspectorPanelTestSupport.panel(title: "操作菜单", below: window)
        XCTAssertEqual(notes.selectedID, first, "右键先选中目标行")
        // 打开笔记 / 移动到 / 更换图标 / 复制笔记正文 / 导出 Markdown / 移到垃圾桶
        XCTAssertEqual(menuRows.count, 6)
        try InspectorPanelTestSupport.click(try XCTUnwrap(menuRows.first).rect,
                                            in: try XCTUnwrap(menu.contentView), window: menu)
        XCTAssertFalse(menu.isVisible)
        try TipTapTaskTestSupport.wait("TipTap 笔记未打开") {
            environment.tipTapNoteEditor.presentedNoteID == first
        }
        XCTAssertEqual(notes.note(first)?.document.plainText, "正文")
    }

    func testNoteRowContextMenuMovesNoteIntoFolderThroughSubmenu() throws {
        let environment = fixture()
        let notes = environment.notesWorkspace
        let parent = try XCTUnwrap(notes.addFolder("工作", parentID: nil))
        let folder = try XCTUnwrap(notes.addFolder("会议", parentID: parent))
        let id = notes.create()
        notes.edit(id) { $0.title = "待归档笔记"; $0.document = NativeDocument(plainText: "正文") }
        var menuRows: [BusinessMenuRowFrame] = []
        let host = host(environment, onPopupRows: { menuRows = $0 })
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1100, height: 720)
        defer { window.close() }

        try rightClickNote(id, in: window)
        let menu = try InspectorPanelTestSupport.panel(title: "操作菜单", below: window)
        try InspectorPanelTestSupport.click(try XCTUnwrap(menuRows.dropFirst().first).rect,
                                            in: try XCTUnwrap(menu.contentView), window: menu)
        let child = try InspectorPanelTestSupport.panel(title: "移动到", below: window)
        // 未归档 / 工作 / 缩进的会议 / 移到新文件夹…
        let rowTop = PopupMetrics.menuInset + 2 * (PopupMetrics.menuRowHeight + 2)
        try InspectorPanelTestSupport.click(
            CGRect(x: 20, y: rowTop, width: 60, height: PopupMetrics.menuRowHeight),
            in: try XCTUnwrap(child.contentView), window: child)

        XCTAssertEqual(notes.notes.first { $0.id == id }?.folder, "会议")
        XCTAssertEqual(notes.notes.first { $0.id == id }?.folderID, folder)
        XCTAssertTrue(notes.isFolderExpanded(folder))
    }

    func testNoteRowContextMenuAppliesDirectoryIcon() throws {
        let environment = fixture()
        let notes = environment.notesWorkspace
        let id = notes.create(title: "图标测试")
        var menuRows: [BusinessMenuRowFrame] = []
        let host = host(environment, onPopupRows: { menuRows = $0 })
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1100, height: 720)
        defer { window.close() }
        window.appearance = NSAppearance(named: .darkAqua)

        try rightClickNote(id, in: window)
        let menu = try InspectorPanelTestSupport.panel(title: "操作菜单", below: window)
        try InspectorPanelTestSupport.click(try XCTUnwrap(menuRows.dropFirst(2).first).rect,
                                            in: try XCTUnwrap(menu.contentView), window: menu)
        let palette = try InspectorPanelTestSupport.panel(title: "更换图标", below: window)
        // SwiftUI 的网格按钮不出现在测试宿主的 AX 树中。点第一行的「会议」图标。
        try InspectorPanelTestSupport.click(CGRect(x: 139, y: 23, width: 12, height: 12),
                                            in: try XCTUnwrap(palette.contentView), window: palette)

        XCTAssertEqual(notes.notes.first { $0.id == id }?.icon, "person.2")
        XCTAssertFalse(palette.isVisible)
        XCTAssertFalse(menu.isVisible)
    }

    func testPlainPlaceholderDoesNotCoverAnEmptyFormattedBlock() async throws {
        let (view, window) = try await TipTapTaskTestSupport.open(.empty)
        defer { window.close() }
        let placeholder = "Boolean(document.querySelector('.note-body .is-empty[data-placeholder]'))"
        let empty = try await view.evaluateJavaScript(placeholder) as? Bool
        XCTAssertEqual(empty, true)
        let id = UUID()
        let heading = NativeDocument(blocks: [DocumentBlock(kind: .heading(2))])
        TipTapTaskTestSupport.display(heading, id: id, in: view)
        try await TipTapCompactTestSupport.wait("空标题未打开") { view.presentedID == id }
        let rendered = try await view.evaluateJavaScript("document.querySelector('.note-body > h2') !== null") as? Bool
        XCTAssertEqual(rendered, true)
    }

}
