import AppKit
import SwiftUI
import XCTest
@testable import WorkFollow

/// 语雀式笔记大纲：标题几何由编辑器 webview 上报，阅读位置由原生滚动视口
/// 推算，跳转滚原生 NSScrollView。真机链路（webview + 桥接 + 滚动）用与
/// 笔记编辑栏同构的宿主验证；位置推算的纯函数单测边界。
@MainActor
final class MilkdownOutlineTests: XCTestCase {
    private func wait(_ message: String, _ condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await _Concurrency.Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "MilkdownOutlineTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    @MainActor final class ScrollModel: ObservableObject {
        @Published var id = UUID()
        @Published var document = NativeDocument.empty
        let handle = DocumentEditorHandle()
    }

    /// 与笔记编辑栏同构：contentSized 编辑器放在原生 ScrollView 里，
    /// 滚动发生在 NSScrollView 而不是 webview 内部。
    struct ScrollHost: View {
        @ObservedObject var model: ScrollModel
        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("占位标题区").frame(height: 40)
                    DocumentEditor(documentID: model.id, document: model.document,
                        onDocumentChange: { model.document = $0 }, onEscape: { .keepInspector },
                        onEditingChanged: { _ in }, profile: DocumentProfile(), contentSized: true,
                        handle: model.handle)
                        .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 20)
            }
            .frame(width: 760, height: 420)
        }
    }

    private func heading(_ level: Int, _ text: String) -> DocumentBlock {
        .init(kind: .heading(level), runs: [.init(text: text)])
    }

    private func paragraph(_ text: String) -> DocumentBlock {
        .init(kind: .paragraph, runs: [.init(text: text)])
    }

    private func scrollFixture(document: NativeDocument) async throws -> (ScrollModel, MilkdownWebView, NSWindow) {
        let model = ScrollModel()
        model.document = document
        let host = NSHostingView(rootView: ScrollHost(model: model))
        let window = InspectorPanelTestSupport.ownerWindow(for: host, width: 780, height: 440)
        addTeardownBlock { @MainActor in window.contentView = nil; window.close() }
        try await wait("编辑器未加载：\(model.handle.webView?.loadError ?? "等待 WebKit")") {
            model.handle.webView?.isDocumentReady == true
        }
        try await wait("大纲未上报") { !model.handle.outline.isEmpty }
        return (model, try XCTUnwrap(model.handle.webView), window)
    }

    /// 阅读位置：最后一个「块顶已越过视口顶线 + 引导区」的标题；都未越过
    /// 时认为正在读第一节。越线判定与跳转后的高亮、滚动跟随共用这一条口径。
    func testActiveOutlineIndexMath() {
        XCTAssertEqual(MilkdownWebView.activeOutlineIndex(tops: [], viewportTop: 0), 0)
        XCTAssertEqual(MilkdownWebView.activeOutlineIndex(tops: [100, 600], viewportTop: 0), 0,
                       "一个都没越过引导区时停在第一节")
        XCTAssertEqual(MilkdownWebView.activeOutlineIndex(tops: [100, 600], viewportTop: 120), 0,
                       "只有第一节越线，仍读第一节")
        XCTAssertEqual(MilkdownWebView.activeOutlineIndex(tops: [100, 600], viewportTop: 600), 1,
                       "第二节标题进入视口顶线附近后切换")
        XCTAssertEqual(MilkdownWebView.activeOutlineIndex(tops: [50], viewportTop: 0), 0)
        // 越线计数没有上限约束：滚过最后一节后仍停在最后一节。
        XCTAssertEqual(MilkdownWebView.activeOutlineIndex(tops: [100, 600, 900], viewportTop: 1200), 2)
    }

    /// 标题列表按文档顺序上报，携带真实层级、文本与递增的内容坐标。
    func testOutlineEntriesReportHeadingsInDocumentOrder() async throws {
        let document = NativeDocument(blocks: [
            paragraph("开篇正文"),
            heading(1, "第一章 计划"),
            paragraph("第一章内容"),
            heading(2, "1.1 细则"),
            paragraph("细则内容"),
            heading(2, "1.2 复盘"),
        ])
        let (model, _, _) = try await scrollFixture(document: document)
        XCTAssertEqual(model.handle.outline.map(\.text), ["第一章 计划", "1.1 细则", "1.2 复盘"])
        XCTAssertEqual(model.handle.outline.map(\.level), [1, 2, 2])
        XCTAssertEqual(model.handle.outline.map(\.top), model.handle.outline.map(\.top).sorted(),
                       "标题 top 应自上而下递增，阅读位置与跳转都依赖这个有序性")
        XCTAssertTrue(model.handle.outline.allSatisfy { $0.id.count == 36 }, "条目 id 应是块 UUID 字符串")
    }

    /// 换到没有标题的文档：大纲清空，不能残留上一篇的条目。
    func testOutlineResetsOnDocumentChange() async throws {
        let document = NativeDocument(blocks: [heading(2, "有标题"), paragraph("正文")])
        let (model, _, _) = try await scrollFixture(document: document)
        XCTAssertFalse(model.handle.outline.isEmpty)
        model.id = UUID()
        model.document = NativeDocument(plainText: "只有一段正文")
        try await wait("换文档后大纲未清空") { model.handle.outline.isEmpty }
    }

    /// 点击大纲跳转：原生滚动 NSScrollView，目标条目立即点亮（跳到文档
    /// 尾部被滚动范围钳制时也以用户点击为准）——「上报 → 推算 → 跳转」链路闭环。
    func testJumpScrollsViewportAndActivatesTargetHeading() async throws {
        let document = NativeDocument(blocks: [
            heading(1, "第一节"),
            paragraph(String(repeating: "这一段把内容撑高。", count: 24)),
            paragraph(String(repeating: "第二段继续撑高。", count: 24)),
            paragraph(String(repeating: "第三段继续撑高。", count: 24)),
            paragraph(String(repeating: "第四段继续撑高。", count: 24)),
            heading(1, "第二节"),
            paragraph("第二节内容"),
        ])
        let (model, view, _) = try await scrollFixture(document: document)
        let entries = model.handle.outline
        XCTAssertEqual(entries.count, 2)
        // 初始视口在文档顶部：活动位置停在第一节。
        XCTAssertEqual(model.handle.outlineActiveIndex, 0)
        let clipBefore = view.enclosingScrollView?.contentView.bounds.origin.y ?? 0
        view.scrollToOutlineTop(entries[1].top, index: 1)
        try await wait("跳转后阅读位置没有落到第二节") { model.handle.outlineActiveIndex == 1 }
        // 目标标题在视口里但够不到顶线的钳制情形下，滚动也应该真的发生。
        let clipAfter = view.enclosingScrollView?.contentView.bounds.origin.y ?? 0
        XCTAssertGreaterThan(clipAfter, clipBefore + 30, "跳转应真的滚动了编辑器视口")
    }

    /// 选区驱动的大纲高亮（语雀口径）：鼠标选中视口中部的标题时，焦点线
    /// 没有越过它、几何口径答不出来，选区必须立即点亮所属节——用户反馈的
    /// 「选中标题栏没有立即点亮」回归。
    func testSelectionInHeadingActivatesOutlineImmediately() async throws {
        let filler = String(repeating: "这一段把内容撑高。", count: 24)
        let document = NativeDocument(blocks: [
            heading(1, "第一节"),
            paragraph(filler),
            paragraph(filler),
            heading(1, "第二节"),
            paragraph("第二节内容"),
        ])
        let (model, view, _) = try await scrollFixture(document: document)
        XCTAssertEqual(model.handle.outlineActiveIndex, 0)
        // plainText 以 \n 连接：第二节标题的纯文本区段。
        let secondHeadingLocation = 3 + 1 + filler.count + 1 + filler.count + 1
        try MilkdownTestSupport.select(view, NSRange(location: secondHeadingLocation, length: 3))
        try await wait("选中第二节标题后大纲未点亮") { model.handle.outlineActiveIndex == 1 }
        // 光标落到第二节正文（非标题块）：应停留在所属节的标题上。
        try MilkdownTestSupport.select(view, NSRange(location: secondHeadingLocation + 4, length: 1))
        try await wait("正文选区未落在所属节") { model.handle.outlineActiveIndex == 1 }
        // 回到第一节正文：大纲回落到第一节。
        try MilkdownTestSupport.select(view, NSRange(location: 4, length: 1))
        try await wait("正文选区未落回第一节") { model.handle.outlineActiveIndex == 0 }
    }

    /// 选区点亮后，无滚动的重排不得把高亮打回几何口径——真实应用里选区
    /// 发布会触发 SwiftUI 重渲染 → 编辑器 layout() → updateViewport()，
    /// 视口没动却重算几何，点选视口中部标题的高亮被打回上一节（用户反馈
    /// 「还是不准」的根因）。滚动真的发生时才交回几何口径。
    func testSelectionHighlightSurvivesRelayoutWithoutScroll() async throws {
        let filler = String(repeating: "这一段把内容撑高。", count: 60)
        let document = NativeDocument(blocks: [
            heading(1, "第一节"),
            paragraph(filler),
            paragraph(filler),
            heading(1, "第二节"),
            paragraph("第二节内容"),
        ])
        let (model, view, _) = try await scrollFixture(document: document)
        let tops = model.handle.outline.map(\.top)
        let secondHeadingLocation = 3 + 1 + filler.count + 1 + filler.count + 1
        try MilkdownTestSupport.select(view, NSRange(location: secondHeadingLocation, length: 3))
        try await wait("选中第二节标题后大纲未点亮") { model.handle.outlineActiveIndex == 1 }

        // 无滚动重排：视口没动，几何口径没有新信息。
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        for _ in 0..<10 {
            try await _Concurrency.Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(model.handle.outlineActiveIndex, 1, "无滚动重排不得覆盖选区高亮")
        }

        // 滚动真的发生：交回几何口径，活动位置与同一输入下的推算一致。
        let scroll = try XCTUnwrap(view.enclosingScrollView)
        let maxY = max(0, (scroll.documentView?.frame.size.height ?? 0) - scroll.contentSize.height)
        scroll.contentView.setBoundsOrigin(CGPoint(x: 0, y: maxY))
        let viewportTop = max(0, maxY - 54)
        try await wait("滚动后未交回几何口径") {
            model.handle.outlineActiveIndex == MilkdownWebView.activeOutlineIndex(tops: tops, viewportTop: viewportTop)
        }
    }
}
