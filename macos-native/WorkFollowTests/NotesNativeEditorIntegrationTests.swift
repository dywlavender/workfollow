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
                      onToolbarFrames: @escaping ([String: CGRect]) -> Void = { _ in },
                      onToolbarBounds: @escaping (CGRect) -> Void = { _ in },
                      onMenuTriggers: @escaping ([String: CGRect]) -> Void = { _ in },
                      onPopupRows: @escaping ([BusinessMenuRowFrame]) -> Void = { _ in }) -> NSHostingView<some View> {
        NSHostingView(rootView: NotesWorkspaceView(notes: environment.notesWorkspace,
            navigation: environment.navigation, tasks: environment.taskWorkspace)
            .environmentObject(environment)
            .coordinateSpace(name: "business-menu")
            .environment(\.popupContentObservation, { content in
                AnyView(content
                    .coordinateSpace(name: "business-menu")
                    .onPreferenceChange(BusinessMenuRowFrames.self, perform: onPopupRows))
            })
            .onPreferenceChange(BusinessMenuTriggerFrames.self, perform: onMenuTriggers)
            .onPreferenceChange(EditorToolbarCommandFramesKey.self, perform: onToolbarFrames)
            .onPreferenceChange(DocumentFormattingToolbarBoundsKey.self, perform: onToolbarBounds))
    }

    private func editor(in view: NSView) throws -> MilkdownWebView { try MilkdownTestSupport.editor(in: view) }

    func testNoteUsesTaskEditorAndRealFormattingControls() throws {
        let environment = fixture()
        let notes = environment.notesWorkspace
        notes.create()
        let id = try XCTUnwrap(notes.selectedID)
        notes.edit(id) { $0.title = "原生笔记"; $0.document = NativeDocument(plainText: "正文") }
        var toolbarFrames: [String: CGRect] = [:]
        var toolbarBounds = CGRect.zero
        let host = host(environment, onToolbarFrames: { toolbarFrames = $0 },
                        onToolbarBounds: { toolbarBounds = $0 })
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1100, height: 720)
        defer { window.close() }
        let editor = try editor(in: host)
        XCTAssertEqual(editor.documentIdentity, id)
        XCTAssertEqual(try MilkdownTestSupport.script(editor, "parseFloat(getComputedStyle(document.querySelector('.ProseMirror')).fontSize)") as? CGFloat, EditorPreferences.bodyFontSize)
        XCTAssertTrue(editor.usesContentHeight)
        try MilkdownTestSupport.select(editor, NSRange(location: 0, length: 2))
        // 格式工具条常驻在正文上方，不再依赖底栏 A 开关。
        try InspectorPanelTestSupport.waitUntil("Formatting toolbar did not render") {
            toolbarFrames["format.bold"] != nil && toolbarBounds.width > 0
        }
        let bold = try XCTUnwrap(toolbarFrames["format.bold"])
        XCTAssertGreaterThan(toolbarBounds.width, 0)
        let boldInHost = bold.offsetBy(dx: toolbarBounds.minX, dy: toolbarBounds.minY)
        try InspectorPanelTestSupport.click(boldInHost, in: host, window: window)
        try MilkdownTestSupport.wait("工具条加粗未提交") { notes.notes.first { $0.id == id }?.document.blocks[0].runs[0].marks.contains(.bold) == true }
        let document = try XCTUnwrap(notes.notes.first { $0.id == id }?.document)
        XCTAssertTrue(document.blocks[0].runs[0].marks.contains(.bold))
        XCTAssertTrue((window.firstResponder as? NSView)?.isDescendant(of: editor.webView) == true || window.firstResponder === editor.webView)
    }

    func testOfficialBlockHandleOpensHeadingMenuAndMovesOneNestedChecklistRow() throws {
        let heading = DocumentBlock(kind: .heading(2), runs: [.init(text: "项目进展")])
        let parent = DocumentBlock(kind: .bullet, runs: [.init(text: "评审清单")])
        let first = DocumentBlock(kind: .checklist(false), runs: [.init(text: "核对正文")], indentLevel: 1)
        let reminder = ChecklistItemMeta(reminderAt: Date(timeIntervalSinceReferenceDate: 9000), allDay: true)
        let second = DocumentBlock(kind: .checklist(true), runs: [.init(text: "发送纪要")], indentLevel: 1, checklist: reminder)
        let tail = DocumentBlock(kind: .paragraph, runs: [.init(text: "保留后文")])
        let original = NativeDocument(blocks: [heading, parent, first, second, tail])
        let environment = fixture()
        let notes = environment.notesWorkspace
        notes.create()
        let id = try XCTUnwrap(notes.selectedID)
        notes.edit(id) { $0.title = "拖动段落测试"; $0.document = original }
        let host = host(environment)
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1100, height: 720)
        defer { window.close() }
        let view = try editor(in: host)
        try MilkdownTestSupport.hoverBlock(view)
        XCTAssertEqual(try MilkdownTestSupport.script(view, "!!document.querySelector('.wf-block-handle > .icon-tabler-h-2')") as? Bool, true)
        try MilkdownTestSupport.script(view, "document.querySelector('.wf-block-handle').click()")
        try MilkdownTestSupport.wait("二级标题的段落菜单未出现") { view.menuPanel?.isVisible == true }
        try MilkdownTestSupport.chooseMenu(view, title: "三级标题")
        XCTAssertEqual(view.document.blocks.first?.kind, .heading(3))
        try MilkdownTestSupport.command(view, "undo")
        XCTAssertEqual(view.document, original)

        try MilkdownTestSupport.hoverBlock(view, at: 3)
        let drag = try XCTUnwrap(MilkdownTestSupport.script(view, """
            (() => {
              const handle = document.querySelector('.wf-block-handle');
              const target = document.querySelectorAll('.wf-checklist')[0];
              const rect = target.getBoundingClientRect();
              const source = handle.getBoundingClientRect();
              const point = { clientX: source.left + source.width / 2, clientY: source.top + source.height / 2 };
              const destination = { clientX: point.clientX, clientY: rect.top + 5 };
              const dataTransfer = new DataTransfer();
              const event = (type, coords) => new DragEvent(type, { bubbles: true, cancelable: true, dataTransfer, ...coords });
              handle.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, button: 0, ...point }));
              handle.dispatchEvent(event('dragstart', point));
              const draggedText = dataTransfer.getData('text/plain');
              const hit = document.elementFromPoint(destination.clientX, destination.clientY);
              const gutterHitsEditor = !!hit?.closest('.ProseMirror');
              hit?.dispatchEvent(event('dragover', destination));
              const hasDropCursor = !!document.querySelector('.wf-drop-cursor');
              hit?.dispatchEvent(event('drop', destination));
              handle.dispatchEvent(event('dragend', destination));
              return { draggedText, gutterHitsEditor, hasDropCursor, draggable: handle.draggable };
            })()
            """) as? [String: Any])
        XCTAssertEqual(drag["draggable"] as? Bool, true)
        XCTAssertEqual((drag["draggedText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), "发送纪要")
        XCTAssertEqual(drag["gutterHitsEditor"] as? Bool, true)
        XCTAssertEqual(drag["hasDropCursor"] as? Bool, true)
        try MilkdownTestSupport.wait("检查项调整顺序后未写回笔记") {
            notes.notes.first { $0.id == id }?.document.blocks.map(\.id) == [heading.id, parent.id, second.id, first.id, tail.id]
        }
        XCTAssertEqual(view.document.blocks, [heading, parent, second, first, tail])
        try MilkdownTestSupport.command(view, "undo")
        XCTAssertEqual(view.document, original)
    }

    func testContinuingAListInASavedNotePreservesItsItemsAndFollowingParagraphs() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notes-existing-list-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let notes = [DocumentBlockKind.bullet, .ordered, .checklist(true)].map { kind in
            Note(id: UUID(), title: "已有正文", document: NativeDocument(blocks: [
                .init(kind: .paragraph, runs: [.init(text: "前文")]),
                .init(kind: kind, runs: [.init(text: "已有一项")], listStart: kind == .ordered ? 7 : nil,
                      checklist: kind.isChecklist ? .init(reminderAt: Date(timeIntervalSinceReferenceDate: 9000)) : nil),
                .init(kind: kind, runs: [.init(text: "已有二项")]),
                .init(kind: .paragraph, runs: []),
                .init(kind: .paragraph, runs: [.init(text: "后续正文")]),
                .init(kind: .paragraph, runs: []),
            ]), folder: "未归档", updatedAt: Date())
        }
        try NativePreviewRepository(directory: directory).save(.init(tasks: notes.map { $0.migratedTask() }, notes: []))
        let environment = AppEnvironment(directory: directory)
        environment.navigation.destination = .notes
        let host = host(environment)
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1100, height: 720)
        defer { window.contentView = nil; window.close() }
        var savedDocuments: [UUID: NativeDocument] = [:]
        for note in notes {
            environment.notesWorkspace.selectedID = note.id
            let view = try MilkdownTestSupport.editor(in: host, id: note.id)
            let client = try MilkdownTestSupport.inputClient(view)
            let blocks = view.document.blocks
            let existingIndex = 2
            let offset = blocks.prefix(existingIndex + 1).map(\.plainText).joined(separator: "\n").utf16.count
            try MilkdownTestSupport.select(view, NSRange(location: offset, length: 0))
            func newline() throws {
                try MilkdownTestSupport.script(view, """
                    document.querySelector('.ProseMirror').dispatchEvent(new InputEvent('beforeinput', {
                      inputType: 'insertParagraph', bubbles: true, cancelable: true
                    }))
                    """)
            }
            try newline()
            let newIndex = existingIndex + 1
            let existingKind = blocks[existingIndex].kind
            let kind = existingKind.isChecklist ? DocumentBlockKind.checklist(false) : existingKind
            try MilkdownTestSupport.wait("第一次回车应续出空列表项", timeout: 2) {
                view.document.blocks.count == blocks.count + 1 && view.document.blocks[newIndex].kind == kind
            }
            let newItem = view.document.blocks[newIndex]
            let implicitRange = NSRange(location: NSNotFound, length: 0)
            client.setMarkedText("ceshi", selectedRange: NSRange(location: 5, length: 0),
                                 replacementRange: implicitRange)
            try MilkdownTestSupport.wait("没有收到新项的组合输入", timeout: 2) {
                view.document.blocks.dropFirst(newIndex).first?.plainText == "ceshi"
            }
            client.insertText("测试内容", replacementRange: implicitRange)
            try MilkdownTestSupport.wait("没有收到新项的候选词", timeout: 2) {
                view.document.plainText.contains("测试内容") &&
                    (try? MilkdownTestSupport.script(view, "workfollowEditor.imeLog().some(event => event.e === 'ce')")) as? Bool == true
            }
            let committed = try XCTUnwrap(view.document.blocks.dropFirst(newIndex).first)
            XCTAssertEqual(committed.id, newItem.id, "\(kind)")
            XCTAssertEqual(committed.kind, kind, "新文字刚上屏就应保留列表格式")
            XCTAssertEqual(committed.plainText, "测试内容", "新文字应留在新列表项")
            XCTAssertEqual(Array(view.document.blocks.prefix(newIndex)), Array(blocks.prefix(newIndex)))
            XCTAssertEqual(Array(view.document.blocks.dropFirst(newIndex + 1)), Array(blocks.dropFirst(newIndex)))
            try newline()
            try MilkdownTestSupport.wait("文字上屏后回车应继续列表", timeout: 2) {
                view.document.blocks.count == blocks.count + 2
            }
            XCTAssertEqual(view.document.blocks[newIndex + 1].kind, kind)
            XCTAssertEqual(view.document.blocks[newIndex + 1].plainText, "")
            XCTAssertEqual(Array(view.document.blocks.prefix(newIndex + 1)), Array(blocks.prefix(newIndex)) + [committed])
            XCTAssertEqual(Array(view.document.blocks.dropFirst(newIndex + 2)), Array(blocks.dropFirst(newIndex)))
            savedDocuments[note.id] = view.document
        }
        let saved = expectation(description: "列表和相邻段落已保存")
        environment.flush { error in
            XCTAssertNil(error)
            saved.fulfill()
        }
        wait(for: [saved], timeout: 5)
        let snapshot = try XCTUnwrap(NativePreviewRepository(directory: directory).load())
        for (id, document) in savedDocuments {
            let stored = try XCTUnwrap(snapshot.tasks.first { $0.id == id }?.document)
            XCTAssertEqual(QuillDeltaCodec.delta(from: stored), QuillDeltaCodec.delta(from: document))
        }
    }

    func testSwitchingNotesFlushesOutgoingCompositionAndPersistsEachDocument() throws {
        let environment = fixture()
        let notes = environment.notesWorkspace
        notes.create()
        let first = try XCTUnwrap(notes.selectedID)
        notes.edit(first) { $0.title = "第一篇"; $0.document = NativeDocument(plainText: "甲") }
        notes.create()
        let second = try XCTUnwrap(notes.selectedID)
        notes.edit(second) { $0.title = "第二篇"; $0.document = NativeDocument(plainText: "乙") }
        notes.selectedID = first
        let host = host(environment)
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1100, height: 720)
        defer { window.close() }
        let editor = try editor(in: host)
        try MilkdownTestSupport.select(editor, NSRange(location: 1, length: 0))
        let client = try MilkdownTestSupport.inputClient(editor)
        client.setMarkedText("组合输入", selectedRange: NSRange(location: 4, length: 0), replacementRange: client.selectedRange())
        InspectorPanelTestSupport.settle(window)
        // WebKit's input proxy does not synchronously report its marked range.
        // Verify the actual body before switching and the persisted value below.
        try MilkdownTestSupport.wait("WebKit 输入未进入正文") { editor.document.plainText == "甲组合输入" }
        notes.selectedID = second
        InspectorPanelTestSupport.settle(window)
        let rebound = try MilkdownTestSupport.editor(in: host, id: second)
        XCTAssertTrue(rebound === editor, "The shared editor rebinds its document rather than replacing its host")
        XCTAssertEqual(rebound.documentIdentity, second)
        XCTAssertEqual(rebound.document.plainText, "乙")
        XCTAssertEqual(notes.notes.first { $0.id == first }?.document.plainText, "甲组合输入")
        try MilkdownTestSupport.select(rebound, NSRange(location: 1, length: 0))
        try MilkdownTestSupport.command(rebound, "insertText", ["text": "续写"])
        InspectorPanelTestSupport.settle(window)
        let saved = expectation(description: "notes saved")
        environment.flush { error in XCTAssertNil(error); saved.fulfill() }
        wait(for: [saved], timeout: 5)
        let directory = try XCTUnwrap(directories[ObjectIdentifier(environment)])
        let reopened = try XCTUnwrap(NativePreviewRepository(directory: directory).load())
        XCTAssertEqual(reopened.tasks.first { $0.id == first }?.document.plainText, "甲组合输入")
        XCTAssertEqual(reopened.tasks.first { $0.id == second }?.document.plainText, "乙续写")
    }

    func testSwitchingNotesWhileComposingATitleKeepsEachNotesOwnTitle() throws {
        let environment = fixture()
        let notes = environment.notesWorkspace
        let first = notes.create()
        let second = notes.create()
        notes.edit(first) { $0.title = "第一篇" }
        notes.edit(second) { $0.title = "第二篇" }
        notes.selectedID = first
        let host = host(environment)
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1100, height: 720)
        defer { window.contentView = nil; window.close() }

        func titleField(in view: NSView) -> HeightTrackingTextField? {
            if let field = view as? HeightTrackingTextField { return field }
            return view.subviews.lazy.compactMap { titleField(in: $0) }.first
        }

        let title = try XCTUnwrap(titleField(in: host))
        XCTAssertTrue(window.makeFirstResponder(title))
        InspectorPanelTestSupport.settle(window)
        let editor = try XCTUnwrap(title.currentEditor() as? NSTextView)
        let end = NSRange(location: editor.string.utf16.count, length: 0)
        editor.setSelectedRange(end)
        editor.setMarkedText("gengxin", selectedRange: NSRange(location: 7, length: 0), replacementRange: end)
        XCTAssertTrue(editor.hasMarkedText())

        notes.selectedID = second
        InspectorPanelTestSupport.settle(window)

        let nextTitle = try XCTUnwrap(titleField(in: host))
        XCTAssertEqual(nextTitle.stringValue, "第二篇")
        XCTAssertEqual(notes.notes.first { $0.id == second }?.title, "第二篇")
    }

    func testNoteActionsMenuConvertsNoteToTaskInPlace() throws {
        let environment = fixture()
        let notes = environment.notesWorkspace
        let id = notes.create()
        notes.edit(id) { $0.title = "待转任务"; $0.document = NativeDocument(plainText: "保留正文") }
        var menuTriggers: [String: CGRect] = [:]
        var menuRows: [BusinessMenuRowFrame] = []
        let host = host(environment, onMenuTriggers: { menuTriggers = $0 },
                        onPopupRows: { menuRows = $0 })
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1100, height: 720)
        defer { window.close() }

        try InspectorPanelTestSupport.click(try XCTUnwrap(menuTriggers["笔记操作"]), in: host, window: window)
        let menu = try InspectorPanelTestSupport.panel(title: "笔记操作", below: window)
        // Rows: 收藏 / 复制笔记正文 / 保存为笔记模板 / 导出为 / 转换为任务 / 移到垃圾桶.
        XCTAssertEqual(menuRows.count, 6)
        let convert = try XCTUnwrap(menuRows.dropLast().last)
        try InspectorPanelTestSupport.click(convert.rect,
                                            in: try XCTUnwrap(menu.contentView), window: menu)

        XCTAssertTrue(notes.notes.isEmpty)
        XCTAssertNil(notes.selectedID)
        XCTAssertEqual(environment.taskWorkspace.task(for: id)?.kind, .text)
        XCTAssertEqual(environment.taskWorkspace.task(for: id)?.document.plainText, "保留正文")
        XCTAssertEqual(environment.taskWorkspace.tasksInActiveLists.map(\.id), [id])
    }

    /// 树化后首行位置：页头 44 + 间距 8 + 搜索 34 + 间距 8 + 作用域 26 + 间距 8
    /// + 「未归档」文件夹行 30 + 笔记行 28 的中心 ≈ 距顶 174。
    /// SwiftUI 树节点不暴露 AX 元素，这里按固定列布局定位。
    private func rightClickFirstNoteRow(in window: NSWindow) throws {
        let height = try XCTUnwrap(window.contentView).bounds.height
        let point = NSPoint(x: 96, y: height - 174)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point,
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
        XCTAssertTrue(PopupInteractionRegistry.shared.showContextMenu(for: event))
        InspectorPanelTestSupport.settle(window)
    }

    func testNoteRowRightClickSelectsRowAndTogglesFavorite() throws {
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

        // 行上挂 .draggable 后，普通点击仍要能选中并打开详情。
        try InspectorPanelTestSupport.click(CGRect(x: 96, y: 168, width: 12, height: 12),
                                            in: host, window: window)
        XCTAssertEqual(notes.selectedID, first)
        notes.selectedID = other

        try rightClickFirstNoteRow(in: window)
        let menu = try InspectorPanelTestSupport.panel(title: "操作菜单", below: window)
        XCTAssertEqual(notes.selectedID, first, "右键先选中目标行")
        // 打开笔记 / 收藏 / 移动到 / 更换图标 / 复制笔记正文 / 导出为 / 转换为任务 / 移到垃圾桶
        XCTAssertEqual(menuRows.count, 8)
        try InspectorPanelTestSupport.click(menuRows[1].rect,
                                            in: try XCTUnwrap(menu.contentView), window: menu)
        XCTAssertEqual(notes.notes.first { $0.id == first }?.favorite, true)
        XCTAssertFalse(menu.isVisible)
    }

    func testNoteRowContextMenuMovesNoteIntoFolderThroughSubmenu() throws {
        let environment = fixture()
        let notes = environment.notesWorkspace
        XCTAssertTrue(notes.addFolder("会议"))
        let id = notes.create()
        notes.edit(id) { $0.title = "待归档笔记"; $0.document = NativeDocument(plainText: "正文") }
        var menuRows: [BusinessMenuRowFrame] = []
        let host = host(environment, onPopupRows: { menuRows = $0 })
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1100, height: 720)
        defer { window.close() }

        try rightClickFirstNoteRow(in: window)
        let menu = try InspectorPanelTestSupport.panel(title: "操作菜单", below: window)
        try InspectorPanelTestSupport.click(menuRows[2].rect,
                                            in: try XCTUnwrap(menu.contentView), window: menu)
        let child = try InspectorPanelTestSupport.panel(title: "移动到", below: window)
        // 子菜单行不暴露 AX；按共用菜单几何点第二行（未归档 / 会议 / 移到新文件夹…）。
        let rowTop = PopupMetrics.menuInset + PopupMetrics.menuRowHeight + 2
        try InspectorPanelTestSupport.click(
            CGRect(x: 20, y: rowTop, width: 60, height: PopupMetrics.menuRowHeight),
            in: try XCTUnwrap(child.contentView), window: child)

        XCTAssertEqual(notes.notes.first { $0.id == id }?.folder, "会议")
        XCTAssertEqual(notes.notes.first { $0.id == id }?.folderID, notes.folderID(named: "会议"))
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

        try rightClickFirstNoteRow(in: window)
        let menu = try InspectorPanelTestSupport.panel(title: "操作菜单", below: window)
        try InspectorPanelTestSupport.click(try XCTUnwrap(menuRows.dropFirst(3).first).rect,
                                            in: try XCTUnwrap(menu.contentView), window: menu)
        let palette = try InspectorPanelTestSupport.panel(title: "更换图标", below: window)
        // SwiftUI 的网格按钮不出现在测试宿主的 AX 树中。点第一行的「会议」图标。
        try InspectorPanelTestSupport.click(CGRect(x: 139, y: 23, width: 12, height: 12),
                                            in: try XCTUnwrap(palette.contentView), window: palette)

        XCTAssertEqual(notes.notes.first { $0.id == id }?.icon, "person.2")
        XCTAssertFalse(palette.isVisible)
        XCTAssertFalse(menu.isVisible)
    }

    func testLongNoteUsesOuterCompactScrollView() throws {
        let environment = fixture()
        let notes = environment.notesWorkspace
        notes.create()
        let id = try XCTUnwrap(notes.selectedID)
        let body = (1...70).map { "第\($0)段：检查长笔记滚动" }.joined(separator: "\n")
        notes.edit(id) { $0.title = "长笔记"; $0.document = NativeDocument(plainText: body) }
        let host = host(environment)
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1100, height: 720)
        defer { window.close() }
        let editor = try editor(in: host)
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        XCTAssertFalse(scroll.documentView === editor)
        XCTAssertEqual(scroll.scrollerStyle, .overlay)
        try MilkdownTestSupport.command(editor, "focusEnd")
        InspectorPanelTestSupport.settle(window)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        XCTAssertEqual(editor.document.plainText, body)
    }

    func testPlainPlaceholderDoesNotCoverAnEmptyFormattedBlock() {
        XCTAssertTrue(DocumentEditorPlaceholder.isVisible(for: .empty))
        for kind: DocumentBlockKind in [.heading(1), .bullet, .checklist(false), .quote, .code] {
            let document = NativeDocument(blocks: [DocumentBlock(kind: kind)])
            XCTAssertFalse(DocumentEditorPlaceholder.isVisible(for: document))
        }
    }
}
