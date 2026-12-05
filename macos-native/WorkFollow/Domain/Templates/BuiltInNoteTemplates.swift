import Foundation

enum BuiltInNoteTemplates {
    private typealias Node = TipTapNoteNode

    static let weeklyWorkID = UUID(uuidString: "30000000-0000-4000-8000-000000000007")!
    static let nextWeeklyWorkID = UUID(uuidString: "30000000-0000-4000-8000-000000000008")!

    static var all: [TaskTemplate] {
        [weeklyWork(), nextWeeklyWork(), meetingNotes, weeklyReport, dailyLog, readingNotes, projectRetrospective, technicalDesign]
    }

    static func resolve(_ template: TaskTemplate, now: Date = Date()) -> TaskTemplate {
        switch template.id {
        case weeklyWorkID: weeklyWork(for: now)
        case nextWeeklyWorkID: nextWeeklyWork(for: now)
        default: template
        }
    }

    private static let createdAt = Date(timeIntervalSince1970: 1_704_067_200)

    static func weeklyWork(for date: Date = Date()) -> TaskTemplate {
        makeWeeklyWork(id: weeklyWorkID, name: "每周工作", weekOffset: 0, for: date)
    }

    static func nextWeeklyWork(for date: Date = Date()) -> TaskTemplate {
        makeWeeklyWork(id: nextWeeklyWorkID, name: "每周工作（下周）", weekOffset: 1, for: date)
    }

    private static func makeWeeklyWork(id: UUID, name: String, weekOffset: Int, for date: Date) -> TaskTemplate {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "zh_CN")
        calendar.firstWeekday = 2 // 周一为每周第一天
        let startOfDay = calendar.startOfDay(for: date)
        let weekday = calendar.component(.weekday, from: startOfDay)
        let offsetToMonday = (weekday - 2 + 7) % 7
        let monday = calendar.date(byAdding: .day, value: -offsetToMonday + weekOffset * 7, to: startOfDay) ?? startOfDay
        let sunday = calendar.date(byAdding: .day, value: 6, to: monday) ?? monday

        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年MM月dd日"

        let dayNames = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
        let title = "\(formatter.string(from: monday)) - \(formatter.string(from: sunday)) 每周工作"
        var blocks: [Node] = []
        for index in 0..<7 {
            let day = calendar.date(byAdding: .day, value: index, to: monday) ?? monday
            blocks.append(heading("\(formatter.string(from: day)) \(dayNames[index])", level: 1))
            blocks.append(paragraph(""))
            blocks.append(paragraph(""))
            blocks.append(paragraph(""))
        }
        let root = Node(type: "doc", content: [Node(type: "noteTitle", content: [.text(title)])] + blocks)
        return TaskTemplate(id: id, name: name, title: title,
                            document: root.nativeBody(), createdAt: createdAt, kind: "note")
    }

    private static var meetingNotes: TaskTemplate {
        template("000001", "会议纪要", blocks: [
            callout("note", "会议信息", "背景、时间与参会人"),
            heading("议程"),
            checklist("确认议题与目标", "记录讨论中的关键问题"),
            heading("结论"),
            paragraph("写下已确定的结论和待确认的问题。"),
            heading("行动项"),
            table([["待办", "负责人", "截止时间"], ["", "", ""]]),
        ])
    }

    private static var weeklyReport: TaskTemplate {
        template("000004", "周报", blocks: [
            heading("本周进展"),
            checklist("记录关键产出", "核对里程碑"),
            heading("关键指标"),
            table([["指标", "本周", "变化"], ["", "", ""]]),
            callout("tip", "下周计划", "列出优先事项、风险和需要的支持。"),
        ])
    }

    private static var dailyLog: TaskTemplate {
        template("000002", "每日记录", blocks: [
            heading("今日完成"), checklist("列出今天完成的事"),
            heading("值得记录的事"), paragraph("今天发生了哪些美好或值得关注的事？"),
            heading("问题与感想"), paragraph("遇到了哪些问题？有什么感想或总结？"),
        ])
    }

    private static var projectRetrospective: TaskTemplate {
        template("000003", "项目复盘", blocks: [
            callout("note", "项目概况", "目标、范围与最终结果"),
            heading("指标回顾"),
            table([["目标", "实际", "差异"], ["", "", ""]]),
            heading("经验与改进"),
            paragraph("记录值得延续的做法和需要改进的地方。"),
            heading("后续行动"),
            checklist("确定改进项、负责人和复盘时间"),
        ])
    }

    private static var readingNotes: TaskTemplate {
        template("000005", "读书笔记", title: "书名（作者）", blocks: [
            callout("note", "资料信息", "书名、作者、出处与阅读日期"),
            heading("核心摘录"),
            Node(type: "blockquote", content: [paragraph("选一段原文并注明页码或链接。")]),
            heading("我的思考"),
            paragraph(""),
            heading("行动"),
            checklist("记录读完后想做的一件事"),
        ])
    }

    private static var technicalDesign: TaskTemplate {
        template("000006", "技术方案设计", blocks: [
            callout("important", "方案概览", "目标、约束与成功标准"),
            heading("架构"),
            Node(type: "codeBlock", attrs: ["language": .string("mermaid")],
                 content: [.text("flowchart LR\n  Input[输入] --> Service[处理]\n  Service --> Output[输出]")]),
            heading("备选方案"),
            Node(type: "toggle", attrs: ["label": .string("展开方案对比")], content: [
                table([["方案", "优势", "代价"], ["方案 A", "", ""], ["方案 B", "", ""]]),
            ]),
            heading("实现片段"),
            Node(type: "codeBlock", attrs: ["language": .string("swift"), "filename": .string("Design.swift")],
                 content: [.text("struct Design {\n    let goal: String\n}")]),
        ])
    }

    private static func template(_ suffix: String, _ name: String, title: String? = nil,
                                 blocks: [Node]) -> TaskTemplate {
        let title = title ?? name
        let root = Node(type: "doc", content: [Node(type: "noteTitle", content: [.text(title)])] + blocks)
        return TaskTemplate(id: UUID(uuidString: "30000000-0000-4000-8000-000000" + suffix)!,
                            name: name, title: title, document: root.nativeBody(), createdAt: createdAt, kind: "note")
    }

    private static func paragraph(_ text: String) -> Node {
        Node(type: "paragraph", content: text.isEmpty ? nil : [.text(text)])
    }

    private static func heading(_ text: String, level: Int = 2) -> Node {
        Node(type: "heading", attrs: ["level": .number(Double(level))], content: [.text(text)])
    }

    private static func callout(_ kind: String, _ title: String, _ text: String) -> Node {
        Node(type: "callout", attrs: ["kind": .string(kind), "title": .string(title)], content: [paragraph(text)])
    }

    private static func checklist(_ items: String...) -> Node {
        Node(type: "taskList", content: items.map { text in
            Node(type: "taskItem", attrs: ["checked": .bool(false)], content: [paragraph(text)])
        })
    }

    private static func table(_ rows: [[String]]) -> Node {
        Node(type: "table", content: rows.enumerated().map { index, row in
            Node(type: "tableRow", content: row.map { text in
                Node(type: index == 0 ? "tableHeader" : "tableCell", content: [paragraph(text)])
            })
        })
    }
}
