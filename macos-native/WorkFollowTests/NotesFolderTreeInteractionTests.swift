import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
enum NotesDirectoryTestSupport {
    static func outline(in view: NSView) throws -> NativeNotesOutline.OutlineView {
        func find(_ node: NSView) -> NativeNotesOutline.OutlineView? {
            (node as? NativeNotesOutline.OutlineView) ?? node.subviews.lazy.compactMap(find).first
        }
        return try XCTUnwrap(find(view))
    }

    static func row(for id: NativeNotesOutline.ItemID, in outline: NSOutlineView) throws -> Int {
        try XCTUnwrap((0..<outline.numberOfRows).first { row in
            outline.view(atColumn: 0, row: row, makeIfNecessary: true)?.accessibilityIdentifier()
                == id.accessibilityID
        })
    }

    static func click(_ id: NativeNotesOutline.ItemID, in outline: NSOutlineView, window: NSWindow) throws {
        let frame = outline.rect(ofRow: try row(for: id, in: outline))
        try InspectorPanelTestSupport.click(
            CGRect(x: frame.midX - 8, y: frame.midY - 6, width: 16, height: 12), in: outline, window: window)
    }
}

@MainActor
final class NotesFolderTreeInteractionTests: XCTestCase {
    private func fixture(notes: [Note]) throws -> AppEnvironment {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notes-tree-interaction-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try NativePreviewRepository(directory: directory).save(.init(tasks: notes.map { $0.migratedTask() }, notes: []))
        let environment = AppEnvironment(directory: directory)
        environment.navigation.destination = .notes
        return environment
    }

    private func host(_ environment: AppEnvironment) -> NSHostingView<some View> {
        NSHostingView(rootView: NotesWorkspaceView(
            notes: environment.notesWorkspace,
            navigation: environment.navigation)
            .environmentObject(environment))
    }

    func testOldFavoritedNoteAndRegularNoteOpenFromTheSameFolder() throws {
        let folder = NoteFolderTree.unfiledName
        let legacy = Note(id: UUID(), title: "旧收藏笔记", document: NativeDocument(plainText: "旧笔记正文"),
                          folder: folder, favorite: true, updatedAt: Date(timeIntervalSince1970: 1))
        let regular = Note(id: UUID(), title: "普通笔记", document: NativeDocument(plainText: "普通正文"),
                            folder: folder, updatedAt: Date(timeIntervalSince1970: 2))
        let environment = try fixture(notes: [legacy, regular])
        let notes = environment.notesWorkspace
        let view = host(environment)
        let window = InspectorPanelTestSupport.ownerWindow(for: view, width: 1100, height: 720)
        defer { window.close() }
        InspectorPanelTestSupport.settle(window)

        let outline = try NotesDirectoryTestSupport.outline(in: view)
        XCTAssertEqual(outline.style, .sourceList)
        let displayed = notes.notes(inFolderNamed: folder, query: "")
        XCTAssertEqual(displayed.map(\.id), [legacy.id, regular.id])
        XCTAssertFalse(try XCTUnwrap(notes.note(regular.id)).document.isLoaded)
        var previous: TipTapNoteWebView?
        for note in displayed {
            try NotesDirectoryTestSupport.click(.note(note.id), in: outline, window: window)
            XCTAssertEqual(notes.selectedID, note.id)
            let editor = environment.tipTapNoteEditor
            try TipTapTaskTestSupport.wait("未打开所选笔记") { editor.presentedNoteID == note.id }
            XCTAssertTrue(try XCTUnwrap(notes.note(note.id)).document.isLoaded)
            if let previous { XCTAssertTrue(editor === previous) }
            previous = editor
        }
        let directoryRevision = notes.directoryRevision
        notes.edit(regular.id) { $0.title = "改名的普通笔记" }
        try TipTapTaskTestSupport.wait("笔记名称未更新到目录") {
            guard let row = try? NotesDirectoryTestSupport.row(for: .note(regular.id), in: outline) else { return false }
            let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView
            return cell?.textField?.stringValue == "改名的普通笔记"
        }
        XCTAssertEqual(notes.directoryRevision, directoryRevision)
    }

    func testClickingFolderTogglesExpansionAndKeepsCurrentNoteOpen() throws {
        let environment = try fixture(notes: [])
        let notes = environment.notesWorkspace
        let folder = try XCTUnwrap(notes.addFolder("工作", parentID: nil))
        let child = try XCTUnwrap(notes.addFolder("会议", parentID: folder))
        notes.create(title: "另一篇笔记")
        let note = notes.create(folder: "会议", title: "周会纪要")
        notes.expandAncestors(ofFolderNamed: "会议")

        let view = host(environment)
        let window = InspectorPanelTestSupport.ownerWindow(for: view, width: 1100, height: 720)
        defer { window.close() }
        let outline = try NotesDirectoryTestSupport.outline(in: view)
        let noteRow = try NotesDirectoryTestSupport.row(for: .note(note), in: outline)
        XCTAssertEqual(outline.level(forRow: noteRow), 2)

        try NotesDirectoryTestSupport.click(.folder(folder), in: outline, window: window)
        XCTAssertFalse(notes.isFolderExpanded(folder))
        XCTAssertTrue(notes.isFolderExpanded(child))
        XCTAssertEqual(notes.selectedID, note)
        XCTAssertEqual(outline.selectedRow, -1)

        let folderRow = try NotesDirectoryTestSupport.row(for: .folder(folder), in: outline)
        try InspectorPanelTestSupport.click(outline.frameOfOutlineCell(atRow: folderRow), in: outline, window: window)
        XCTAssertTrue(notes.isFolderExpanded(folder))
        XCTAssertEqual(notes.selectedID, note)
        XCTAssertEqual(outline.selectedRow, try NotesDirectoryTestSupport.row(for: .note(note), in: outline))

        let scroll = try XCTUnwrap(outline.enclosingScrollView)
        let trailingX = scroll.convert(NSPoint(x: scroll.bounds.maxX, y: 0), to: view).x
        try InspectorPanelTestSupport.click(CGRect(x: trailingX - 27, y: 16, width: 12, height: 12),
                                            in: view, window: window)
        let created = try XCTUnwrap(notes.selected)
        XCTAssertNotEqual(created.id, note)
        XCTAssertEqual(created.folder, "工作")
        XCTAssertEqual(created.folderID, folder)
    }

    func testSidebarSearchKeepsEditorUntilReturnAndRevealsCollapsedFolder() throws {
        let environment = try fixture(notes: [])
        let notes = environment.notesWorkspace
        let parent = try XCTUnwrap(notes.addFolder("资料", parentID: nil))
        let folder = try XCTUnwrap(notes.addFolder("深层目录", parentID: parent))
        let wanted = notes.create(folder: "深层目录", title: "周会备忘",
                                  document: NativeDocument(plainText: "下周核对专项预算。"))
        let current = notes.create(title: "当前笔记", document: NativeDocument(plainText: "继续编辑这里。"))
        notes.setFolderExpanded(parent, false)

        let view = host(environment)
        let window = InspectorPanelTestSupport.ownerWindow(for: view, width: 1100, height: 720)
        defer { window.close() }
        let outline = try NotesDirectoryTestSupport.outline(in: view)
        let editor = environment.tipTapNoteEditor
        try TipTapTaskTestSupport.wait("未打开当前笔记") { editor.presentedNoteID == current }
        try InspectorPanelTestSupport.click(CGRect(x: 48, y: 60, width: 20, height: 14), in: view, window: window)
        let searchField = try XCTUnwrap(window.firstResponder as? NSTextView)
        searchField.insertText("专项预算", replacementRange: searchField.selectedRange())
        InspectorPanelTestSupport.settle(window, duration: 0.35)
        XCTAssertEqual(notes.selectedID, current)
        XCTAssertEqual(editor.presentedNoteID, current)
        XCTAssertFalse(notes.isFolderExpanded(parent))

        try InspectorPanelTestSupport.sendReturn(to: window)
        try TipTapTaskTestSupport.wait("回车没有打开搜索结果") { notes.selectedID == wanted }
        try TipTapTaskTestSupport.wait("未打开搜索结果") { editor.presentedNoteID == wanted }
        XCTAssertTrue(notes.isFolderExpanded(parent))
        XCTAssertTrue(notes.isFolderExpanded(folder))
        XCTAssertTrue(try NotesDirectoryTestSupport.outline(in: view) === outline)
        XCTAssertEqual(outline.selectedRow, try NotesDirectoryTestSupport.row(for: .note(wanted), in: outline))
    }
}
