import Foundation

/// Converts the legacy native projection once, when a note is opened.
enum LegacyQuillToTipTapMigrator {
    private typealias Node = TipTapNoteNode
    static let comparisonPageSource = "workfollow-markdown-source"

    static func importedMarkdown(_ doc: TipTapNoteNode) -> String? {
        guard let block = doc.children.dropFirst().first,
              block.attrs?["language"]?.stringValue == comparisonPageSource else { return nil }
        return block.string
    }

    static func document(for note: Note) throws -> TipTapNoteNode {
        let native = try note.document.materialized()
        if let doc = native.noteBlocks {
            if doc.children.first?.type != "noteTitle" {
                let heading = note.titleHeading.map(note.headingWithCurrentTitle)
                    ?? DocumentBlock(id: note.id, kind: .heading(1), runs: [DocumentRun(text: note.title)])
                let title = Node(type: "noteTitle", attrs: attributes(heading), content: inline(heading.runs))
                return .init(type: "doc", content: [title] + doc.bodyChildren)
            }
            guard doc.title != note.title, var titleNode = doc.children.first else { return doc }
            // A CLI rename updates the title field without writing the body.
            titleNode.content = note.title.isEmpty ? nil : [.text(note.title)]
            return .init(type: "doc", content: [titleNode] + doc.children.dropFirst())
        }
        var rows = native.blocks
        let first = rows.first
        let heading: DocumentBlock
        if let first, note.usesBodyHeadingAsTitle(first),
           note.titleHeading?.id == first.id || note.title.isEmpty || first.plainText == note.title {
            rows.removeFirst()
            heading = note.title.isEmpty ? first : note.headingWithCurrentTitle(first)
        } else {
            heading = note.titleHeading.map(note.headingWithCurrentTitle)
                ?? DocumentBlock(id: note.id, kind: .heading(1), runs: [DocumentRun(text: note.title)])
        }
        let title = Node(type: "noteTitle", attrs: attributes(heading), content: inline(heading.runs))
        return .init(type: "doc", content: [title] + body(from: rows))
    }

    static func compactDocument(_ document: NativeDocument) throws -> TipTapNoteNode {
        let native = try document.materialized()
        if let saved = native.noteBlocks {
            return .init(type: "doc", content: Array(saved.bodyChildren))
        }
        return .init(type: "doc", content: body(from: native.blocks))
    }

    static func body(from rows: [DocumentBlock]) -> [TipTapNoteNode] {
        var cursor = 0
        var body: [Node] = []
        while cursor < rows.count {
            let row = rows[cursor]
            if listType(row.kind) != nil {
                body.append(list(rows, cursor: &cursor))
            } else if row.kind == .code {
                var lines = [row]
                cursor += 1
                while cursor < rows.count, rows[cursor].kind == .code,
                      rows[cursor].code?.groupID == row.code?.groupID {
                    lines.append(rows[cursor])
                    cursor += 1
                }
                let text = lines.map(\.plainText).joined(separator: "\n")
                let language = row.code?.language ?? (text.contains("<!-- slide -->") ? "carousel" : "")
                body.append(.init(type: "codeBlock", attrs: [
                    "id": .string(row.code?.groupID.uuidString ?? row.id.uuidString),
                    "language": .string(language),
                    "legacyLineIDs": .array(lines.map { .string($0.id.uuidString) })
                ], content: text.isEmpty ? nil : [.text(text)]))
            } else if row.kind == .quote {
                var content: [Node] = []
                let marker = alert(row)
                cursor += 1
                if let marker {
                    if let firstParagraph = marker.firstParagraph { content.append(firstParagraph) }
                } else { content.append(paragraph(row)) }
                while cursor < rows.count, rows[cursor].kind == .quote, alert(rows[cursor]) == nil {
                    content.append(paragraph(rows[cursor]))
                    cursor += 1
                }
                var attrs: [String: JSONValue] = [:]
                if let marker { attrs = ["id": .string(row.id.uuidString), "kind": .string(marker.kind)] }
                body.append(.init(type: marker == nil ? "blockquote" : "callout", attrs: attrs,
                                  content: content.isEmpty ? [Node(type: "paragraph")] : content))
            } else {
                body.append(block(row))
                cursor += 1
            }
        }
        return body.isEmpty ? [Node(type: "paragraph")] : body
    }

    private static func attributes(_ row: DocumentBlock) -> [String: JSONValue] {
        var attrs: [String: JSONValue] = ["id": .string(row.id.uuidString)]
        if row.indentLevel > 0 { attrs["nativeIndent"] = .number(Double(row.indentLevel)) }
        if let value = row.align { attrs["align"] = .string(value.rawValue) }
        if let value = row.bodySize { attrs["bodySize"] = .string(value.rawValue) }
        attrs["legacyChecklist"] = Node.payload(row.checklist)
        return attrs
    }

    private static func paragraph(_ row: DocumentBlock, text: String? = nil) -> Node {
        .init(type: "paragraph", attrs: attributes(row), content: inline(text.map { [DocumentRun(text: $0)] } ?? row.runs))
    }

    private static func block(_ row: DocumentBlock) -> Node {
        switch row.kind {
        case .heading(let level):
            var attrs = attributes(row)
            attrs["level"] = .number(Double(level))
            return .init(type: "heading", attrs: attrs, content: inline(row.runs))
        case .divider: return .init(type: "horizontalRule", attrs: attributes(row))
        default: break
        }
        if row.runs.count == 1, let run = row.runs.first {
            if let table = run.table {
                return .init(type: "table", attrs: ["id": .string(table.id.uuidString)], content:
                    table.rows.enumerated().map { r, cells in
                        Node(type: "tableRow", content: cells.enumerated().map { c, text in
                            let alignment = table.alignments.flatMap { $0.indices.contains(c) ? $0[c] : nil } ?? "left"
                            let formatted = table.formattedRows.flatMap { rows in
                                rows.indices.contains(r) && rows[r].indices.contains(c) ? rows[r][c] : nil
                            }
                            return Node(type: r == 0 ? "tableHeader" : "tableCell", attrs: ["align": .string(alignment)],
                                content: [Node(type: "paragraph", content: inline(formatted ?? [DocumentRun(text: text)]))])
                        })
                    })
            }
            if let file = run.attachment, image(file) {
                let caption = file.imageCaption ?? ""
                return .init(type: "imageBlock", attrs: imageAttributes(file, alt: run.text),
                             content: caption.isEmpty ? nil : [.text(caption)])
            }
        }
        return paragraph(row)
    }

    private static func listType(_ kind: DocumentBlockKind) -> String? {
        switch kind {
        case .bullet: "bulletList"
        case .ordered: "orderedList"
        case .checklist: "taskList"
        default: nil
        }
    }

    private static func list(_ rows: [DocumentBlock], cursor: inout Int) -> Node {
        let first = rows[cursor]
        let listName = listType(first.kind)!
        let depth = first.indentLevel
        var items: [Node] = []
        while cursor < rows.count, listType(rows[cursor].kind) == listName, rows[cursor].indentLevel == depth {
            let row = rows[cursor]
            cursor += 1
            var content = [paragraph(row)]
            while cursor < rows.count, rows[cursor].indentLevel > depth, listType(rows[cursor].kind) != nil {
                content.append(list(rows, cursor: &cursor))
            }
            if case .checklist(let checked) = row.kind {
                items.append(.init(type: "taskItem", attrs: ["checked": .bool(checked)], content: content))
            } else {
                items.append(.init(type: "listItem", content: content))
            }
        }
        return .init(type: listName, attrs: first.listStart.map { ["start": .number(Double($0))] }, content: items)
    }

    private static func alert(_ row: DocumentBlock) -> (kind: String, firstParagraph: Node?)? {
        guard let firstRun = row.runs.first else { return nil }
        let trimmedLeading = firstRun.text.drop(while: { $0 == " " || $0 == "\t" })
        let prefixes = ["[!NOTE]", "[!TIP]", "[!IMPORTANT]", "[!WARNING]", "[!CAUTION]"]
        let upper = trimmedLeading.uppercased()
        guard let matched = prefixes.first(where: { upper.hasPrefix($0) }) else { return nil }
        let afterMarker = trimmedLeading.dropFirst(matched.count)
        let remainder: Substring
        if afterMarker.isEmpty {
            remainder = ""
        } else if afterMarker.first == "\n" {
            remainder = afterMarker.dropFirst()
        } else if afterMarker.first == "\r" {
            let next = afterMarker.dropFirst()
            remainder = next.first == "\n" ? next.dropFirst() : next
        } else if afterMarker.first == " " || afterMarker.first == "\t" {
            remainder = afterMarker.drop(while: { $0 == " " || $0 == "\t" })
        } else {
            return nil
        }
        let kind = String(matched.dropFirst(2).dropLast()).lowercased()
        var runs = Array(row.runs.dropFirst())
        if !remainder.isEmpty {
            var updated = firstRun
            updated.text = String(remainder)
            runs.insert(updated, at: 0)
        }
        let firstParagraph: Node? = runs.isEmpty ? nil
            : .init(type: "paragraph", attrs: attributes(row), content: inline(runs))
        return (kind, firstParagraph)
    }

    private static func image(_ file: NativeAttachment) -> Bool {
        file.isInlineImage || ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff"].contains((file.storedName as NSString).pathExtension.lowercased())
    }

    private static func imageAttributes(_ file: NativeAttachment, alt: String) -> [String: JSONValue] {
        let inline = file.isInlineImage || file.storedName.hasPrefix("https://")
        let src = inline ? file.storedName : "workfollow-note-asset://file/" + file.storedName
        var attrs: [String: JSONValue] = ["id": .string(file.id.uuidString), "src": .string(src), "alt": .string(alt.isEmpty ? file.name : alt)]
        if let size = file.displaySize {
            attrs["width"] = .number(size.width)
            attrs["height"] = .number(size.height)
        }
        if let ratio = file.imageRatio { attrs["ratio"] = .number(ratio) }
        if let caption = file.imageCaption { attrs["caption"] = .string(caption) }
        return attrs
    }

    private static func inline(_ runs: [DocumentRun]) -> [Node] {
        runs.flatMap { run -> [Node] in
            var marks: [Node.Mark] = []
            var legacy: [String: JSONValue] = [:]
            let ordered = run.marks.map(DocumentMarkCodec.encodeMark).sorted { $0.type < $1.type }
            for mark in ordered {
                let link = mark.value.map { ["href": JSONValue.string($0)] }
                let color = mark.value.map { ["color": JSONValue.string($0)] }
                switch mark.type {
                case "link": marks.append(.init(type: "link", attrs: link))
                case "textColor": marks.append(.init(type: "textStyle", attrs: color))
                case "highlight", "highlightColor": marks.append(.init(type: "highlight", attrs: color))
                case "strikethrough": marks.append(.init(type: "strike"))
                case "bold", "italic", "underline", "code": marks.append(.init(type: mark.type))
                default: legacy[mark.type] = mark.value.map(JSONValue.string) ?? .bool(true)
                }
            }
            if !legacy.isEmpty { marks.append(.init(type: "legacyStyle", attrs: ["values": .object(legacy)])) }
            // TipTap's inline `code` mark excludes all other marks (`excludes: '_'`); keeping
            // co-existing marks (e.g. `bold` + `code` from legacy Quill) fails ProseMirror `node.check()`.
            if marks.contains(where: { $0.type == "code" }) {
                marks = [.init(type: "code")]
            }
            if let formula = run.formula {
                return [Node(type: "mathInline", attrs: ["id": .string(formula.id.uuidString), "latex": .string(formula.latex)], marks: marks)]
            }
            if let file = run.attachment, image(file) {
                return [Node(type: "inlineImage", attrs: imageAttributes(file, alt: run.text), marks: marks)]
            }
            if run.attachment != nil || run.diagram != nil {
                var attrs: [String: JSONValue] = ["alt": .string(run.attachment?.name ?? run.diagram?.title ?? run.text)]
                attrs["asset"] = Node.payload(run.attachment)
                attrs["drawing"] = Node.payload(run.diagram)
                return [Node(type: "legacyAsset", attrs: attrs, marks: marks)]
            }
            return run.text.components(separatedBy: "\n").enumerated().flatMap { index, text in
                (index == 0 ? [] : [Node(type: "hardBreak")]) + (text.isEmpty ? [] : [Node.text(text, marks: marks)])
            }
        }
    }
}
