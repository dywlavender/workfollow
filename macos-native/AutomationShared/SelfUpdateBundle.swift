import Foundation

enum SelfUpdateBundle {
    static func verifiedBaseline(build: Int, candidates: [URL]) -> URL? {
        candidates.first { hasVerifiedBuild(build, at: $0) }
    }

    static func hasVerifiedBuild(_ build: Int, at app: URL) -> Bool {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == "com.workfollow.native.preview",
              let version = plist["CFBundleVersion"] as? String, Int(version) == build else {
            return false
        }
        let verifier = Process()
        verifier.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verifier.arguments = ["--verify", "--deep", "--strict", app.path]
        verifier.standardOutput = FileHandle.nullDevice
        verifier.standardError = FileHandle.nullDevice
        do {
            try verifier.run()
            verifier.waitUntilExit()
            return verifier.terminationStatus == 0
        } catch {
            return false
        }
    }
}
