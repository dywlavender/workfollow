import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class TipTapTaskFormattingToolbarTests: XCTestCase {
    private static let toolbar = "editor.formatToolbar"
    private static let preference = TipTapFormattingToolbarPreference.taskDetail

    func testToolbarFocusesBodyAndReflectsParagraphMarksAndHistory() async throws {
        let fixture = try Fixture(width: WFMetrics.inspectorMinimum)
        defer { fixture.close() }
        let editor = try await fixture.editor()
        let formatting = try XCTUnwrap(editor.formatting)
        for item in ["undo", "redo", "paragraph", "bold", "italic", "underline", "insert"] {
            let control = try XCTUnwrap(fixture.anchors.visible("editor.format." + item), item)
            XCTAssertEqual(control.bounds.intersection(control.visibleRect).width, control.bounds.width,
                           accuracy: 0.5, "标准窄栏首屏应完整显示 \(item)")
        }
        XCTAssertNil(fixture.anchors.visible("editor.format.textStyles"))
        try capture(fixture.host, name: "task-toolbar-standard-narrow", top: 110)
        fixture.window.makeFirstResponder(nil)
        XCTAssertFalse(editor.hasEditorFocus)
        let before = try fixture.frame("editor.format.bold")

        try await fixture.click("editor.format.paragraph")
        let paragraphPanel = try await fixture.panel("段落样式")
        try await wait("正文获得焦点后应确认原生菜单已经展开") {
            guard editor.hasEditorFocus else { return false }
            return try await editor.evaluateJavaScript("document.documentElement.hasAttribute('data-native-format-panel')") as? Bool == true
        }
        XCTAssertEqual(paragraphPanel.frame.width, 114, accuracy: 0.5)
        XCTAssertNotNil(fixture.anchors.visible("editor.format.option.h6"))
        try await fixture.click("editor.format.option.h2")
        try await wait("选择标题 2 后应关闭段落菜单") { !paragraphPanel.isVisible }
        try await wait("点击样式后正文应聚焦，并回传标题 2") {
            editor.hasEditorFocus && formatting.snapshot.paragraph == "h2"
        }
        XCTAssertEqual(try fixture.frame("editor.format.bold").minX, before.minX, accuracy: 0.5)

        try await fixture.click("editor.format.paragraph")
        let headingPanel = try await fixture.panel("段落样式")
        XCTAssertEqual(headingPanel.frame.width, 114, accuracy: 0.5)
        try capture(try XCTUnwrap(headingPanel.contentView), name: "paragraph-menu-selected")
        try InspectorPanelTestSupport.sendEscape(to: fixture.window)
        try await wait("段落菜单应收起") { !headingPanel.isVisible }

        try await fixture.click("editor.format.bold")
        try await wait("插入点上的粗体状态未回传") { formatting.snapshot.active.contains("bold") }
        try await selectFirstLine(editor)
        try await fixture.click("editor.format.bold")
        try await wait("粗体应作用于选中的整行") {
            try await editor.evaluateJavaScript("document.querySelector('.note-body h2 strong')?.textContent === '阶段联调'") as? Bool == true
        }
        try await fixture.revealAndClick("editor.format.clear")
        try await wait("清除格式后应回到正文") {
            formatting.snapshot.paragraph == "paragraph" && !formatting.snapshot.active.contains("bold") && formatting.snapshot.canUndo
        }
        try await fixture.revealAndClick("editor.format.undo")
        try await wait("撤销后样式栏应同步恢复") { formatting.snapshot.paragraph == "h2" && formatting.snapshot.canRedo }
        try await fixture.revealAndClick("editor.format.redo")
        try await wait("重做后样式栏应同步恢复") { formatting.snapshot.paragraph == "paragraph" }

        try await fixture.revealAndClick("editor.format.alignment")
        _ = try await fixture.panel("段落对齐")
        try await fixture.click("editor.format.option.center")
        try await wait("居中对齐应写入正文并回传样式栏") {
            guard formatting.snapshot.alignment == "center" else { return false }
            return try await editor.evaluateJavaScript("!!document.querySelector('.note-body p[data-align=center]')") as? Bool == true
        }
        try await fixture.revealAndClick("editor.format.indent")
        _ = try await fixture.panel("缩进")
        try await fixture.click("editor.format.option.increaseIndent")
        try await wait("直接打开的缩进菜单应作用于当前段落") {
            try await editor.evaluateJavaScript("!!document.querySelector('.note-body p[data-indent]')") as? Bool == true
        }
        try await fixture.revealAndClick("editor.format.taskList")
        try await wait("检查项应激活样式栏中的列表状态") {
            formatting.snapshot.paragraph == "taskList" && formatting.snapshot.active.contains("taskList")
        }

        try await fixture.click("editor.format.insert")
        let insert = try await fixture.panel("插入块")
        let actions = ["task.child", "task.tags", "task.relation", "task.diagram",
                       "codeBlock", "horizontalRule", "callout", "mathBlock", "fileCard"]
        try await wait("插入菜单应包含任务操作和扩展块，不与主行重复") {
            actions.allSatisfy { fixture.anchors.visible("editor.format.option." + $0)?.window === insert }
                && fixture.anchors.visible("editor.format.option.blockquote") == nil
        }
        try await fixture.click("editor.format.option.task.child")
        try await wait("插入菜单的子任务没有落到当前任务") {
            fixture.environment.taskWorkspace.allTasks.contains { $0.parentID == fixture.id }
        }
    }

    func testPinnedToolbarScrollsHorizontallyAndRemembersItsShortcut() async throws {
        let fixture = try Fixture(long: true, width: 260)
        defer { fixture.close() }
        let editor = try await fixture.editor()
        let toolbar = try XCTUnwrap(fixture.anchors.visible(Self.toolbar))
        let bodyScroll = try XCTUnwrap(editor.enclosingScrollView)
        let toolbarScroll = try XCTUnwrap(fixture.anchors.visible("editor.format.paragraph")?.enclosingScrollView)
        XCTAssertEqual(toolbar.bounds.height, 34, accuracy: 0.5)
        XCTAssertFalse(toolbar.isDescendant(of: bodyScroll))
        let pinned = try fixture.frame(Self.toolbar)
        let pinnedInsert = try fixture.frame("editor.format.insert")
        let bodyVisible = editor.visibleRect
        let point = editor.convert(NSPoint(x: bodyVisible.midX, y: bodyVisible.midY), to: nil)
        NSApp.sendEvent(EditorBodyScrollTests.Wheel(owner: fixture.window, point: point, amount: -6, phase: [], precise: false))
        try await wait("正文滚轮应滚动外层视口") { bodyScroll.contentView.bounds.minY > 15 }
        XCTAssertEqual(try fixture.frame(Self.toolbar), pinned)

        let bodyOffset = bodyScroll.contentView.bounds.minY
        try fixture.wheelToolbar(-5)
        try await wait("极窄窗口仍可用滚轮横移常用样式") { toolbarScroll.contentView.bounds.minX > 30 }
        XCTAssertEqual(bodyScroll.contentView.bounds.minY, bodyOffset, accuracy: 0.5)
        let toolbarOffset = toolbarScroll.contentView.bounds.minX
        try fixture.wheelToolbar(65, precise: true)
        try await wait("精确滚动应能向左露出前面的按钮") { toolbarScroll.contentView.bounds.minX < toolbarOffset - 20 }
        let restoredOffset = toolbarScroll.contentView.bounds.minX
        let sweep = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                          wheel1: 0, wheel2: -65, wheel3: 0))
        toolbarScroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: sweep)))
        try await wait("触控板横扫应交由原生滚动视图") { toolbarScroll.contentView.bounds.minX > restoredOffset + 20 }
        XCTAssertEqual(try fixture.frame("editor.format.insert"), pinnedInsert)

        editor.focusEditor()
        try await wait("发送快捷键前正文应获得焦点") { editor.hasEditorFocus }
        try TipTapCompactTestSupport.key("T", code: 17, modifiers: [.command, .shift], in: fixture.window)
        try await wait("⇧⌘T 应隐藏任务样式栏") { fixture.anchors.visible(Self.toolbar) == nil }
        XCTAssertFalse(UserDefaults.standard.bool(forKey: Self.preference))
        try TipTapCompactTestSupport.key("T", code: 17, modifiers: [.command, .shift], in: fixture.window)
        try await wait("⇧⌘T 应重新显示任务样式栏") { fixture.anchors.visible(Self.toolbar) != nil }
        XCTAssertTrue(UserDefaults.standard.bool(forKey: Self.preference))
        fixture.window.makeFirstResponder(nil)
        XCTAssertTrue(TipTapCompactEditorRegistry.shared.nativeToolbarEditor === editor,
                      "菜单快捷键在正文没有焦点时也应定位到当前任务")
        _ = try await editor.call("command", ["name": "toggleToolbar"])
        let embeddedHeight = try await editor.evaluateJavaScript("document.getElementById('format-bar').offsetHeight") as? Int
        XCTAssertEqual(embeddedHeight, 0)

        let floating = StickyNoteWindowController.shared
        floating.attach(environment: fixture.environment)
        defer { floating.close(taskID: fixture.id) }
        floating.open(taskID: fixture.id)
        try await wait("任务在浮窗打开时，主窗样式栏应自动隐藏") {
            floating.isOpen(fixture.id) && fixture.anchors.visible(Self.toolbar) == nil && !editor.permitsEditing
        }
        floating.close(taskID: fixture.id)
        try await wait("关闭浮窗后主窗应恢复原来的显示偏好") {
            !floating.isOpen(fixture.id) && fixture.anchors.visible(Self.toolbar) != nil && editor.permitsEditing
        }
    }

    func testIndependentColorDefaultsSurviveRelaunchAndManyPicksInOnePalette() throws {
        let suite = "toolbar-colors-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let colors = TipTapRecentFormattingColors(defaults: defaults)
        XCTAssertEqual(colors.defaultColor(for: .ink), .init(tone: "red"))
        XCTAssertEqual(colors.defaultColor(for: .highlight), .init(tone: "amber"))
        colors.record(.init(tone: "teal"), for: .highlight)
        for swatch in DocumentColorPalette.swatches.prefix(10) {
            colors.record(.init(hex: swatch.hex), for: .ink)
        }
        colors.remember(["items": [["axis": "ink", "tone": "blue"]]])
        let reopened = TipTapRecentFormattingColors(defaults: defaults)
        XCTAssertEqual(reopened.defaultColor(for: .ink), .init(tone: "blue"))
        XCTAssertEqual(reopened.defaultColor(for: .highlight), .init(tone: "teal"))
        XCTAssertEqual(reopened.colors(for: .ink).count, 6)
    }

    func testColorSplitButtonsApplyToggleAndRememberPaletteChoices() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let editor = try await fixture.editor()
        let formatting = try XCTUnwrap(editor.formatting)
        let recents = TipTapRecentFormattingColors.shared
        try await selectFirstLine(editor)
        for axis in [TipTapFormattingColorAxis.ink, .highlight] {
            let main = "editor.format." + axis.rawValue
            let menu = main + ".menu"
            let palette = "editor.format.palette." + axis.rawValue
            let initial = recents.defaultColor(for: axis)
            let tone = initial.tone == "teal" ? "purple" : "teal"
            let choice = TipTapFormattingColor(tone: tone)
            let left = try fixture.frame(main), right = try fixture.frame(menu)
            XCTAssertEqual(left.width, 24, accuracy: 0.5)
            XCTAssertEqual(right.width, 12, accuracy: 0.5)
            XCTAssertEqual(left.maxX, right.minX, accuracy: 0.5)
            XCTAssertEqual(left.midY, right.midY, accuracy: 0.5)

            try await fixture.click(main)
            try await wait("主按钮应直接应用常用色") { formatting.snapshot.color(for: axis) == initial }
            XCTAssertNil(fixture.anchors.visible(palette + ".default"))
            try await fixture.click(main)
            try await wait("同色再点一次应取消") { formatting.snapshot.color(for: axis) == nil }

            try await fixture.click(menu)
            let panel = try await fixture.panel(axis.title)
            try await fixture.click(palette + ".tone." + tone)
            try await wait("选色应套用并关闭调色板") {
                !panel.isVisible && formatting.snapshot.color(for: axis) == choice
            }
            XCTAssertEqual(recents.defaultColor(for: axis), choice)
            try await fixture.click(menu)
            _ = try await fixture.panel(axis.title)
            try await fixture.click(palette + ".default")
            try await wait("调色板清除只影响选区") { formatting.snapshot.color(for: axis) == nil }
            XCTAssertEqual(recents.defaultColor(for: axis), choice)
            try await fixture.click(main)
            try await wait("清除后主按钮应继续应用新颜色") { formatting.snapshot.color(for: axis) == choice }
            XCTAssertEqual(try fixture.frame(main), left)
        }
        let bothMarks = try await editor.evaluateJavaScript("""
            ['ink', 'highlight'].every(axis =>
              document.querySelector('.note-body [data-' + axis + '-tone]')?.textContent === '阶段联调')
            """) as? Bool
        XCTAssertEqual(bothMarks, true)
    }

    func testMixedColorSelectionAppliesToWholeRangeBeforeTogglingOff() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let editor = try await fixture.editor()
        let formatting = try XCTUnwrap(editor.formatting)
        _ = try await editor.evaluateJavaScript("""
            document.querySelector('.note-body').editor.commands.setTextSelection({from:1, to:3})
            """)
        try await fixture.click("editor.format.ink")
        try await wait("前两个字应带色") { formatting.snapshot.ink != nil }
        try await selectFirstLine(editor)
        try await wait("半行带色时不能把整行判为同色") { formatting.snapshot.ink == nil }
        try await fixture.click("editor.format.ink")
        try await wait("首次点击应统一整行字色") {
            try await editor.evaluateJavaScript("document.querySelector('.note-body p span')?.textContent === '阶段联调'") as? Bool == true
        }
        try await fixture.click("editor.format.ink")
        try await wait("再次点击应清除整行字色") { formatting.snapshot.ink == nil }
    }

    func testListMarkersFollowUniformLineColorAndBoldInWebKit() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let editor = try await fixture.editor()
        _ = try await editor.evaluateJavaScript("""
            const ed = document.querySelector('.note-body').editor;
            ed.commands.setContent(`
              <ol>
                <li>
                  <p><strong><span data-ink-tone="red">整行红字加粗</span></strong></p>
                  <ul><li><p>普通嵌套子项</p></li></ul>
                </li>
                <li><p>前半段<span data-ink-tone="red">局部红字</span></p></li>
              </ol>
              <ul>
                <li><p><span style="color:#0b7bff">整行自定义蓝</span></p></li>
              </ul>
            `);
            """)
        try await wait("列表标记属性应同步渲染到 DOM") {
            try await editor.evaluateJavaScript("""
                (() => {
                  const ordered = document.querySelectorAll('.note-body > ol > li');
                  const nested = document.querySelector('.note-body > ol > li > ul > li');
                  const bullet = document.querySelector('.note-body > ul > li');
                  if (ordered.length !== 2 || !nested || !bullet) return false;
                  const first = ordered[0];
                  const partial = ordered[1];
                  const firstMarker = getComputedStyle(first, '::marker');
                  const nestedMarker = getComputedStyle(nested, '::marker');
                  const partialMarker = getComputedStyle(partial, '::marker');
                  const bulletMarker = getComputedStyle(bullet, '::marker');
                  const defaultInk = getComputedStyle(document.querySelector('.note-body')).color;
                  return first.dataset.markerTone === 'red'
                    && first.dataset.markerBold === 'true'
                    && firstMarker.color !== defaultInk
                    && Number(firstMarker.fontWeight) >= 700
                    && !nested.hasAttribute('data-marker-tone')
                    && !nested.hasAttribute('data-marker-bold')
                    && nestedMarker.color === defaultInk
                    && Number(nestedMarker.fontWeight) < 600
                    && !partial.hasAttribute('data-marker-tone')
                    && partialMarker.color === defaultInk
                    && bullet.dataset.markerColor === 'true'
                    && bulletMarker.color === 'rgb(11, 123, 255)';
                })()
                """) as? Bool == true
        }
    }

    func testColorPalettesKeepSixtyChoicesOutsideTheNarrowInspectorInBothAppearances() async throws {
        for dark in [false, true] {
            let fixture = try Fixture(dark: dark)
            defer { fixture.close() }
            let editor = try await fixture.editor()
            let theme = dark ? "dark" : "light"
            let formatting = try XCTUnwrap(editor.formatting)
            try await wait("主题自适应色还未同步") { formatting.palette.count == 11 }
            XCTAssertEqual(formatting.palette.first { $0.id == "blue" }?.ink, dark ? "#a3c8f4" : "#2d6ba9")
            XCTAssertNotNil(fixture.anchors.visible("editor.format.undo"))
            XCTAssertNotNil(fixture.anchors.visible("editor.format.italic"))
            try capture(fixture.host, name: "task-toolbar-" + theme, top: 110)
            try captureHover(fixture.anchors, name: "task-" + theme)

            fixture.window.setContentSize(NSSize(width: 260, height: 430))
            let scroll = try XCTUnwrap(fixture.anchors.views["editor.format.ink"]?.enclosingScrollView)
            try await wait("需要一个比调色板窄的样式栏视口") {
                fixture.host.layoutSubtreeIfNeeded()
                return fixture.host.bounds.width < PopupMetrics.editorFormattingColorWidth
                    && scroll.contentSize.width < PopupMetrics.editorFormattingColorWidth
            }
            try capture(fixture.host, name: "task-toolbar-narrow-" + theme, top: 110)
            try await selectFirstLine(editor)
            try await fixture.revealAndClick("editor.format.ink.menu")
            let ink = try await fixture.panel("文字颜色")
            try await verifyPalette(ink, fixture: fixture, axis: "ink")
            try capture(fixture.host, name: "task-toolbar-ink-open-" + theme, top: 110)
            try await wait("调色板打开时应隐藏 WebView 划词气泡") {
                try await editor.evaluateJavaScript("document.documentElement.hasAttribute('data-native-format-panel')") as? Bool == true
            }
            try capture(try XCTUnwrap(ink.contentView), name: "task-palette-" + theme)
            try await fixture.click("editor.format.palette.ink.hex.2")
            try await wait("选中文字应写入色板蓝色") { formatting.snapshot.ink?.hex == "#0b7bff" }
            try await wait("调色板关闭后应恢复划词气泡") {
                try await editor.evaluateJavaScript("document.documentElement.hasAttribute('data-native-format-panel')") as? Bool == false
            }

            try await fixture.revealAndClick("editor.format.highlight.menu")
            let highlight = try await fixture.panel("背景高亮")
            try await verifyPalette(highlight, fixture: fixture, axis: "highlight")
            try capture(try XCTUnwrap(highlight.contentView), name: "task-highlight-" + theme)
            try await fixture.click("editor.format.palette.highlight.hex.17")
            try await wait("选中文字应写入色板高亮") { formatting.snapshot.highlight?.hex == "#fff3cc" }
            let applied = try await editor.evaluateJavaScript("""
                (() => {
                  const p = document.querySelector('.note-body p');
                  return p.textContent === '阶段联调' &&
                    p.querySelector('span[style*="color"]')?.textContent === '阶段联调' &&
                    p.querySelector('mark')?.textContent === '阶段联调';
                })()
                """) as? Bool
            XCTAssertEqual(applied, true)
        }
    }

    func testMainNoteUsesTheSameNativeToolbarAndHidesItInSourceMode() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("note-native-toolbar-\(UUID())")
        let environment = AppEnvironment(directory: directory)
        environment.navigation.destination = .notes
        let id = environment.notesWorkspace.create(title: "验收笔记", document: NativeDocument(plainText: "笔记正文"))
        let noteKey = TipTapFormattingToolbarPreference.note
        let previous = UserDefaults.standard.object(forKey: noteKey)
        UserDefaults.standard.set(true, forKey: noteKey)
        let anchors = Anchors()
        let host = NSHostingView(rootView: NotesWorkspaceView(notes: environment.notesWorkspace, navigation: environment.navigation)
            .environmentObject(environment)
            .environment(\.workflowActionObservation, { anchors.views[$0] = $1 }))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1100, height: 600)
        defer {
            window.contentView = nil
            window.close()
            UserDefaults.standard.set(previous, forKey: noteKey)
            try? FileManager.default.removeItem(at: directory)
        }
        let editor = environment.tipTapNoteEditor
        try await wait("主笔记应打开，并挂上与任务同高的原生样式栏") {
            editor.presentedNoteID == id && editor.formatting.documentID == id
                && anchors.visible(Self.toolbar)?.bounds.height == 34
        }
        let embeddedHeight = try await editor.evaluateJavaScript("document.getElementById('format-bar').offsetHeight") as? Int
        XCTAssertEqual(embeddedHeight, 0)
        _ = try await editor.evaluateJavaScript("""
            (() => {
              const e = document.querySelector('.note-body').editor;
              const from = e.state.doc.firstChild.nodeSize + 1;
              return e.commands.setTextSelection({ from, to: from + 4 });
            })()
            """)
        try await wait("正文应可使用笔记样式栏") { editor.formatting.snapshot.inlineEditable }
        for item in ["undo", "redo", "paragraph", "bold", "italic", "underline", "strike", "code",
                     "ink", "ink.menu", "highlight", "highlight.menu", "clear", "bulletList", "orderedList", "taskList",
                     "alignment", "indent", "blockquote", "table", "imageBlock", "link", "insert"] {
            let control = try XCTUnwrap(anchors.visible("editor.format." + item), item)
            XCTAssertEqual(control.bounds.intersection(control.visibleRect).width, control.bounds.width,
                           accuracy: 0.5, "宽笔记窗口应直接展示全部 5 组样式按钮：\(item)")
        }
        try capture(host, name: "note-toolbar-wide-light", top: 110)
        try captureHover(anchors, name: "note-light")
        window.appearance = NSAppearance(named: .darkAqua)
        try await wait("主笔记的工具栏应随深色模式切换") {
            editor.formatting.palette.first { $0.id == "blue" }?.ink == "#a3c8f4"
        }
        try capture(host, name: "note-toolbar-wide-dark", top: 110)
        try captureHover(anchors, name: "note-dark")
        window.appearance = NSAppearance(named: .aqua)
        try await wait("主笔记应恢复浅色调色板") {
            editor.formatting.palette.first { $0.id == "blue" }?.ink == "#2d6ba9"
        }
        try await anchors.click("editor.format.insert")
        try await wait("插入菜单应显示 Mermaid 图表和三栏布局") {
            anchors.visible("editor.format.option.mermaid") != nil
                && anchors.visible("editor.format.option.threeColumns") != nil
        }
        for (id, title) in [("mermaid", "Mermaid 图表"), ("threeColumns", "三栏布局")] {
            let option = try XCTUnwrap(anchors.visible("editor.format.option." + id))
            let titleWidth = (title as NSString).size(withAttributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold)
            ]).width
            let iconSpacingAndInsets: CGFloat = 24 + 8 + 12
            XCTAssertGreaterThanOrEqual(option.bounds.intersection(option.visibleRect).width,
                                        ceil(titleWidth) + iconSpacingAndInsets, title)
        }
        let menu = try XCTUnwrap(anchors.visible("editor.format.option.mermaid")?.window?.contentView)
        try capture(menu, name: "note-insert-menu-light")
        try await anchors.click("editor.format.insert")
        try await wait("插入菜单应收起") { anchors.visible("editor.format.option.mermaid") == nil }
        try await anchors.click("editor.format.underline")
        try await wait("笔记样式栏中的下划线应作用于所选正文") {
            try await editor.evaluateJavaScript("document.querySelector('.note-body p u')?.textContent === '笔记正文'") as? Bool == true
        }
        editor.performEditorCommand("source")
        try await wait("源码模式应隐藏原生样式栏") { editor.commandState.value.source && anchors.visible(Self.toolbar) == nil }
        editor.performEditorCommand("source")
        try await wait("返回正文应恢复原生样式栏") { !editor.commandState.value.source && anchors.visible(Self.toolbar) != nil }
    }

    func testNarrowFloatingNoteSharesTaskColorsAndHighlightShortcutWhileOpen() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let task = try await fixture.editor()
        let preference = TipTapFormattingToolbarPreference.floatingNote
        let previous = UserDefaults.standard.object(forKey: preference)
        UserDefaults.standard.set(true, forKey: preference)
        let floating = FloatingNoteWindowController.shared
        let anchors = Anchors()
        floating.attach(environment: fixture.environment)
        floating.actionObservation = { [weak anchors] in anchors?.views[$0] = $1 }
        let id = fixture.environment.notesWorkspace.create(title: "浮窗验收", document: NativeDocument(plainText: "浮窗正文"))
        floating.open(noteID: id)
        defer {
            floating.close(noteID: id)
            floating.actionObservation = nil
            UserDefaults.standard.set(previous, forKey: preference)
        }
        try await wait("浮窗已加载原生样式栏") {
            fixture.environment.floatingTipTapEditors[id]?.presentedNoteID == id && anchors.views["editor.format.ink"] != nil
        }
        let note = try XCTUnwrap(fixture.environment.floatingTipTapEditors[id])
        let window = try XCTUnwrap(note.window)
        window.setContentSize(FloatingEditorWindowController.minimumSize)
        InspectorPanelTestSupport.settle(window)
        let highlight = try XCTUnwrap(anchors.views["editor.format.highlight.menu"])
        highlight.scrollToVisible(highlight.bounds.insetBy(dx: -22, dy: 0))
        _ = try await note.evaluateJavaScript("""
            (() => {
              const e = document.querySelector('.note-body').editor;
              const from = e.state.doc.firstChild.nodeSize + 1;
              return e.commands.setTextSelection({from, to:from+4});
            })()
            """)
        try await wait("窄窗横滚后应同时容纳两个完整的按钮") {
            note.formatting.snapshot.inlineEditable &&
                ["ink", "ink.menu", "highlight", "highlight.menu"].allSatisfy {
                    guard let v = anchors.visible("editor.format." + $0) else { return false }
                    return v.visibleRect.width >= v.bounds.width - 0.5
                }
        }
        for dark in [false, true] {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let style = dark ? "dark" : "light"
            try await wait("窄浮窗应回传当前主题色") {
                note.formatting.palette.first { $0.id == "blue" }?.ink == (dark ? "#a3c8f4" : "#2d6ba9")
            }
            try capture(try XCTUnwrap(window.contentView), name: "floating-" + style, top: 105)
            try captureHover(anchors, name: "floating-" + style)
        }
        fixture.window.makeKeyAndOrderFront(nil)
        try await selectFirstLine(task)
        try await fixture.click("editor.format.ink.menu")
        try await fixture.click("editor.format.palette.ink.tone.indigo")
        try await fixture.click("editor.format.highlight.menu")
        try await fixture.click("editor.format.palette.highlight.tone.green")
        try await wait("任务详情应立即应用新颜色") {
            task.formatting?.snapshot.ink?.tone == "indigo" && task.formatting?.snapshot.highlight?.tone == "green"
        }

        window.makeKeyAndOrderFront(nil)
        try await anchors.click("editor.format.ink")
        try await wait("已打开的浮窗应直接使用任务中选的字色") { note.formatting.snapshot.ink?.tone == "indigo" }
        try TipTapCompactTestSupport.key("h", code: 4, modifiers: [.command, .option], in: window)
        try await wait("浮窗快捷键应立即使用任务中选的高亮色") { note.formatting.snapshot.highlight?.tone == "green" }
        try await anchors.click("editor.format.highlight")
        try await wait("浮窗主按钮应取消相同高亮，保留字色") {
            note.formatting.snapshot.highlight == nil && note.formatting.snapshot.ink?.tone == "indigo"
        }
        floating.close(noteID: id)
        try await wait("浮窗应保存并关闭") { !floating.isOpen(id) }
    }

    private func verifyPalette(_ panel: NSWindow, fixture: Fixture, axis: String) async throws {
        try await wait("应渲染 60 个色格和 11 个主题色") {
            fixture.anchors.views.filter { $0.key.hasPrefix("editor.format.palette.\(axis).hex.") && $0.value.window === panel }.count == 60
                && fixture.anchors.views.filter { $0.key.hasPrefix("editor.format.palette.\(axis).tone.") && $0.value.window === panel }.count == 11
        }
        XCTAssertEqual(panel.parent, fixture.window)
        XCTAssertGreaterThan(panel.frame.width, fixture.window.frame.width)
        let screen = try XCTUnwrap(panel.screen)
        XCTAssertTrue(screen.visibleFrame.insetBy(dx: -1, dy: -1).contains(panel.frame), "跨出窄栏后仍应留在屏幕内")
    }

    private func selectFirstLine(_ editor: TipTapCompactWebView) async throws {
        _ = try await editor.evaluateJavaScript("""
            (() => {
              const e = document.querySelector('.note-body').editor;
              return e.commands.setTextSelection({ from: 1, to: e.state.doc.firstChild.nodeSize - 1 });
            })()
            """)
    }

    private func wait(_ message: String, _ condition: () async throws -> Bool) async throws {
        try await TipTapCompactTestSupport.wait(message, until: condition)
    }

    private func captureHover(_ anchors: Anchors, name: String) throws {
        guard ProcessInfo.processInfo.environment["WORKFOLLOW_TOOLBAR_CAPTURE_DIR"] != nil else { return }
        let toolbar = try XCTUnwrap(anchors.visible(Self.toolbar))
        let window = try XCTUnwrap(toolbar.window)
        let host = try XCTUnwrap(window.contentView)
        let origin = window.frame.origin
        defer { window.setFrameOrigin(origin) }
        for key in ["ink", "highlight.menu"] {
            let view = try XCTUnwrap(anchors.visible("editor.format." + key))
            let frame = view.convert(view.bounds, to: nil)
            let pointer = NSEvent.mouseLocation
            window.setFrameOrigin(NSPoint(x: pointer.x - frame.midX, y: pointer.y - frame.midY))
            InspectorPanelTestSupport.settle(window, duration: 0.06)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved,
                location: NSPoint(x: frame.midX, y: frame.midY), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            window.sendEvent(event)
            InspectorPanelTestSupport.settle(window)
            try capture(host, name: name + "-hover-" + key, top: 110)
        }
    }

    private func capture(_ view: NSView, name: String, top: CGFloat? = nil) throws {
        guard let path = ProcessInfo.processInfo.environment["WORKFOLLOW_TOOLBAR_CAPTURE_DIR"] else { return }
        view.layoutSubtreeIfNeeded()
        var rect = view.bounds
        if let top {
            rect.size.height = min(top, rect.height)
            if !view.isFlipped { rect.origin.y = view.bounds.maxY - rect.height }
        }
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: rect))
        view.cacheDisplay(in: rect, to: bitmap)
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: folder.appendingPathComponent(name + ".png"))
    }

    @MainActor
    private final class Anchors {
        var views: [String: NSView] = [:]
        func visible(_ key: String) -> NSView? {
            guard let view = views[key], view.window?.isVisible == true,
                  !view.isHiddenOrHasHiddenAncestor, !view.bounds.intersection(view.visibleRect).isEmpty else { return nil }
            return view
        }

        func click(_ key: String) async throws {
            try await TipTapCompactTestSupport.wait("按钮没有出现在当前窗口：\(key)") { self.visible(key) != nil }
            let button = try XCTUnwrap(visible(key))
            let owner = try XCTUnwrap(button.window)
            let rect = button.convert(button.bounds.intersection(button.visibleRect), to: nil)
            try InspectorPanelTestSupport.click(screenFrame: owner.convertToScreen(rect), in: owner)
        }
    }

    @MainActor
    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("task-format-toolbar-\(UUID())")
        let anchors = Anchors()
        let environment: AppEnvironment
        let id: UUID
        let host: NSHostingView<AnyView>
        let window: NSWindow
        let previousPreference: Any?

        init(long: Bool = false, width: CGFloat = 830, dark: Bool = false) throws {
            previousPreference = UserDefaults.standard.object(forKey: TipTapTaskFormattingToolbarTests.preference)
            UserDefaults.standard.removeObject(forKey: TipTapTaskFormattingToolbarTests.preference)
            environment = AppEnvironment(directory: directory)
            let workspace = environment.taskWorkspace
            id = try XCTUnwrap(workspace.createTask(title: "样式栏验收任务", in: .inbox).taskID)
            let body = long ? (["阶段联调"] + (1...55).map { "第 \($0) 行验收正文" }).joined(separator: "\n") : "阶段联调"
            _ = workspace.setDocument(id, NativeDocument(plainText: body))
            workspace.select(id)
            let anchors = anchors
            host = NSHostingView(rootView: AnyView(TaskInspectorShell(workspace: workspace, showBack: false)
                .environmentObject(environment)
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.workflowActionObservation, { [weak anchors] in anchors?.views[$0] = $1 })))
            window = InspectorPanelTestSupport.ownerWindow(for: host, width: width, height: 430)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        }

        func editor() async throws -> TipTapCompactWebView {
            let editor = try await TipTapTaskTestSupport.loadedEditor(in: host, id: id)
            try await TipTapCompactTestSupport.wait("原生样式栏状态未同步") {
                editor.formatting?.snapshot.inlineEditable == true && self.anchors.visible(TipTapTaskFormattingToolbarTests.toolbar) != nil
            }
            return editor
        }

        func click(_ key: String) async throws {
            try await anchors.click(key)
        }

        func revealAndClick(_ key: String) async throws {
            let view = try XCTUnwrap(anchors.views[key], key)
            view.scrollToVisible(view.bounds.insetBy(dx: -8, dy: 0))
            InspectorPanelTestSupport.settle(window, duration: 0.05)
            try await anchors.click(key)
        }

        func panel(_ title: String) async throws -> NSWindow {
            try await TipTapCompactTestSupport.wait("未打开原生浮层：\(title)") {
                InspectorPanelTestSupport.visibleWindows(below: self.window).contains { $0.title == title }
            }
            return try XCTUnwrap(InspectorPanelTestSupport.visibleWindows(below: window).first { $0.title == title })
        }

        func frame(_ key: String) throws -> CGRect {
            let view = try XCTUnwrap(anchors.visible(key))
            return view.convert(view.bounds, to: nil)
        }

        func wheelToolbar(_ amount: CGFloat, precise: Bool = false) throws {
            let frame = try frame(TipTapTaskFormattingToolbarTests.toolbar)
            NSApp.sendEvent(EditorBodyScrollTests.Wheel(owner: window,
                point: NSPoint(x: frame.midX, y: frame.midY), amount: amount, phase: [], precise: precise))
        }

        func close() {
            window.contentView = nil
            window.close()
            UserDefaults.standard.set(previousPreference, forKey: TipTapTaskFormattingToolbarTests.preference)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
