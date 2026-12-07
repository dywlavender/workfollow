import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
final class NotePopoverPolishTests: XCTestCase {
    func testSlashShowsCommonFormatsWithCompleteRowsAndSearchesDeepHeadings() async throws {
        let (editor, window) = try await open()
        defer { window.close() }
        let query = """
            const e = document.querySelector('.note-body').editor;
            e.view.focus();
            const start = e.state.doc.firstChild.nodeSize + 1;
            const query = text => {
              const current = e.state.doc.child(1);
              e.view.dispatch(e.state.tr.insertText(text, start, start + current.content.size));
              e.commands.setTextSelection(start + text.length);
            };
            """
        try await check(editor, query + """
            query('/');
            const panel = document.querySelector('.slash-menu'), list = panel.querySelector('.slash-options');
            const rows = [...list.querySelectorAll('.slash-row')];
            const visible = rows.filter(row => row.offsetTop < list.clientHeight);
            return !panel.hidden && panel.offsetWidth === 236 && panel.offsetHeight <= 312 &&
              visible.length >= 7 && visible.every(row => row.offsetTop + row.offsetHeight <= list.clientHeight) &&
              rows.every(row => !row.hasAttribute('title')) &&
              rows.filter(row => /^h/.test(row.dataset.format) && row.dataset.format.length === 2)
                .map(row => row.dataset.format).join() === 'h1,h2,h3';
            """)
        try await capture(editor, "01-slash-light")
        window.setContentSize(NSSize(width: 410, height: 260))
        try await check(editor, query + """
            window.tipTapNotes.appearance({dark:true});
            for (const [text, format] of [['/h4','h4'],['/#####','h5'],['/标题 6','h6']]) {
              query(text);
              const rows = [...document.querySelectorAll('.slash-row[data-format]')];
              if (rows.length !== 1 || rows[0].dataset.format !== format || rows[0].hasAttribute('title')) return false;
            }
            return true;
            """)
        try await capture(editor, "02-slash-narrow-dark")
    }

    func testColorPaletteMarksOneColorAndTracksTheToolbarIndicator() async throws {
        let (editor, window) = try await open()
        defer { window.close() }
        try await check(editor, """
            const e = document.querySelector('.note-body').editor;
            e.view.focus();
            const start = e.state.doc.firstChild.nodeSize + 1;
            e.commands.setTextSelection({from:start,to:start + 4});
            const colorBtn = document.querySelector('.toolbar-color');
            const hlBtn = document.querySelector('.toolbar-highlight');
            hlBtn.click();
            document.querySelector('.color-swatches [data-axis=highlight][data-tone=teal]').click();
            hlBtn.click();
            const toneColors = [...document.querySelectorAll('.tone-swatches [data-axis=highlight][data-tone]')];
            const hexColors = [...document.querySelectorAll('.hex-swatches [data-axis=highlight][data-hex]')];
            const marks = toneColors.filter(swatch => !!swatch.querySelector('svg, .wf-symbol'));
            const toneOk = toneColors.length === 11 && hexColors.length === 60 &&
              marks.length === 1 && marks[0].dataset.tone === 'teal' &&
              marks[0].ariaPressed === 'true' && hlBtn.dataset.tone === 'teal' &&
              !!hlBtn.querySelector('.wf-color-bar') && !!colorBtn.querySelector('.wf-color-letter');
            document.querySelector('.hex-swatches [data-hex="#ffe58a"]').click();
            hlBtn.click();
            const hexMarks = [...document.querySelectorAll('.hex-swatches .swatch')].filter(s => !!s.querySelector('svg, .wf-symbol'));
            return toneOk && hexMarks.length === 1 && hexMarks[0].dataset.hex === '#ffe58a' &&
              hlBtn.dataset.hex === '#ffe58a' &&
              !!document.querySelector('.format-bar .mark-bold .wf-symbol[data-symbol=bold]');
            """)
        try await capture(editor, "03-palette-light")
        _ = try await editor.evaluateJavaScript("window.tipTapNotes.appearance({dark:true})")
        try await capture(editor, "04-palette-dark")
    }

    func testIconAndCoverGridsUseCompactPreviewsAndKeepTheirActions() async throws {
        let (editor, window) = try await open(cover: "gradient:moss")
        defer { window.close() }
        try await check(editor, """
            document.querySelector('.page-icon').click();
            const list = document.querySelector('.select-popover[data-layout=icons] .popover-options');
            const icons = list.querySelectorAll('button:not(.popover-action)');
            const remove = list.firstElementChild;
            return icons.length === 18 && getComputedStyle(list).gridTemplateColumns.split(' ').length === 6 &&
              icons[0].offsetHeight === 32 && remove.textContent === '移除图标' && !remove.hasAttribute('title');
            """)
        try await capture(editor, "05-icon-grid")
        try await check(editor, """
            document.querySelector('.note-cover-actions .popover-trigger').click();
            const list = document.querySelector('.select-popover[data-layout=covers] .popover-options');
            const previews = list.querySelectorAll('.popover-cover-preview');
            const choose = list.lastElementChild;
            return previews.length === 6 && getComputedStyle(list).gridTemplateColumns.split(' ').length === 3 &&
              previews[0].parentElement.offsetHeight === 36 &&
              [...previews].every(value => getComputedStyle(value).backgroundImage.startsWith('linear-gradient')) &&
              list.querySelector('[aria-selected=true]').dataset.value === 'gradient:moss' &&
              choose.textContent === '选择本地图片…' && !choose.hasAttribute('title');
            """)
        try await capture(editor, "06-cover-grid")
    }

    func testPlainTextHidesTheGripAndContextSearchAndLinkControlsAlign() async throws {
        let (editor, window) = try await open()
        defer { window.close() }
        try await check(editor, """
            const e = document.querySelector('.note-body').editor;
            const source = e.getJSON();
            source.content.push({type:'heading',attrs:{level:2},content:[{type:'text',text:'标题'}]},
              {type:'bulletList',content:[{type:'listItem',content:[{type:'paragraph'}]}]},
              {type:'codeBlock',content:[{type:'text',text:'let preview = true'}]});
            e.commands.setContent(source, true);
            const handle = document.querySelector('.block-handle');
            const hover = node => {
              const bounds = node.getBoundingClientRect();
              node.dispatchEvent(new PointerEvent('pointermove',{bubbles:true,clientX:bounds.left + 12,clientY:bounds.top + 8}));
            };
            hover(e.view.dom.querySelector('.note-code'));
            if (handle.hidden) return false;
            for (const tag of ['p','h2','ul']) {
              hover(e.view.dom.querySelector(':scope > ' + tag));
              if (!handle.hidden) return false;
            }
            const p = e.view.dom.querySelector(':scope > p'), rect = p.getBoundingClientRect();
            e.commands.setTextSelection(e.state.doc.firstChild.nodeSize + 1);
            p.dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true,clientX:rect.left + 22,clientY:rect.top + 8}));
            const menu = document.querySelector('.note-context-menu');
            return !menu.hidden && menu.offsetWidth === 206 && !menu.querySelector('[title]') &&
              Array.from(menu.querySelectorAll('button')).some(button => button.classList.contains('danger'));
            """)
        try await capture(editor, "07-context")
        try await check(editor, """
            const menu = document.querySelector('.note-context-menu');
            menu.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true}));
            window.tipTapNotes.command({name:'findReplace'});
            const field = document.querySelector('.note-find-field');
            const input = field.querySelector('input');
            input.value = '排版';
            input.dispatchEvent(new Event('input',{bubbles:true}));
            document.querySelector('.note-find [aria-label="下一处"]').click();
            const replace = document.querySelector('.note-replace-row input');
            return field.contains(document.querySelector('.note-find-count')) &&
              field.offsetHeight === 28 && field.offsetWidth === replace.offsetWidth &&
              Math.abs(field.getBoundingClientRect().left - replace.getBoundingClientRect().left) < 1;
            """)
        try await capture(editor, "08-find")
        try await check(editor, """
            document.querySelector('.note-find [aria-label="关闭查找"]').click();
            document.querySelector('.toolbar-link').click();
            const panel = document.querySelector('.link-popover');
            const field = panel.querySelector('input'), apply = panel.querySelector('button');
            return !!panel.querySelector('.link-prefix :is(svg, .wf-symbol)') && field.offsetHeight === 28 &&
              apply.offsetHeight === 28 && !apply.hasAttribute('title');
            """)
        try await capture(editor, "09-link")
    }

    func testNativeReadingSettingsAndFolderEditor() async throws {
        let environment = try environment()
        environment.navigation.destination = .notes
        _ = environment.notesWorkspace.create(title: "阅读排版")
        var action: NSView?
        let host = NSHostingView(rootView: NotesWorkspaceView(notes: environment.notesWorkspace, navigation: environment.navigation)
            .environmentObject(environment)
            .environment(\.workflowActionObservation, { anchor, view in
                if anchor == "note.readingSettings" { action = view }
            }))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1080, height: 700)
        defer { window.close() }
        try await TipTapCompactTestSupport.wait("未显示阅读排版按钮") {
            action?.window === window && action?.visibleRect.isEmpty == false
        }
        InspectorPanelTestSupport.settle(window, duration: 0.20)
        let button = try XCTUnwrap(action)
        let buttonFrame = button.convert(button.bounds.intersection(button.visibleRect), to: nil)
        try InspectorPanelTestSupport.click(screenFrame: window.convertToScreen(buttonFrame), in: window)
        let moreMenu = { InspectorPanelTestSupport.visibleWindows(below: window).first { $0.title == "更多笔记操作" } }
        try await TipTapCompactTestSupport.wait("未打开更多笔记操作菜单") { moreMenu() != nil }
        try InspectorPanelTestSupport.sendReturn(to: try XCTUnwrap(moreMenu()))
        try await TipTapCompactTestSupport.wait("未打开阅读排版弹框") {
            InspectorPanelTestSupport.visibleWindows(below: window).contains { $0.title == "阅读排版" }
        }
        let readingPanel = try XCTUnwrap(InspectorPanelTestSupport.visibleWindows(below: window)
            .first { $0.title == "阅读排版" })
        XCTAssertEqual(readingPanel.frame.width, 276, accuracy: 1)
        if let popover = readingPanel.contentView {
            try capture(popover, "10-reading-settings")
        }

        let folder = NSHostingView(rootView: NoteFolderEditSheet(folderName: "项目笔记", initialIcon: "folder",
            initialColorHex: "#0b7bff", onSave: { _, _, _ in true }, onCancel: {}))
        folder.frame = CGRect(origin: .zero, size: folder.fittingSize)
        XCTAssertGreaterThanOrEqual(folder.frame.width, 320)
        XCTAssertEqual(DocumentColorPalette.swatches.first(where: { $0.hex == "#0b7bff" })?.name, "蓝色")
        try capture(folder, "11-folder-editor")
    }

    private func open(cover: String? = nil) async throws -> (TipTapNoteWebView, NSWindow) {
        let environment = try environment()
        let id = environment.notesWorkspace.create(title: "编辑器视觉验收",
            document: NativeDocument(plainText: "排版与交付计划\n第二段用于查找和上下文操作。\n浅色、深色与窗口布局。"))
        if let cover { environment.notesWorkspace.setNoteCover(cover, for: id) }
        let editor = environment.tipTapNoteEditor
        let window = InspectorPanelTestSupport.ownerWindow(for: editor, width: 920, height: 640)
        editor.display(try XCTUnwrap(environment.notesWorkspace.note(id)), dark: false, outline: false,
                       readingStyle: NoteReadingStyle(outlineMode: .off, toolbar: true))
        let deadline = ContinuousClock.now + .seconds(6)
        while editor.presentedNoteID != id && ContinuousClock.now < deadline {
            try await _Concurrency.Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(editor.presentedNoteID, id)
        editor.focusEditor()
        addTeardownBlock { withExtendedLifetime(environment) {} }
        return (editor, window)
    }

    private func environment() throws -> AppEnvironment {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("note-popovers-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return AppEnvironment(directory: directory)
    }

    private func check(_ editor: TipTapNoteWebView, _ script: String, line: UInt = #line) async throws {
        let result = try await editor.evaluateJavaScript("(() => {\n" + script + "\n})()") as? Bool
        XCTAssertEqual(result, true, line: line)
    }

    private var captureDirectory: URL? {
        ProcessInfo.processInfo.environment["WORKFOLLOW_NOTE_POPOVER_CAPTURES"].map { URL(fileURLWithPath: $0) }
    }

    private func capture(_ editor: TipTapNoteWebView, _ name: String) async throws {
        guard let directory = captureDirectory else { return }
        _ = try await editor.evaluateJavaScript("""
            document.getAnimations().filter(animation => animation.animationName === 'note-menu-in')
              .forEach(animation => animation.finish());
            """)
        let image = try await editor.takeSnapshot(configuration: WKSnapshotConfiguration())
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        try save(bitmap, name, in: directory)
    }

    private func capture(_ view: NSView, _ name: String) throws {
        guard let directory = captureDirectory else { return }
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try save(rep, name, in: directory)
    }

    private func save(_ image: NSBitmapImageRep, _ name: String, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent(name + ".png"))
    }
}
