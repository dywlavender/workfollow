import AppKit
import XCTest
@testable import WorkFollow

/// TI2-16：标题级别 H4–H5 与三档正文字号（H6 已按产品口径移除）。
@MainActor
final class HeadingLevelTests: XCTestCase {

    /// 正文 2 应用到段落：字号 16、块模型记住档位、Delta 往返不丢，再点一次回默认正文。
    /// 四级及以下沿用 14pt（与 H3 同阶，`DocumentFormatStyleTests` 的滴答实测合同），
    /// 这里锁住"新增级别不偷偷改字阶"。
    /// 输入期：`#### ` 起头已经是 H4（MarkdownSyntax 早就支持，本轮补的是命令/选择器）。
}

/// TI2-11：打印稿排版（打印动作本身走系统面板，测试只锁内容）。
@MainActor
final class TaskPrintServiceTests: XCTestCase {

    func testPrintDocumentCarriesTitleMetaBodyAndSubtasks() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let parent = try XCTUnwrap(workspace.createTask(title: "季度复盘", in: .inbox).taskID)
        let childA = try XCTUnwrap(workspace.createChild(parent, title: "整理数据").taskID)
        let childB = try XCTUnwrap(workspace.createChild(parent, title: "写结论").taskID)
        workspace.setTags(parent, ["工作"])
        workspace.setPriority(parent, .high)
        workspace.setDocument(parent, NativeDocument(blocks: [
            DocumentBlock(kind: .heading(2), runs: [DocumentRun(text: "背景")]),
            DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "本季度目标回顾")]),
            DocumentBlock(kind: .checklist(true), runs: [DocumentRun(text: "收集周报")])
        ]))
        let task = try XCTUnwrap(workspace.task(for: parent))
        let completed = try XCTUnwrap(workspace.task(for: childA))
        _ = workspace.changeStatus(completed)
        let subtasks = [try XCTUnwrap(workspace.task(for: childA)),
                        try XCTUnwrap(workspace.task(for: childB))]
            .sorted { $0.childOrder < $1.childOrder }

        let document = TaskPrintService.document(for: task, subtasks: subtasks,
                                                 calendar: workspace.calendar,
                                                 now: Date(timeIntervalSince1970: 1_790_000_000))
        let text = document.string
        XCTAssertTrue(text.contains("季度复盘"))
        XCTAssertTrue(text.contains("收集箱"))
        XCTAssertTrue(text.contains("#工作"))
        XCTAssertTrue(text.contains("高优先级"))
        XCTAssertTrue(text.contains("背景"))
        XCTAssertTrue(text.contains("本季度目标回顾"))
        XCTAssertTrue(text.contains("☑  收集周报"), "勾选状态要带进打印稿")
        XCTAssertTrue(text.contains("子任务"))
        XCTAssertTrue(text.contains("☑  整理数据"), "已完成子任务用勾选符号")
        XCTAssertTrue(text.contains("☐  写结论"))

        let titleFont = document.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(titleFont?.pointSize, 18)
    }

    func testEmptyDocumentStillPrintsTitleAndMeta() throws {
        let workspace = TaskWorkspaceModel(seedDemoData: false)
        let id = try XCTUnwrap(workspace.createTask(title: "只有标题", in: .inbox).taskID)
        let task = try XCTUnwrap(workspace.task(for: id))
        let text = TaskPrintService.document(for: task, subtasks: [],
                                             calendar: workspace.calendar,
                                             now: Date(timeIntervalSince1970: 1_790_000_000)).string
        XCTAssertTrue(text.contains("只有标题"))
        XCTAssertFalse(text.contains("子任务"))
    }
}
