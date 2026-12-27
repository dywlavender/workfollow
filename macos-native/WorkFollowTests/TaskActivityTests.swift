import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class TaskActivityTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("workfollow-task-activity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testTodayCreatedFutureTasksAndSameDayCompletedAppearAccurately() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let yesterday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 15, minute: 0))!
        let todayMorning = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 10, minute: 0))!
        let todayNoon = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 13, minute: 30))!
        let todayAfternoon = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 16, minute: 40))!
        let nextWeek = calendar.date(from: DateComponents(year: 2027, month: 1, day: 5, hour: 0, minute: 0))!

        // 1. 今天新建、排期在未来的任务
        let futureTask = Task(
            id: UUID(), title: "准备 Q1 技术评审材料",
            document: NativeDocument(plainText: "提前收集各模块 SLA 指标"),
            list: TaskList(name: "工作"), priority: .high,
            schedule: TaskSchedule(dueAt: nextWeek),
            parentID: nil, childOrder: 0,
            createdAt: todayAfternoon, updatedAt: todayAfternoon
        )

        // 2. 今天新建、无排期任务
        let unscheduledTask = Task(
            id: UUID(), title: "调研新版本缓存压缩参数",
            list: TaskList(name: "收集箱"), priority: .none,
            schedule: TaskSchedule(),
            parentID: nil, childOrder: 1,
            createdAt: todayNoon, updatedAt: todayNoon
        )

        // 3. 今天新建且今天完成的任务
        let sameDayDone = Task(
            id: UUID(), title: "修复笔记动态滚动卡顿",
            list: TaskList(name: "工作"), priority: .medium,
            schedule: TaskSchedule(dueAt: todayMorning),
            status: .completed, parentID: nil, childOrder: 2,
            createdAt: todayMorning, updatedAt: todayNoon, completedAt: todayNoon
        )

        // 4. 昨天新建、今天完成的任务
        let carriedDone = Task(
            id: UUID(), title: "核对周会发布清单",
            list: TaskList(name: "工作"), priority: .low,
            schedule: TaskSchedule(dueAt: yesterday),
            status: .completed, parentID: nil, childOrder: 3,
            createdAt: yesterday, updatedAt: todayAfternoon, completedAt: todayAfternoon
        )

        // 5. 昨天新建、今天推进更新的长任务
        let updatedLong = Task(
            id: UUID(), title: "订单表慢查询治理",
            document: NativeDocument(plainText: "已完成联合索引压测，P99 降至 12ms"),
            list: TaskList(name: "项目"), priority: .high,
            schedule: TaskSchedule(dueAt: nextWeek),
            status: .active, parentID: nil, childOrder: 4,
            createdAt: yesterday, updatedAt: todayNoon
        )

        let tasks = [futureTask, unscheduledTask, sameDayDone, carriedDone, updatedLong]

        // 检验「今天 + 全部」
        let todayAll = TaskActivityBuilder.build(
            tasks: tasks, range: .today, filter: .all, now: todayAfternoon, calendar: calendar
        )
        XCTAssertEqual(todayAll.groups.count, 1)
        XCTAssertEqual(todayAll.groups[0].title, "今天")
        XCTAssertEqual(todayAll.totalCreated, 3)
        XCTAssertEqual(todayAll.totalCompleted, 2)
        XCTAssertEqual(todayAll.totalUpdated, 1)
        XCTAssertEqual(todayAll.groups[0].createdCount, 3)
        XCTAssertEqual(todayAll.groups[0].completedCount, 2)
        // sameDayDone 在「全部」下只出现 1 次（不重复）
        XCTAssertEqual(todayAll.groups[0].events.filter { $0.taskID == sameDayDone.id }.count, 1)
        XCTAssertTrue(todayAll.groups[0].events.first { $0.taskID == sameDayDone.id }?.createdAndCompletedSameDay == true)

        // 检验未来排期标签与未排期标签
        let futureEvent = try XCTUnwrap(todayAll.groups[0].events.first { $0.taskID == futureTask.id })
        XCTAssertEqual(futureEvent.kind, .created)
        XCTAssertTrue(futureEvent.scheduleIsFuture)
        XCTAssertNotNil(futureEvent.scheduleLabel)
        let unscheduledEvent = try XCTUnwrap(todayAll.groups[0].events.first { $0.taskID == unscheduledTask.id })
        XCTAssertEqual(unscheduledEvent.scheduleLabel, "未排期")

        // 检验「今天 + 新建」筛选：包含 3 条今天新建（含当天完成那条）
        let todayCreated = TaskActivityBuilder.build(
            tasks: tasks, range: .today, filter: .created, now: todayAfternoon, calendar: calendar
        )
        XCTAssertEqual(Set(todayCreated.groups[0].events.map(\.taskID)), Set([futureTask.id, unscheduledTask.id, sameDayDone.id]))

        // 检验「近 7 天 + 全部」：分为今天与昨天两天，carriedDone 昨天新建、今天完成
        let weekAll = TaskActivityBuilder.build(
            tasks: tasks, range: .lastSevenDays, filter: .all, now: todayAfternoon, calendar: calendar
        )
        XCTAssertEqual(weekAll.groups.map(\.title), ["今天", "昨天"])
        XCTAssertTrue(weekAll.groups[1].events.contains { $0.taskID == carriedDone.id && $0.kind == .created })
        XCTAssertTrue(weekAll.groups[0].events.contains { $0.taskID == carriedDone.id && $0.kind == .completed })

        let markdown = TaskActivityBuilder.markdownExport(snapshot: todayAll, range: .today)
        XCTAssertTrue(markdown.contains("准备 Q1 技术评审材料"))
        XCTAssertTrue(markdown.contains("新建并完成"))
    }

    func testCaptureLightAndDarkVisualSnapshotsOfTaskActivity() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 19, minute: 30))!
        let yesterday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 15, minute: 20))!
        let nextWeek = calendar.date(from: DateComponents(year: 2027, month: 1, day: 5, hour: 0, minute: 0))!
        let tomorrow = calendar.date(from: DateComponents(year: 2026, month: 12, day: 27, hour: 0, minute: 0))!

        let directory = try temporaryDirectory()
        var clock = yesterday
        let environment = AppEnvironment(clock: { clock }, directory: directory)
        let workspace = environment.taskWorkspace
        _ = workspace.createTask(title: "复核本周线上故障复盘文档", in: .today)
        if let firstID = workspace.allTasks.first?.id {
            _ = workspace.setDocument(firstID, NativeDocument(plainText: "已同步给研发与测试团队确认"))
            clock = now.addingTimeInterval(-5600)
            _ = workspace.complete(firstID)
        }
        clock = now.addingTimeInterval(-11000)
        _ = workspace.createTask(title: "调研跨端数据增量同步方案", in: .inbox)
        clock = now.addingTimeInterval(-9000)
        if let doneID = workspace.createTask(title: "整理待办动态与笔记动态交互细节", in: .today).taskID {
            clock = now.addingTimeInterval(-2400)
            _ = workspace.complete(doneID)
        }
        clock = now.addingTimeInterval(-4200)
        _ = workspace.createTask(title: "跟进灰度发版告警监控阈值", in: .tomorrow)
        clock = now.addingTimeInterval(-1800)
        if let futureID = workspace.createTask(title: "准备 Q1 架构评审汇报 PPT", in: .inbox).taskID {
            _ = workspace.setSchedule(futureID, TaskSchedule(dueAt: nextWeek))
            _ = workspace.setPriority(futureID, .high)
            _ = workspace.setDocument(futureID, NativeDocument(plainText: "补充 Redis 连接池与慢查询优化收益数据"))
        }
        clock = now
        environment.navigation.destination = .taskActivity

        let outputDir = URL(fileURLWithPath: "/tmp/workfollow-task-activity", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        func snapshot(dark: Bool, filename: String) async throws {
            let root = RootShellView(workspace: workspace, navigation: environment.navigation)
                .environmentObject(environment)
                .environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: root)
            let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 1180, height: 700)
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

        try await snapshot(dark: false, filename: "task-activity-light.png")
        try await snapshot(dark: true, filename: "task-activity-dark.png")
    }
}
