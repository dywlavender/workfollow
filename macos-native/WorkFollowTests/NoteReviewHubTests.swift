import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class NoteReviewHubTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("workfollow-note-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testDailyBaselineAndActivityDiffExtractsOnlyNewlyAddedSnippets() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        var now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 15, minute: 0))!
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(clock: { now }, directory: directory)
        let notes = environment.notesWorkspace

        // 昨天创建的老笔记
        let oldBlock = DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "昨天记录的旧方案背景")])
        let oldID = notes.create(folder: "项目", title: "Redis 连接池排查", document: NativeDocument(blocks: [oldBlock]))
        let oldNote = try XCTUnwrap(notes.note(oldID))
        try await environment.noteHistoryStore.record(oldNote, reason: .automatic, at: now)

        // 切到今天：在老笔记中新增 2 段，并新建 1 篇今日笔记
        now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 10, minute: 30))!
        let addedHeading = DocumentBlock(kind: .heading(2), runs: [DocumentRun(text: "今日压测新结论")])
        let addedBullet = DocumentBlock(kind: .bullet, runs: [DocumentRun(text: "连接数峰值下调至 120 后 P99 稳定在 8ms")])
        let updatedDoc = NativeDocument(blocks: [oldBlock, addedHeading, addedBullet])
        let headingBlock = DocumentBlock(kind: .heading(1), runs: [DocumentRun(text: "Redis 连接池排查")])
        notes.saveTipTapNote(oldID, title: "Redis 连接池排查", heading: headingBlock, document: updatedDoc)

        let freshBlock = DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "本周发版 checklist 与灰度观察窗口")])
        let freshID = notes.create(folder: "周会", title: "12-26 发布记录", document: NativeDocument(blocks: [freshBlock]))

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
        XCTAssertEqual(groups[0].title, "今天")
        XCTAssertEqual(groups[0].entries.count, 2)

        let updatedEntry = try XCTUnwrap(groups[0].entries.first { $0.noteID == oldID })
        XCTAssertFalse(updatedEntry.isCreatedInRange)
        XCTAssertFalse(updatedEntry.isFallbackSummary)
        XCTAssertEqual(updatedEntry.snippets.map(\.text), [
            "今日压测新结论",
            "连接数峰值下调至 120 后 P99 稳定在 8ms"
        ])
        XCTAssertFalse(updatedEntry.snippets.contains { $0.text.contains("旧方案背景") })

        let freshEntry = try XCTUnwrap(groups[0].entries.first { $0.noteID == freshID })
        XCTAssertTrue(freshEntry.isCreatedInRange)
        XCTAssertEqual(freshEntry.snippets.map(\.text), ["本周发版 checklist 与灰度观察窗口"])

        let markdown = NoteActivityBuilder.markdownExport(groups: groups, range: .today)
        XCTAssertTrue(markdown.contains("Redis 连接池排查"))
        XCTAssertTrue(markdown.contains("今日压测新结论"))
        XCTAssertTrue(markdown.contains("12-26 发布记录"))

        // 验证一键生成总结笔记的结构化富文本与目标文件夹选择
        XCTAssertEqual(NoteActivityBuilder.preferredSummaryFolder(in: ["项目", "工作总结"]), "工作总结")
        XCTAssertEqual(NoteActivityBuilder.preferredSummaryFolder(in: ["项目"]), NoteFolderTree.unfiledName)
        let summaryDoc = NoteActivityBuilder.summaryDocument(groups: groups, range: .thisWeek)
        XCTAssertTrue(summaryDoc.plainText.contains("一、本周核心进展"))
        XCTAssertTrue(summaryDoc.plainText.contains("Redis 连接池排查"))
        XCTAssertTrue(summaryDoc.plainText.contains("二、待跟进与下步计划"))
    }

    func testChecklistScannerAndInPlaceTogglePreserveRichDocument() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        var now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 11, minute: 0))!
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(clock: { now }, directory: directory)
        let notes = environment.notesWorkspace

        // 12 天前的笔记（含 1 个未完成沉淀项）
        let staleItem = DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "补齐慢查询索引复核")])
        let staleNoteID = notes.create(folder: "疑难问题", title: "订单表慢查询", document: NativeDocument(blocks: [
            DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "背景说明保留不变")]),
            staleItem
        ]))

        // 今天的笔记（含 2 个未完成 + 1 个已完成）
        now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 14, minute: 20))!
        let activeOne = DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "确认灰度回滚脚本")])
        let activeTwo = DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "通知测试团队回归")])
        let doneOne = DocumentBlock(kind: .checklist(true), runs: [DocumentRun(text: "整理压测数据")])
        let todayNoteID = notes.create(folder: "项目", title: "Q4 发版准备", document: NativeDocument(blocks: [
            activeOne, activeTwo, doneOne
        ]))

        let before = NoteChecklistScanner.scan(
            notes: notes.notes,
            folderPath: { notes.folderPath(named: $0) },
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(before.pendingCount, 3)
        XCTAssertEqual(before.staleCount, 1)
        XCTAssertEqual(before.completedCount, 1)
        XCTAssertEqual(before.filteredItems(for: .stale).first?.noteID, staleNoteID)
        XCTAssertEqual(before.filteredItems(for: .stale).first?.staleDays, 12)

        // 原地勾选其中一条，验证状态更新且原笔记其他段落无损保留
        XCTAssertTrue(notes.toggleChecklistItem(noteID: staleNoteID, blockID: staleItem.id))
        let after = NoteChecklistScanner.scan(
            notes: notes.notes,
            folderPath: { notes.folderPath(named: $0) },
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(after.pendingCount, 2)
        XCTAssertEqual(after.staleCount, 0)
        XCTAssertEqual(after.completedCount, 2)

        let savedStale = try XCTUnwrap(notes.note(staleNoteID))
        XCTAssertTrue(savedStale.document.plainText.contains("背景说明保留不变"))
        XCTAssertTrue(notes.toggleChecklistItem(noteID: todayNoteID, blockID: activeOne.id))
    }

    func testDirectoryFolderCollapseAndExpandControls() async throws {
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(directory: directory)
        let notes = environment.notesWorkspace

        let parentID = try XCTUnwrap(notes.addFolder("工作", parentID: nil))
        let childID = try XCTUnwrap(notes.addFolder("后端架构", parentID: parentID))
        let otherID = try XCTUnwrap(notes.addFolder("学习资料", parentID: nil))

        notes.expandAllFolders()
        XCTAssertTrue(notes.isFolderExpanded(parentID))
        XCTAssertTrue(notes.isFolderExpanded(childID))
        XCTAssertTrue(notes.isFolderExpanded(otherID))

        notes.collapseAllExceptFolder(named: "后端架构")
        XCTAssertTrue(notes.isFolderExpanded(parentID))
        XCTAssertTrue(notes.isFolderExpanded(childID))
        XCTAssertFalse(notes.isFolderExpanded(otherID))

        notes.collapseAllFolders()
        XCTAssertTrue(notes.expandedFolderIDs.isEmpty)
    }

    func testOpenFromHubAndReturnRestoresPreviousCanvas() async throws {
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(directory: directory)
        let notes = environment.notesWorkspace
        let noteID = notes.create(folder: "项目", title: "测试往返跳转")
        environment.navigation.destination = .notes

        notes.canvasMode = .activity
        notes.openFromHub(.activity, noteID: noteID)
        XCTAssertEqual(notes.canvasMode, .editor)
        XCTAssertEqual(notes.selectedID, noteID)
        XCTAssertEqual(notes.returnHub, .activity)
        XCTAssertTrue(notes.shouldBackCommandReturnToHub)

        environment.moveNoteVisit(by: -1)
        XCTAssertEqual(notes.canvasMode, .activity)
        XCTAssertNil(notes.returnHub)

        notes.openFromHub(.checklists, noteID: noteID)
        XCTAssertEqual(notes.returnHub, .checklists)
        notes.clearReturnHub()
        XCTAssertNil(notes.returnHub)
        XCTAssertFalse(notes.shouldBackCommandReturnToHub)
    }

    func testCaptureLightAndDarkVisualSnapshotsOfReviewHub() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 16, minute: 15))!
        var clock = calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 10, minute: 0))!
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(clock: { clock }, directory: directory)
        let notes = environment.notesWorkspace
        let parentID = try XCTUnwrap(notes.addFolder("日常工作", parentID: nil))
        _ = notes.addFolder("项目", parentID: parentID)
        _ = notes.addFolder("疑难问题", parentID: nil)
        _ = notes.addFolder("周会", parentID: nil)

        // 沉淀 12 天的笔记
        let staleID = notes.create(folder: "疑难问题", title: "订单表慢查询优化", document: NativeDocument(blocks: [
            DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "覆盖索引在高峰期仍有回表延迟")]),
            DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "验证联合索引 (tenant_id, created_at) 的执行计划")]),
            DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "评估归档 90 天前历史订单分表方案")])
        ]))
        try await environment.noteHistoryStore.record(try XCTUnwrap(notes.note(staleID)), reason: .automatic, at: clock)

        // 昨天的笔记
        clock = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 17, minute: 40))!
        let yestOld = DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "初版排期讨论记录")])
        let yestID = notes.create(folder: "周会", title: "12月第4周同步纪要", document: NativeDocument(blocks: [
            yestOld,
            DocumentBlock(kind: .bullet, runs: [DocumentRun(text: "客户端离线缓存方案进入联调阶段")]),
            DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "拉齐设计稿最终间距走查")]),
            DocumentBlock(kind: .checklist(true), runs: [DocumentRun(text: "同步本周线上故障复盘文档")])
        ]))
        try await environment.noteHistoryStore.record(try XCTUnwrap(notes.note(yestID)), reason: .automatic, at: clock)

        // 之前创建、今天新增 4 段的老笔记（展示 "+4 段" 精确 Diff 卡片）
        clock = calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 18, minute: 0))!
        let redisOld = DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "早期监控截图说明")])
        let redisID = notes.create(folder: "项目", title: "Redis 连接池与超时治理", document: NativeDocument(blocks: [redisOld]))
        try await environment.noteHistoryStore.record(try XCTUnwrap(notes.note(redisID)), reason: .automatic, at: clock)
        clock = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 11, minute: 20))!
        notes.saveTipTapNote(
            redisID,
            title: "Redis 连接池与超时治理",
            heading: DocumentBlock(kind: .heading(1), runs: [DocumentRun(text: "Redis 连接池与超时治理")]),
            document: NativeDocument(blocks: [
                redisOld,
                DocumentBlock(kind: .heading(2), runs: [DocumentRun(text: "今日压测关键结论")]),
                DocumentBlock(kind: .bullet, runs: [DocumentRun(text: "最大空闲连接收紧到 64 后，高峰期超时告警降为 0")]),
                DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "周一灰度切流 20% 并观察 2 小时指标")]),
                DocumentBlock(kind: .quote, runs: [DocumentRun(text: "优先保护核心下单链路，非核心缓存降级走本地 LRU")])
            ])
        )

        clock = now
        _ = notes.create(folder: "项目", title: "Q1 知识库回顾工作流规划", document: NativeDocument(blocks: [
            DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "保持按项目分笔记的习惯，但通过时间轴动态流和检查项聚合避免信息沉底。")]),
            DocumentBlock(kind: .checklist(false), runs: [DocumentRun(text: "补充每周自动汇总到周报的快捷模板")]),
            DocumentBlock(kind: .checklist(true), runs: [DocumentRun(text: "完成目录栏紧凑排版与两段式色板升级")])
        ]))

        environment.navigation.destination = .notes
        let outputDir = URL(fileURLWithPath: "/tmp/workfollow-note-review-hub", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        func snapshot(mode: NoteWorkspaceCanvasMode, filter: NoteDirectoryFilter, dark: Bool, filename: String) async throws {
            notes.directoryFilter = filter
            notes.canvasMode = mode
            let root = NotesWorkspaceView(notes: notes, navigation: environment.navigation)
                .environmentObject(environment)
                .environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: root)
            let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1120, height: 700)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defer {
                window.contentView = nil
                window.close()
            }
            try await _Concurrency.Task.sleep(for: .milliseconds(350))
            InspectorPanelTestSupport.settle(window, duration: 0.12)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: outputDir.appendingPathComponent(filename))
        }

        try await snapshot(mode: .activity, filter: .recent, dark: false, filename: "activity-light.png")
        try await snapshot(mode: .activity, filter: .recent, dark: true, filename: "activity-dark.png")
        try await snapshot(mode: .checklists, filter: .all, dark: false, filename: "checklists-light.png")
        try await snapshot(mode: .checklists, filter: .all, dark: true, filename: "checklists-dark.png")

        notes.openFromHub(.activity, noteID: redisID)
        try await snapshot(mode: .editor, filter: .recent, dark: false, filename: "editor-return-pill-light.png")
    }
}
