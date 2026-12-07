import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class NoteHistoryTests: XCTestCase {
    func testGzipRoundTripAndAutomaticDeduplication() async throws {
        let directory = try temporaryDirectory()
        let store = NoteHistoryStore(directory: directory)
        let note = example(title: "评审", text: "周五验收")
        try await store.record(note, reason: .automatic)
        try await store.record(note, reason: .automatic)
        let automatic = try await store.revisions(noteID: note.id)
        XCTAssertEqual(automatic.count, 1)
        let revision = try XCTUnwrap(automatic.first)
        let doc = try await store.document(at: revision)
        XCTAssertEqual(doc, note.document.noteBlocks)
        XCTAssertEqual(revision.wordCount, 4)
        let db = try SQLiteDatabase(url: directory.appendingPathComponent("NoteHistory.sqlite"), readOnly: true)
        let bytes = try XCTUnwrap(try db.rows("SELECT block_doc FROM note_revisions").first?[0])
        XCTAssertEqual(Array(bytes.prefix(2)), [0x1F, 0x8B])

        try await store.record(note, reason: .manual)
        let manual = try await store.revisions(noteID: note.id)
        XCTAssertEqual(manual.map(\.reason), [.manual, .automatic])
    }

    func testTimeTiersAndHardLimit() async throws {
        let directory = try temporaryDirectory()
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let store = NoteHistoryStore(directory: directory, calendar: calendar)
        var note = example(title: "历史", text: "原文")
        let now = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_793_527_200)).addingTimeInterval(43_200)
        let oldest = calendar.date(byAdding: .day, value: -60, to: now)!
        for offset in [0.0, 3600.0, 7200.0] {
            try await store.record(note, reason: .manual, at: oldest.addingTimeInterval(offset))
        }
        let priorDay = calendar.date(byAdding: .day, value: -3, to: now)!
        for offset in [0.0, 3600.0, 7200.0] {
            try await store.record(note, reason: .manual, at: priorDay.addingTimeInterval(offset))
        }
        try await store.record(note, reason: .manual, at: now)
        let tiered = try await store.revisions(noteID: note.id)
        XCTAssertEqual(tiered.count, 3)

        for index in 1...43 {
            note.document = NativeDocument(plainText: "版本 \(index)")
            try await store.record(note, reason: .automatic, at: now.addingTimeInterval(Double(index)))
        }
        let limited = try await store.revisions(noteID: note.id)
        XCTAssertEqual(limited.count, 40)
        XCTAssertEqual(limited.first?.createdAt, now.addingTimeInterval(43))
    }

    func testEditingSnapshotsAfterTenMinutes() async throws {
        let store = NoteHistoryStore(directory: try temporaryDirectory())
        let note = example(title: "有连续编辑的笔记", text: "当前进度")
        let start = Date(timeIntervalSince1970: 1_793_527_200)
        try await store.edited(note, at: start)
        try await store.edited(note, at: start.addingTimeInterval(599))
        let before = try await store.revisions(noteID: note.id)
        XCTAssertTrue(before.isEmpty)
        try await store.edited(note, at: start.addingTimeInterval(600))
        let after = try await store.revisions(noteID: note.id)
        XCTAssertEqual(after.first?.createdAt, start.addingTimeInterval(600))
    }

    func testRestoreCanRecoverOverwrittenBodyAndCloneToSameFolder() async throws {
        let environment = AppEnvironment(directory: try temporaryDirectory())
        let notes = environment.notesWorkspace
        let draft = example(title: "评审", text: "周五验收")
        let noteID = notes.create(folder: "工作", title: draft.title, document: draft.document)
        try await environment.saveNoteSnapshot(noteID, reason: .manual)
        let versions = try await environment.noteHistoryStore.revisions(noteID: noteID)
        let first = try XCTUnwrap(versions.first)
        notes.edit(noteID) { $0.document = NativeDocument(plainText: "周一验收") }
        try await environment.restoreNoteVersion(first)
        XCTAssertEqual(notes.note(noteID)?.document.noteBlocks, draft.document.noteBlocks)
        let current = try await environment.noteHistoryStore.revisions(noteID: noteID)
        let beforeRestore = try XCTUnwrap(current.first { $0.reason == .beforeRestore })
        let overwritten = try await environment.noteHistoryStore.document(at: beforeRestore)
        XCTAssertTrue(overwritten.string.contains("周一验收"))
        let copyID = try await environment.copyNoteVersion(beforeRestore)
        XCTAssertNotEqual(copyID, noteID)
        XCTAssertEqual(notes.note(copyID)?.folder, "工作")
        XCTAssertEqual(notes.note(copyID)?.document.plainText, "周一验收")
        XCTAssertEqual(notes.note(noteID)?.document.plainText, "周五验收")

        notes.delete(noteID)
        let inTrash = try await environment.noteHistoryStore.revisions(noteID: noteID)
        XCTAssertFalse(inTrash.isEmpty)
        notes.purge(noteID)
        for _ in 0..<60 {
            if try await environment.noteHistoryStore.revisions(noteID: noteID).isEmpty { return }
            try await _Concurrency.Task.sleep(for: .milliseconds(25))
        }
        XCTFail("永久删除笔记后仍存在历史快照")
    }

    func testAIWholeBodyWriteCreatesPriorVersion() async throws {
        let environment = AppEnvironment(directory: try temporaryDirectory())
        let notes = environment.notesWorkspace
        environment.navigation.destination = .notes
        let id = notes.create(title: "验收", document: NativeDocument(plainText: "原文"))
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor)
        defer { window.close() }
        editor.display(try XCTUnwrap(notes.note(id)), dark: false, outline: false)
        for _ in 0..<100 where editor.presentedNoteID != id {
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        let packet = try await editor.call("aiBodySnapshot", [:]) as? [String: Any]
        let version = try XCTUnwrap(TipTapAIEditorVersion(packet: try XCTUnwrap(packet)))
        let applied = try await environment.applyNoteAIRewrite("改写后的正文", version: version, in: editor)
        XCTAssertTrue(applied)
        try await editor.captureLatest()
        XCTAssertEqual(notes.note(id)?.document.plainText, "改写后的正文")
        let revisions = try await environment.noteHistoryStore.revisions(noteID: id)
        let prior = try XCTUnwrap(revisions.first { $0.reason == .beforeAI })
        let document = try await environment.noteHistoryStore.document(at: prior)
        XCTAssertEqual(document.nativeBody().plainText, "原文")
    }

    func testHistorySheetRendersOriginalAsReadOnly() async throws {
        let environment = AppEnvironment(directory: try temporaryDirectory())
        let notes = environment.notesWorkspace
        environment.navigation.destination = .notes
        let draft = example(title: "评审", text: "周五验收")
        let id = notes.create(title: draft.title, document: draft.document)
        try await environment.saveNoteSnapshot(id, reason: .manual)
        let revisions = try await environment.noteHistoryStore.revisions(noteID: id)
        let revision = try XCTUnwrap(revisions.first)
        notes.edit(id) { $0.document = NativeDocument(plainText: "周一验收") }
        let host = NSHostingView(rootView: NotesWorkspaceView(notes: notes, navigation: environment.navigation)
            .environmentObject(environment))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 560, height: 740)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        environment.showNoteHistory(id)

        func findPreview(in view: NSView) -> TipTapNoteWebView? {
            if let editor = view as? TipTapNoteWebView { return editor }
            return view.subviews.lazy.compactMap(findPreview(in:)).first
        }

        var preview: TipTapNoteWebView?
        for _ in 0..<200 {
            if let content = window.attachedSheet?.contentView, let editor = findPreview(in: content),
               editor.presentedNoteID == revision.id {
                preview = editor
                break
            }
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        let editor = try XCTUnwrap(preview)
        XCTAssertLessThanOrEqual(try XCTUnwrap(window.attachedSheet).frame.width, 560)
        XCTAssertFalse(editor.permitsEditing)
        let markdown = try await editor.markdown(for: revision.id)
        XCTAssertTrue(markdown.contains("周五验收"))
        let rendered = try await editor.evaluateJavaScript("""
            const block = document.querySelector('.note-body p[data-block-bg="blue"]');
            block?.textContent === '周五验收' && !block.isContentEditable
            """) as? Bool
        XCTAssertEqual(rendered, true)
        XCTAssertEqual(notes.note(id)?.document.plainText, "周一验收")
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("note-history-tests-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func example(title: String, text: String) -> Note {
        let root = TipTapNoteNode(type: "doc", content: [
            .init(type: "noteTitle", content: [.text(title)]),
            .init(type: "paragraph", attrs: ["bg": .string("blue")], content: [.text(text)]),
        ])
        return Note(id: UUID(), title: title, document: root.nativeBody(), folder: "工作", updatedAt: Date())
    }
}
