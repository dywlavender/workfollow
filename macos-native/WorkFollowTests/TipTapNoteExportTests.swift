import AppKit
import PDFKit
import SwiftUI
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
final class TipTapNoteExportTests: XCTestCase {
    private func workspace() throws -> (AppEnvironment, UUID, NSWindow, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkFollow-NoteExport-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(directory: directory)
        environment.navigation.destination = .notes
        let noteID = environment.notesWorkspace.create()
        let window = InspectorPanelTestSupport.ownerWindow(for: NSHostingView(rootView:
            NotesWorkspaceView(notes: environment.notesWorkspace, navigation: environment.navigation)
                .environmentObject(environment)), width: 1180, height: 760)
        return (environment, noteID, window, directory)
    }

    private func paste(_ markdown: String, into id: UUID, in editor: TipTapNoteWebView) async throws {
        _ = try await editor.prepareExport(for: id)
        _ = try await editor.callAsyncJavaScript("""
            const body = document.querySelector('.note-body');
            body.focus();
            const transfer = new DataTransfer();
            transfer.setData('text/plain', markdown);
            body.dispatchEvent(new ClipboardEvent('paste', { bubbles: true, cancelable: true, clipboardData: transfer }));
            """, arguments: ["markdown": markdown], in: nil, contentWorld: .page)
    }

    func testStandaloneHTMLIncludesRichBlocksAndLocalAssets() async throws {
        let (environment, id, window, directory) = try workspace()
        defer { window.close() }
        let attachments = directory.appendingPathComponent("Attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
        let png = "iVBORw0KGgoAAAANSUhEUgAAABoAAAAOCAIAAAC+b5sUAAAAJ0lEQVR4nGN0yrrCQD3AREWzGEaNowQwUaQbA4waRz5gokDvkDMOALiWAZxPCgA6AAAAAElFTkSuQmCC"
        let image = try XCTUnwrap(Data(base64Encoded: png))
        try image.write(to: attachments.appendingPathComponent("sample.png"))
        try image.write(to: attachments.appendingPathComponent("inline.png"))
        let attachment = Data("Attached text".utf8)
        try attachment.write(to: attachments.appendingPathComponent("sample.txt"))
        let markdown = #"""
            # 导出 & 验收

            > [!TIP]
            > 有 **语义** 的卡片

            $E=mc^2$

            ~~~swift
            let value = 42
            ~~~

            ~~~mermaid
            flowchart LR
                A[准备] --> B[完成]
            ~~~

            ~~~carousel
            FirstSlide
            <!-- slide -->
            SecondSlide
            ~~~

            ![样例](<workfollow-note-asset://file/sample.png>)

            行内样例 ![样例](<workfollow-note-asset://file/inline.png>)

            <a data-note-file="true" data-stored-name="sample.txt" href="workfollow-note-asset://file/sample.txt">测试附件.txt</a>

            <a data-note-file="true" data-stored-name="sample.png" href="workfollow-note-asset://file/sample.png">截图附件.png</a>
            """#
        let editor = environment.tipTapNoteEditor
        try await paste(markdown, into: id, in: editor)
        let token = try XCTUnwrap(editor.activeToken)
        let imageNames = try await editor.call("imageAssets", ["token": token]) as? [String]
        XCTAssertEqual(Set(try XCTUnwrap(imageNames)), ["sample.png", "inline.png"])
        let htmlNames = try await editor.call("imageAssets", ["token": token, "includeFiles": true]) as? [String]
        XCTAssertEqual(Set(try XCTUnwrap(htmlNames)), ["sample.png", "inline.png", "sample.txt"])

        let attachmentURL = "data:text/plain;base64," + attachment.base64EncodedString()
        let imageURL = "data:image/png;base64," + png
        let markdownText = try await editor.markdown(for: id)
        XCTAssertTrue(markdownText.contains(imageURL))
        XCTAssertTrue(markdownText.contains("测试附件.txt"))
        XCTAssertFalse(markdownText.contains(attachmentURL))

        let printSnapshot = try await TipTapNoteExport.snapshot(of: id, from: editor, as: .pdf)
        guard case .richFragment(let printHTML) = printSnapshot else { return XCTFail("PDF 缺少富文本正文") }
        XCTAssertTrue(printHTML.contains(imageURL))
        XCTAssertTrue(printHTML.contains("测试附件.txt"))
        XCTAssertFalse(printHTML.contains(attachmentURL))
        XCTAssertFalse(printHTML.contains("download="))

        let snapshot = try await TipTapNoteExport.snapshot(of: id, from: editor, as: .html)
        let data = try await snapshot.data(title: "导出 & 验收", as: .html)
        let html = try XCTUnwrap(String(data: data, encoding: .utf8))
        for marker in ["<title>导出 &amp; 验收</title>", "export-callout-title", "<span class=\"katex\">",
                       "class=\"shiki ", "data:image/svg+xml", "FirstSlide", "SecondSlide",
                       imageURL, "data:font/woff2;base64,", attachmentURL, "download=\"测试附件.txt\"", "download=\"截图附件.png\""] {
            XCTAssertTrue(html.contains(marker), "独立 HTML 缺少 \(marker)")
        }
        XCTAssertFalse(html.contains("<script"))
        XCTAssertFalse(html.contains("workfollow-note-asset://file/"))
        XCTAssertEqual(editor.presentedNoteID, id)
    }

    func testCalloutStripesKeepTheirSemanticColorsInHTMLAndPDF() async throws {
        let (environment, id, window, _) = try workspace()
        defer { window.close() }
        let colors = [
            "note": [23, 85, 166], "tip": [23, 112, 68], "important": [104, 67, 165],
            "warning": [128, 87, 0], "caution": [172, 37, 49],
        ]
        let markdown = ["note", "tip", "important", "warning", "caution"].map {
            "> [!\($0.uppercased())]\n> Callout example"
        }.joined(separator: "\n\n")
        let editor = environment.tipTapNoteEditor
        try await paste(markdown, into: id, in: editor)

        let htmlSnapshot = try await TipTapNoteExport.snapshot(of: id, from: editor, as: .html)
        let htmlData = try await htmlSnapshot.data(title: "Callouts", as: .html)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let preview = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        preview.loadHTMLString(String(decoding: htmlData, as: UTF8.self), baseURL: nil)
        var accents: [String: String] = [:]
        for _ in 0..<80 {
            if let rendered = try? await preview.evaluateJavaScript("""
                Object.fromEntries(Array.from(document.querySelectorAll('.note-export blockquote[data-callout]'), block => {
                  const stripe = getComputedStyle(block, '::before');
                  return [block.dataset.callout, parseFloat(stripe.width) > 0 && stripe.content !== 'none' ? stripe.backgroundColor : ''];
                }))
                """) as? [String: String], rendered.count == colors.count {
                accents = rendered
                break
            }
            try await _Concurrency.Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(accents, colors.mapValues { "rgb(\($0[0]), \($0[1]), \($0[2]))" })

        let pdfSnapshot = try await TipTapNoteExport.snapshot(of: id, from: editor, as: .pdf)
        let pdfData = try await pdfSnapshot.data(title: "Callouts", as: .pdf)
        let pdf = try XCTUnwrap(PDFDocument(data: pdfData))
        let page = try XCTUnwrap(pdf.page(at: 0)?.pageRef)
        let bounds = page.getBoxRect(.mediaBox)
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(ceil(bounds.width)), height: Int(ceil(bounds.height)),
            bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.white.cgColor)
        context.fill(bounds)
        context.drawPDFPage(page)
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        for (kind, rgb) in colors {
            // Sample the page's left content edge, away from the card title and icon.
            let hasStripe = (40...46).contains { x in
                var pixel = [Int](repeating: 0, count: bitmap.samplesPerPixel)
                return (0..<bitmap.pixelsHigh).lazy.filter { y in
                    bitmap.getPixel(&pixel, atX: x, y: y)
                    return zip(pixel, rgb).allSatisfy { abs($0 - $1) < 4 }
                }.prefix(21).count == 21
            }
            XCTAssertTrue(hasStripe, "PDF 缺少 \(kind) 提示卡片的语义色条")
        }
    }

    func testPDFPaginatesAndIncludesCollapsedNoteContent() async throws {
        let (environment, id, window, _) = try workspace()
        defer { window.close() }
        let body = (1...105).map { "Printable paragraph \($0)" }.joined(separator: "\n\n")
        let markdown = """
            # Print notes

            <details><summary>More details</summary>
            <div data-toggle-body="true">

            ExpandThisText

            </div>
            </details>

            \(body)
            """
        let editor = environment.tipTapNoteEditor
        try await paste(markdown, into: id, in: editor)
        let snapshot = try await TipTapNoteExport.snapshot(of: id, from: editor, as: .pdf)
        let data = try await snapshot.data(title: "Print notes", as: .pdf)
        let document = try XCTUnwrap(PDFDocument(data: data))
        let firstPage = try XCTUnwrap(document.page(at: 0))
        XCTAssertGreaterThan(document.pageCount, 1)
        XCTAssertEqual(firstPage.bounds(for: .mediaBox).height, 841.89, accuracy: 2)
        XCTAssertTrue(document.string?.contains("ExpandThisText") == true)
        XCTAssertTrue(document.string?.contains("Printable paragraph 105") == true)
    }
}
