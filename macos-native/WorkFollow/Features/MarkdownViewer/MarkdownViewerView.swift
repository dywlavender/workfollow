import AppKit
import SwiftUI
import WebKit

/// Standalone, reusable offline Markdown viewer backed by `MarkdownViewerRuntime`.
/// Supports GFM, GitHub Alerts, KaTeX, Mermaid, Shiki dual-theme highlighting,
/// Carousels, Image/Diagram Lightbox, TOC outline, and local `file://` links.
struct MarkdownViewerView: View {
    let markdown: String
    let documentID: String
    var cachedWebView: MarkdownViewerWebView? = nil
    var showOutline: Bool? = nil
    var onOpenFile: ((URL, Int?, Int?) -> Void)? = nil

    @State private var issue: String?
    @State private var retryNonce = 0

    var body: some View {
        VStack(spacing: 0) {
            if let issue {
                HStack(spacing: 8) {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                    Spacer(minLength: 8)
                    Button("重试") { retryNonce += 1 }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
            }
            MarkdownViewerRepresentable(
                markdown: markdown,
                documentID: documentID,
                cachedWebView: cachedWebView,
                showOutline: showOutline,
                retryNonce: retryNonce,
                onIssue: { message in
                    if issue != message { issue = message }
                },
                onOpenFile: onOpenFile
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityIdentifier("markdown.viewer.container")
    }
}

/// Modal preview sheet reusable from AI chat replies, artifacts, or any Markdown source.
struct MarkdownPreviewSheet: View {
    let title: String
    let markdown: String
    let documentID: String
    @Environment(\.dismiss) private var dismiss
    @State private var webView = MarkdownViewerWebView()
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.richtext")
                    .foregroundStyle(WFColors.accent)
                Text(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Markdown 预览" : title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    webView.toggleOutline()
                } label: {
                    Label("目录", systemImage: "list.bullet.indent")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .help("显示或隐藏文档目录")

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(markdown, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
                } label: {
                    Label(copied ? "已复制" : "复制源码", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .help("复制原始 Markdown")

                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
            Divider()
            MarkdownViewerView(
                markdown: markdown,
                documentID: documentID,
                cachedWebView: webView
            )
        }
        .frame(minWidth: 760, idealWidth: 960, minHeight: 540, idealHeight: 720)
        .accessibilityIdentifier("markdown.viewer.sheet")
    }
}

struct MarkdownViewerRepresentable: NSViewRepresentable {
    let markdown: String
    let documentID: String
    var cachedWebView: MarkdownViewerWebView? = nil
    var showOutline: Bool? = nil
    var retryNonce: Int = 0
    var onIssue: ((String?) -> Void)? = nil
    var onOpenFile: ((URL, Int?, Int?) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme

    final class Coordinator {
        var lastRetryNonce = 0
        var ownsWebView = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MarkdownViewerWebView {
        let owns = cachedWebView == nil
        let view = cachedWebView ?? MarkdownViewerWebView()
        context.coordinator.ownsWebView = owns
        view.onIssue = onIssue
        view.onOpenFile = onOpenFile
        context.coordinator.lastRetryNonce = retryNonce
        return view
    }

    func updateNSView(_ view: MarkdownViewerWebView, context: Context) {
        view.onIssue = onIssue
        view.onOpenFile = onOpenFile
        if context.coordinator.lastRetryNonce != retryNonce {
            context.coordinator.lastRetryNonce = retryNonce
            view.retry()
        }
        view.display(
            markdown: markdown,
            documentID: documentID,
            dark: colorScheme == .dark,
            showOutline: showOutline
        )
    }

    static func dismantleNSView(_ view: MarkdownViewerWebView, coordinator: Coordinator) {
        if coordinator.ownsWebView {
            view.teardown()
        } else {
            view.onIssue = nil
            view.onOpenFile = nil
        }
    }
}

/// Offline `WKWebView` host for `MarkdownViewerRuntime`.
final class MarkdownViewerWebView: WKWebView, WKNavigationDelegate, WKUIDelegate {
    private struct DesiredState: Equatable {
        let documentID: String
        let markdown: String
        let dark: Bool
        let showOutline: Bool?
    }

    private final class MessageHandler: NSObject, WKScriptMessageHandler {
        weak var viewer: MarkdownViewerWebView?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            viewer?.receive(message)
        }
    }

    private static let channel = "markdownViewer"
    private let entry = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "MarkdownViewerRuntime")
    private var ready = false
    private(set) var isTornDown = false
    private var runtimeID = UUID()
    private var desired: DesiredState?
    private var rendered: DesiredState?
    private var renderTask: _Concurrency.Task<Void, Never>?

    var onIssue: ((String?) -> Void)?
    var onOpenFile: ((URL, Int?, Int?) -> Void)?

    private(set) var lastRenderedDocumentID: String?
    private(set) var lastRenderedRevision: Int = 0

    init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let handler = MessageHandler()
        configuration.userContentController.add(handler, name: Self.channel)
        super.init(frame: .zero, configuration: configuration)
        handler.viewer = self
        navigationDelegate = self
        uiDelegate = self
        setValue(false, forKey: "drawsBackground")
        setAccessibilityIdentifier("markdown.viewer.webview")
        startRuntime()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func display(markdown: String, documentID: String, dark: Bool, showOutline: Bool? = nil) {
        let appearanceName: NSAppearance.Name = dark ? .darkAqua : .aqua
        if appearance?.name != appearanceName {
            appearance = NSAppearance(named: appearanceName)
        }
        let next = DesiredState(documentID: documentID, markdown: markdown, dark: dark, showOutline: showOutline)
        guard desired != next else { return }
        desired = next
        scheduleRender()
    }

    func toggleOutline() {
        guard ready else { return }
        evaluateJavaScript("window.markdownViewer?.toggleOutline();", completionHandler: nil)
    }

    func retry() {
        guard !isTornDown else { return }
        if ready {
            rendered = nil
            scheduleRender()
        } else {
            startRuntime()
        }
    }

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        ready = false
        renderTask?.cancel()
        renderTask = nil
        desired = nil
        rendered = nil
        onIssue = nil
        onOpenFile = nil
        stopLoading()
        configuration.userContentController.removeScriptMessageHandler(forName: Self.channel)
        configuration.userContentController.removeAllUserScripts()
        navigationDelegate = nil
        uiDelegate = nil
        loadHTMLString("", baseURL: nil)
    }

    private func startRuntime() {
        runtimeID = UUID()
        renderTask?.cancel()
        renderTask = nil
        ready = false
        rendered = nil
        guard let entry else {
            DispatchQueue.main.async { [weak self] in
                self?.onIssue?("找不到 Markdown 预览器资源（MarkdownViewerRuntime）。")
            }
            return
        }
        loadFileURL(entry, allowingReadAccessTo: entry.deletingLastPathComponent())
    }

    private func scheduleRender() {
        guard ready, let desired else { return }
        if rendered == desired { return }

        // If only theme changed on an already-rendered document, use fast setTheme.
        if let prev = rendered,
           prev.documentID == desired.documentID,
           prev.markdown == desired.markdown,
           prev.showOutline == desired.showOutline,
           prev.dark != desired.dark {
            let runtime = runtimeID
            let target = desired
            renderTask?.cancel()
            renderTask = _Concurrency.Task { [weak self] in
                guard let self else { return }
                do {
                    _ = try await callAsyncJavaScript(
                        "await window.markdownViewer.setTheme(dark);",
                        arguments: ["dark": target.dark],
                        in: nil,
                        contentWorld: .page
                    )
                    guard runtime == runtimeID, self.desired == target else { return }
                    self.rendered = target
                    self.onIssue?(nil)
                } catch {
                    if runtime == runtimeID {
                        self.onIssue?("切换预览主题失败：\(error.localizedDescription)")
                    }
                }
            }
            return
        }

        let runtime = runtimeID
        let target = desired
        let isIncrementalSameDoc = rendered?.documentID == target.documentID
        renderTask?.cancel()
        renderTask = _Concurrency.Task { [weak self] in
            guard let self else { return }
            // Light debounce during live split-mode editing; immediate on first load or doc switch.
            if isIncrementalSameDoc {
                do { try await _Concurrency.Task.sleep(for: .milliseconds(70)) }
                catch { return }
            }
            guard !(_Concurrency.Task.isCancelled), runtime == runtimeID, self.desired == target else { return }
            do {
                var options: [String: Any] = [
                    "documentId": target.documentID,
                    "dark": target.dark,
                ]
                if let showOutline = target.showOutline {
                    options["showOutline"] = showOutline
                }
                let result = try await callAsyncJavaScript(
                    "return await window.markdownViewer.render(markdown, options);",
                    arguments: ["markdown": target.markdown, "options": options],
                    in: nil,
                    contentWorld: .page
                )
                guard runtime == runtimeID, self.desired == target else { return }
                self.rendered = target
                self.lastRenderedDocumentID = target.documentID
                if let info = result as? [String: Any], let rev = info["revision"] as? Int {
                    self.lastRenderedRevision = rev
                }
                self.onIssue?(nil)
            } catch {
                if !(_Concurrency.Task.isCancelled), runtime == runtimeID {
                    self.onIssue?("Markdown 预览渲染失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func receive(_ message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.request.url == entry,
              let packet = message.body as? [String: Any],
              let event = packet["event"] as? String else { return }

        switch event {
        case "ready":
            ready = true
            scheduleRender()
        case "copy":
            if let text = packet["text"] as? String {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        case "openExternal":
            if let raw = packet["url"] as? String,
               let url = URL(string: raw),
               ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
            }
        case "openFile":
            guard let path = packet["path"] as? String, !path.isEmpty else { return }
            let fileURL = URL(fileURLWithPath: path)
            let startLine = packet["startLine"] as? Int
            let endLine = packet["endLine"] as? Int
            if let onOpenFile {
                onOpenFile(fileURL, startLine, endLine)
            } else if FileManager.default.fileExists(atPath: fileURL.path) {
                NSWorkspace.shared.open(fileURL)
            } else {
                onIssue?("找不到本地文件：\(fileURL.lastPathComponent)")
            }
        default:
            break
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = true
        scheduleRender()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onIssue?("无法载入 Markdown 预览器：\(error.localizedDescription)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        startRuntime()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if isTornDown, action.request.url?.absoluteString == "about:blank" {
            decisionHandler(.allow)
            return
        }
        if action.request.url == entry && action.targetFrame?.isMainFrame == true {
            decisionHandler(.allow)
        } else {
            if action.targetFrame != nil,
               action.navigationType == .linkActivated,
               let url = action.request.url,
               ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.navigationType == .linkActivated,
           let url = action.request.url,
           ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
        }
        return nil
    }
}
