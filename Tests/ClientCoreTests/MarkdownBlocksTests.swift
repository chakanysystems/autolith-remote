import XCTest
@testable import ClientCore

final class MarkdownBlocksTests: XCTestCase {
    func testTextWithoutTableIsOneUnchangedBlock() {
        let text = "\nA | B in prose\n\n- item\n"
        XCTAssertEqual(MarkdownBlock.parse(text), [.text(text)])
    }

    func testTableBetweenProse() {
        let text = """
        Results:

        | Name | Count | Note |
        |:-----|------:|:----:|
        | `a` | 1 | x \\| y |
        | b | 2

        Done.
        """
        XCTAssertEqual(MarkdownBlock.parse(text), [
            .text("Results:"),
            .table(MarkdownTable(alignments: [.leading, .trailing, .center],
                                 header: ["Name", "Count", "Note"],
                                 rows: [["`a`", "1", "x | y"], ["b", "2", ""]])),
            .text("Done."),
        ])
    }

    func testTableWithoutOuterPipesEndsAtLineWithoutPipe() {
        let text = "a | b\n--- | ---\n1 | 2 | 3\nafter"
        XCTAssertEqual(MarkdownBlock.parse(text), [
            .table(MarkdownTable(alignments: [.leading, .leading], header: ["a", "b"], rows: [["1", "2"]])),
            .text("after"),
        ])
    }

    func testMismatchedDelimiterIsNotATable() {
        let text = "| a | b |\n| --- |\n| 1 | 2 |"
        XCTAssertEqual(MarkdownBlock.parse(text), [.text(text)])
    }

    func testTableInsideFencedCodeStaysText() {
        let text = "```\n| a | b |\n|---|---|\n```\n~~~~md\n| c |\n| - |\n~~~~"
        XCTAssertEqual(MarkdownBlock.parse(text), [.text(text)])
    }

    func testTableAfterClosedFence() {
        let text = "```\ncode\n```\n| a |\n| - |\n| 1 |"
        XCTAssertEqual(MarkdownBlock.parse(text), [
            .text("```\ncode\n```"),
            .table(MarkdownTable(alignments: [.leading], header: ["a"], rows: [["1"]])),
        ])
    }
}
