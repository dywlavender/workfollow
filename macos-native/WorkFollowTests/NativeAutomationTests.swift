import AppKit
import Combine
import XCTest
@testable import WorkFollow

@MainActor
final class NativeAutomationTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-automation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func request(_ operation: String, _ args: [String: String] = [:]) -> AutomationRequest {
        AutomationRequest(operation: operation, arguments: args)
    }
    private func service(_ root: URL) -> NativeAutomationService {
        let tasks = TaskWorkspaceModel(initialTasks: [])
        return NativeAutomationService(tasks: tasks, notes: NotesWorkspaceModel(taskWorkspace: tasks), directory: root)
    }
    private func fields(_ value: AutomationValue) throws -> [String: String] {
        ["id": try XCTUnwrap(value["id"]?.string), "version": try XCTUnwrap(value["version"]?.string)]
    }

    func testArgumentsHandleMultilineContentWithoutShellInterpretation() throws {
        let body = "第一行\n引号 \"\"，以及 $() 和 `文字` 保持原样。"
        let call = try AutomationInvocation.parse(["note", "create", "--title", "测试", "--content-file", "-", "--json"]) { path in
            XCTAssertEqual(path, "-"); return body
        }
        XCTAssertTrue(call.json)
        XCTAssertEqual(call.request?.arguments["content"], body)
        XCTAssertThrowsError(try AutomationInvocation.parse(["task", "add", "--title", "x", "--unknown", "x"]) { _ in "" })
        XCTAssertThrowsError(try AutomationInvocation.parse(["note", "append", "--id", UUID().uuidString, "--content", "x"]) { _ in "" })
        XCTAssertThrowsError(try AutomationInvocation.parse(["note", "create", "--content", "x", "--content-file", "a"]) { _ in "" })
    }

    func testTaskCreationScheduleAndMetadataQueriesStayInCurrentWorkspace() throws {
        let service = service(try directory())
        let value = try service.execute(request("task.add", ["title": "提交周报", "priority": "high", "date": "2026-10-27", "due": "2026-10-28", "content": "检查数据\n发送邮件"]))
        let id = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(value["id"]?.string)))
        let task = try XCTUnwrap(service.tasks.task(for: id))
        XCTAssertEqual(task.priority, .high)
        XCTAssertNotEqual(task.schedule.dueAt, task.schedule.deadlineAt)
        XCTAssertEqual(task.document.plainText, "检查数据\n发送邮件")
        XCTAssertNil(service.tasks.selectedTaskID)
        let listed = try service.execute(request("task.list", ["query": "检查数据", "completed": "false", "limit": "1"]))
        guard case let .array(items)? = listed["items"] else { return XCTFail("Missing items") }
        XCTAssertEqual(items.count, 1)
        XCTAssertNil(items[0]["content"])
        XCTAssertEqual(items[0]["url"]?.string, "workfollow://task/" + id.uuidString)
        XCTAssertThrowsError(try service.execute(request("task.list", ["limit": "0"])))
    }

    func testTaskUpdateIsUndoableAndStaleVersionDoesNotOverwriteNewerEdits() throws {
        let service = service(try directory())
        let created = try service.execute(request("task.add", ["title": "旧标题", "content": "旧正文"]))
        var args = try fields(created)
        args["title"] = "新标题"; args["priority"] = "high"; args["content"] = "新正文"
        let updated = try service.execute(request("task.update", args))
        XCTAssertEqual(updated["title"]?.string, "新标题")
        XCTAssertEqual(updated["content"]?.string, "新正文")
        XCTAssertThrowsError(try service.execute(request("task.update", args))) { error in
            XCTAssertEqual((error as? AutomationFailure)?.code, "version_conflict")
        }
        service.tasks.undo()
        let old = try service.execute(request("task.get", ["id": try XCTUnwrap(created["id"]?.string)]))
        XCTAssertEqual(old["title"]?.string, "旧标题")
        XCTAssertEqual(old["content"]?.string, "旧正文")
        XCTAssertEqual(old["priority"]?.string, "none")
    }

    func testTaskCompleteAndReopenUseDomainActions() throws {
        let service = service(try directory())
        let created = try service.execute(request("task.add", ["title": "确认交付"]))
        let completed = try service.execute(request("task.complete", fields(created)))
        XCTAssertEqual(completed["completed"], .bool(true))
        let reopened = try service.execute(request("task.reopen", fields(completed)))
        XCTAssertEqual(reopened["completed"], .bool(false))
    }

    func testNoteCreateAppendAndReplaceKeepSelectionAndExistingFormatting() throws {
        let service = service(try directory())
        let selected = service.notes.create()
        let created = try service.execute(request("note.create", ["title": "纪要", "content": "原文"]))
        let id = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(created["id"]?.string)))
        service.notes.edit(id) { $0.document = NativeDocument(blocks: [DocumentBlock(kind: .heading(2), runs: [DocumentRun(text: "原文")])]) }
        let before = try service.execute(request("note.get", ["id": id.uuidString]))
        var append = try fields(before); append["content"] = "补充第一行\n补充第二行"
        let appended = try service.execute(request("note.append", append))
        XCTAssertEqual(appended["content"]?.string, "原文\n补充第一行\n补充第二行")
        XCTAssertEqual(service.notes.notes.first { $0.id == id }?.document.blocks.first?.kind, .heading(2))
        XCTAssertEqual(service.notes.selectedID, selected)
        XCTAssertThrowsError(try service.execute(request("note.append", append)))
        var replace = try fields(appended); replace["title"] = "新版纪要"; replace["content"] = "完整替换"
        let replaced = try service.execute(request("note.update", replace))
        XCTAssertEqual(replaced["content"]?.string, "完整替换")
        XCTAssertEqual(replaced["title"]?.string, "新版纪要")
    }

    func testMarkdownArgumentsRequireAnExplicitSupportedFormatAndBody() throws {
        let id = UUID().uuidString
        for operation in ["create", "update", "append"] {
            let identity = operation == "create" ? [] : ["--id", id, "--version", "1"]
            let call = try AutomationInvocation.parse(["note", operation] + identity
                + ["--content-file", "review.md", "--format", "markdown"]) { _ in "# 标题" }
            XCTAssertEqual(call.request?.arguments["format"], "markdown")
            XCTAssertEqual(call.request?.arguments["content"], "# 标题")
        }
        let plain = try AutomationInvocation.parse(["note", "create", "--content-file", "review.md"]) { _ in "# 标题" }
        XCTAssertNil(plain.request?.arguments["format"])
        for tokens in [
            ["note", "create", "--content", "x", "--format", "html"],
            ["note", "create", "--format", "markdown"],
            ["note", "update", "--id", id, "--version", "1", "--format", "markdown"],
            ["task", "add", "--title", "x", "--content", "x", "--format", "markdown"]
        ] {
            XCTAssertThrowsError(try AutomationInvocation.parse(tokens) { _ in "" })
        }
    }

    private var markdownBody: String {
        "# SQL 复习\n\n- **重点**\n> 注意边界\n\n| 函数 | 用途 |\n| --- | --- |\n| `SUM` | 求和 |\n\n```sql\nSELECT '# literal', '**literal**' FROM dual;\n\nSELECT 2 FROM dual;\n```"
    }

    func testMarkdownNoteCreatesSemanticBlocksAndRoundTripsThroughStorage() throws {
        let service = service(try directory())
        let result = try service.execute(request("note.create", ["content": markdownBody, "format": "markdown"]))
        let id = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(result["id"]?.string)))
        let document = try XCTUnwrap(service.notes.notes.first { $0.id == id }?.document)
        XCTAssertEqual(document.blocks.first?.kind, .heading(1))
        XCTAssertEqual(document.blocks.first?.plainText, "SQL 复习")
        XCTAssertEqual(document.blocks.first { $0.kind == .bullet }?.runs.first?.marks, [.bold])
        XCTAssertEqual(document.blocks.first { $0.kind == .quote }?.plainText, "注意边界")
        XCTAssertEqual(document.blocks.flatMap(\.runs).compactMap(\.table).first?.rows, [["函数", "用途"], ["SUM", "求和"]])
        let code = document.blocks.filter { $0.kind == .code }
        XCTAssertEqual(code.map(\.plainText), ["SELECT '# literal', '**literal**' FROM dual;", "", "SELECT 2 FROM dual;"])
        XCTAssertTrue(code.flatMap(\.runs).allSatisfy { $0.marks.isEmpty })
        XCTAssertFalse(try XCTUnwrap(result["content"]?.string).contains("```"))
        let restored = try JSONDecoder().decode(NativeDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(restored, document)
        var codec = MilkdownDocumentCodec()
        let wire = try codec.encode(restored)
        XCTAssertEqual(try codec.decode(wire), document)
    }

    func testMarkdownAppendAndReplacePreserveExistingBlocksAndUndo() throws {
        let service = service(try directory())
        let created = try service.execute(request("note.create", ["content": "# 原标题", "format": "markdown"]))
        let id = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(created["id"]?.string)))
        let original = try XCTUnwrap(service.notes.notes.first { $0.id == id }?.document)
        var args = try fields(created)
        args["content"] = "- [x] **已完成**"; args["format"] = "markdown"
        let appended = try service.execute(request("note.append", args))
        let document = try XCTUnwrap(service.notes.notes.first { $0.id == id }?.document)
        XCTAssertEqual(document.blocks.first, original.blocks.first)
        XCTAssertEqual(document.blocks.last?.kind, .checklist(true))
        XCTAssertEqual(document.blocks.last?.runs.first?.marks, [.bold])
        XCTAssertThrowsError(try service.execute(request("note.append", args)))
        args = try fields(appended); args["content"] = "## 新标题"; args["format"] = "markdown"
        let replaced = try service.execute(request("note.update", args))
        XCTAssertEqual(service.notes.notes.first { $0.id == id }?.document.blocks.map(\.kind), [.heading(2)])
        _ = try service.execute(request("operation.undo", ["id": try XCTUnwrap(replaced["undoID"]?.string)]))
        XCTAssertEqual(service.notes.notes.first { $0.id == id }?.document, document)
    }

    func testDefaultAndExplicitTextKeepMarkdownLiteral() throws {
        let service = service(try directory())
        for format in [nil, "text"] as [String?] {
            var args = ["content": markdownBody]
            args["format"] = format
            let result = try service.execute(request("note.create", args))
            XCTAssertEqual(result["content"]?.string, markdownBody)
            let id = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(result["id"]?.string)))
            let document = try XCTUnwrap(service.notes.notes.first { $0.id == id }?.document)
            XCTAssertTrue(document.blocks.allSatisfy { $0.kind == .paragraph })
            XCTAssertTrue(document.blocks.flatMap(\.runs).allSatisfy { $0.marks.isEmpty && $0.table == nil })
        }
    }

    func testMarkdownModeAcceptsEmptyAndUnformattedTextAndNormalizesLineEndings() throws {
        let service = service(try directory())
        let empty = try service.execute(request("note.create", ["content": "", "format": "markdown"]))
        var args = try fields(empty); args["content"] = "# 标题\r\n正文\r末行"; args["format"] = "markdown"
        let appended = try service.execute(request("note.append", args))
        XCTAssertEqual(appended["content"]?.string, "标题\n正文\n末行")
        args = try fields(appended); args["content"] = "普通中文\n第二行"; args["format"] = "markdown"
        let plain = try service.execute(request("note.update", args))
        XCTAssertEqual(plain["content"]?.string, args["content"])
        args = try fields(plain); args["content"] = ""; args["format"] = "markdown"
        XCTAssertThrowsError(try service.execute(request("note.append", args)))
        XCTAssertEqual(try service.execute(request("note.update", args))["content"]?.string, "")
    }

    func testInvalidFormatCannotMutateNotesWhenBypassingCLIParser() throws {
        let service = service(try directory())
        for args in [["content": "# 标题", "format": "html"], ["format": "markdown"]] {
            XCTAssertThrowsError(try service.execute(request("note.create", args)))
            XCTAssertTrue(service.notes.notes.isEmpty)
        }
        let created = try service.execute(request("note.create", ["content": "原文"]))
        for operation in ["note.update", "note.append"] {
            var args = try fields(created); args["format"] = "markdown"
            XCTAssertThrowsError(try service.execute(request(operation, args)))
            args["format"] = "html"; args["content"] = "不应写入"
            XCTAssertThrowsError(try service.execute(request(operation, args)))
        }
        XCTAssertEqual(try service.execute(request("note.get", ["id": try XCTUnwrap(created["id"]?.string)]))["content"]?.string, "原文")
    }

    func testBridgeAcknowledgesWritesAfterSQLitePersistence() async throws {
        let root = try directory(), service = service(root), channel = AutomationChannel(workspaceDirectory: root)
        let repository = NativePreviewRepository(directory: root)
        try repository.save(NativeWorkspaceSnapshot(tasks: [], notes: []))
        let persistence = PersistenceCoordinator(repository: repository)
        let tasks = service.tasks.taskChanges.sink { persistence.schedule(changes: $0) }
        defer { tasks.cancel() }
        let bridge = NativeAutomationBridge(channel: channel, service: service, canProcess: { true },
                                            flush: { persistence.flush(completion: $0) })
        let input = request("note.create", ["title": "已保存", "content": "# 持久化正文", "format": "markdown"])
        try channel.submit(input)
        await bridge.processPending()
        let response = try XCTUnwrap(channel.response(for: input.id))
        XCTAssertTrue(response.ok)
        XCTAssertTrue(try channel.pending().isEmpty)
        let saved = try XCTUnwrap(repository.load())
        XCTAssertEqual(saved.tasks.first(where: { $0.kind == .note })?.title, "已保存")
        XCTAssertEqual(saved.tasks.first(where: { $0.kind == .note })?.document.plainText, "持久化正文")
        XCTAssertEqual(saved.tasks.first(where: { $0.kind == .note })?.document.blocks.first?.kind, .heading(1))
    }

    func testBridgeReportsSaveFailureAndDoesNotRunExpiredRequests() async throws {
        let root = try directory(), service = service(root), channel = AutomationChannel(workspaceDirectory: root)
        let bridge = NativeAutomationBridge(channel: channel, service: service, canProcess: { true },
                                            flush: { $0(CocoaError(.fileWriteUnknown)) })
        let input = request("task.add", ["title": "保存失败"])
        try channel.submit(input)
        await bridge.processPending()
        XCTAssertEqual(try channel.response(for: input.id)?.error?.code, "save_failed")
        var expired = request("task.add", ["title": "不应创建"])
        expired.expiresAt = Date().addingTimeInterval(-1)
        try channel.submit(expired)
        await bridge.processPending()
        XCTAssertEqual(try channel.response(for: expired.id)?.error?.code, "expired")
        XCTAssertFalse(service.tasks.allTasks.contains { $0.title == "不应创建" })
    }

    func testAutomationLaunchSuppressesInitialWindow() {
        let policy = WidgetMainWindowLaunchPolicy(arguments: ["WorkFollow", AutomationChannel.launchArgument])
        XCTAssertTrue(policy.startedForAutomation)
        XCTAssertFalse(policy.startedForWidget)
        XCTAssertTrue(policy.suppressInitialMainWindow)
    }
}

@MainActor
final class NativeAutomationMarkdownRuntimeTests: XCTestCase {
    func testCLIImportedMarkdownRendersAndRemainsEditableInMilkdown() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tasks = TaskWorkspaceModel(initialTasks: [])
        let service = NativeAutomationService(tasks: tasks, notes: NotesWorkspaceModel(taskWorkspace: tasks), directory: root)
        let source = "# Oracle SQL 复习\n\n## 核心知识\n- **重点**与 `SUM`\n\n| 函数 | 用途 |\n| --- | --- |\n| `SUM` | 求和 |\n| `RANK` | 排名 |\n\n```sql\nSELECT '<script>', '**literal**' FROM dual;\n```\n\n尾段"
        let invocation = try AutomationInvocation.parse(["note", "create", "--content-file", "-", "--format", "markdown"]) { _ in source }
        let created = try service.execute(XCTUnwrap(invocation.request))
        let id = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(created["id"]?.string)))
        let document = try XCTUnwrap(service.notes.notes.first { $0.id == id }?.document)
        let view = MilkdownWebView(frame: NSRect(x: 0, y: 0, width: 720, height: 640))
        let window = InspectorPanelTestSupport.ownerWindow(for: view, width: 740, height: 660)
        defer { view.detach(); window.contentView = nil; window.close() }
        var edited: NativeDocument?
        view.bind(.init(id: id, document: document, profile: .init(), readOnly: false,
                        fontSize: 15, onChange: { edited = $0 }, onEscape: { .keepInspector }, onEditingChanged: { _ in }), handle: nil)
        _ = try await MilkdownTestSupport.editorAsync(in: view, id: id)
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelectorAll('.ProseMirror [data-kind=heading]').length") as? Int, 2)
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror strong').textContent") as? String, "重点")
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelectorAll('.ProseMirror table').length") as? Int, 1)
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror table').rows.length") as? Int, 3)
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror [data-kind=code] .wf-block-content').textContent") as? String,
                       "SELECT '<script>', '**literal**' FROM dual;")
        XCTAssertEqual(try MilkdownTestSupport.script(view, "document.querySelectorAll('.ProseMirror script').length") as? Int, 0)
        if let path = ProcessInfo.processInfo.environment["WORKFOLLOW_MARKDOWN_SCREENSHOT"] {
            let image: NSImage = try await withCheckedThrowingContinuation { continuation in
                view.webView.takeSnapshot(with: nil) { image, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(with: Result { try XCTUnwrap(image) }) }
                }
            }
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
        }
        try MilkdownTestSupport.select(view, NSRange(location: document.plainText.utf16.count, length: 0))
        try MilkdownTestSupport.command(view, "insertText", ["text": "可编辑"])
        await view.flush()
        let changed = try XCTUnwrap(edited)
        XCTAssertTrue(changed.plainText.hasSuffix("尾段可编辑"))
        XCTAssertEqual(changed.blocks.first?.kind, .heading(1))
        XCTAssertEqual(changed.blocks.flatMap(\.runs).compactMap(\.table).first?.rows,
                       [["函数", "用途"], ["SUM", "求和"], ["RANK", "排名"]])
    }

    private var sqlSegments: [String] {
        // SQL keywords inside the comment can make automatic detection prefer VB.NET.
        ["SELECT account_id, SUM(amount) AS total\nFROM ledger\n/* opening comment\ncontinued on a different persisted line\nstill inside comment */\nWHERE amount > 0\n\nGROUP BY account_id;",
         "SELECT customer_id, COUNT(*) AS orders\nFROM orders\nGROUP BY customer_id;"]
    }

    private var sqlMarkdown: String {
        "# SQL 分组\n\n正文\n\n```sql\n\(sqlSegments[0])\n```\n\n分隔段落\n\n```sql\n\(sqlSegments[1])\n```\n\n尾段"
    }

    func testSQLGroupsKeepBlankLinesContinuousGeometryAndMultilineHighlighting() async throws {
        let root = try sqlDirectory()
        let (_, id, document) = try importSQL(sqlMarkdown, at: root)
        let (view, window) = try await sqlView(document, id: id)
        defer { view.detach(); window.contentView = nil; window.close() }
        try assertSQLGroups(view, document: document, expected: sqlSegments, phase: "import")
        let comments = try XCTUnwrap(MilkdownTestSupport.script(view, """
            Array.from(document.querySelectorAll('.ProseMirror [data-kind=code] .wf-block-content'),
              line => Array.from(line.querySelectorAll('.hljs-comment'), span => span.textContent).join(''))
            """) as? [String])
        XCTAssertEqual(Array(comments.prefix(8)), ["", "", "/* opening comment",
            "continued on a different persisted line", "still inside comment */", "", "", ""])
        XCTAssertTrue(document.blocks.filter { $0.kind == .code }.flatMap(\.runs).allSatisfy { $0.marks.isEmpty })
        await view.flush()
        XCTAssertEqual(view.document, document, "Decorations must not merge stored lines or change block IDs")
    }

    func testSQLGroupsSurviveBodyEditEnterCopyUndoRedoAndStorageReopen() async throws {
        let root = try sqlDirectory()
        let (service, id, original) = try importSQL(sqlMarkdown, at: root)
        var edited = original
        let (view, window) = try await sqlView(original, id: id, onChange: { edited = $0 })
        defer { view.detach(); window.contentView = nil; window.close() }
        let highlightCount = try XCTUnwrap(MilkdownTestSupport.script(view, "window.workfollowEditor.highlightCount()") as? Int)
        try MilkdownTestSupport.select(view, (original.plainText as NSString).range(of: "正文"))
        try MilkdownTestSupport.command(view, "insertText", ["text": "正文已编辑"])
        await view.flush()
        XCTAssertTrue(edited.plainText.contains("正文已编辑"))
        XCTAssertEqual(edited.blocks.filter { $0.kind == .code }, original.blocks.filter { $0.kind == .code })
        XCTAssertEqual(try MilkdownTestSupport.script(view, "window.workfollowEditor.highlightCount()") as? Int, highlightCount)
        try assertSQLGroups(view, document: edited, expected: sqlSegments, phase: "body-edit")

        let beforeEnter = edited
        let split = (edited.plainText as NSString).range(of: "FROM ledger")
        XCTAssertNotEqual(split.location, NSNotFound)
        try MilkdownTestSupport.select(view, NSRange(location: split.location + "FROM ".utf16.count, length: 0))
        try MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror').dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',keyCode:13,which:13,bubbles:true,cancelable:true}))")
        await view.flush()
        let afterEnter = edited
        var expected = sqlSegments
        expected[0] = expected[0].replacingOccurrences(of: "FROM ledger", with: "FROM \nledger")
        XCTAssertEqual(afterEnter.blocks.count, beforeEnter.blocks.count + 1)
        let oldIDs = Set(beforeEnter.blocks.map(\.id))
        XCTAssertTrue(oldIDs.isSubset(of: Set(afterEnter.blocks.map(\.id))))
        XCTAssertEqual(Set(afterEnter.blocks.map(\.id)).count, afterEnter.blocks.count)
        for block in beforeEnter.blocks where block.plainText != "FROM ledger" {
            XCTAssertEqual(afterEnter.blocks.first { $0.id == block.id }, block)
        }
        try assertSQLGroups(view, document: afterEnter, expected: expected, phase: "enter")
        // Partial first/last lines, including the internal empty line and comment.
        let copied = String(expected[0].dropFirst("SELECT ".count).dropLast())
        try MilkdownTestSupport.select(view, (afterEnter.plainText as NSString).range(of: copied))
        try assertSQLCopy(view, expected: copied)
        try MilkdownTestSupport.command(view, "undo"); await view.flush()
        XCTAssertEqual(edited, beforeEnter)
        try assertSQLGroups(view, document: edited, expected: sqlSegments, phase: "undo")
        try MilkdownTestSupport.command(view, "redo"); await view.flush()
        XCTAssertEqual(edited, afterEnter)
        try assertSQLGroups(view, document: edited, expected: expected, phase: "redo")

        let restored = try saveAndLoadSQL(edited, service: service, id: id, root: root)
        view.detach(); window.orderOut(nil)
        let (reopened, reopenedWindow) = try await sqlView(restored, id: id)
        defer { reopened.detach(); reopenedWindow.contentView = nil; reopenedWindow.close() }
        try assertSQLGroups(reopened, document: restored, expected: expected, phase: "reopen")
        await reopened.flush()
        XCTAssertEqual(reopened.document, afterEnter)
    }

    /// Manual full-document acceptance; never substitutes a small fixture for the 47 SQL fences.
    func testRealSQLDocumentAcceptance() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["WORKFOLLOW_SQL_ACCEPTANCE_SOURCE"], !path.isEmpty else {
            throw XCTSkip("Set WORKFOLLOW_SQL_ACCEPTANCE_SOURCE for manual 47-fence acceptance")
        }
        guard (path as NSString).isAbsolutePath else {
            throw NSError(domain: "SQLAcceptance", code: 2, userInfo: [NSLocalizedDescriptionKey: "Source path must be absolute"])
        }
        let sourceURL = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        let reportURL = try acceptanceOutputURL(try XCTUnwrap(environment["WORKFOLLOW_SQL_ACCEPTANCE_REPORT"],
            "Set WORKFOLLOW_SQL_ACCEPTANCE_REPORT to an external JSON output path"), source: sourceURL)
        let screenshotURL = try environment["WORKFOLLOW_SQL_ACCEPTANCE_SCREENSHOT"].map {
            try acceptanceOutputURL($0, source: sourceURL)
        }
        guard screenshotURL != reportURL else {
            throw NSError(domain: "SQLAcceptance", code: 3, userInfo: [NSLocalizedDescriptionKey: "Report and screenshot paths must differ"])
        }
        var results: [SQLGroupResult] = [], fenceCount = 0, storageMatches = true
        var failure: String?
        defer {
            do {
                // Only measurements/status are reported, not the original SQL or source path.
                let rows = try JSONSerialization.jsonObject(with: JSONEncoder().encode(results))
                let report: [String: Any] = ["schemaVersion": 1, "expectedGroups": 47, "sourceSQLFences": fenceCount,
                    "passed": failure == nil && fenceCount == 47 && results.count == 94 && storageMatches
                        && results.allSatisfy { $0.issues.isEmpty },
                    "storageAndIDsMatch": storageMatches, "groups": rows, "error": failure as Any? ?? NSNull()]
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: reportURL, options: .atomic)
            } catch { XCTFail("Cannot write SQL acceptance report: \(error)") }
        }
        do {
            let source = try String(contentsOf: sourceURL, encoding: .utf8)
            let expected = try extractSQLFences(source)
            fenceCount = expected.count
            guard fenceCount == 47 else {
                XCTFail("Manual acceptance requires exactly 47 independently extracted SQL fences, got \(fenceCount)")
                failure = "Expected 47 SQL fences; found \(fenceCount)"
                return
            }
            let root = try sqlDirectory()
            let (service, id, imported) = try importSQL(source, at: root)
            var restored = try saveAndLoadSQL(imported, service: service, id: id, root: root)
            storageMatches = restored == imported
            for phase in ["sqlite-load", "save-reopen"] {
                let (view, window) = try await sqlView(restored, id: id)
                defer { view.detach(); window.contentView = nil; window.close() }
                results += try assertSQLGroups(view, document: restored, expected: expected, phase: phase)
                await view.flush()
                storageMatches = storageMatches && view.document == imported
                XCTAssertEqual(view.document, imported, "Acceptance must preserve every stored block/ID")
                if phase == "sqlite-load", let screenshotURL {
                    try await sqlScreenshot(view, to: screenshotURL)
                }
                restored = try saveAndLoadSQL(view.document, service: service, id: id, root: root)
                storageMatches = storageMatches && restored == imported
            }
        } catch {
            failure = String(describing: error)
            throw error
        }
    }

    private func sqlDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sql-runtime-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func importSQL(_ source: String, at root: URL) throws -> (NativeAutomationService, UUID, NativeDocument) {
        let tasks = TaskWorkspaceModel(initialTasks: [])
        let service = NativeAutomationService(tasks: tasks, notes: NotesWorkspaceModel(taskWorkspace: tasks), directory: root)
        let invocation = try AutomationInvocation.parse(["note", "create", "--content-file", "-", "--format", "markdown"]) { _ in source }
        let created = try service.execute(XCTUnwrap(invocation.request))
        let id = try XCTUnwrap(UUID(uuidString: try XCTUnwrap(created["id"]?.string)))
        return (service, id, try XCTUnwrap(service.notes.notes.first { $0.id == id }?.document))
    }

    private func sqlView(_ document: NativeDocument, id: UUID,
                         onChange: @escaping (NativeDocument) -> Void = { _ in }) async throws -> (MilkdownWebView, NSWindow) {
        let view = MilkdownWebView(frame: NSRect(x: 0, y: 0, width: 720, height: 640))
        let window = InspectorPanelTestSupport.ownerWindow(for: view, width: 740, height: 660)
        view.bind(.init(id: id, document: document, profile: .init(), readOnly: false,
                        fontSize: 15, onChange: onChange, onEscape: { .keepInspector }, onEditingChanged: { _ in }), handle: nil)
        do { _ = try await MilkdownTestSupport.editorAsync(in: view, id: id) }
        catch { view.detach(); window.contentView = nil; window.close(); throw error }
        return (view, window)
    }

    private func saveAndLoadSQL(_ document: NativeDocument, service: NativeAutomationService, id: UUID, root: URL) throws -> NativeDocument {
        let json = root.appendingPathComponent("document.json")
        try JSONEncoder().encode(document).write(to: json, options: .atomic)
        let decoded = try JSONDecoder().decode(NativeDocument.self, from: Data(contentsOf: json))
        XCTAssertEqual(decoded, document)
        service.notes.edit(id) { $0.document = decoded }
        try NativePreviewRepository(directory: root).save(NativeWorkspaceSnapshot(tasks: service.tasks.allTasks, notes: []))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(SQLiteWorkspaceRepository.filename).path))
        let loaded = try XCTUnwrap(NativePreviewRepository(directory: root).load())
        let restored = try XCTUnwrap(loaded.tasks.first { $0.id == id && $0.kind == .note }?.document)
        XCTAssertEqual(restored, document, "JSON/SQLite must preserve line blocks and IDs")
        return restored
    }

    private func assertSQLCopy(_ view: MilkdownWebView, expected: String) throws {
        let board = NSPasteboard.general
        let saved = board.pasteboardItems?.map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        } ?? []
        defer {
            board.clearContents()
            let items = saved.map { values in
                let item = NSPasteboardItem()
                for (type, data) in values { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { board.writeObjects(items) }
        }
        board.clearContents()
        try MilkdownTestSupport.script(view, "document.querySelector('.ProseMirror').dispatchEvent(new ClipboardEvent('copy',{bubbles:true,cancelable:true,clipboardData:new DataTransfer()}))")
        try MilkdownTestSupport.wait("SQL selection was not copied") { DocumentClipboardCodec.read(from: board)?.document.plainText == expected }
        let fragment = try XCTUnwrap(DocumentClipboardCodec.read(from: board))
        XCTAssertEqual(fragment.document.plainText, expected)
        // The public flavor is Markdown, not plain SQL; the private flavor above must be lossless.
        XCTAssertEqual(board.string(forType: .string), DocumentClipboardCodec.markdown(fragment))
        XCTAssertTrue(fragment.document.blocks.allSatisfy { $0.kind == .code })
        XCTAssertFalse(fragment.startsAtParagraphBoundary)
        XCTAssertFalse(fragment.endsAtParagraphBoundary)
    }

    private struct SQLGeometry: Codable {
        let top, bottom, left, right: Double
        let borderTop, borderBottom, paddingTop, paddingBottom: Double
        let topLeft, topRight, bottomLeft, bottomRight: Double
    }
    private struct SQLRow: Decodable {
        let id, group, text, start, end: String
        let geometry: SQLGeometry
    }
    private struct SQLGroupResult: Encodable {
        let phase: String
        let index: Int
        let groupID: String
        let textMatches: Bool
        let expectedLines: Int
        let issues: [String]
        let lines: [SQLGeometry]
    }

    private func sqlRows(_ view: MilkdownWebView) throws -> [SQLRow] {
        let value = try XCTUnwrap(MilkdownTestSupport.script(view, """
            Array.from(document.querySelectorAll('.ProseMirror [data-kind=code]'), node => {
              const content = node.querySelector('.wf-block-content');
              const css = getComputedStyle(content), r = content.getBoundingClientRect();
              const plain = content.cloneNode(true);
              plain.querySelectorAll('.wf-empty-run, .wf-ghost').forEach(placeholder => placeholder.remove());
              const px = name => parseFloat(css[name]);
              return {id:node.getAttribute('data-block-id') || '',
                group:node.getAttribute('data-code-group') || '', text:plain.textContent,
                start:node.getAttribute('data-code-start') || '', end:node.getAttribute('data-code-end') || '',
                geometry:{top:r.top, bottom:r.bottom, left:r.left, right:r.right,
                  borderTop:px('borderTopWidth'), borderBottom:px('borderBottomWidth'),
                  paddingTop:px('paddingTop'), paddingBottom:px('paddingBottom'),
                  topLeft:px('borderTopLeftRadius'), topRight:px('borderTopRightRadius'),
                  bottomLeft:px('borderBottomLeftRadius'), bottomRight:px('borderBottomRightRadius')}};
            })
            """))
        return try JSONDecoder().decode([SQLRow].self, from: JSONSerialization.data(withJSONObject: value))
    }

    @discardableResult
    private func assertSQLGroups(_ view: MilkdownWebView, document: NativeDocument, expected: [String], phase: String,
                                 file: StaticString = #filePath, line: UInt = #line) throws -> [SQLGroupResult] {
        let rows = try sqlRows(view)
        var groups: [[SQLRow]] = [], blocks: [[DocumentBlock]] = []
        for row in rows {
            if groups.last?.last?.group == row.group { groups[groups.count - 1].append(row) }
            else { groups.append([row]) }
        }
        var previousWasCode = false
        for block in document.blocks {
            if block.kind == .code {
                if previousWasCode { blocks[blocks.count - 1].append(block) } else { blocks.append([block]) }
            }
            previousWasCode = block.kind == .code
        }
        XCTAssertEqual(groups.count, expected.count, "\(phase): DOM group count", file: file, line: line)
        XCTAssertEqual(blocks.count, expected.count, "\(phase): stored contiguous code groups", file: file, line: line)
        XCTAssertEqual(Set(rows.map(\.group)).count, expected.count, "\(phase): unique group IDs", file: file, line: line)
        return (0..<max(expected.count, groups.count)).map { index in
            let actual = index < groups.count ? groups[index] : []
            let stored = index < blocks.count ? blocks[index] : []
            let text = index < expected.count ? expected[index] : nil
            let textMatches = text == actual.map(\.text).joined(separator: "\n")
            var issues: [String] = []
            func check(_ condition: Bool, _ message: String) {
                if !condition { issues.append(message) }
                XCTAssertTrue(condition, "\(phase) SQL \(index + 1): \(message)", file: file, line: line)
            }
            check(groups.count == expected.count && blocks.count == expected.count
                  && Set(rows.map(\.group)).count == expected.count, "Group counts/unique IDs differ")
            check(!actual.isEmpty && !stored.isEmpty && text != nil, "Missing/unexpected group")
            check(textMatches, "Text differs from independent SQL source")
            check(stored.map(\.plainText).joined(separator: "\n") == text, "Stored text differs from SQL source")
            check(actual.count == stored.count, "DOM/stored line count differs")
            check(actual.count == text?.components(separatedBy: "\n").count, "SQL line count differs")
            let groupID = stored.first?.id.uuidString ?? ""
            for (offset, row) in actual.enumerated() {
                let g = row.geometry, first = offset == 0, last = offset == actual.count - 1
                check(row.group == groupID, "Line \(offset + 1): group is not first block UUID")
                check(offset < stored.count && row.id == stored[offset].id.uuidString, "Line \(offset + 1): block ID changed")
                check(row.start == String(first) && row.end == String(last), "Line \(offset + 1): start/end flags")
                check(g.bottom > g.top && g.right > g.left, "Line \(offset + 1): empty/invisible content rect")
                check(first ? g.borderTop > 0 && g.paddingTop > 0 && g.topLeft > 0 && g.topRight > 0
                            : g.borderTop == 0 && g.paddingTop == 0 && g.topLeft == 0 && g.topRight == 0,
                      "Line \(offset + 1): top border/padding/radius")
                check(last ? g.borderBottom > 0 && g.paddingBottom > 0 && g.bottomLeft > 0 && g.bottomRight > 0
                           : g.borderBottom == 0 && g.paddingBottom == 0 && g.bottomLeft == 0 && g.bottomRight == 0,
                      "Line \(offset + 1): bottom border/padding/radius")
                if offset > 0 {
                    let previous = actual[offset - 1].geometry
                    check(abs(g.top - previous.bottom) <= 0.5, "Line \(offset + 1): content gap/overlap exceeds 0.5 CSS px")
                    check(abs(g.left - previous.left) <= 0.5 && abs(g.right - previous.right) <= 0.5,
                          "Line \(offset + 1): content edges are misaligned")
                }
            }
            return SQLGroupResult(phase: phase, index: index + 1, groupID: actual.first?.group ?? "",
                textMatches: textMatches, expectedLines: text?.components(separatedBy: "\n").count ?? 0,
                issues: issues, lines: actual.map(\.geometry))
        }
    }

    /// Independent regex oracle: CRLF/CR normalization only; never trim SQL or use the production parser.
    private func extractSQLFences(_ source: String) throws -> [String] {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let regex = try NSRegularExpression(pattern: #"(?im)^[ \t]{0,3}(`{3,}|~{3,})[ \t]*sql[ \t]*\n([\s\S]*?)^[ \t]{0,3}\1[ \t]*(?:\n|$)"#)
        return regex.matches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)).map { match in
            let body = (normalized as NSString).substring(with: match.range(at: 2))
            // Remove only the line terminator before the closing fence, preserving internal/trailing empty lines.
            return body.hasSuffix("\n") ? String(body.dropLast()) : body
        }
    }

    private func acceptanceOutputURL(_ path: String, source: URL) throws -> URL {
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().resolvingSymlinksInPath()
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").resolvingSymlinksInPath()
        guard (path as NSString).isAbsolutePath, url != source,
              ![repo, library].contains(where: { url.path == $0.path || url.path.hasPrefix($0.path + "/") }),
              FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) else {
            throw NSError(domain: "SQLAcceptance", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Output must be an absolute path in an existing directory outside the repo and ~/Library, distinct from the source"])
        }
        return url
    }

    private func sqlScreenshot(_ view: MilkdownWebView, to url: URL) async throws {
        let visible = try MilkdownTestSupport.script(view, """
            (() => {
              const rows = Array.from(document.querySelectorAll('.ProseMirror [data-kind=code]'));
              const first = rows.find(node => node.dataset.codeStart === 'true' && node.dataset.codeEnd === 'false');
              if (!first) return false;
              first.querySelector('.wf-block-content').scrollIntoView({block:'center', behavior:'instant'});
              const r = first.getBoundingClientRect();
              return r.bottom > 0 && r.top < innerHeight;
            })()
            """) as? Bool
        XCTAssertEqual(visible, true, "Screenshot must show a multiline SQL group")
        let image: NSImage = try await withCheckedThrowingContinuation { continuation in
            view.webView.takeSnapshot(with: nil) { image, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(with: Result { try XCTUnwrap(image) }) }
            }
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url, options: .atomic)
    }
}
