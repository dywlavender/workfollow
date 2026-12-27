import AppKit
import Combine

enum TipTapFormattingToolbarPreference {
    static let taskDetail = "tasks.inspector.formatToolbar"
    static let floatingTask = "tasks.floating.formatToolbar"
    static let summary = "summary.editor.formatToolbar"
    static let note = "notes.reading.toolbar"
    static let floatingNote = "notes.floating.toolbar"

    static func toggle(_ key: String, defaultVisible: Bool = true) {
        let defaults = UserDefaults.standard
        defaults.set(!(defaults.object(forKey: key) as? Bool ?? defaultVisible), forKey: key)
    }

    static func matches(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift]
            && event.charactersIgnoringModifiers?.lowercased() == "t"
    }
}

enum TipTapFormattingColorAxis: String {
    case ink, highlight

    var title: String { self == .ink ? "文字颜色" : "背景高亮" }
    var symbol: String { self == .ink ? "character" : "highlighter" }
}

struct TipTapFormattingColor: Decodable, Equatable {
    var tone: String? = nil
    var hex: String? = nil

    var payload: [String: String] {
        if let tone { return ["tone": tone] }
        if let hex { return ["hex": hex] }
        return [:]
    }
}

struct TipTapFormattingThemeColor: Decodable, Equatable, Identifiable {
    var id: String
    var title: String
    var ink: String
    var highlight: String

    func hex(for axis: TipTapFormattingColorAxis) -> String { axis == .ink ? ink : highlight }
}

struct TipTapFormattingSnapshot: Decodable, Equatable {
    var paragraph = "paragraph"
    var canSetParagraph = false
    var inlineEditable = false
    var active: Set<String> = []
    var ink: TipTapFormattingColor?
    var highlight: TipTapFormattingColor?
    var alignment: String?
    var canIndent = false
    var canUndo = false
    var canRedo = false

    /// 切换文档时的中性就绪态：避免在新文档首帧回传前的几十毫秒里整条样式栏闪灰。
    static let transitional = TipTapFormattingSnapshot(
        paragraph: "paragraph",
        canSetParagraph: true,
        inlineEditable: true,
        alignment: "left",
        canIndent: true
    )

    func color(for axis: TipTapFormattingColorAxis) -> TipTapFormattingColor? { axis == .ink ? ink : highlight }
}

@MainActor
final class TipTapFormattingState: ObservableObject {
    @Published private(set) var snapshot = TipTapFormattingSnapshot()
    @Published private(set) var palette: [TipTapFormattingThemeColor] = []
    private(set) var documentID: UUID?

    func receive(_ body: [String: Any], for id: UUID) {
        if let state = body["state"], let next = Self.decode(TipTapFormattingSnapshot.self, from: state),
           documentID != id || snapshot != next {
            documentID = id
            snapshot = next
        }
        if let colors = body["palette"], let next = Self.decode([TipTapFormattingThemeColor].self, from: colors),
           palette != next {
            palette = next
        }
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, from value: Any) -> Value? {
        guard let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

@MainActor
final class TipTapRecentFormattingColors: ObservableObject {
    static let shared = TipTapRecentFormattingColors()
    private static let key = "notes.editor.recentColors"
    private let defaults: UserDefaults
    @Published private(set) var items: [[String: String]]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = defaults.array(forKey: Self.key) as? [[String: String]] ?? []
    }

    func defaultColor(for axis: TipTapFormattingColorAxis) -> TipTapFormattingColor {
        // The editor's adaptive yellow is named amber (姜黄).
        colors(for: axis).first ?? .init(tone: axis == .ink ? "red" : "amber")
    }

    func remember(_ body: [String: Any]) {
        guard let item = (body["items"] as? [[String: String]])?.first,
              let raw = item["axis"], let axis = TipTapFormattingColorAxis(rawValue: raw) else { return }
        record(.init(tone: item["tone"], hex: item["hex"]), for: axis)
    }

    func record(_ choice: TipTapFormattingColor, for axis: TipTapFormattingColorAxis) {
        var item = choice.payload
        guard !item.isEmpty else { return }
        item["axis"] = axis.rawValue
        // Keep six per palette, so picking many ink colors never evicts the last highlight.
        var next = [item] + items.filter { $0 != item }
        let sameAxis = next.indices.filter { next[$0]["axis"] == axis.rawValue }
        for index in sameAxis.dropFirst(6).reversed() { next.remove(at: index) }
        guard items != next else { return }
        items = next
        defaults.set(next, forKey: Self.key)
    }

    func colors(for axis: TipTapFormattingColorAxis) -> [TipTapFormattingColor] {
        items.filter { $0["axis"] == axis.rawValue }.prefix(6).map {
            TipTapFormattingColor(tone: $0["tone"], hex: $0["hex"])
        }
    }
}

enum TipTapFormattingAction {
    case undo, redo, clear, link
    case mark(String)
    case paragraph(String)
    case align(String)
    case indent(Int)
    case insert(String)
    case color(TipTapFormattingColorAxis, TipTapFormattingColor?)
    case panel(Bool)

    var focusesBody: Bool {
        if case .panel(false) = self { return false }
        return true
    }

    @MainActor
    func packet(token: String) -> [String: Any] {
        var packet: [String: Any]
        switch self {
        case .undo: packet = ["action": "undo"]
        case .redo: packet = ["action": "redo"]
        case .clear: packet = ["action": "clear"]
        case .link: packet = ["action": "link"]
        case .mark(let value): packet = ["action": "mark", "value": value]
        case .paragraph(let value): packet = ["action": "paragraph", "value": value]
        case .align(let value): packet = ["action": "align", "value": value]
        case .indent(let value): packet = ["action": "indent", "value": value]
        case .insert(let value): packet = ["action": "insert", "value": value]
        case .panel(let open): packet = ["action": "panel", "value": open]
        case .color(let axis, let choice):
            packet = ["action": "color", "axis": axis.rawValue, "choice": choice.map { $0.payload as Any } ?? NSNull()]
        }
        packet["token"] = token
        return packet
    }
}
