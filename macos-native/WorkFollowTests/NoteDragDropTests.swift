import AppKit
import XCTest
@testable import WorkFollow

@MainActor
final class NoteDragDropTests: XCTestCase {
    func testNativeDropPromotesSubtreeToSiblingAndNestsItAgain() throws {
        let notes = NotesWorkspaceModel()
        let parent = try XCTUnwrap(notes.addFolder("工作", parentID: nil))
        let peer = try XCTUnwrap(notes.addFolder("归档", parentID: nil))
        let child = try XCTUnwrap(notes.addFolder("周报", parentID: parent))
        let grandchild = try XCTUnwrap(notes.addFolder("历史", parentID: child))
        let note = notes.create(folder: "周报", title: "本周记录")

        let directory = NativeNotesOutline(notes: notes, selectedNoteID: nil, floatingNoteIDs: [],
                                          onOpenNote: { _ in }, onNewSubfolder: { _, _ in },
                                          onContextMenu: { _, _ in })
        let coordinator = directory.makeCoordinator()
        defer { coordinator.detach() }
        coordinator.update(from: directory)
        let outline = coordinator.outline
        let parentItem = outline.child(1, ofItem: nil)
        let childItem = try XCTUnwrap(outline.child(0, ofItem: parentItem))
        let grandchildItem = outline.child(1, ofItem: childItem)
        let writer = try XCTUnwrap(coordinator.outlineView(outline, pasteboardWriterForItem: childItem))
        let drag = DragInfo(writer: writer)
        XCTAssertEqual(coordinator.outlineView(outline, validateDrop: drag, proposedItem: grandchildItem,
                                               proposedChildIndex: NSOutlineViewDropOnItemIndex), [])
        XCTAssertEqual(coordinator.outlineView(outline, validateDrop: drag, proposedItem: nil, proposedChildIndex: 2),
                       .move)
        XCTAssertTrue(coordinator.outlineView(outline, acceptDrop: drag, item: nil, childIndex: 2))
        XCTAssertEqual(notes.folderNodes.filter { $0.depth == 0 }.map(\.id), [parent, child, peer])
        XCTAssertEqual(notes.folderNodes.first { $0.id == grandchild }?.parentID, child)
        XCTAssertEqual(notes.notes.first { $0.id == note }?.folderID, child)

        coordinator.update(from: directory)
        XCTAssertTrue(coordinator.outlineView(outline, acceptDrop: drag, item: parentItem,
                                              childIndex: NSOutlineViewDropOnItemIndex))
        XCTAssertEqual(notes.folderPath(named: "历史"), ["工作", "周报", "历史"])
    }

    private func makeModel() -> (NotesWorkspaceModel, Note) {
        let note = Note(id: UUID(), title: "会议记录", document: .empty, folder: "未归档",
                        updatedAt: Date(timeIntervalSince1970: 10))
        return (NotesWorkspaceModel(initialNotes: [note], folders: ["会议"]), note)
    }

    func testPayloadRoundTripsAndRejectsOtherDomains() throws {
        let id = UUID()
        XCTAssertEqual(NoteDragPayload.decode(NoteDragPayload.encode(id)), id)
        XCTAssertNil(NoteDragPayload.decode(id.uuidString), "任务拖拽负载不能当笔记收")
        XCTAssertNil(NoteDragPayload.decode(SidebarDragPayload.encode(.list("工作"))))
        XCTAssertNil(NoteDragPayload.decode(nil))
        XCTAssertNil(NoteDragPayload.decode(NoteDragPayload.prefix))
    }

    func testOnlyFolderRowsAreDropTargets() {
        XCTAssertEqual(NoteFolderDrop.target(folder: "会议", trash: false), "会议")
        XCTAssertEqual(NoteFolderDrop.target(folder: "未归档", trash: false), "未归档")
        XCTAssertNil(NoteFolderDrop.target(folder: nil, trash: false), "没有指定文件夹")
        XCTAssertNil(NoteFolderDrop.target(folder: "会议", trash: true), "垃圾桶不是归属")
    }

    func testDropMovesNoteIntoFolderAndKeepsStableFolderID() throws {
        let (model, note) = makeModel()
        let folderID = try XCTUnwrap(model.folderID(named: "会议"))
        XCTAssertTrue(NoteFolderDrop.move(payload: NoteDragPayload.encode(note.id), to: "会议", notes: model))
        XCTAssertEqual(model.notes.first?.folder, "会议")
        XCTAssertEqual(model.notes.first?.folderID, folderID)

        XCTAssertTrue(NoteFolderDrop.move(payload: NoteDragPayload.encode(note.id), to: "未归档", notes: model))
        XCTAssertEqual(model.notes.first?.folder, "未归档")
        XCTAssertNil(model.notes.first?.folderID)
    }

    func testDropRejectsTaskPayloadAndTrashedNote() {
        let (model, note) = makeModel()
        XCTAssertFalse(NoteFolderDrop.move(payload: note.id.uuidString, to: "会议", notes: model))
        XCTAssertEqual(model.notes.first?.folder, "未归档")

        model.delete(note.id)
        XCTAssertFalse(NoteFolderDrop.move(payload: NoteDragPayload.encode(note.id), to: "会议", notes: model),
                       "垃圾桶里的笔记不能被拖走")
        XCTAssertEqual(model.notes.first?.folder, "未归档")

        model.restore(note.id)
        XCTAssertFalse(NoteFolderDrop.move(payload: NoteDragPayload.encode(UUID()), to: "会议", notes: model))
    }

    private final class DragInfo: NSObject, NSDraggingInfo {
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .move }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        let draggingPasteboard = NSPasteboard.withUniqueName()
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 0 }
        var draggingFormation: NSDraggingFormation = .none
        var animatesToDestination = true
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }

        init(writer: NSPasteboardWriting) {
            super.init()
            draggingPasteboard.writeObjects([writer])
        }

        func slideDraggedImage(to screenPoint: NSPoint) {}
        override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
        func resetSpringLoading() {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions,
                                    for view: NSView?, classes classArray: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    }
}
