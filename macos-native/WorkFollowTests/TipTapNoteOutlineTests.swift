import AppKit
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
final class TipTapNoteOutlineTests: XCTestCase {
    func testOutlineLeavesCanvasCenteredAndTracksJumpWithAnInsetMarker() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("workfollow-note-outline-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        let title = "目录样例"
        let note = TipTapNoteNode(type: "doc", content: [
            .init(type: "noteTitle", content: [.text(title)]),
            .init(type: "paragraph", content: [
                wiki("笔记", link: .note(UUID())), .text("、"), wiki("待办", link: .task(UUID())),
            ]),
        ] + section("第一节") + section("第二节"))
        let id = environment.notesWorkspace.create(title: title, document: note.nativeBody())
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor, width: 1180, height: 640)
        defer { window.close() }
        editor.display(try XCTUnwrap(environment.notesWorkspace.note(id)), dark: false, outline: false)
        try await wait("笔记未载入") { editor.presentedNoteID == id }

        let wide = try await editor.callAsyncJavaScript("""
            const outline = document.getElementById('outline');
            const canvas = document.getElementById('canvas');
            const original = canvas.getBoundingClientRect();
            window.tipTapNotes.outline({visible: true});
            const shown = canvas.getBoundingClientRect();
            const mask = element => getComputedStyle(element, '::before').getPropertyValue('mask-image');
            const links = [...document.querySelectorAll('.wiki-link')];
            const masks = links.map(mask);
            return innerWidth >= 1080 && outline.classList.contains('in-gutter')
                && getComputedStyle(outline).backdropFilter === 'none'
                && Math.abs(original.x - shown.x) < .5 && Math.abs(original.width - shown.width) < .5
                && masks.length === 2 && masks[0] !== masks[1] && masks.every(value => value.includes('image/svg+xml'))
                && links.every(link => getComputedStyle(link, '::before').backgroundColor === getComputedStyle(link).color);
            """, arguments: [:], in: nil, contentWorld: .page) as? Bool
        XCTAssertEqual(wide, true)

        _ = try await editor.evaluateJavaScript("document.querySelectorAll('#outline button')[1].click()")
        try await wait("点击目录未跳转到第二节或更新指示线") {
            try await editor.evaluateJavaScript("""
                (() => {
                    const current = document.querySelector('#outline button[aria-current="location"]');
                    return document.getElementById('page').scrollTop > 300
                        && current?.textContent === '第二节' && getComputedStyle(current, '::before').width === '2px';
                })()
                """) as? Bool == true
        }

        _ = try await editor.call("presentation", ["width": "full"])
        try await wait("撑满正文未切换到浮层目录") {
            try await editor.evaluateJavaScript("""
                getComputedStyle(document.getElementById('outline')).backdropFilter !== 'none'
                """) as? Bool == true
        }

        window.setContentSize(NSSize(width: 900, height: 640))
        _ = try await editor.call("presentation", ["width": "standard"])
        try await wait("窄窗口未保留浮层目录") {
            try await editor.evaluateJavaScript("""
                innerWidth < 1080 && getComputedStyle(document.getElementById('outline')).backdropFilter !== 'none'
                """) as? Bool == true
        }
    }

    private func wiki(_ title: String, link: NativeResourceLink) -> TipTapNoteNode {
        .init(type: "wikiLink", attrs: [
            "title": .string(title), "href": .string(link.url.absoluteString),
            "kind": .string(link.url.host ?? "note"),
        ])
    }

    private func section(_ title: String) -> [TipTapNoteNode] {
        [.init(type: "heading", attrs: ["level": .number(2)], content: [.text(title)])]
            + (1...24).map { .init(type: "paragraph", content: [.text("第 \($0) 行记录")]) }
    }

    private func wait(_ message: String, until condition: () async throws -> Bool) async throws {
        for _ in 0..<120 {
            if try await condition() { return }
            try await _Concurrency.Task.sleep(for: .milliseconds(40))
        }
        throw NSError(domain: "TipTapNoteOutlineTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
