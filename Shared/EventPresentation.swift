import Foundation

/// A message block with its inline Markdown parsed for display.
enum PresentedBlock: Sendable {
    case text(AttributedString)
    case table(PresentedTable)

    init(_ block: MarkdownBlock) {
        switch block {
        case .text(let text):
            self = .text(inlineMarkdown(text))
        case .table(let table):
            self = .table(PresentedTable(alignments: table.alignments,
                                         header: table.header.map(inlineMarkdown),
                                         rows: table.rows.map { $0.map(inlineMarkdown) }))
        }
    }
}

struct PresentedTable: Sendable {
    let alignments: [MarkdownTable.Alignment]
    let header: [AttributedString]
    let rows: [[AttributedString]]
}

/// Constructed on the transcript worker before a message reaches SwiftUI.
struct EventPresentation: Sendable {
    var startsResponse = false
    let blocks: [PresentedBlock]?
    let preview: String
    let hasLongOutput: Bool

    init(_ event: Event) {
        blocks = event.activityKind == nil ? MarkdownBlock.parse(event.text).map(PresentedBlock.init) : nil
        preview = String(event.text.prefix(600))
        hasLongOutput = event.hasLongOutput
    }
}

private func inlineMarkdown(_ text: String) -> AttributedString {
    #if canImport(Darwin)
    return (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        ?? AttributedString(text)
    #else
    // Linux stores a plain-text presentation; Markdown rendering is client-side.
    return AttributedString(text)
    #endif
}
