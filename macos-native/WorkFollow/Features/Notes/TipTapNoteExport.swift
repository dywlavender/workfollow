import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

enum TipTapNoteExportFormat: String, CaseIterable {
    case markdown, pdf, html

    var contentType: UTType {
        switch self {
        case .markdown: NoteExportFormat.markdown.contentType
        case .pdf: .pdf
        case .html: .html
        }
    }

    var menuTitle: String {
        switch self {
        case .markdown: NoteExportFormat.markdown.menuTitle
        case .pdf: NoteExportFormat.pdf.menuTitle
        case .html: "独立 HTML (.html)"
        }
    }

    func filename(title: String) -> String {
        switch self {
        case .markdown: NoteExportService.suggestedFileName(for: title, format: .markdown)
        case .pdf: NoteExportService.suggestedFileName(for: title, format: .pdf)
        case .html:
            NoteExportService.suggestedFileName(for: title, format: .markdown).dropLast(3) + ".html"
        }
    }
}

@MainActor
struct TipTapNoteExportMenu: View {
    @EnvironmentObject private var environment: AppEnvironment
    let note: Note
    let editor: TipTapNoteWebView

    var body: some View {
        Menu {
            ForEach(TipTapNoteExportFormat.allCases, id: \.self) { format in
                Button(format.menuTitle) { environment.exportTipTapNote(note, as: format, from: editor) }
            }
        } label: {
            Image(systemName: "square.and.arrow.up").foregroundStyle(WFColors.secondaryText)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .hoverTip("导出笔记")
        .accessibilityLabel("导出笔记")
        .accessibilityIdentifier("note.export")
    }
}

@MainActor
enum TipTapNoteExport {
    case markdown(String)
    case richFragment(String)

    static func snapshot(of noteID: UUID, from editor: TipTapNoteWebView, as format: TipTapNoteExportFormat,
                         includeCover: Bool = true) async throws -> Self {
        if format == .markdown { return .markdown(try await editor.markdown(for: noteID)) }
        let token = try await editor.prepareExport(for: noteID)
        let includeFiles = format == .html
        var payload: [String: Any] = ["token": token, "includeFiles": includeFiles, "includeCover": includeCover]
        let names = try await editor.call("imageAssets", payload) as? [String] ?? []
        payload["assets"] = editor.exportAssetURLs(for: names, includeFiles: includeFiles)
        guard let fragment = try await editor.call("exportHTML", payload) as? String else {
            throw TipTapNoteWebView.Failure.notOpen
        }
        return .richFragment(fragment)
    }

    static func styledHTML(of noteID: UUID, title: String, from editor: TipTapNoteWebView) async throws -> String {
        guard case .richFragment(let fragment) = try await snapshot(of: noteID, from: editor, as: .html, includeCover: false) else {
            throw TipTapNoteWebView.Failure.notOpen
        }
        return try html(fragment: fragment, title: title)
    }

    func data(title: String, as format: TipTapNoteExportFormat) async throws -> Data {
        switch self {
        case .markdown(let markdown): return Data(markdown.utf8)
        case .richFragment(let fragment):
            let html = try Self.html(fragment: fragment, title: title)
            if format == .pdf { return try await TipTapNotePDF().data(html: html, title: title) }
            return Data(html.utf8)
        }
    }

    private static func html(fragment: String, title: String) throws -> String {
        let visibleTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let escapedTitle = (visibleTitle.isEmpty ? "未命名笔记" : visibleTitle)
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <!doctype html>
        <html lang="zh-CN" class="note-export-page">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'">
        <title>\(escapedTitle)</title>
        <style>\(try stylesheet.get())</style>
        </head>
        <body>\(fragment)</body>
        </html>
        """
    }

    // Bundle the same reading styles and KaTeX fonts as the editor into the export.
    private static let stylesheet: Result<String, Error> = Result {
        guard let url = Bundle.main.url(forResource: "editor", withExtension: "css", subdirectory: "TipTapNotesRuntime") else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "笔记导出样式缺失。"])
        }
        let css = try String(contentsOf: url, encoding: .utf8)
        let result = NSMutableString(string: css)
        let fontURLs = try NSRegularExpression(pattern: #"url\((["']?)(?:\./)?fonts/([\w.-]+)\1\)"#)
        let original = css as NSString
        let fonts = fontURLs.matches(in: css, range: NSRange(location: 0, length: original.length))
        let directory = url.deletingLastPathComponent().appendingPathComponent("fonts", isDirectory: true)
        for font in fonts.reversed() {
            let name = original.substring(with: font.range(at: 2))
            let asset = directory.appendingPathComponent(name)
            let data = try Data(contentsOf: asset)
            result.replaceCharacters(in: font.range, with: "url(\"data:font/\(asset.pathExtension);base64,\(data.base64EncodedString())\")")
        }
        return result as String
    }
}

@MainActor
private final class TipTapNotePDF: NSObject, WKNavigationDelegate {
    private static let paperSize = NSSize(width: 595.28, height: 841.89) // A4 in points
    private static let margin = 42.0
    private static let contentSize = CGSize(width: floor(paperSize.width - 2 * margin),
                                           height: floor(paperSize.height - 2 * margin))
    private let webView: WKWebView
    private var load: CheckedContinuation<Void, Error>?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: CGRect(origin: .zero, size: Self.contentSize), configuration: configuration)
        super.init()
        webView.appearance = NSAppearance(named: .aqua)
        webView.mediaType = "print"
        webView.navigationDelegate = self
    }

    func data(html: String, title: String) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            load = continuation
            if webView.loadHTMLString(html, baseURL: nil) == nil {
                finishLoading(TipTapNoteWebView.Failure.invalidDocument)
            }
        }
        let bounds = try await webView.callAsyncJavaScript(Self.pageBreaks,
            arguments: ["pageHeight": Self.contentSize.height], in: nil, contentWorld: .page)
        guard let ends = bounds as? [Double], !ends.isEmpty else { throw TipTapNoteWebView.Failure.invalidDocument }

        let data = NSMutableData()
        var paper = CGRect(origin: .zero, size: Self.paperSize)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &paper, [kCGPDFContextTitle: title] as CFDictionary) else {
            throw TipTapNoteWebView.Failure.invalidDocument
        }
        var top = 0.0
        for (pageIndex, end) in ends.enumerated() {
            let configuration = WKPDFConfiguration()
            configuration.rect = CGRect(x: 0, y: top, width: Self.contentSize.width, height: end - top)
            let slice = try await webView.pdf(configuration: configuration)
            guard let provider = CGDataProvider(data: slice as CFData),
                  let page = CGPDFDocument(provider)?.page(at: 1) else {
                throw TipTapNoteWebView.Failure.invalidDocument
            }
            let box = page.getBoxRect(.mediaBox)
            context.beginPDFPage(nil)
            context.saveGState()
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(paper)
            context.translateBy(x: Self.margin - box.minX, y: paper.height - Self.margin - box.maxY)
            context.clip(to: box)
            context.drawPDFPage(page)
            context.restoreGState()
            if ends.count > 1 {
                Self.drawPageNumber("\(pageIndex + 1) / \(ends.count)", in: context, paper: paper)
            }
            context.endPDFPage()
            top = end
        }
        context.closePDF()
        return data as Data
    }

    private static func drawPageNumber(_ text: String, in context: CGContext, paper: CGRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
            .foregroundColor: NSColor(calibratedWhite: 0.56, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        context.saveGState()
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: (paper.width - CGFloat(width)) / 2, y: 18)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    // Use the actual print layout to keep sections and individual table rows together.
    private static let pageBreaks = """
        await document.fonts.ready;
        await Promise.all(Array.from(document.images, image => image.decode().catch(() => {})));
        const article = document.querySelector('.note-export');
        const last = Math.max(1, Math.ceil(article.getBoundingClientRect().bottom));
        const headings = 'h1, h2, h3, h4, h5, h6, summary';
        const boundaries = [...article.children, ...article.querySelectorAll('tr, li, [data-toggle-body] > *, pre .line')]
            .filter(block => !block.previousElementSibling?.matches(headings))
            .map(block => Math.floor(block.getBoundingClientRect().top));
        const keepTogether = [...article.querySelectorAll(
            '.export-code, .carousel-slide, .export-diagram, figure[data-type], blockquote[data-callout], .export-attachment, tr, ' + headings
        )].map(block => {
            const box = block.getBoundingClientRect();
            return { top: Math.floor(box.top), bottom: Math.ceil(box.bottom) + (block.matches(headings) ? 20 : 0) };
        }).filter(box => box.bottom - box.top <= pageHeight).reverse();
        const breakpoints = boundaries.filter(top => !keepTogether.some(box => box.top < top && top < box.bottom));
        const content = [...article.querySelectorAll('p, pre')];
        const line = document.createRange();
        const ends = [];
        let start = 0;
        while (start + pageHeight < last) {
            const limit = start + pageHeight;
            let next = limit;
            for (const box of keepTogether) {
                if (box.top > start && box.top < next && box.bottom > next) next = box.top;
            }
            if (next === limit) {
                let boundary = start;
                for (const top of breakpoints) {
                    if (top > boundary && top <= limit) boundary = top;
                }
                if (boundary > start + pageHeight * .7) next = boundary;
                else {
                    // A single oversized paragraph or code block can continue on a new page.
                    const block = content.find(node => {
                        const box = node.getBoundingClientRect();
                        return box.top < limit && box.bottom > limit;
                    });
                    if (block) {
                        line.selectNodeContents(block);
                        for (const box of line.getClientRects()) {
                            const top = Math.floor(box.top);
                            if (top > start && top < next && box.bottom > next) next = top;
                        }
                    }
                }
            }
            ends.push(next);
            start = next;
        }
        ends.push(last);
        return ends;
        """

    private func finishLoading(_ error: Error? = nil) {
        guard let load else { return }
        self.load = nil
        if let error { load.resume(throwing: error) } else { load.resume() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishLoading()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishLoading(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoading(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishLoading(TipTapNoteWebView.Failure.invalidDocument)
    }
}
