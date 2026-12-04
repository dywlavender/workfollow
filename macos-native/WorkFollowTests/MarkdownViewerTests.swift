import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
final class MarkdownViewerTests: XCTestCase {
    private func wait(_ reason: String, timeout: TimeInterval = 10, until condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if try await condition() { return }
            try await _Concurrency.Task.sleep(for: .milliseconds(50))
        } while Date() < deadline
        throw NSError(domain: "MarkdownViewerTests", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
    }

    func testOfflineViewerRendersFullFeatureMatrixAndBridgesInteractions() async throws {
        let viewer = MarkdownViewerWebView()
        let window = InspectorPanelTestSupport.ownerWindow(for: viewer, width: 1120, height: 760)
        defer { window.close() }

        var openedFile: (URL, Int?, Int?)?
        var lastIssue: String?
        viewer.onOpenFile = { url, start, end in
            openedFile = (url, start, end)
        }
        viewer.onIssue = { issue in
            lastIssue = issue
        }

        let sampleMarkdown = """
        # 系统架构总览

        价格是 $100 到 $200，不是公式。行内公式：$E = mc^2$。

        $$
        \\sum_{i=1}^{n} i = \\frac{n(n+1)}{2}
        $$

        > [!NOTE]
        > 这是一条说明，含 `inlineCode`。

        > [!WARNING]
        > 这是一条警告。

        ## 表格与任务

        | 能力 | 状态 |
        | --- | --- |
        | GFM | 已完成 |

        - [x] 已完成项
        - [ ] 未完成项

        ## 时序图与代码

        ```mermaid
        sequenceDiagram
          Alice->>Bob: 你好 WorkFollow
          Bob-->>Alice: 收到
        ```

        ```swift
        struct Greeting {
            let text = "Hello"
        }
        ```

        ## 轮播与文件链接

        查看 [MarkdownViewerView.swift](file:///tmp/MarkdownViewerView.swift#L12-L34)

        ````carousel
        第一页内容
        <!-- slide -->
        第二页内容
        ````

        <script>window.__xssInjected = true;</script>
        """

        viewer.display(markdown: sampleMarkdown, documentID: "doc-full", dark: false)

        try await wait("MarkdownViewer 未完成首次渲染。") {
            viewer.lastRenderedDocumentID == "doc-full" && viewer.lastRenderedRevision > 0
        }
        XCTAssertNil(lastIssue)

        let audit = try await viewer.evaluateJavaScript("""
            (() => {
              const root = document.getElementById('viewer-content');
              return {
                xssInjected: Boolean(window.__xssInjected),
                tableCount: root.querySelectorAll('.md-table-wrap table').length,
                taskCount: root.querySelectorAll('.task-list-item-checkbox').length,
                alertNote: root.querySelectorAll('.markdown-alert-note').length,
                alertWarning: root.querySelectorAll('.markdown-alert-warning').length,
                alertSvgW: Math.round(root.querySelector('.markdown-alert-title svg')?.getBoundingClientRect().width || 0),
                alertSvgH: Math.round(root.querySelector('.markdown-alert-title svg')?.getBoundingClientRect().height || 0),
                alertSvgHasPath: Boolean(root.querySelector('.markdown-alert-title svg path')),
                alertBoxH: Math.round(root.querySelector('.markdown-alert-note')?.getBoundingClientRect().height || 0),
                katexCount: root.querySelectorAll('.katex').length,
                currencyKept: root.textContent.includes('价格是 $100 到 $200'),
                shikiBlocks: root.querySelectorAll('.md-code-card pre.shiki').length,
                mermaidSvgs: root.querySelectorAll('.md-mermaid-stage svg').length,
                mermaidHasDefaultPurple: (root.querySelector('.md-mermaid-stage svg')?.outerHTML || '').toUpperCase().includes('#ECECFF'),
                carouselTotal: Number(root.querySelector('.md-carousel')?.dataset.carouselTotal || 0),
                tocItems: document.querySelectorAll('#viewer-toc-list .viewer-toc-item').length,
                fileLinks: root.querySelectorAll('a.md-file-link').length,
                theme: document.documentElement.dataset.theme
              };
            })()
            """) as? [String: Any]

        let report = try XCTUnwrap(audit)
        XCTAssertEqual(report["xssInjected"] as? Bool, false)
        XCTAssertEqual(report["tableCount"] as? Int, 1)
        XCTAssertEqual(report["taskCount"] as? Int, 2)
        XCTAssertEqual(report["alertNote"] as? Int, 1)
        XCTAssertEqual(report["alertWarning"] as? Int, 1)
        XCTAssertEqual(report["alertSvgW"] as? Int, 16)
        XCTAssertEqual(report["alertSvgH"] as? Int, 16)
        XCTAssertEqual(report["alertSvgHasPath"] as? Bool, true)
        XCTAssertLessThan(report["alertBoxH"] as? Int ?? 999, 110)
        XCTAssertGreaterThanOrEqual(report["katexCount"] as? Int ?? 0, 2)
        XCTAssertEqual(report["currencyKept"] as? Bool, true)
        XCTAssertEqual(report["shikiBlocks"] as? Int, 1)
        XCTAssertEqual(report["mermaidSvgs"] as? Int, 1)
        XCTAssertEqual(report["mermaidHasDefaultPurple"] as? Bool, false)
        XCTAssertEqual(report["carouselTotal"] as? Int, 2)
        XCTAssertGreaterThanOrEqual(report["tocItems"] as? Int ?? 0, 4)
        XCTAssertEqual(report["fileLinks"] as? Int, 1)
        XCTAssertEqual(report["theme"] as? String, "light")

        // Verify carousel slide switching
        let carouselCounterAfterNext = try await viewer.evaluateJavaScript("""
            (() => {
              document.querySelector('.md-carousel [data-carousel-action="next"]')?.click();
              return document.querySelector('.md-carousel .md-carousel-counter')?.textContent?.trim();
            })()
            """) as? String
        XCTAssertEqual(carouselCounterAfterNext, "2 / 2")

        // Verify Mermaid lightbox open & close
        let lightboxOpened = try await viewer.evaluateJavaScript("""
            (() => {
              document.querySelector('[data-action="zoom-mermaid"]')?.click();
              const lb = document.getElementById('viewer-lightbox');
              const isOpen = !lb.hidden && Boolean(lb.querySelector('svg'));
              document.getElementById('lightbox-close')?.click();
              return isOpen && lb.hidden;
            })()
            """) as? Bool
        XCTAssertEqual(lightboxOpened, true)

        // Verify file:// link bridges path and line range back to Swift
        _ = try await viewer.evaluateJavaScript("document.querySelector('a.md-file-link')?.click();")
        try await wait("点击 file:// 链接后未收到 Swift 回调。") { openedFile != nil }
        XCTAssertEqual(openedFile?.0.path, "/tmp/MarkdownViewerView.swift")
        XCTAssertEqual(openedFile?.1, 12)
        XCTAssertEqual(openedFile?.2, 34)

        // Verify dark theme switches cleanly and re-renders Mermaid SVG
        viewer.display(markdown: sampleMarkdown, documentID: "doc-full", dark: true)
        try await wait("切换深色模式未生效。") {
            let theme = try? await viewer.evaluateJavaScript("document.documentElement.dataset.theme") as? String
            return theme == "dark"
        }
        let darkMermaidCount = try await viewer.evaluateJavaScript("document.querySelectorAll('.md-mermaid-stage svg').length") as? Int
        XCTAssertEqual(darkMermaidCount, 1)
    }

}
