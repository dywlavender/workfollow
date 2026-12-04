import Foundation

enum DocumentMarkCodec {
    struct Mark {
        var type: String
        var value: String?
    }

    enum Failure: Error { case unsupportedMark }

    static func encodeMark(_ mark: DocumentMark) -> Mark {
        switch mark {
        case .bold: .init(type: "bold")
        case .italic: .init(type: "italic")
        case .underline: .init(type: "underline")
        case .highlight: .init(type: "highlight")
        case .strikethrough: .init(type: "strikethrough")
        case .code: .init(type: "code")
        case .link(let url): .init(type: "link", value: url)
        case .muted: .init(type: "muted")
        case .caption: .init(type: "caption")
        case .symbol(let symbol): .init(type: "symbol", value: symbol.rawValue)
        case .ink(let ink): .init(type: "ink", value: ink.token)
        case .textColor(let value): .init(type: "textColor", value: value)
        case .highlightColor(let value): .init(type: "highlightColor", value: value)
        }
    }
    static func decodeMark(_ mark: Mark) throws -> DocumentMark {
        switch mark.type {
        case "bold": return .bold
        case "italic": return .italic
        case "underline": return .underline
        case "highlight": return .highlight
        case "strikethrough": return .strikethrough
        case "code": return .code
        case "link": return .link(mark.value ?? "")
        case "muted": return .muted
        case "caption": return .caption
        case "symbol":
            guard let value = mark.value.flatMap(DocumentInlineSymbol.init(rawValue:)) else { throw Failure.unsupportedMark }
            return .symbol(value)
        case "ink":
            guard let value = mark.value.flatMap(DocumentInk.init(token:)) else { throw Failure.unsupportedMark }
            return .ink(value)
        case "textColor": return .textColor(mark.value ?? "")
        case "highlightColor": return .highlightColor(mark.value ?? "")
        default: throw Failure.unsupportedMark
        }
    }
}
