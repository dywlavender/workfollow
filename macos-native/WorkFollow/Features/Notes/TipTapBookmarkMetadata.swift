import Foundation
import ImageIO
import UniformTypeIdentifiers

struct TipTapBookmarkMetadata: Equatable, Sendable {
    var title = ""
    var description = ""
    var favicon = ""

    static func accepts(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false && url.user == nil && url.password == nil
    }

    static func fetch(_ url: URL) async -> Self {
        guard accepts(url) else { return Self() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: HTTPSRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        guard let (data, response) = try? await read(url, using: session, upTo: 512 * 1024),
              response.mimeType.map({ $0 == "text/html" || $0 == "application/xhtml+xml" }) ?? true else { return Self() }
        let html = decode(data, encoding: response.textEncodingName)
        var metadata = fromHTML(html)
        guard let page = response.url, let icon = iconURL(in: html, relativeTo: page),
              let (bytes, _) = try? await read(icon, using: session, upTo: 256 * 1024),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }) else { return metadata }
        let mime = type == .ico ? "image/x-icon" : type.preferredMIMEType
        if let mime, ["image/png", "image/jpeg", "image/gif", "image/webp", "image/x-icon"].contains(mime) {
            metadata.favicon = "data:\(mime);base64,\(bytes.base64EncodedString())"
        }
        return metadata
    }

    static func fromHTML(_ html: String) -> Self {
        let head = html.range(of: "</head", options: .caseInsensitive).map { String(html[..<$0.lowerBound]) } ?? html
        var meta: [String: String] = [:]
        for tag in matches(#"<meta\b(?:[^>"']|"[^"]*"|'[^']*')*>"#, in: head) {
            let attrs = attributes(tag[0])
            if let key = (attrs["name"] ?? attrs["property"])?.lowercased(), let content = attrs["content"], meta[key] == nil {
                meta[key] = content
            }
        }
        let titleTag = matches(#"<title\b[^>]*>([\s\S]*?)</title\s*>"#, in: head).first?[1]
        let title = [meta["og:title"], meta["twitter:title"], titleTag]
            .compactMap { $0 }.map { cleaned($0, limit: 240) }.first { !$0.isEmpty } ?? ""
        let description = [meta["description"], meta["og:description"], meta["twitter:description"]]
            .compactMap { $0 }.map { cleaned($0, limit: 500) }.first { !$0.isEmpty } ?? ""
        return Self(title: title, description: description)
    }

    private static func iconURL(in html: String, relativeTo page: URL) -> URL? {
        for tag in matches(#"<link\b(?:[^>"']|"[^"]*"|'[^']*')*>"#, in: html) {
            let attrs = attributes(tag[0])
            if attrs["rel"]?.lowercased().split(whereSeparator: \.isWhitespace).contains("icon") == true,
               let href = attrs["href"], let icon = URL(string: decodeEntities(href), relativeTo: page)?.absoluteURL,
               accepts(icon), icon.host == page.host { return icon }
        }
        return URL(string: "/favicon.ico", relativeTo: page)?.absoluteURL
    }

    private static func read(_ url: URL, using session: URLSession, upTo limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(from: url)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            throw URLError(.badServerResponse)
        }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count == limit { break }
        }
        return (data, response)
    }

    private static func decode(_ data: Data, encoding: String?) -> String {
        if let encoding {
            let converted = CFStringConvertIANACharSetNameToEncoding(encoding as CFString)
            if converted != kCFStringEncodingInvalidId,
               let contents = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(converted))) {
                return contents
            }
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func matches(_ pattern: String, in text: String) -> [[String]] {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { result in
            (0..<result.numberOfRanges).map { offset in
                Range(result.range(at: offset), in: text).map { String(text[$0]) } ?? ""
            }
        }
    }

    private static func attributes(_ tag: String) -> [String: String] {
        var result: [String: String] = [:]
        for values in matches(#"\s([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#, in: tag) {
            result[values[1].lowercased()] = values.dropFirst(2).first { !$0.isEmpty } ?? ""
        }
        return result
    }

    private static func cleaned(_ text: String, limit: Int) -> String {
        let compact = decodeEntities(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(compact.prefix(limit))
    }

    private static func decodeEntities(_ text: String) -> String {
        var value = text
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "]
        for parts in matches(#"&(#[xX][0-9a-fA-F]+|#\d+|[a-zA-Z]+);"#, in: text) {
            let entity = parts[1].lowercased()
            if let known = named[entity] { value = value.replacingOccurrences(of: parts[0], with: known) }
            else if entity.hasPrefix("#") {
                let hex = entity.hasPrefix("#x")
                if let number = UInt32(entity.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10), let scalar = UnicodeScalar(number) {
                    value = value.replacingOccurrences(of: parts[0], with: String(scalar))
                }
            }
        }
        return value
    }

    private final class HTTPSRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.map(accepts) == true ? request : nil)
        }
    }
}
