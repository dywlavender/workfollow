import SwiftUI
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
final class TipTapNoteCraftMediaTests: XCTestCase {
    func testCodeActionsAndTableControlsFollowEditingSelection() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkFollow-CraftMedia-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        environment.navigation.destination = .notes
        let id = environment.notesWorkspace.create(title: "富块操作")
        let window = InspectorPanelTestSupport.ownerWindow(for: NSHostingView(rootView:
            NotesWorkspaceView(notes: environment.notesWorkspace, navigation: environment.navigation)
                .environmentObject(environment)), width: 1180, height: 760)
        defer { window.close() }
        let editor = environment.tipTapNoteEditor
        let token = try await editor.prepareExport(for: id)
        let markdown = """
            ~~~swift
            let total = 42
            ~~~

            | 事项 | 状态 |
            | --- | --- |
            | 周报 | 完成 |
            """
        let result = try await editor.callAsyncJavaScript("""
            const api = window.tipTapNotes;
            const body = document.querySelector('.note-body');
            body.focus();
            const clipboardData = new DataTransfer();
            clipboardData.setData('text/plain', markdown);
            body.dispatchEvent(new ClipboardEvent('paste', { bubbles: true, cancelable: true, clipboardData }));
            const code = body.querySelector('.note-code');
            api.reveal({token, query:'let total'});
            const codeCaret = code.classList.contains('code-has-caret');
            api.reveal({token, query:'周报'});
            const wrapper = body.querySelector('.tableWrapper');
            const toolbar = document.querySelector('.table-tools');
            const left = toolbar.querySelector('[aria-label="列居左"]');
            const centered = toolbar.querySelector('[aria-label="列居中"]');
            const header = toolbar.querySelector('[aria-label="切换首行表头"]');
            const defaultPressed = left.ariaPressed === 'true' && header.ariaPressed === 'true';
            centered.click();
            const centerPressed = left.ariaPressed === 'false' && centered.ariaPressed === 'true' &&
                [...wrapper.querySelector('table').rows].every(row => row.cells[0].dataset.align === 'center');
            api.reveal({token, query:'完成'});
            const otherColumn = left.ariaPressed === 'true' && centered.ariaPressed === 'false';
            header.click();
            const headerChanged = header.ariaPressed === 'false' && !wrapper.querySelector('th');
            const bounds = wrapper.getBoundingClientRect();
            wrapper.dispatchEvent(new PointerEvent('pointermove', {bubbles: true, clientX: bounds.left + 8, clientY: bounds.top + 8}));
            await new Promise(requestAnimationFrame);
            const row = document.querySelector('.row-edge');
            const column = document.querySelector('.column-edge');
            const gap = !row.hidden && !column.hidden &&
                Math.abs(row.getBoundingClientRect().top - bounds.bottom - 4) < .5 &&
                Math.abs(column.getBoundingClientRect().left - bounds.right - 4) < .5;
            const rowHit = document.elementFromPoint(bounds.left + bounds.width / 2, bounds.bottom + 2);
            const columnHit = document.elementFromPoint(bounds.right + 2, bounds.top + bounds.height / 2);
            return [codeCaret, defaultPressed, centerPressed, otherColumn, headerChanged, gap, rowHit === row, columnHit === column];
            """, arguments: ["markdown": markdown, "token": token], in: nil, contentWorld: .page) as? [Bool]
        XCTAssertEqual(result, Array(repeating: true, count: 8))
    }
}
