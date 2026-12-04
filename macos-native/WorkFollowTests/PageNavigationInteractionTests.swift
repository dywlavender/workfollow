import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class PageNavigationInteractionTests: XCTestCase {
    func testReturningToNotesReusesTheEditorAndRestoresExplicitSelection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let note = Note(id: UUID(), title: "虚构笔记", document: NativeDocument(plainText: "页面切换回归正文"),
                        folder: "未归档", updatedAt: Date())
        try NativePreviewRepository(directory: directory).save(.init(tasks: [], notes: [note]))
        let environment = AppEnvironment(directory: directory)
        environment.companionEnabled = false
        environment.navigation.destination = .notes
        environment.notesWorkspace.selectedID = note.id
        let host = NSHostingView(rootView: RootShellView(workspace: environment.taskWorkspace, navigation: environment.navigation)
            .environmentObject(environment))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1280, height: 800)
        defer { window.contentView = nil; window.close() }
        let editor = environment.tipTapNoteEditor
        try TipTapTaskTestSupport.wait("未打开当前笔记") { editor.presentedNoteID == note.id }
        environment.navigate(to: .inbox)
        InspectorPanelTestSupport.settle(window)
        environment.navigate(to: .notes)
        InspectorPanelTestSupport.settle(window)
        XCTAssertEqual(environment.notesWorkspace.visibleNote(trash: false)?.id, note.id)
        XCTAssertTrue(environment.tipTapNoteEditor === editor)
        XCTAssertEqual(editor.presentedNoteID, note.id)
    }
}
