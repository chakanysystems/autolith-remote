import SwiftUI

/// An assistant message: inline-Markdown prose with any tables laid out between it.
struct MessageBlocksView: View {
    let blocks: [PresentedBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case .text(let text): Text(text).textSelection(.enabled)
                case .table(let table): MarkdownTableView(table: table)
                }
            }
        }
    }
}

/// A pipe table. Cells wrap at a readable width and wide tables scroll sideways.
struct MarkdownTableView: View {
    let table: PresentedTable
    private static let maximumCellWidth: CGFloat = 240

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(table.header.indices, id: \.self) { column in
                        cell(table.header[column], column: column).fontWeight(.semibold)
                    }
                }
                Divider().frame(height: 1).overlay(Color.secondary.opacity(0.4)).gridCellUnsizedAxes(.horizontal)
                ForEach(table.rows.indices, id: \.self) { row in
                    if row > 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                    GridRow {
                        ForEach(table.rows[row].indices, id: \.self) { column in
                            cell(table.rows[row][column], column: column)
                        }
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .textSelection(.enabled)
    }

    private func cell(_ text: AttributedString, column: Int) -> some View {
        let alignment = table.alignments.indices.contains(column) ? table.alignments[column] : .leading
        return CappedWidth(maximum: Self.maximumCellWidth) {
            Text(text).font(.callout).multilineTextAlignment(alignment.text)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .gridColumnAlignment(alignment.horizontal)
    }
}

private extension MarkdownTable.Alignment {
    var horizontal: HorizontalAlignment {
        switch self {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    var text: TextAlignment {
        switch self {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}

/// Offers its content at most `maximum` points of width, so text wraps there even inside a
/// horizontal scroll view that offers unlimited width.
private struct CappedWidth: Layout {
    let maximum: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        return content.sizeThatFits(ProposedViewSize(width: min(proposal.width ?? maximum, maximum), height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}
