import Foundation

/// Resolves release files by name in one public Drive folder. No Google account is used.
struct SelfUpdateDriveSource {
    private struct Entry: Decodable {
        let id: String
        let resourceKey: String?
    }

    private struct Listing: Decodable {
        let files: [Entry]
        let nextPageToken: String?
    }

    private static let filesURL = URL(string: "https://www.googleapis.com/drive/v3/files")!
    private let folderID: String
    private let resourceKey: String?
    private let apiKey: String
    private let session: URLSession

    init?(folderURL: URL, apiKey: String, session: URLSession = .shared) {
        let parts = folderURL.pathComponents
        guard folderURL.scheme == "https", folderURL.host == "drive.google.com",
              let index = parts.firstIndex(of: "folders"), index + 1 < parts.count,
              Self.isIdentifier(parts[index + 1]), !apiKey.isEmpty else { return nil }
        folderID = parts[index + 1]
        resourceKey = URLComponents(url: folderURL, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name.lowercased() == "resourcekey" })?.value
        self.apiKey = apiKey
        self.session = session
    }

    static var bundled: Self? {
        guard let folder = Bundle.main.object(forInfoDictionaryKey: "WorkFollowUpdateDriveFolderURL") as? String,
              let url = URL(string: folder),
              let key = Bundle.main.object(forInfoDictionaryKey: "WorkFollowUpdateDriveAPIKey") as? String else { return nil }
        return Self(folderURL: url, apiKey: key)
    }

    func manifestData() async throws -> Data {
        let request = try await requestForFile(named: "manifest.json")
        let (data, response) = try await session.data(for: request)
        try validate(response)
        return data
    }

    func downloadPackage(named name: String, to destination: URL) async throws {
        let request = try await requestForFile(named: name)
        let (file, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        try validate(response)
        try FileManager.default.moveItem(at: file, to: destination)
    }

    private func requestForFile(named name: String) async throws -> URLRequest {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard !name.isEmpty, name.unicodeScalars.allSatisfy(allowed.contains) else {
            throw SelfUpdateError.channelIncomplete("更新文件名无效。")
        }
        var query = [
            URLQueryItem(name: "q", value: "'\(folderID)' in parents and trashed = false and name = '\(name)'"),
            URLQueryItem(name: "fields", value: "nextPageToken,files(id,resourceKey)"),
            URLQueryItem(name: "orderBy", value: "modifiedTime desc"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "includeItemsFromAllDrives", value: "true"),
        ]
        while true {
            let (data, response) = try await session.data(for: makeRequest(Self.filesURL, query: query))
            try validate(response)
            let listing = try JSONDecoder().decode(Listing.self, from: data)
            if let file = listing.files.first, Self.isIdentifier(file.id) {
                return makeRequest(Self.filesURL.appendingPathComponent(file.id), query: [
                    URLQueryItem(name: "alt", value: "media"),
                    URLQueryItem(name: "supportsAllDrives", value: "true"),
                ], file: file)
            }
            guard let next = listing.nextPageToken else {
                throw name == "manifest.json" ? SelfUpdateError.manifestMissing
                    : SelfUpdateError.channelIncomplete("缺少 \(name)")
            }
            query.removeAll { $0.name == "pageToken" }
            query.append(URLQueryItem(name: "pageToken", value: next))
        }
    }

    private func makeRequest(_ baseURL: URL, query: [URLQueryItem], file: Entry? = nil) -> URLRequest {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.queryItems = query
        var request = URLRequest(url: components.url!, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(apiKey, forHTTPHeaderField: "X-Goog-Api-Key")
        let keys = [(folderID, resourceKey), (file?.id ?? "", file?.resourceKey)].compactMap { id, key in
            key.flatMap { Self.isIdentifier($0) ? "\(id)/\($0)" : nil }
        }
        if !keys.isEmpty {
            request.setValue(keys.joined(separator: ","), forHTTPHeaderField: "X-Goog-Drive-Resource-Keys")
        }
        return request
    }

    private func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.url?.scheme == "https" else {
            let status = (response as? HTTPURLResponse)?.statusCode
            throw SelfUpdateError.channelIncomplete(
                status.map { "云端请求失败（HTTP \($0)）" } ?? "云端返回了无效响应。"
            )
        }
    }

    private static func isIdentifier(_ value: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return !value.isEmpty && value.unicodeScalars.allSatisfy(allowed.contains)
    }
}
