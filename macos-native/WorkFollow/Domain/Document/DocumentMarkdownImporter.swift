import Foundation

enum DocumentMarkdownImporter {
    static func document(from text: String) -> NativeDocument? {
        guard !text.isEmpty else { return nil }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var blocks: [DocumentBlock] = []
        var structural = false, marked = false, index = 0
        while index < lines.count {
            let line = lines[index]
            if let fence = openingFence(line) {
                structural = true
                index += 1
                var codeLines: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if candidate.count >= fence.length, candidate.allSatisfy({ $0 == fence.marker }) { index += 1; break }
                    codeLines.append(lines[index]); index += 1
                }
                if codeLines.isEmpty { codeLines = [""] }
                let code = DocumentCodeMetadata(groupID: UUID(), language: fence.language)
                blocks += codeLines.map { DocumentBlock(kind: .code, runs: [DocumentRun(text: $0)], code: code) }
                continue
            }
            if let parsed = markdownTable(lines, at: index) {
                structural = true
                blocks.append(DocumentBlock(kind: .paragraph,
                    runs: [DocumentRun(text: "\u{FFFC}", table: parsed.table)]))
                index = parsed.nextIndex
                continue
            }
            if line.isEmpty {
                blocks.append(DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: "")]))
            } else if let parsedLine = markdownLine(line) {
                let parsed = parsedLine.block
                let kind = nativeKind(parsed.kind)
                structural = structural || kind != .paragraph
                let runs = parsed.inlines.map { inline -> DocumentRun in
                    let marks = Set(inline.marks.map(nativeMark))
                    marked = marked || !marks.isEmpty
                    return DocumentRun(text: inline.text, marks: marks)
                }
                var block = DocumentBlock(kind: kind,
                    runs: kind == .divider ? [DocumentRun(text: "\u{FFFC}")]
                        : (runs.isEmpty ? [DocumentRun(text: line)] : runs), indentLevel: parsedLine.indentLevel)
                if kind == .ordered, let ordinal = parsedLine.ordinal {
                    let expected = DocumentListStructure.ordinal(at: blocks.count, in: blocks + [block])
                    if ordinal != expected { block.listStart = ordinal }
                }
                blocks.append(block)
            } else {
                blocks.append(DocumentBlock(kind: .paragraph, runs: [DocumentRun(text: line)]))
            }
            index += 1
        }
        return structural || marked ? NativeDocument(blocks: blocks) : nil
    }

    private static func nativeKind(_ value: MarkdownSyntax.BlockKind) -> DocumentBlockKind {
        switch value {
        case .paragraph: .paragraph
        case .heading(let level): .heading(level)
        case .bullet: .bullet
        case .ordered: .ordered
        case .checklist(let checked): .checklist(checked)
        case .quote: .quote
        case .codeBlock: .code
        case .divider: .divider
        }
    }

    private static func markdownTable(_ lines: [String], at index: Int) -> (table: NativeTable, nextIndex: Int)? {
        guard index + 1 < lines.count,
              let header = markdownTableCells(lines[index]),
              let delimiter = markdownTableCells(lines[index + 1]),
              header.count == delimiter.count,
              delimiter.allSatisfy({ $0.range(of: #"^:?-+:?$"#, options: .regularExpression) != nil }),
              MarkdownSyntax.parse(lines[index].trimmingCharacters(in: .whitespaces))
                .blocks.first?.kind == .paragraph else { return nil }

        var rows = [header.map(markdownTableCellText)]
        var nextIndex = index + 2
        while nextIndex < lines.count,
              let cells = markdownTableCells(lines[nextIndex]),
              MarkdownSyntax.parse(lines[nextIndex].trimmingCharacters(in: .whitespaces))
                .blocks.first?.kind == .paragraph {
            rows.append(cells.map(markdownTableCellText))
            nextIndex += 1
        }
        // Pad instead of truncating excess cells, so imported text is never discarded.
        return (NativeTable(rows: rows), nextIndex)
    }

    private static func markdownTableCells(_ line: String) -> [String]? {
        let indentation = line.prefix { $0 == " " || $0 == "\t" }
        guard indentation.count <= 3, !indentation.contains("\t") else { return nil }
        let source = line.trimmingCharacters(in: .whitespaces)
        var cells: [String] = [], cell = ""
        var backslashes = 0
        var endsWithPipe = false
        for character in source {
            if character == "|", backslashes % 2 == 0 {
                cells.append(cell); cell = ""
                endsWithPipe = true
            } else {
                if character == "|" {
                    // GFM requires escaped pipes even inside code spans.
                    cell.removeLast()
                }
                cell.append(character)
                endsWithPipe = false
            }
            backslashes = character == "\\" ? backslashes + 1 : 0
        }
        guard !cells.isEmpty else { return nil } // No unescaped pipe.
        cells.append(cell)
        if source.hasPrefix("|") { cells.removeFirst() }
        if endsWithPipe, cells.count > 1 { cells.removeLast() }
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func markdownTableCellText(_ cell: String) -> String {
        let source = cell as NSString
        return MarkdownSyntax.parseInlines(source, in: NSRange(location: 0, length: source.length))
            .map(\.text).joined()
    }

    private static func markdownLine(_ line: String) -> (block: MarkdownSyntax.Block, indentLevel: Int, ordinal: Int?)? {
        let prefix = line.prefix { $0 == " " || $0 == "\t" }
        let unindented = String(line.dropFirst(prefix.count))
        let nested = MarkdownSyntax.parse(unindented).blocks.first
        let parsed: MarkdownSyntax.Block?
        let indent: Int
        if let nested, nativeKind(nested.kind).isList {
            parsed = nested
            indent = min(8, prefix.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) } / 2)
        } else {
            parsed = MarkdownSyntax.parse(line).blocks.first; indent = 0
        }
        guard let parsed else { return nil }
        let ordinal = nativeKind(parsed.kind) == .ordered ? Int(unindented.prefix { $0.isNumber }) : nil
        return (parsed, indent, ordinal)
    }

    private static func nativeMark(_ value: MarkdownSyntax.InlineMark) -> DocumentMark {
        switch value {
        case .bold: .bold
        case .italic: .italic
        case .underline: .underline
        case .highlight: .highlight
        case .strikethrough: .strikethrough
        case .code: .code
        case .link(let url): .link(url)
        }
    }

    private static func openingFence(_ text: String) -> (marker: Character, length: Int, language: String?)? {
        let indentation = text.prefix { $0 == " " }.count
        guard indentation <= 3 else { return nil }
        let content = text.dropFirst(indentation)
        guard let marker = content.first, marker == "`" || marker == "~" else { return nil }
        let length = content.prefix { $0 == marker }.count
        guard length >= 3 else { return nil }
        let info = content.dropFirst(length)
        guard marker != "`" || !info.contains("`") else { return nil }
        let language = info.split(whereSeparator: \.isWhitespace).first.map(String.init)
        return (marker, length, language)
    }
}
