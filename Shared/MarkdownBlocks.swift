import Foundation

/// A GitHub-style pipe table found in a message.
struct MarkdownTable: Equatable, Sendable {
    enum Alignment: Equatable, Sendable { case leading, center, trailing }

    var alignments: [Alignment]
    var header: [String]
    var rows: [[String]]
}

/// One block of a message: prose for inline Markdown rendering, or a table.
enum MarkdownBlock: Equatable, Sendable {
    case text(String)
    case table(MarkdownTable)

    /// Split `source` into prose and pipe tables. Text without a table comes back as one unchanged
    /// block, and table syntax inside fenced code stays text.
    static func parse(_ source: String) -> [MarkdownBlock] {
        let lines = source.components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var prose: [String] = []
        var fence: CodeFence?
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if let open = fence {
                if open.isClosed(by: line) { fence = nil }
            } else if let opened = CodeFence(opening: line) {
                fence = opened
            } else if index + 1 < lines.count,
                      let header = tableCells(line),
                      let alignments = delimiterRow(lines[index + 1]),
                      alignments.count == header.count {
                var rows: [[String]] = []
                index += 2
                while index < lines.count, let cells = tableCells(lines[index]) {
                    rows.append(fitted(cells, to: header.count))
                    index += 1
                }
                appendProse(prose, to: &blocks)
                prose = []
                blocks.append(.table(MarkdownTable(alignments: alignments, header: header, rows: rows)))
                continue
            }
            prose.append(line)
            index += 1
        }
        guard !blocks.isEmpty else { return [.text(source)] }
        appendProse(prose, to: &blocks)
        return blocks
    }

    /// The cells of a row, or nil when the line has no pipe or is indented as code.
    /// `\|` stands for a literal pipe inside a cell.
    private static func tableCells(_ line: String) -> [String]? {
        guard let body = unindented(line)?.trimmingCharacters(in: .whitespaces), body.contains("|") else { return nil }
        var characters = Array(body)
        if characters.first == "|" { characters.removeFirst() }
        var cells: [String] = []
        var cell = ""
        var position = 0
        while position < characters.count {
            let character = characters[position]
            if character == "\\", position + 1 < characters.count, characters[position + 1] == "|" {
                cell.append("|")
                position += 2
                continue
            }
            if character == "|" {
                cells.append(cell)
                cell = ""
            } else {
                cell.append(character)
            }
            position += 1
        }
        // A trailing pipe closes the last cell instead of opening an empty one.
        if !cell.allSatisfy(\.isWhitespace) || cells.isEmpty { cells.append(cell) }
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Column alignments from a row such as `| :--- | :---: | ---: |`, or nil for any other line.
    private static func delimiterRow(_ line: String) -> [MarkdownTable.Alignment]? {
        guard let cells = tableCells(line) else { return nil }
        var alignments: [MarkdownTable.Alignment] = []
        for cell in cells {
            let leading = cell.hasPrefix(":")
            let trailing = cell.count > 1 && cell.hasSuffix(":")
            let dashes = cell.dropFirst(leading ? 1 : 0).dropLast(trailing ? 1 : 0)
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            alignments.append(leading && trailing ? .center : trailing ? .trailing : .leading)
        }
        return alignments
    }

    private static func fitted(_ cells: [String], to count: Int) -> [String] {
        cells.count >= count ? Array(cells.prefix(count)) : cells + Array(repeating: "", count: count - cells.count)
    }

    /// Append the prose collected since the last table, without its surrounding blank lines.
    private static func appendProse(_ lines: [String], to blocks: inout [MarkdownBlock]) {
        let isBlank = { (line: String) in line.allSatisfy(\.isWhitespace) }
        guard let first = lines.firstIndex(where: { !isBlank($0) }),
              let last = lines.lastIndex(where: { !isBlank($0) }) else { return }
        blocks.append(.text(lines[first...last].joined(separator: "\n")))
    }
}

/// An open ``` or ~~~ fence. Its contents are code, never a table.
private struct CodeFence {
    let marker: Character
    let length: Int

    init?(opening line: String) {
        guard let body = unindented(line), let first = body.first, first == "`" || first == "~" else { return nil }
        let length = body.prefix { $0 == first }.count
        guard length >= 3, first == "~" || !body.dropFirst(length).contains("`") else { return nil }
        marker = first
        self.length = length
    }

    func isClosed(by line: String) -> Bool {
        guard let body = unindented(line) else { return false }
        let run = body.prefix { $0 == marker }.count
        return run >= length && body.dropFirst(run).allSatisfy(\.isWhitespace)
    }
}

/// The line without up to three leading spaces, or nil when it is indented as a code block.
private func unindented(_ line: String) -> Substring? {
    let spaces = line.prefix { $0 == " " }.count
    return spaces > 3 ? nil : line.dropFirst(spaces)
}
