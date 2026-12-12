import AppKit
import Foundation

/// 在目标 App 退出后安装更新，并写入结果供下次启动读取。
@MainActor
enum SelfUpdateApplier {
    struct Request: Codable {
        var mode: String
        var target: String
        var zip: String?
        var backupDir: String
        var statusPath: String
        var build: Int?
        var baseline: Baseline?
    }

    struct Baseline: Codable {
        var build: Int
        var cache: String
        var zip: String?
    }

    private struct DeltaChanges: Decodable {
        var baselineBuild: Int
        var build: Int
        var removed: [String]
        var replaced: [String]
    }

    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(arguments: [String]) -> Int32 {
        guard let flag = arguments.firstIndex(of: "--request"), arguments.count > flag + 1 else {
            FileHandle.standardError.write(Data("缺少 --request <path>\n".utf8))
            return 2
        }
        let requestURL = URL(fileURLWithPath: arguments[flag + 1])
        do {
            let data = try Data(contentsOf: requestURL)
            let request = try JSONDecoder().decode(Request.self, from: data)
            try execute(request, launch: !arguments.contains("--no-launch"))
            return 0
        } catch {
            let message = String(describing: error)
            FileHandle.standardError.write(Data("\(message)\n".utf8))
            if let data = try? Data(contentsOf: requestURL),
               let request = try? JSONDecoder().decode(Request.self, from: data) {
                writeStatus(request, ok: false, message: message)
            }
            return 1
        }
    }

    private static func execute(_ request: Request, launch: Bool) throws {
        let target = URL(fileURLWithPath: request.target, isDirectory: true)
        let backupDir = URL(fileURLWithPath: request.backupDir, isDirectory: true)
        try waitForAppExit(target)
        switch request.mode {
        case "hot": try applyHot(request, target: target)
        case "full": try applyFull(request, target: target)
        case "delta": try applyDelta(request, target: target, backupDir: backupDir)
        case "restore": try restore(request, target: target, backupDir: backupDir)
        default: throw Failure(message: "未知模式：\(request.mode)")
        }
        if request.mode == "hot" {
            try? runTool("/usr/bin/codesign", ["--force", "--deep", "-s", "-", target.path])
        }
        if launch {
            registerWidget(target)
            relaunch(target)
        }
        writeStatus(request, ok: true,
                    message: request.mode == "restore"
                        ? "已恢复到上一版本。"
                        : "已更新到构建 \(request.build ?? 0)。")
    }

    // MARK: - 等待退出

    private static func waitForAppExit(_ target: URL, timeout: TimeInterval = 30) throws {
        let targetPath = target.resolvingSymlinksInPath().standardizedFileURL.path
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let running = NSWorkspace.shared.runningApplications.contains {
                !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == targetPath
            }
            if !running { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        throw Failure(message: "App 未在 30 秒内退出，本次更新未做任何改动。")
    }

    // MARK: - 应用

    /// 与目标同卷的临时目录：保证 rename 原子性。
    private static func scratchDirectory(near target: URL) throws -> URL {
        let scratch = target.deletingLastPathComponent()
            .appendingPathComponent(".wf-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        return scratch
    }

    private static func extract(zip: URL, into directory: URL) throws {
        try runTool("/usr/bin/ditto", ["-x", "-k", zip.path, directory.path])
    }

    private static func applyHot(_ request: Request, target: URL) throws {
        guard let zipPath = request.zip else { throw Failure(message: "缺少 zip 路径。") }
        let backupDir = URL(fileURLWithPath: request.backupDir, isDirectory: true)
        try backup(target: target, to: backupDir)
        let scratch = try scratchDirectory(near: target)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try extract(zip: URL(fileURLWithPath: zipPath), into: scratch)
        let contents = scratch.appendingPathComponent("Contents", isDirectory: true)
        guard FileManager.default.fileExists(atPath: contents.path) else {
            throw Failure(message: "热更包缺少 Contents/（zip 结构不符）。")
        }
        // 逐项覆盖进现有 bundle。热更包只含变化的文件（含 Info.plist），
        // 不做删除——资源删除走全量包。
        let fileManager = FileManager.default
        for item in try fileManager.contentsOfDirectory(at: contents, includingPropertiesForKeys: nil) {
            let destination = target.appendingPathComponent("Contents/\(item.lastPathComponent)")
            try? fileManager.removeItem(at: destination)
            try fileManager.copyItem(at: item, to: destination)
        }
        makeExecutables(target)
    }

    private static func applyFull(_ request: Request, target: URL) throws {
        guard let zipPath = request.zip, let build = request.build else {
            throw Failure(message: "缺少全量包路径或目标版本。")
        }
        let backupDir = URL(fileURLWithPath: request.backupDir, isDirectory: true)
        let scratch = try scratchDirectory(near: target)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try extract(zip: URL(fileURLWithPath: zipPath), into: scratch)
        let extracted = scratch.appendingPathComponent("WorkFollow.app", isDirectory: true)
        try installVerified(extracted, build: build, target: target, backupDir: backupDir, scratch: scratch)
    }

    private static func applyDelta(_ request: Request, target: URL, backupDir: URL) throws {
        guard let zip = request.zip, let baseline = request.baseline, let build = request.build else {
            throw Failure(message: "差量更新缺少更新包、基线或目标版本。")
        }
        let scratch = try scratchDirectory(near: target)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let patch = scratch.appendingPathComponent("patch", isDirectory: true)
        try extract(zip: URL(fileURLWithPath: zip), into: patch)
        let plan = try JSONDecoder().decode(DeltaChanges.self, from: Data(
            contentsOf: patch.appendingPathComponent("delta.json")))
        guard plan.baselineBuild == baseline.build, plan.build == build, build > baseline.build else {
            throw Failure(message: "差量包与基线或目标版本不一致。")
        }
        let base = try cacheBaseline(baseline, target: target, backupDir: backupDir, scratch: scratch)
        let candidate = scratch.appendingPathComponent("WorkFollow.app", isDirectory: true)
        try runTool("/usr/bin/ditto", [base.path, candidate.path])
        try mergeDelta(plan, payload: patch.appendingPathComponent("payload"), into: candidate)
        try installVerified(candidate, build: build, target: target, backupDir: backupDir, scratch: scratch)
    }

    private static func cacheBaseline(_ baseline: Baseline, target: URL, backupDir: URL,
                                      scratch: URL) throws -> URL {
        let cache = URL(fileURLWithPath: baseline.cache, isDirectory: true)
        let backup = backupDir.appendingPathComponent("WorkFollow.app", isDirectory: true)
        let source: URL
        if let local = SelfUpdateBundle.verifiedBaseline(build: baseline.build, candidates: [cache, target, backup]) {
            if local == cache { return cache }
            source = local
        } else {
            guard let zip = baseline.zip else { throw Failure(message: "找不到有效的差量基线。") }
            let extracted = scratch.appendingPathComponent("baseline", isDirectory: true)
            try extract(zip: URL(fileURLWithPath: zip), into: extracted)
            source = extracted.appendingPathComponent("WorkFollow.app", isDirectory: true)
            guard SelfUpdateBundle.hasVerifiedBuild(baseline.build, at: source) else {
                throw Failure(message: "差量基线的版本、应用标识或签名校验失败。")
            }
        }
        let manager = FileManager.default
        let parent = cache.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let staged = parent.appendingPathComponent("baseline-\(UUID().uuidString).app")
        defer { try? manager.removeItem(at: staged) }
        try runTool("/usr/bin/ditto", [source.path, staged.path])
        try removeIfPresent(cache)
        try manager.moveItem(at: staged, to: cache)
        return cache
    }

    private static func mergeDelta(_ plan: DeltaChanges, payload: URL, into app: URL) throws {
        let manager = FileManager.default
        for path in plan.removed { try removeIfPresent(deltaItem(path, in: app)) }
        for path in plan.replaced {
            let source = try deltaItem(path, in: payload)
            let target = try deltaItem(path, in: app)
            try removeIfPresent(target)
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.copyItem(at: source, to: target)
        }
    }

    private static func deltaItem(_ path: String, in root: URL) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count > 1, components.first == "Contents", let leaf = components.last,
              !path.contains("\0"), components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw Failure(message: "差量包包含无效的文件路径。")
        }
        var parent = root
        for component in components.dropLast() {
            parent = parent.appendingPathComponent(String(component), isDirectory: true)
            if let type = try? FileManager.default.attributesOfItem(atPath: parent.path)[.type] as? FileAttributeType,
               type != .typeDirectory {
                throw Failure(message: "差量包的父目录不是实际目录。")
            }
        }
        return parent.appendingPathComponent(String(leaf))
    }

    private static func removeIfPresent(_ url: URL) throws {
        let manager = FileManager.default
        if (try? manager.attributesOfItem(atPath: url.path)) != nil {
            try manager.removeItem(at: url)
        }
    }

    private static func installVerified(_ app: URL, build: Int, target: URL, backupDir: URL,
                                        scratch: URL) throws {
        guard SelfUpdateBundle.hasVerifiedBuild(build, at: app) else {
            throw Failure(message: "更新包的版本、应用标识或签名校验失败。")
        }
        let manager = FileManager.default
        let previous = scratch.appendingPathComponent("Replaced.app", isDirectory: true)
        let hadPrevious = manager.fileExists(atPath: target.path)
        if hadPrevious {
            try backup(target: target, to: backupDir)
            try manager.moveItem(at: target, to: previous)
        }
        do {
            try manager.moveItem(at: app, to: target)
        } catch {
            if hadPrevious { try manager.moveItem(at: previous, to: target) }
            throw error
        }
    }

    private static func restore(_ request: Request, target: URL, backupDir: URL) throws {
        let backup = backupDir.appendingPathComponent("WorkFollow.app", isDirectory: true)
        guard FileManager.default.fileExists(atPath: backup.path) else {
            throw Failure(message: "备份不存在，无法恢复。")
        }
        let scratch = try scratchDirectory(near: target)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let staged = scratch.appendingPathComponent("WorkFollow.app", isDirectory: true)
        try runTool("/usr/bin/ditto", [backup.path, staged.path])
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        try FileManager.default.moveItem(at: staged, to: target)
    }

    /// 完整备份当前 app（ditto 保留权限与符号链接），仅保留最近一份。
    private static func backup(target: URL, to backupDir: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let destination = backupDir.appendingPathComponent("WorkFollow.app", isDirectory: true)
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try runTool("/usr/bin/ditto", [target.path, destination.path])
    }

    /// 主二进制与 CLI 恢复可执行位（ditto/unzip 一般会带，这里兜底）。
    private static func makeExecutables(_ target: URL) {
        let macos = target.appendingPathComponent("Contents/MacOS")
        guard let items = try? FileManager.default.contentsOfDirectory(at: macos,
                                                                       includingPropertiesForKeys: nil)
        else { return }
        for item in items {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                   ofItemAtPath: item.path)
        }
    }

    private static func registerWidget(_ target: URL) {
        let widget = target.appendingPathComponent("Contents/PlugIns/WorkFollowWidgets.appex")
        if FileManager.default.fileExists(atPath: widget.path) {
            try? runTool("/usr/bin/pluginkit", ["-a", widget.path])
        }
    }

    private static func relaunch(_ target: URL) {
        try? runTool("/usr/bin/open", [target.path])
    }

    private static func runTool(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw Failure(message: "\(path) 退出码 \(process.terminationStatus)")
        }
    }

    private static func writeStatus(_ request: Request, ok: Bool, message: String) {
        let payload: [String: Any] = ["ok": ok, "message": message,
                                      "build": request.build ?? 0,
                                      "finishedAt": ISO8601DateFormatter().string(from: Date())]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        else { return }
        let url = URL(fileURLWithPath: request.statusPath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
