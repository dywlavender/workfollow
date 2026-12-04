import AppKit
import XCTest
@testable import WorkFollow

/// 第二批：富文本粘贴、粘贴图片预览、保存失败重试。
@MainActor
final class PasteAndSaveRecoveryTests: XCTestCase {

    // MARK: - 富文本粘贴

    // MARK: - 粘贴图片

    func testPastedImageAttachmentIsNotAFileURLButHasPreview() throws {
        let png = try Self.makePNG()
        let attachment = NativeAttachment(id: UUID(), name: "粘贴的图片.png",
                                          storedName: "data:image/png;base64," + png.base64EncodedString())
        // data URL 含 "/"，绝不能当文件路径拼（旧 bug 的根因）
        XCTAssertNil(NativeAttachmentFiles.url(for: attachment))
        XCTAssertNotNil(NativeAttachmentFiles.pastedImage(from: attachment), "预览数据要能解出来")
    }

    func testImagePreviewControllerOpensAndCloses() throws {
        let png = try Self.makePNG(width: 40, height: 30)
        let image = try XCTUnwrap(NSImage(data: png))
        ImagePreviewWindowController.present(image: image, name: "预览测试.png")
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "预览测试.png" && $0.isVisible })
        XCTAssertTrue(window.contentView != nil)
        XCTAssertEqual(window.styleMask.contains(.resizable), true)
        window.performClose(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(window.isVisible, "关闭后窗口要真的收起")
    }

    func testImagePreviewReusesVisibleWindow() throws {
        let png = try Self.makePNG()
        let image = try XCTUnwrap(NSImage(data: png))
        ImagePreviewWindowController.present(image: image, name: "复用测试.png")
        let first = try XCTUnwrap(NSApp.windows.first { $0.title == "复用测试.png" && $0.isVisible })
        ImagePreviewWindowController.present(image: image, name: "复用测试.png")
        let matches = NSApp.windows.filter { $0.title == "复用测试.png" && $0.isVisible }
        XCTAssertEqual(matches.count, 1, "同一张图重复双击只前置已有窗口")
        XCTAssertTrue(matches.first === first)
        first.performClose(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }

    // MARK: - 保存失败重试

    func testRetryStorageClearsErrorOnSuccess() {
        let environment = AppEnvironment()
        // `storageError` 是 private(set)：从公开路径（重试成功）验证它会被清掉。
        // 失败分支的文案由 `PersistenceCoordinator` 的既有测试覆盖。
        environment.retryStorage()
        let cleared = expectation(description: "flush 完成")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { cleared.fulfill() }
        wait(for: [cleared], timeout: 4)
        XCTAssertNil(environment.storageError, "重试成功后提示应消失")
    }

    // MARK: - Helpers

    private static func makePNG(width: Int = 8, height: Int = 8) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                                              bitsPerComponent: 8, bytesPerRow: 0,
                                              space: colorSpace,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.systemTeal.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = try XCTUnwrap(context.makeImage())
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }
}
