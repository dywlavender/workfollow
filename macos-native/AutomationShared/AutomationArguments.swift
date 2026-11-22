import Foundation

struct AutomationInvocation {
    var request: AutomationRequest?
    var appPath: String?
    var timeout: TimeInterval = 20
    var json = false

    static let options: [String: Set<String>] = [
        "status": [],
        "memory.list": [], "memory.add": ["content"],
        "memory.update": ["id", "version", "content"], "memory.delete": ["id", "version"],
        "schedule.list": ["query", "limit", "offset"], "schedule.get": ["id"],
        "schedule.add": ["title", "content", "at", "repeat", "time-zone", "enabled", "deliver-result"],
        "schedule.update": ["id", "version", "title", "content", "at", "repeat", "time-zone", "enabled", "deliver-result"],
        "schedule.delete": ["id", "version"], "schedule.run": ["id"],
        "task.add": ["title", "list", "section", "priority", "date", "due", "content", "reminder", "reminder-offsets", "repeat", "repeat-interval", "repeat-weekdays", "repeat-until", "repeat-count"],
        "task.list": ["query", "list", "section", "tag", "completed", "from", "to", "date-field", "priority", "limit", "offset"],
        "task.count": ["query", "list", "tag", "completed", "from", "to", "date-field", "priority"],
        "meeting.list": ["query", "limit", "offset"], "meeting.get": ["id", "query"],
        "knowledge.search": ["query", "kind", "list", "folder", "tag"], "operation.undo": ["id"],
        "task.lists": [], "task.get": ["id"],
        "task.update": ["id", "version", "title", "list", "section", "clear-section", "priority", "date", "due", "clear-date", "clear-due", "content", "reminder", "reminder-offsets", "clear-reminder", "repeat", "repeat-interval", "repeat-weekdays", "repeat-until", "repeat-count", "clear-repeat"],
        "task.complete": ["id", "version"], "task.reopen": ["id", "version"],
        "task.trash": ["id"],
        "note.create": ["title", "folder", "content", "format"],
        "note.list": ["query", "folder", "limit", "offset"], "note.folders": [], "note.get": ["id"],
        "note.update": ["id", "version", "title", "folder", "content", "format"],
        "note.append": ["id", "version", "content", "format"],
        "list.list": ["query", "group", "archived", "limit", "offset"],
        "list.get": ["name"], "list.create": ["name", "group"],
        "list.rename": ["name", "to"], "list.move": ["name", "group", "clear-group"],
        "list.archive": ["name"], "list.unarchive": ["name"], "list.delete": ["name"],
        "group.list": [], "group.get": ["name"], "group.create": ["name"],
        "group.rename": ["name", "to"], "group.dissolve": ["name"],
        "section.list": ["list"], "section.get": ["id"],
        "section.create": ["list", "title"], "section.rename": ["id", "title"],
        "section.move": ["id", "list"], "section.delete": ["id"]
    ]
    static let help = """
    workfollowctl — 操作本机 WorkFollow 原生 App

      status
      memory list
      memory add --content TEXT
      memory update --id UUID --version VERSION --content TEXT
      memory delete --id UUID --version VERSION
      schedule list [--query TEXT] [--limit N] [--offset N]
      schedule get --id UUID
      schedule add --content TEXT --at ISO8601 [--title TEXT] [--repeat once|daily|weekdays|weekly]
                   [--time-zone Asia/Shanghai] [--enabled true|false] [--deliver-result true|false]
      schedule update --id UUID --version VERSION [--content TEXT] [--at ISO8601] [--repeat VALUE] [--enabled true|false]
                      [--deliver-result true|false]
      schedule delete --id UUID --version VERSION
      schedule run --id UUID
      task add --title TEXT [--list NAME] [--section ID] [--priority none|low|medium|high]
               [--date YYYY-MM-DD|ISO8601] [--due YYYY-MM-DD|ISO8601] [--content TEXT]
      task list [--query TEXT] [--list NAME] [--section ID] [--completed true|false] [--limit N] [--offset N]
                [--from DATE] [--to DATE] [--date-field schedule|deadline|completed] [--tag NAME]
      task count [--from DATE] [--to DATE] [--completed true|false] [--list NAME] [--priority VALUE]
                 [--date-field schedule|deadline|completed] [--tag NAME]
      task lists
      task get --id UUID
      task update --id UUID --version VERSION [--title TEXT] [--list NAME] [--priority VALUE]
                  [--section ID|--clear-section] [--date DATE|--clear-date] [--due DATE|--clear-due] [--content TEXT]
      task complete|reopen --id UUID --version VERSION
      task trash --id UUID（移入垃圾桶，删除语义与 App 内一致，可撤销）
      meeting list [--query TEXT] [--limit N] [--offset N]
      meeting get --id UUID [--query TEXT]
      knowledge search --query TEXT [--kind task|note|meeting] [--list NAME] [--folder NAME] [--tag NAME]
      operation undo --id UNDO_ID
      note create [--title TEXT] [--folder NAME] [--content TEXT] [--format text|markdown]
      note list [--query TEXT] [--folder NAME] [--limit N] [--offset N]
      note folders
      note get --id UUID
      note update --id UUID --version VERSION [--title TEXT] [--folder NAME] [--content TEXT] [--format text|markdown]
      note append --id UUID --version VERSION --content TEXT [--format text|markdown]

      list list [--query TEXT] [--group NAME] [--archived true|false] [--limit N] [--offset N]
      list get --name NAME
      list create --name NAME [--group NAME]
      list rename --name NAME --to NAME
      list move --name NAME (--group NAME|--clear-group)
      list archive|unarchive|delete --name NAME
      group list
      group get --name NAME
      group create --name NAME
      group rename --name NAME --to NAME
      group dissolve --name NAME
      section list --list NAME
      section get --id ID
      section create --list NAME --title TEXT
      section rename --id ID --title TEXT
      section move --id ID --list NAME
      section delete --id ID

    task add/update 还支持：--reminder ISO8601（绝对提醒时间）或 --reminder-offsets 0,-10（准时/提前分钟）。
    --repeat never|daily|weekly|monthly|yearly|weekdays|weekends；--repeat-interval N、--repeat-weekdays 2,4、--repeat-until DATE、--repeat-count N。
    task update 使用 --clear-reminder / --clear-repeat 清除；task list 支持 --from / --to（含结束当天）。
    --content-file PATH 可替代 --content，UTF-8 文本；PATH 为 - 时读取标准输入。
    笔记正文默认 --format text；--format markdown 解析标题、列表、行内样式、代码块和表格，文件扩展名不决定格式。
    --format 须与正文一起提供；note get 的 content 为纯文本投影，不含格式标记。
    --date 是安排日期，--due 是截止日期。待办和笔记的版本从各自 get 返回值取得。
    group 是侧边栏清单分组；section 是清单内任务分组，--section 使用 section list 返回的 ID。
    删除清单把任务移回收集箱；解散 group 或删除 section 保留内容并移出该分组。
    通用选项：--json（单行 JSON）、--app PATH（指定 App）、--timeout SECONDS（默认 20）。
    App 未运行时会在后台启动。待办/笔记写入返回 ID、版本及打开链接；分类命令返回对应元数据或移除结果。
    """

    static func validateContentFormat(_ arguments: [String: String]) throws {
        guard let format = arguments["format"] else { return }
        guard ["text", "markdown"].contains(format) else {
            throw AutomationFailure.argument("--format 可选 text、markdown。")
        }
        guard arguments["content"] != nil else {
            throw AutomationFailure.argument("--format 须与 --content 或 --content-file 一起使用。")
        }
    }

    static func parse(_ tokens: [String], readContent: (String) throws -> String) throws -> Self {
        var invocation = Self(), words: [String] = [], values: [String: String] = [:]
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if token == "--help" || token == "-h" { return invocation }
            if !token.hasPrefix("--") { words.append(token); index += 1; continue }
            let key = String(token.dropFirst(2))
            guard values[key] == nil else { throw AutomationFailure.argument("选项重复：\(token)") }
            if ["json", "clear-date", "clear-due", "clear-section", "clear-group", "clear-reminder", "clear-repeat"].contains(key) { values[key] = "true"; index += 1; continue }
            guard index + 1 < tokens.count, !tokens[index + 1].hasPrefix("--") else {
                throw AutomationFailure.argument("\(token) 缺少值。")
            }
            values[key] = tokens[index + 1]; index += 2
        }
        if words.isEmpty { return invocation }
        let operation = words.joined(separator: ".")
        guard let allowed = options[operation] else { throw AutomationFailure.argument("未知命令：\(words.joined(separator: " "))。请运行 --help。") }
        let global: Set<String> = ["json", "app", "timeout", "content-file"]
        for key in values.keys where !allowed.contains(key) && !global.contains(key) {
            throw AutomationFailure.argument("\(operation) 不支持 --\(key)。")
        }
        invocation.json = values.removeValue(forKey: "json") != nil
        invocation.appPath = values.removeValue(forKey: "app")
        if let raw = values.removeValue(forKey: "timeout") {
            guard let seconds = Double(raw), seconds.isFinite, seconds > 0, seconds <= 120 else {
                throw AutomationFailure.argument("--timeout 须在 0 到 120 秒之间。")
            }
            invocation.timeout = seconds
        }
        if let file = values.removeValue(forKey: "content-file") {
            guard allowed.contains("content"), values["content"] == nil else {
                throw AutomationFailure.argument("--content-file 只用于正文写入，且不能与 --content 同时使用。")
            }
            values["content"] = try readContent(file)
        }
        try validateContentFormat(values)
        var required: [String] = []
        if ["memory.add", "memory.update"].contains(operation) { required.append("content") }
        if operation == "schedule.add" { required += ["content", "at"] }
        if ["task.add", "section.create", "section.rename"].contains(operation) { required.append("title") }
        if operation.hasPrefix("list.") && operation != "list.list"
            || operation.hasPrefix("group.") && operation != "group.list" { required.append("name") }
        if operation == "list.rename" || operation == "group.rename" { required.append("to") }
        if ["section.list", "section.create", "section.move"].contains(operation) { required.append("list") }
        if ["section.get", "section.rename", "section.move", "section.delete"].contains(operation) { required.append("id") }
        for key in required where values[key]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            throw AutomationFailure.argument("请提供非空 --\(key)。")
        }
        if ["task.get", "task.update", "task.complete", "task.reopen", "task.trash", "note.get", "note.update", "note.append", "meeting.get", "operation.undo", "memory.update", "memory.delete", "schedule.get", "schedule.update", "schedule.delete", "schedule.run"].contains(operation) {
            guard let id = values["id"], UUID(uuidString: id) != nil else { throw AutomationFailure.argument("请提供有效的 --id UUID。") }
        }
        if ["task.update", "task.complete", "task.reopen", "note.update", "note.append", "memory.update", "memory.delete", "schedule.update", "schedule.delete"].contains(operation), values["version"] == nil {
            throw AutomationFailure.argument("请先读取最新记录，再传入其 --version。")
        }
        if operation.hasSuffix(".update"), Set(values.keys).subtracting(["id", "version"]).isEmpty {
            throw AutomationFailure.argument("请至少提供一个要修改的字段。")
        }
        if operation == "note.append", values["content"]?.isEmpty != false { throw AutomationFailure.argument("追加内容不能为空。") }
        for (field, clear) in [("date", "clear-date"), ("due", "clear-due"), ("section", "clear-section"), ("group", "clear-group"), ("reminder", "clear-reminder"), ("repeat", "clear-repeat")] where values[field] != nil && values[clear] != nil {
            throw AutomationFailure.argument("--\(field) 与 --\(clear) 不能同时使用。")
        }
        if operation == "list.move", values["group"] == nil && values["clear-group"] == nil {
            throw AutomationFailure.argument("请提供 --group 或 --clear-group。")
        }
        invocation.request = AutomationRequest(operation: operation, arguments: values,
            expiresAt: Date().addingTimeInterval(invocation.timeout))
        return invocation
    }
}
