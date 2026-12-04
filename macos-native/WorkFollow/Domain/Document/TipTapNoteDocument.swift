import Foundation

struct TipTapNoteNode: Codable, Equatable {
    struct Mark: Codable, Equatable {
        var type: String
        var attrs: [String: JSONValue]? = nil
    }

    var type: String
    var attrs: [String: JSONValue]? = nil
    var content: [Self]? = nil
    var text: String? = nil
    var marks: [Mark]? = nil

    var children: [Self] { content ?? [] }
    var bodyChildren: ArraySlice<Self> {
        children.dropFirst(children.first?.type == "noteTitle" ? 1 : 0)
    }
    var string: String {
        switch type {
        case "text": text ?? ""
        case "hardBreak": "\n"
        case "mathInline", "mathBlock": attrs?["latex"]?.stringValue ?? ""
        case "wikiLink", "bookmark":
            attrs?["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? attrs?["href"]?.stringValue ?? ""
        case "fileCard": attrs?["name"]?.stringValue ?? ""
        case "dateChip": attrs?["date"]?.stringValue ?? ""
        case "inlineTag": attrs?["name"]?.stringValue.map { "#" + $0 } ?? ""
        case "columns", "column": children.map(\.string).joined(separator: "\n")
        case "imageBlock", "inlineImage", "legacyAsset": children.isEmpty ? attrs?["alt"]?.stringValue ?? "" : children.map(\.string).joined()
        default: children.map(\.string).joined()
        }
    }

    var id: UUID? { attrs?["id"]?.stringValue.flatMap(UUID.init(uuidString:)) }
    var title: String { children.first?.string.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }

    var inlineTagNames: Set<String> {
        var names: Set<String> = []
        func visit(_ node: Self) {
            if node.type == "inlineTag", let name = node.attrs?["name"]?.stringValue.flatMap(TaskTag.normalizedName) {
                names.insert(name)
            }
            node.children.forEach(visit)
        }
        visit(self)
        return names
    }

    static func text(_ value: String, marks: [Mark] = []) -> Self {
        .init(type: "text", text: value, marks: marks.isEmpty ? nil : marks)
    }

    static func payload<T: Encodable>(_ value: T?) -> JSONValue? {
        guard let value, let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    func payload<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        guard let value = attrs?[key], let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static let markNames = ["strike": "strikethrough", "textStyle": "textColor"]

    private var nativeMarks: Set<DocumentMark> {
        Set((marks ?? []).flatMap { mark -> [DocumentMark] in
            if mark.type == "legacyStyle" {
                return (mark.attrs?["values"]?.objectValue ?? [:]).compactMap { key, value in
                    try? DocumentMarkCodec.decodeMark(.init(type: key, value: value.stringValue))
                }
            }
            let value = mark.attrs?["href"]?.stringValue ?? mark.attrs?["color"]?.stringValue
            let type = mark.type == "highlight" && value != nil ? "highlightColor" : Self.markNames[mark.type] ?? mark.type
            return (try? DocumentMarkCodec.decodeMark(.init(type: type, value: value))).map { [$0] } ?? []
        })
    }

    var nativeImage: NativeAttachment? {
        guard let src = attrs?["src"]?.stringValue, !src.isEmpty else { return nil }
        let storedName = if let url = URL(string: src), url.scheme == "workfollow-note-asset" { url.lastPathComponent } else { src }
        let alt = attrs?["alt"]?.stringValue
        return NativeAttachment(id: id ?? UUID(), name: alt?.isEmpty == false ? alt! : "图片", storedName: storedName,
            displayWidth: attrs?["width"]?.doubleValue, displayHeight: attrs?["height"]?.doubleValue,
            imageCaption: type == "imageBlock" ? children.map(\.string).joined() : attrs?["caption"]?.stringValue,
            imageRatio: attrs?["ratio"]?.doubleValue)
    }

    private var runs: [DocumentRun] {
        switch type {
        case "text", "hardBreak", "dateChip", "inlineTag": [DocumentRun(text: string, marks: nativeMarks)]
        case "mathInline", "mathBlock":
            [DocumentRun(text: string, marks: nativeMarks, formula: NativeFormula(id: id ?? UUID(), latex: string))]
        case "imageBlock", "inlineImage":
            [DocumentRun(text: string, marks: nativeMarks, attachment: nativeImage)]
        case "wikiLink", "bookmark":
            [DocumentRun(text: string, marks: nativeMarks.union(
                attrs?["href"]?.stringValue.map { [.link($0)] } ?? []))]
        case "fileCard":
            [DocumentRun(text: string, attachment: attrs?["storedName"]?.stringValue.map {
                NativeAttachment(id: id ?? UUID(), name: string, storedName: $0)
            })]
        case "legacyAsset":
            [DocumentRun(text: string, marks: nativeMarks, attachment: payload(NativeAttachment.self, "asset"),
                         diagram: payload(NativeDiagram.self, "drawing"))]
        default: children.flatMap(\.runs)
        }
    }

    private func row(_ kind: DocumentBlockKind, depth: Int, start: Int? = nil) -> DocumentBlock {
        DocumentBlock(id: id ?? UUID(), kind: kind, runs: runs, indentLevel: attrs?["nativeIndent"]?.intValue ?? depth,
            listStart: start, align: attrs?["align"]?.stringValue.flatMap(DocumentAlignment.init(rawValue:)),
            bodySize: attrs?["bodySize"]?.stringValue.flatMap(DocumentBodySize.init(rawValue:)),
            checklist: payload(ChecklistItemMeta.self, "legacyChecklist"))
    }

    var nativeTitle: DocumentBlock { children.first?.row(.heading(1), depth: 0) ?? DocumentBlock(kind: .heading(1)) }

    func nativeBody() -> NativeDocument {
        NativeDocument(blocks: bodyChildren.flatMap(\.nativeRows), noteBlocks: self)
    }

    var nativeRows: [DocumentBlock] { rows(depth: 0) }

    func updatingChecklistItems(_ updates: [UUID: DocumentBlock]) -> Self {
        guard !updates.isEmpty else { return self }
        var node = self
        if type == "taskItem", let paragraph = children.first, let id = paragraph.id,
           let update = updates[id], case .checklist(let checked) = update.kind {
            var attributes = attrs ?? [:]
            attributes["checked"] = .bool(checked)
            node.attrs = attributes
            var first = paragraph
            var paragraphAttributes = paragraph.attrs ?? [:]
            paragraphAttributes["legacyChecklist"] = Self.payload(update.checklist) ?? .null
            first.attrs = paragraphAttributes
            node.content = [first] + children.dropFirst().map { $0.updatingChecklistItems(updates) }
        } else if let content {
            node.content = content.map { $0.updatingChecklistItems(updates) }
        }
        return node
    }

    private func rows(depth: Int, quote: Bool = false) -> [DocumentBlock] {
        switch type {
        case "columns", "column": return children.flatMap { $0.rows(depth: depth, quote: quote) }
        case "heading": return [row(.heading(attrs?["level"]?.intValue ?? 1), depth: depth)]
        case "horizontalRule": return [row(.divider, depth: depth)]
        case "codeBlock":
            let group = id ?? UUID()
            let oldIDs = attrs?["legacyLineIDs"]?.arrayValue ?? []
            return string.components(separatedBy: "\n").enumerated().map { index, line in
                let oldID = index < oldIDs.count ? oldIDs[index].stringValue.flatMap(UUID.init(uuidString:)) : nil
                return DocumentBlock(id: oldID ?? (index == 0 ? group : UUID()), kind: .code,
                    runs: [DocumentRun(text: line)], indentLevel: depth,
                    code: DocumentCodeMetadata(groupID: group, language: attrs?["language"]?.stringValue))
            }
        case "blockquote", "callout", "toggle":
            var rows: [DocumentBlock] = []
            if type == "callout" {
                let marker = attrs?["kind"]?.stringValue?.uppercased() ?? "NOTE"
                let title = attrs?["title"]?.stringValue ?? ""
                rows.append(DocumentBlock(id: id ?? UUID(), kind: .quote,
                    runs: [DocumentRun(text: "[!\(marker)]" + (title.isEmpty ? "" : " " + title))]))
            } else if type == "toggle" {
                rows.append(DocumentBlock(id: id ?? UUID(), kind: .paragraph,
                                          runs: [DocumentRun(text: attrs?["label"]?.stringValue ?? "折叠内容")]))
            }
            rows.append(contentsOf: children.flatMap { $0.rows(depth: depth, quote: type != "toggle") })
            return rows
        case "bulletList", "orderedList", "taskList":
            return children.enumerated().flatMap { index, item -> [DocumentBlock] in
                guard let first = item.children.first else { return [] }
                let kind: DocumentBlockKind = switch type {
                case "orderedList": .ordered
                case "taskList": .checklist(item.attrs?["checked"]?.boolValue == true)
                default: .bullet
                }
                let start = index == 0 && kind == .ordered ? attrs?["start"]?.intValue : nil
                return [first.row(kind, depth: depth, start: start)] +
                    item.children.dropFirst().flatMap { $0.rows(depth: depth + 1) }
            }
        case "table":
            let cells = children.map(\.children)
            let styled = cells.map { $0.map(\.runs) }
            let values = styled.map { $0.map { $0.map(\.text).joined() } }
            let columns = cells.first?.map { $0.attrs?["align"]?.stringValue ?? "left" }
            let table = NativeTable(id: id ?? UUID(), rows: values, alignments: columns, formattedRows: styled)
            let text = values.map { $0.joined(separator: " | ") }.joined(separator: "\n")
            return [DocumentBlock(id: table.id, kind: .paragraph, runs: [DocumentRun(text: text, table: table)])]
        default: return [row(quote ? .quote : .paragraph, depth: depth)]
        }
    }
}
