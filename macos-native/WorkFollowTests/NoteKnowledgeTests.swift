import AppKit
import XCTest
@testable import WorkFollow

@MainActor
final class NoteKnowledgeTests: XCTestCase {
    func testBackAndForwardRetainTheLinkedBlock() throws {
        let environment = AppEnvironment(directory: try temporaryDirectory())
        let notes = environment.notesWorkspace
        let first = notes.create(title: "原笔记")
        let second = notes.create(title: "参考资料", select: false)
        let block = UUID()
        XCTAssertTrue(environment.openResourceLink(NativeResourceLink.noteSectionURL(noteID: second, headingID: block)))
        XCTAssertEqual(notes.selectedID, second)
        XCTAssertEqual(notes.searchRevealRequest?.blockID, block)
        notes.moveVisit(by: -1)
        XCTAssertEqual(notes.selectedID, first)
        XCTAssertNil(notes.searchRevealRequest)
        notes.moveVisit(by: 1)
        XCTAssertEqual(notes.selectedID, second)
        XCTAssertEqual(notes.searchRevealRequest?.blockID, block)

        notes.moveVisit(by: -1)
        let third = notes.create(title: "新分支")
        XCTAssertEqual(notes.selectedID, third)
        XCTAssertFalse(notes.visitHistory.canGoForward)
        notes.delete(first)
        notes.moveVisit(by: -1)
        XCTAssertNil(notes.selectedID)
    }

    func testStarsAndSharedTagsAffectOnlyMatchingDirectoryRows() async throws {
        var now = Date()
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(clock: { now }, directory: directory)
        let notes = environment.notesWorkspace
        let earlier = notes.create(folder: "项目", title: "Z 早期记录")
        now = now.addingTimeInterval(8 * 86_400)
        let current = notes.create(folder: "项目", title: "A 最新记录")
        XCTAssertEqual(notes.matchingDirectoryRows(.init(filter: .recent)).map(\.id), [current])

        notes.addTag("复核", to: earlier)
        notes.addTag("复核", to: current)
        XCTAssertTrue(environment.taskWorkspace.tagNames.contains("复核"))
        XCTAssertEqual(notes.noteTagCounts["复核"], 2)
        notes.toggleFavorite(earlier)
        XCTAssertEqual(notes.orderedDirectoryRows(.init(order: .title)).map(\.id), [earlier, current])
        XCTAssertEqual(notes.orderedDirectoryRows(.init(order: .title, starsFirst: false)).map(\.id), [current, earlier])
        XCTAssertEqual(notes.matchingDirectoryRows(.init(filter: .starred, tag: "复核")).map(\.id), [earlier])

        notes.removeTag("复核", from: earlier)
        XCTAssertEqual(notes.noteTagCounts["复核"], 1)
        XCTAssertTrue(notes.matchingDirectoryRows(.init(filter: .starred, tag: "复核")).isEmpty)
        try await environment.flushWorkspaceChanges()
        let saved = try XCTUnwrap(NativePreviewRepository(directory: directory).load())
        XCTAssertEqual(saved.tasks.first { $0.id == earlier }?.note?.isFavorite, true)
        XCTAssertEqual(saved.tasks.first { $0.id == current }?.tags, ["复核"])
    }

    func testRichTemplatesOpenInTheProductionEditor() async throws {
        let environment = AppEnvironment(directory: try temporaryDirectory())
        let notes = environment.notesWorkspace
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor)
        defer { window.close() }

        let selectors: [String: String] = [
            "会议纪要": ".note-callout, table, li[data-type=taskItem]",
            "周报": ".note-callout, table, li[data-type=taskItem]",
            "项目复盘": ".note-callout, table, li[data-type=taskItem]",
            "读书笔记": ".note-callout, blockquote, li[data-type=taskItem]",
            "技术方案设计": ".note-callout, .toggle-body, .code-filename",
        ]
        for template in BuiltInNoteTemplates.all {
            let id = notes.create(title: template.title, document: template.document, select: false)
            editor.display(try XCTUnwrap(notes.note(id)), dark: false, outline: false)
            for _ in 0..<100 where editor.presentedNoteID != id {
                try await _Concurrency.Task.sleep(for: .milliseconds(30))
            }
            XCTAssertEqual(editor.presentedNoteID, id, template.name)
            if let checks = selectors[template.name] {
                let ready = try await editor.callAsyncJavaScript("""
                    return checks.split(', ').every(selector => document.querySelector(selector));
                    """, arguments: ["checks": checks], in: nil, contentWorld: .page) as? Bool
                XCTAssertEqual(ready, true, template.name)
            }
            if template.name == "技术方案设计" {
                let filename = try await editor.evaluateJavaScript("""
                    [...document.querySelectorAll('.code-filename')].some(field => field.value === 'Design.swift')
                    """) as? Bool
                XCTAssertEqual(filename, true)
            }
        }
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("note-knowledge-tests-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
