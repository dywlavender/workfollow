import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

@MainActor
final class NoteSwipeNavigationTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("workfollow-swipe-nav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testUnifiedHistoryNavigatesAcrossNotesActivityAndChecklists() throws {
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(directory: directory)
        let notes = environment.notesWorkspace
        environment.navigation.destination = .notes

        let noteA = notes.create(folder: "项目", title: "架构总览")
        let noteB = notes.create(folder: "周会", title: "周会同步", select: false)
        let blockC = UUID()
        let noteC = notes.create(folder: "疑难问题", title: "连接池排查", select: false)

        // 1. 起始页：笔记 A
        notes.visitHistory.select(noteA)
        XCTAssertEqual(notes.canvasMode, .editor)
        XCTAssertEqual(notes.selectedID, noteA)
        XCTAssertFalse(notes.canStepVisit(by: -1))

        // 2. 进入「笔记动态」
        notes.openHub(.activity)
        XCTAssertEqual(notes.canvasMode, .activity)
        XCTAssertTrue(notes.canStepVisit(by: -1))
        XCTAssertEqual(notes.visitTargetTitle(by: -1), "架构总览")

        // 3. 从笔记动态点进笔记 B
        notes.openFromHub(.activity, noteID: noteB)
        XCTAssertEqual(notes.canvasMode, .editor)
        XCTAssertEqual(notes.selectedID, noteB)
        XCTAssertEqual(notes.visitTargetTitle(by: -1), "笔记动态")

        // 4. 进入「散落检查项」
        notes.openHub(.checklists)
        XCTAssertEqual(notes.canvasMode, .checklists)
        XCTAssertEqual(notes.visitTargetTitle(by: -1), "周会同步")

        // 5. 从散落检查项点进笔记 C（带块定位）
        notes.openFromHub(.checklists, noteID: noteC, blockID: blockC)
        XCTAssertEqual(notes.canvasMode, .editor)
        XCTAssertEqual(notes.selectedID, noteC)
        XCTAssertEqual(notes.visitTargetTitle(by: -1), "散落检查项")
        XCTAssertFalse(notes.canStepVisit(by: 1))

        // 连续右滑后退：Note C -> 散落检查项 -> Note B -> 笔记动态 -> Note A
        environment.moveNoteVisit(by: -1)
        XCTAssertEqual(notes.canvasMode, .checklists)
        XCTAssertEqual(notes.visitTargetTitle(by: 1), "连接池排查")

        environment.moveNoteVisit(by: -1)
        XCTAssertEqual(notes.canvasMode, .editor)
        XCTAssertEqual(notes.selectedID, noteB)
        XCTAssertEqual(notes.visitTargetTitle(by: 1), "散落检查项")

        environment.moveNoteVisit(by: -1)
        XCTAssertEqual(notes.canvasMode, .activity)
        XCTAssertEqual(notes.visitTargetTitle(by: 1), "周会同步")

        environment.moveNoteVisit(by: -1)
        XCTAssertEqual(notes.canvasMode, .editor)
        XCTAssertEqual(notes.selectedID, noteA)
        XCTAssertFalse(notes.canStepVisit(by: -1))
        XCTAssertEqual(notes.visitTargetTitle(by: 1), "笔记动态")

        // 连续左滑前进回到 Note C，并保留块定位
        environment.moveNoteVisit(by: 1)
        XCTAssertEqual(notes.canvasMode, .activity)
        environment.moveNoteVisit(by: 1)
        XCTAssertEqual(notes.canvasMode, .editor)
        XCTAssertEqual(notes.selectedID, noteB)
        environment.moveNoteVisit(by: 1)
        XCTAssertEqual(notes.canvasMode, .checklists)
        environment.moveNoteVisit(by: 1)
        XCTAssertEqual(notes.canvasMode, .editor)
        XCTAssertEqual(notes.selectedID, noteC)
        XCTAssertEqual(notes.searchRevealRequest?.blockID, blockC)

        // 删除 Note B 后，从散落检查项后退应自动跳过已删除笔记并直达「笔记动态」
        environment.moveNoteVisit(by: -1)
        XCTAssertEqual(notes.canvasMode, .checklists)
        notes.delete(noteB)
        XCTAssertEqual(notes.visitTargetTitle(by: -1), "笔记动态")
        environment.moveNoteVisit(by: -1)
        XCTAssertEqual(notes.canvasMode, .activity)
    }

    func testSwipeGestureMachineDistinguishesAxisDirectionAndThreshold() {
        let machine = NoteSwipeGestureMachine()
        var time: TimeInterval = 10

        // 1. 垂直/斜向滚动：锁定垂直轴，不消费事件、不触发翻页
        machine.handleBegan(now: time)
        let vertical = machine.handleChanged(
            deltaX: 8, deltaY: 22, isDirectionInvertedFromDevice: true,
            canNavigate: { _ in true }, targetTitle: { _ in "笔记动态" }, now: time
        )
        XCTAssertFalse(vertical.consumeEvent)
        XCTAssertNil(vertical.visual)
        // 后续即使水平位移增大，同一手势内也不再误触发
        let afterVertical = machine.handleChanged(
            deltaX: 90, deltaY: 0, isDirectionInvertedFromDevice: true,
            canNavigate: { _ in true }, targetTitle: { _ in "笔记动态" }, now: time
        )
        XCTAssertFalse(afterVertical.consumeEvent)
        XCTAssertNil(machine.handleEnded(cancelled: false, now: time))

        // 2. 自然滚动开启（默认）：正 deltaX 为右滑返回（.back），达阈值仅触发一次触觉反馈
        time += 1
        machine.handleBegan(now: time)
        let partial = machine.handleChanged(
            deltaX: 34, deltaY: 2, isDirectionInvertedFromDevice: true,
            canNavigate: { $0 == .back }, targetTitle: { _ in "笔记动态" }, now: time
        )
        XCTAssertTrue(partial.consumeEvent)
        XCTAssertEqual(partial.visual?.direction, .back)
        XCTAssertEqual(partial.visual?.armed, false)
        XCTAssertFalse(partial.crossedArmThreshold)

        let armed = machine.handleChanged(
            deltaX: 40, deltaY: 1, isDirectionInvertedFromDevice: true,
            canNavigate: { $0 == .back }, targetTitle: { _ in "笔记动态" }, now: time
        )
        XCTAssertTrue(armed.consumeEvent)
        XCTAssertEqual(armed.visual?.armed, true)
        XCTAssertTrue(armed.crossedArmThreshold)

        let continued = machine.handleChanged(
            deltaX: 12, deltaY: 0, isDirectionInvertedFromDevice: true,
            canNavigate: { $0 == .back }, targetTitle: { _ in "笔记动态" }, now: time
        )
        XCTAssertFalse(continued.crossedArmThreshold)
        XCTAssertEqual(machine.handleEnded(cancelled: false, now: time), .back)

        // 3. 冷却期内忽略残留手势
        time += 0.1
        machine.handleBegan(now: time)
        let cooled = machine.handleChanged(
            deltaX: 80, deltaY: 0, isDirectionInvertedFromDevice: true,
            canNavigate: { _ in true }, targetTitle: { _ in "散落检查项" }, now: time
        )
        XCTAssertFalse(cooled.consumeEvent)
        XCTAssertNil(machine.handleEnded(cancelled: false, now: time))

        // 4. 关闭自然滚动（inverted == false）：正 deltaX 表示手指向左滑 -> 前进（.forward）
        time += 1
        machine.handleBegan(now: time)
        let forwardStep = machine.handleChanged(
            deltaX: 75, deltaY: 0, isDirectionInvertedFromDevice: false,
            canNavigate: { $0 == .forward }, targetTitle: { _ in "散落检查项" }, now: time
        )
        XCTAssertTrue(forwardStep.consumeEvent)
        XCTAssertEqual(forwardStep.visual?.direction, .forward)
        XCTAssertEqual(forwardStep.visual?.targetTitle, "散落检查项")
        XCTAssertEqual(machine.handleEnded(cancelled: false, now: time), .forward)

        // 5. 不可导航方向不消费事件
        time += 1
        machine.handleBegan(now: time)
        let blocked = machine.handleChanged(
            deltaX: 80, deltaY: 0, isDirectionInvertedFromDevice: true,
            canNavigate: { _ in false }, targetTitle: { _ in nil }, now: time
        )
        XCTAssertFalse(blocked.consumeEvent)
        XCTAssertNil(blocked.visual)
        XCTAssertNil(machine.handleEnded(cancelled: false, now: time))
    }

    func testCaptureSwipeEdgeIndicatorVisualSnapshots() async throws {
        let directory = try temporaryDirectory()
        let environment = AppEnvironment(directory: directory)
        let notes = environment.notesWorkspace
        let noteA = notes.create(folder: "项目", title: "Redis 连接池治理")
        notes.visitHistory.select(noteA)
        notes.openHub(.activity)

        let outputDir = URL(fileURLWithPath: "/tmp/workfollow-swipe-verify", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        func snapshot(dark: Bool, state: NoteSwipeVisualState, filename: String) async throws {
            let root = ZStack {
                NoteActivityFeedView(
                    notes: notes,
                    compact: false,
                    onBack: {},
                    onOpenNote: { _ in },
                    onRevealSnippet: { _, _, _ in }
                )
                NoteSwipeEdgeIndicator(state: state)
            }
            .workfollowPageSurface()
            .environmentObject(environment)
            .environment(\.colorScheme, dark ? .dark : .light)

            let host = NSHostingView(rootView: root)
            let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 900, height: 560)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defer {
                window.contentView = nil
                window.close()
            }
            try await _Concurrency.Task.sleep(for: .milliseconds(250))
            InspectorPanelTestSupport.settle(window, duration: 0.1)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                XCTFail("Failed to allocate bitmap for \(filename)")
                return
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else {
                XCTFail("Failed to encode PNG for \(filename)")
                return
            }
            try png.write(to: outputDir.appendingPathComponent(filename))
        }

        try await snapshot(
            dark: false,
            state: NoteSwipeVisualState(direction: .back, progress: 1.0, armed: true, targetTitle: "Redis 连接池治理"),
            filename: "swipe_back_light.png"
        )
        try await snapshot(
            dark: true,
            state: NoteSwipeVisualState(direction: .forward, progress: 1.0, armed: true, targetTitle: "散落检查项"),
            filename: "swipe_forward_dark.png"
        )
    }
}
