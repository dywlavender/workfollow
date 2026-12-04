import AppKit
import ImageIO
import QuickLookUI
import UniformTypeIdentifiers
import WebKit

struct TipTapNoteAssets: Sendable {
    static let scheme = "workfollow-note-asset"
    private static let fileTransferLimitMB = 64
    private static let fileTransferLimit = fileTransferLimitMB * 1024 * 1024
    private static let componentCharacters = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
    private static let imageExtensions: [UTType: String] = [
        .png: "png", .jpeg: "jpg", .gif: "gif", .tiff: "tiff", .bmp: "bmp",
        .heic: "heic", .heif: "heif", .webP: "webp",
    ]
    private static let standardMIME: [String: String] = [
        "txt": "text/plain", "md": "text/markdown", "pdf": "application/pdf", "zip": "application/zip",
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
        "tif": "image/tiff", "tiff": "image/tiff", "bmp": "image/bmp", "webp": "image/webp",
        "heic": "image/heic", "heif": "image/heif", "avif": "image/avif", "ico": "image/x-icon",
    ]
    let directory: URL

    struct Card: Sendable {
        let id: UUID
        let name: String
        let storedName: String
        let bytes: Int

        var payload: [String: Any] {
            ["id": id.uuidString, "name": name, "storedName": storedName, "bytes": bytes]
        }
    }

    func source(for name: String, encoded: Bool = true) -> String {
        let component = encoded ? name.addingPercentEncoding(withAllowedCharacters: Self.componentCharacters) ?? name : name
        return Self.scheme + "://file/" + component
    }

    func attachmentURL(for name: String) -> URL? {
        guard !name.isEmpty, name == (name as NSString).lastPathComponent, name != ".", name != ".." else { return nil }
        let url = directory.appendingPathComponent(name)
        guard let properties = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              properties.isRegularFile == true, properties.isSymbolicLink == false else { return nil }
        return url
    }

    private func destination(id: UUID, extension suffix: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(id.uuidString + (suffix.isEmpty ? "" : "." + suffix))
    }

    private func mimeType(for url: URL) -> String {
        let suffix = url.pathExtension.lowercased()
        return UTType(filenameExtension: suffix)?.preferredMIMEType ?? Self.standardMIME[suffix] ?? "application/octet-stream"
    }

    func saveImage(_ data: Data, name: String) throws -> [String: String] {
        guard data.count <= 32 * 1024 * 1024, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let rawType = CGImageSourceGetType(source), let type = UTType(rawType as String),
              let suffix = type.preferredFilenameExtension ?? Self.imageExtensions[type] else { throw Failure.invalidImage }
        let id = UUID()
        let target = try destination(id: id, extension: suffix)
        try data.write(to: target, options: .atomic)
        return ["id": id.uuidString, "src": self.source(for: target.lastPathComponent), "alt": name]
    }

    func saveFile(from url: URL) throws -> Card {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize else { throw Failure.invalidFile }
        let id = UUID()
        let target = try destination(id: id, extension: url.pathExtension)
        try FileManager.default.copyItem(at: url, to: target)
        return Card(id: id, name: url.lastPathComponent, storedName: target.lastPathComponent, bytes: size)
    }

    static func fileTransferFits(_ payloads: [[String: String]], limit: Int = fileTransferLimit) -> Bool {
        var remaining = limit
        for item in payloads {
            guard let encoded = item["data"] else { continue }
            let padding = encoded.hasSuffix("==") ? 2 : encoded.hasSuffix("=") ? 1 : 0
            let bytes = (encoded.utf8.count + 3) / 4 * 3 - padding
            guard bytes <= remaining else { return false }
            remaining -= bytes
        }
        return true
    }

    func saveFile(_ data: Data, name: String) throws -> Card {
        let id = UUID()
        let displayName = (name as NSString).lastPathComponent
        let target = try destination(id: id, extension: (displayName as NSString).pathExtension)
        try data.write(to: target, options: .atomic)
        return Card(id: id, name: displayName.isEmpty ? "附件" : displayName,
                    storedName: target.lastPathComponent, bytes: data.count)
    }

    func discard(_ cards: [Card]) {
        for card in cards { try? FileManager.default.removeItem(at: directory.appendingPathComponent(card.storedName)) }
    }

    func imageData(for name: String) -> (Data, String)? {
        guard let url = attachmentURL(for: name) else { return nil }
        let mime = mimeType(for: url)
        guard mime.hasPrefix("image/"), let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return (data, mime)
    }

    func exportURL(for name: String, includeFiles: Bool = false) -> (source: String, legacySource: String, dataURL: String)? {
        let url = attachmentURL(for: name) ?? name.removingPercentEncoding.flatMap(attachmentURL(for:))
        guard let url else { return nil }
        let mime = mimeType(for: url)
        guard includeFiles || mime.hasPrefix("image/"), let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return (source(for: url.lastPathComponent), source(for: url.lastPathComponent, encoded: false),
                "data:\(mime);base64,\(data.base64EncodedString())")
    }

    enum Failure: LocalizedError {
        case invalidImage, invalidFile, fileTransferTooLarge
        var errorDescription: String? {
            switch self {
            case .invalidImage: "无法读取此图片，单张图片需小于 32 MB。"
            case .invalidFile: "找不到本地附件。"
            case .fileTransferTooLarge:
                "拖入或粘贴的附件总计超过 \(TipTapNoteAssets.fileTransferLimitMB) MB。请在笔记中输入「/」并选择「文件」。"
            }
        }
    }
}

/// Renders authentic macOS SF Symbols once per process as `@2x` alpha-mask PNG data URIs
/// injected into TipTap WebViews at document start (zero CORS, zero flicker, zero bundled assets).
enum TipTapSymbolAssets {
    private struct Spec {
        let key: String
        let symbol: String
        let size: CGFloat
        let weight: NSFont.Weight

        init(_ key: String, _ symbol: String, size: CGFloat = 13.5, weight: NSFont.Weight = .regular) {
            self.key = key
            self.symbol = symbol
            self.size = size
            self.weight = weight
        }
    }

    private static let specs: [Spec] = [
        .init("paragraph", "text.alignleft"),
        .init("bullet", "list.bullet"),
        .init("ordered", "list.number"),
        .init("checkList", "checklist"),
        .init("quote", "text.quote"),
        .init("bold", "bold"),
        .init("italic", "italic"),
        .init("underline", "underline"),
        .init("strike", "strikethrough"),
        .init("clearFormat", "eraser"),
        .init("undo", "arrow.uturn.backward"),
        .init("redo", "arrow.uturn.forward"),
        .init("code", "chevron.left.forwardslash.chevron.right", size: 12.5),
        .init("link", "link"),
        .init("tag", "tag"),
        .init("bell", "bell"),
        .init("highlight", "highlighter"),
        .init("color", "paintpalette"),
        .init("paste", "doc.on.clipboard"),
        .init("plus", "plus", size: 13),
        .init("close", "xmark", size: 12, weight: .medium),
        .init("clear", "nosign", size: 13),
        .init("up", "arrow.up", size: 12.5),
        .init("down", "arrow.down", size: 12.5),
        .init("chevronDown", "chevron.down", size: 10.5, weight: .semibold),
        .init("chevronRight", "chevron.right", size: 10.5, weight: .semibold),
        .init("chevronLeft", "chevron.left", size: 10.5, weight: .semibold),
        .init("check", "checkmark", size: 11.5, weight: .semibold),
        .init("note", "info.circle"),
        .init("tip", "lightbulb"),
        .init("important", "exclamationmark.bubble"),
        .init("warning", "exclamationmark.triangle"),
        .init("caution", "exclamationmark.octagon"),
        .init("divider", "minus"),
        .init("math", "x.squareroot"),
        .init("diagram", "point.3.connected.trianglepath.dotted"),
        .init("carousel", "rectangle.stack"),
        .init("image", "photo"),
        .init("table", "tablecells"),
        .init("left", "text.alignleft"),
        .init("center", "text.aligncenter"),
        .init("right", "text.alignright"),
        .init("indent", "increase.indent"),
        .init("outdent", "decrease.indent"),
        .init("full", "arrow.up.left.and.arrow.down.right", size: 12.5),
        .init("copy", "doc.on.doc"),
        .init("trash", "trash"),
        .init("eye", "eye"),
        .init("split", "rectangle.split.2x1"),
        .init("wrap", "arrow.turn.down.left", size: 12.5),
        .init("numbers", "number", size: 12.5),
        .init("download", "arrow.down.to.line"),
        .init("zoom", "plus.magnifyingglass"),
        .init("replace", "arrow.triangle.2.circlepath"),
        .init("file", "paperclip"),
        .init("folder", "folder"),
        .init("bookmark", "bookmark"),
        .init("sparkles", "sparkles"),
    ]

    private static let scriptSource: String = {
        var map: [String: String] = [:]
        for spec in specs {
            if let data = renderPNG(symbol: spec.symbol, size: spec.size, weight: spec.weight) {
                map[spec.key] = "data:image/png;base64," + data.base64EncodedString()
            }
        }
        guard let json = try? JSONSerialization.data(withJSONObject: map),
              let encoded = String(data: json, encoding: .utf8) else { return "" }
        return "window.__wfSymbols = \(encoded);"
    }()

    static var userScript: WKUserScript {
        WKUserScript(source: scriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    private static func renderPNG(symbol: String, size: CGFloat, weight: NSFont.Weight) -> Data? {
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else { return nil }
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            .applying(.init(paletteColors: [.black]))
        let image = base.withSymbolConfiguration(config) ?? base
        let canvas: CGFloat = 18
        let pixelSize = Int(canvas * 2)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelSize, pixelsHigh: pixelSize,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: canvas, height: canvas)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        let intrinsic = image.size
        let maxBox: CGFloat = 16
        let scale = min(1, maxBox / max(intrinsic.width, 1), maxBox / max(intrinsic.height, 1))
        let drawSize = NSSize(width: intrinsic.width * scale, height: intrinsic.height * scale)
        let rect = NSRect(x: (canvas - drawSize.width) / 2, y: (canvas - drawSize.height) / 2,
                          width: drawSize.width, height: drawSize.height)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}

final class TipTapNoteImageSchemeHandler: NSObject, WKURLSchemeHandler {
    private let files: TipTapNoteAssets

    init(files: TipTapNoteAssets) { self.files = files }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, url.host == "file", let (data, mime) = files.imageData(for: url.lastPathComponent) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

@MainActor
final class TipTapNoteFilePreview {
    private final class Item: NSObject, QLPreviewItem {
        let previewItemURL: URL?
        let previewItemTitle: String?

        init(url: URL, title: String) {
            previewItemURL = url
            previewItemTitle = title
        }
    }

    private var window: NSPanel?

    func show(_ url: URL, title: String?) {
        let name = title.flatMap { $0.isEmpty ? nil : $0 } ?? url.lastPathComponent
        let frame = NSRect(x: 0, y: 0, width: 720, height: 540)
        guard let preview = QLPreviewView(frame: frame, style: .normal) else { return }
        window?.close()
        let panel = NSPanel(contentRect: frame, styleMask: [.titled, .closable, .resizable],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = name
        panel.contentView = preview
        preview.previewItem = Item(url: url, title: name)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        window = panel
    }
}
