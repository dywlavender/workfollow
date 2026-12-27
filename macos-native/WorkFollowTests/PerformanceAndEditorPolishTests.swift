import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
final class PerformanceAndEditorPolishTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("workfollow-polish-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testChecklistIndexUpdatesIncrementallyWithoutFullRescan() throws {
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(directory: directory)
        let notes = environment.notesWorkspace

        // 首次触发增量索引建立
        _ = notes.checklistCounts()
        let initialBuilds = notes.checklistIndex.fullBuildCount
        XCTAssertEqual(initialBuilds, 1)
        let initialIncremental = notes.checklistIndex.incrementalUpdateCount

        // 新增一篇带 2 个检查项的笔记
        let item1 = DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "检查索引构建耗时")])
        let item2 = DocumentBlock(kind: .checklist(true), runs: [DocumentRun(text: "记录基准指标")])
        let noteID = notes.create(folder: "项目", title: "增量索引验证", document: NativeDocument(blocks: [item1, item2]))

        XCTAssertEqual(notes.checklistIndex.fullBuildCount, initialBuilds)
        XCTAssertGreaterThan(notes.checklistIndex.incrementalUpdateCount, initialIncremental)
        XCTAssertEqual(notes.checklistCounts().pending, 1)
        XCTAssertEqual(notes.checklistSnapshot().completedCount, 1)

        // 单篇笔记编辑新增第 3 个检查项 -> 只增量更新该篇，不触发全量重扫
        let beforeEditIncremental = notes.checklistIndex.incrementalUpdateCount
        let item3 = DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "补齐回归用例")])
        notes.saveTipTapNote(
            noteID,
            title: "增量索引验证",
            heading: DocumentBlock(kind: .heading(1), runs: [DocumentRun(text: "增量索引验证")]),
            document: NativeDocument(blocks: [item1, item2, item3])
        )
        XCTAssertEqual(notes.checklistIndex.fullBuildCount, initialBuilds)
        XCTAssertGreaterThan(notes.checklistIndex.incrementalUpdateCount, beforeEditIncremental)
        XCTAssertEqual(notes.checklistCounts().pending, 2)

        // 移入垃圾桶 -> 增量移除该篇检查项
        let beforeDeleteIncremental = notes.checklistIndex.incrementalUpdateCount
        notes.delete(noteID)
        XCTAssertEqual(notes.checklistIndex.fullBuildCount, initialBuilds)
        XCTAssertGreaterThan(notes.checklistIndex.incrementalUpdateCount, beforeDeleteIncremental)
        XCTAssertEqual(notes.checklistCounts().pending, 0)
        XCTAssertEqual(notes.checklistSnapshot().completedCount, 0)
    }

    func testWikiLinkPreviewResolvesNoteTaskBlockAndMissingTargets() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 15, minute: 30))!
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(clock: { now }, directory: directory)
        let notes = environment.notesWorkspace
        let tasks = environment.taskWorkspace

        let parentID = try XCTUnwrap(notes.addFolder("工作", parentID: nil))
        _ = notes.addFolder("架构评审", parentID: parentID)

        let block1 = DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "第一段：核心目标是降低主线程长列表重排开销。")])
        let block2 = DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "压测 1000 篇笔记下的检查项索引刷新")])
        let noteID = notes.create(folder: "架构评审", title: "2026 性能优化清单", document: NativeDocument(blocks: [block1, block2]))
        notes.toggleFavorite(noteID)

        let links = TipTapNoteLinks(tasks: tasks, notes: notes, directory: directory)
        let noteURL = NativeResourceLink.note(noteID).url.absoluteString
        let notePreview = try XCTUnwrap(links.preview(for: noteURL, now: now, calendar: calendar))
        XCTAssertEqual(notePreview["kind"] as? String, "note")
        XCTAssertEqual(notePreview["title"] as? String, "2026 性能优化清单")
        XCTAssertEqual(notePreview["location"] as? String, "工作 / 架构评审")
        XCTAssertEqual(notePreview["favorite"] as? Bool, true)
        XCTAssertEqual(notePreview["missing"] as? Bool, false)
        XCTAssertEqual(notePreview["canFloat"] as? Bool, true)
        let excerpt = try XCTUnwrap(notePreview["excerpt"] as? String)
        XCTAssertTrue(excerpt.contains("降低主线程长列表重排开销"))
        XCTAssertTrue(excerpt.contains("☐ 压测 1000 篇笔记"))

        // 带 ?block= 参数时从目标块起摘录
        let blockURL = noteURL + "?block=\(block2.id.uuidString)"
        let blockPreview = try XCTUnwrap(links.preview(for: blockURL, now: now, calendar: calendar))
        XCTAssertEqual(blockPreview["excerpt"] as? String, "☐ 压测 1000 篇笔记下的检查项索引刷新")

        // 任务链接预览
        let taskID = try XCTUnwrap(tasks.createTask(title: "核对双链预览卡片深浅色对比度", in: .inbox).taskID)
        let taskURL = NativeResourceLink.task(taskID).url.absoluteString
        let taskPreview = try XCTUnwrap(links.preview(for: taskURL, now: now, calendar: calendar))
        XCTAssertEqual(taskPreview["kind"] as? String, "task")
        XCTAssertEqual(taskPreview["title"] as? String, "核对双链预览卡片深浅色对比度")
        XCTAssertEqual(taskPreview["location"] as? String, "收集箱")
        XCTAssertEqual(taskPreview["completed"] as? Bool, false)
        XCTAssertEqual(taskPreview["missing"] as? Bool, false)

        // 删除后的失效目标
        notes.delete(noteID)
        let missingPreview = try XCTUnwrap(links.preview(for: noteURL, now: now, calendar: calendar))
        XCTAssertEqual(missingPreview["missing"] as? Bool, true)
        XCTAssertEqual(missingPreview["canFloat"] as? Bool, false)
    }

    func testWebViewTeardownReleasesDelegatesAndIsIdempotent() throws {
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(directory: directory)

        let noteEditor = environment.makeTipTapNoteEditor(commandState: TipTapNoteCommandState(), surface: .floating)
        XCTAssertFalse(noteEditor.isTornDown)
        XCTAssertNotNil(noteEditor.navigationDelegate)
        noteEditor.teardown()
        XCTAssertTrue(noteEditor.isTornDown)
        XCTAssertNil(noteEditor.navigationDelegate)
        XCTAssertNil(noteEditor.openLink)
        XCTAssertNil(noteEditor.openLinkFloating)
        noteEditor.teardown() // 幂等调用不崩溃

        let compactEditor = TipTapCompactWebView(directory: directory, label: "测试紧凑编辑器")
        XCTAssertFalse(compactEditor.isTornDown)
        XCTAssertNotNil(compactEditor.navigationDelegate)
        compactEditor.finishOnRemoval()
        XCTAssertTrue(compactEditor.isTornDown)
        XCTAssertNil(compactEditor.navigationDelegate)
        compactEditor.teardown() // 幂等调用不崩溃

        let markdownViewer = MarkdownViewerWebView()
        XCTAssertFalse(markdownViewer.isTornDown)
        XCTAssertNotNil(markdownViewer.navigationDelegate)
        XCTAssertNotNil(markdownViewer.uiDelegate)
        markdownViewer.teardown()
        XCTAssertTrue(markdownViewer.isTornDown)
        XCTAssertNil(markdownViewer.navigationDelegate)
        XCTAssertNil(markdownViewer.uiDelegate)
        markdownViewer.teardown() // 幂等调用不崩溃
    }

    func testChecklistBackgroundWarmupAndActivityCacheInvalidation() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 16, minute: 0))!
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(clock: { now }, directory: directory)
        let notes = environment.notesWorkspace

        _ = notes.create(folder: "项目", title: "预热测试笔记", document: NativeDocument(blocks: [
            DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "后台预热检查项")]),
            DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "今日新增进展段落")])
        ]))

        // 未预热前不阻塞主线程，返回 (0, 0)
        XCTAssertEqual(notes.cachedChecklistCounts().pending, 0)
        notes.warmChecklistIndexIfNeeded()
        let deadline = Date().addingTimeInterval(3)
        while notes.checklistIndexVersion == 0 && Date() < deadline {
            try await _Concurrency.Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(notes.checklistIndexVersion, 0)
        XCTAssertEqual(notes.cachedChecklistCounts().pending, 1)

        // 动态页后台构建并写入缓存
        let rev = notes.revision
        let groups = await NoteActivityBuilder.build(
            notes: notes.notes,
            folderPath: { notes.folderPath(named: $0) },
            createdAt: { notes.createdAt(for: $0) },
            range: .today,
            now: now,
            calendar: calendar,
            historyStore: environment.noteHistoryStore
        )
        XCTAssertEqual(groups.count, 1)
        notes.storeActivityGroups(groups, for: .today, revision: rev)
        XCTAssertEqual(notes.cachedActivityGroups(for: .today)?.count, 1)

        // 编辑笔记后缓存自动失效
        _ = notes.create(folder: "项目", title: "新笔记触发缓存失效")
        XCTAssertNil(notes.cachedActivityGroups(for: .today))
    }

    func testSQLiteRepositoryReusesConnectionsAcrossBatchReadsAndWrites() throws {
        let directory = try temporaryDirectory()
        let repo = SQLiteWorkspaceRepository(directory: directory)
        let now = Date()
        let tasks = (0..<20).map { index in
            Task(
                id: UUID(),
                title: "任务 \(index)",
                document: NativeDocument(plainText: "正文内容 \(index)"),
                list: TaskList.inbox,
                priority: .none,
                schedule: TaskSchedule(),
                parentID: nil,
                childOrder: index,
                createdAt: now,
                updatedAt: now
            )
        }
        try repo.replace(NativeWorkspaceSnapshot(tasks: tasks, notes: []))
        let loaded = try XCTUnwrap(repo.load(deferred: true))
        XCTAssertEqual(loaded.tasks.count, 20)

        // 连续物化全部 20 篇延迟正文，验证只复用 1 条只读连接，而不是重复打开 20 次
        for task in loaded.tasks {
            let body = try task.document.materialized()
            XCTAssertTrue(body.plainText.contains("正文内容"))
        }
        XCTAssertEqual(repo.documentReadCount, 20)
        XCTAssertLessThanOrEqual(repo.databaseOpenCount, 2)
    }

    func testTaskWorkspaceProjectionCacheReusesAndInvalidatesAccurately() throws {
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(directory: directory)
        let workspace = environment.taskWorkspace

        let id = try XCTUnwrap(workspace.createTask(title: "缓存测试任务", in: .inbox).taskID)
        _ = workspace.listNames
        let buildsAfterFirstRead = workspace.projectionCacheBuildCount

        // 连续读取多个高频投影属性，不重复重建缓存
        for _ in 0..<5 {
            _ = workspace.listNames
            _ = workspace.tasksInActiveLists
            _ = workspace.listOpenCounts
            _ = workspace.tagSidebarCounts
            _ = workspace.noteTasks
            _ = workspace.deletedTasks
        }
        XCTAssertEqual(workspace.projectionCacheBuildCount, buildsAfterFirstRead)
        XCTAssertEqual(workspace.listOpenCounts[TaskList.inbox.name], 1)

        // 变更任务后缓存自动失效并反映最新计数
        workspace.complete(id)
        XCTAssertEqual(workspace.listOpenCounts[TaskList.inbox.name] ?? 0, 0)
        XCTAssertGreaterThan(workspace.projectionCacheBuildCount, buildsAfterFirstRead)
    }

    func testWikiLinkHoverPreviewOutlineAndTablePasteInWebKit() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 15, minute: 30))!
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(clock: { now }, directory: directory)
        let notes = environment.notesWorkspace
        let parentID = try XCTUnwrap(notes.addFolder("日常工作", parentID: nil))
        _ = notes.addFolder("项目", parentID: parentID)

        // 被链接的目标笔记
        let targetID = notes.create(folder: "项目", title: "Redis 连接池与超时治理", document: NativeDocument(blocks: [
            DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "最大空闲连接收紧到 64 后，高峰期超时告警降为 0，P99 稳定在 8ms。")]),
            DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "周一灰度切流 20% 并观察 2 小时指标")]),
            DocumentBlock(kind: .bullet, runs: [DocumentRun(text: "优先保护核心下单链路，非核心缓存降级走本地 LRU")])
        ]))
        notes.toggleFavorite(targetID)
        let targetURL = NativeResourceLink.note(targetID).url.absoluteString

        // 主笔记：包含多级标题 + 双链
        let richDoc = TipTapNoteNode(type: "doc", attrs: nil, content: [
            TipTapNoteNode(type: "noteTitle", attrs: nil, content: [TipTapNoteNode(type: "text", text: "Q1 性能与编辑器体验评审")]),
            TipTapNoteNode(type: "heading", attrs: ["level": .number(2)], content: [TipTapNoteNode(type: "text", text: "一、核心性能优化")]),
            TipTapNoteNode(type: "paragraph", attrs: nil, content: [
                TipTapNoteNode(type: "text", text: "相关压测结论详见 "),
                TipTapNoteNode(type: "wikiLink", attrs: [
                    "href": .string(targetURL),
                    "title": .string("Redis 连接池与超时治理"),
                    "kind": .string("note")
                ]),
                TipTapNoteNode(type: "text", text: "，目前已合入主干并补充增量缓存测试。")
            ]),
            TipTapNoteNode(type: "heading", attrs: ["level": .number(3)], content: [TipTapNoteNode(type: "text", text: "1.1 检查项增量索引")]),
            TipTapNoteNode(type: "paragraph", attrs: nil, content: [TipTapNoteNode(type: "text", text: "按 noteID 局部刷新缓存，500+ 笔记下保持毫秒级响应。")]),
            TipTapNoteNode(type: "heading", attrs: ["level": .number(2)], content: [TipTapNoteNode(type: "text", text: "二、编辑器精致度升级")]),
            TipTapNoteNode(type: "heading", attrs: ["level": .number(3)], content: [TipTapNoteNode(type: "text", text: "2.1 双链悬浮预览与大纲进度")])
        ])
        let hostID = notes.create(folder: "项目", title: "Q1 性能与编辑器体验评审",
                                  document: NativeDocument(blocks: [], noteBlocks: richDoc))
        let hostNote = try XCTUnwrap(notes.note(hostID))

        let editor = environment.makeTipTapNoteEditor(commandState: TipTapNoteCommandState(), surface: .main)
        let window = InspectorPanelTestSupport.ownerWindow(for: editor, width: 980, height: 620)
        defer {
            editor.teardown()
            window.contentView = nil
            window.close()
        }

        let style = NoteReadingStyle(outlineMode: .fixed, toolbar: false, nativeToolbar: false)
        editor.display(hostNote, dark: false, outline: true, themed: false, readingStyle: style)

        // 等待 WebView 加载并打开文档
        let deadline = Date().addingTimeInterval(8)
        while editor.presentedNoteID != hostID && Date() < deadline {
            try await _Concurrency.Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(editor.presentedNoteID, hostID)

        // 验证大纲标题计数与进度条
        let outlineHeader = try await editor.evaluateJavaScript("document.querySelector('#outline .outline-title')?.textContent") as? String
        XCTAssertEqual(outlineHeader, "目录 · 4")

        // 验证 Excel/网页表格 HTML 粘贴清洗（首行晋升 th + 对齐保留 + colgroup 剥离）
        let token = try XCTUnwrap(editor.activeToken)
        let excelHTML = #"<table style="width:900px"><colgroup><col width="240"><col width="120"></colgroup><tr><td align="center">指标</td><td style="text-align:right">耗时</td></tr><tr><td>增量更新</td><td style="text-align:right">0.4ms</td></tr></table>"#
        let pasted = try await editor.call("pasteHTML", ["token": token, "html": excelHTML]) as? Bool
        XCTAssertEqual(pasted, true)
        let tableCheck = try await editor.evaluateJavaScript("""
            (() => {
              const ths = [...document.querySelectorAll('.ProseMirror table th')];
              const cols = [...document.querySelectorAll('.ProseMirror table col')];
              return {
                thCount: ths.length,
                align0: ths[0]?.getAttribute('data-align') || '',
                align1: ths[1]?.getAttribute('data-align') || '',
                strippedFixedWidth: cols.every(c => c.getAttribute('width') !== '240' && c.style.width !== '240px')
              };
            })()
            """) as? [String: Any]
        XCTAssertEqual(tableCheck?["thCount"] as? Int, 2)
        XCTAssertEqual(tableCheck?["align0"] as? String, "center")
        XCTAssertEqual(tableCheck?["align1"] as? String, "right")
        XCTAssertEqual(tableCheck?["strippedFixedWidth"] as? Bool, true)

        // 展示双链悬浮预览卡片并抓取浅色与深色实机截图
        let links = TipTapNoteLinks(tasks: environment.taskWorkspace, notes: notes, directory: directory)
        let preview = try XCTUnwrap(links.preview(for: targetURL, now: now, calendar: calendar))
        let shown = try await editor.call("showLinkPreview", ["href": targetURL, "preview": preview]) as? Bool
        XCTAssertEqual(shown, true)
        try await _Concurrency.Task.sleep(for: .milliseconds(200))

        let outputDir = URL(fileURLWithPath: "/tmp/workfollow-polish-verify", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        func capture(_ filename: String) async throws {
            let image: NSImage = try await withCheckedThrowingContinuation { continuation in
                editor.takeSnapshot(with: nil) { image, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let image { continuation.resume(returning: image) }
                    else { continuation.resume(throwing: NSError(domain: "Snapshot", code: -1)) }
                }
            }
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else {
                XCTFail("Failed to capture PNG for \(filename)")
                return
            }
            try png.write(to: outputDir.appendingPathComponent(filename))
        }

        try await capture("editor_wiki_preview_light.png")

        // 切深色再拍一张
        window.appearance = NSAppearance(named: .darkAqua)
        editor.display(hostNote, dark: true, outline: true, themed: false, readingStyle: style)
        try await _Concurrency.Task.sleep(for: .milliseconds(250))
        _ = try await editor.call("showLinkPreview", ["href": targetURL, "preview": preview])
        try await _Concurrency.Task.sleep(for: .milliseconds(180))
        try await capture("editor_wiki_preview_dark.png")
    }
}
