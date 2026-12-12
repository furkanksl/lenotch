import Foundation
import XCTest
@testable import Lenotch

final class AssistantMarkdownTests: XCTestCase {
    func testTheDailyBriefReadsAsHeadingsAndLists() {
        let blocks = AssistantMarkdown.parse("""
        # Daily Brief — Friday, December 11, 2026

        ## Schedule
        - No calendar events today.

        ## Open To-dos (3)
        - [ ] fix slowness of branch retrieval _(Zodex)_
        - [x] check connection method
        """)
        XCTAssertEqual(blocks, [
            .heading(level: 1, text: "Daily Brief — Friday, December 11, 2026"),
            .heading(level: 2, text: "Schedule"),
            .listItem(depth: 0, marker: nil, task: nil, text: "No calendar events today."),
            .heading(level: 2, text: "Open To-dos (3)"),
            .listItem(depth: 0, marker: nil, task: false, text: "fix slowness of branch retrieval _(Zodex)_"),
            .listItem(depth: 0, marker: nil, task: true, text: "check connection method"),
        ])
    }

    func testListsNestNumberAndKeepTheirContinuationLines() {
        let blocks = AssistantMarkdown.parse("""
        Here's the plan:
        1. Draft the deck
           with the Q3 numbers
        2. Send it
            - to Alex
            * and Sam
        3) Wrap up

        After the list.
        """)
        XCTAssertEqual(blocks, [
            .paragraph("Here's the plan:"),
            .listItem(depth: 0, marker: "1.", task: nil, text: "Draft the deck\nwith the Q3 numbers"),
            .listItem(depth: 0, marker: "2.", task: nil, text: "Send it"),
            .listItem(depth: 1, marker: nil, task: nil, text: "to Alex"),
            .listItem(depth: 1, marker: nil, task: nil, text: "and Sam"),
            .listItem(depth: 0, marker: "3.", task: nil, text: "Wrap up"),
            .paragraph("After the list."),
        ])
    }

    func testParagraphsKeepLineBreaksAndInlineMarkersAreNotBlocks() {
        let blocks = AssistantMarkdown.parse("""
        **Bold** start, *not* a list
        second line
        #hashtag stays text
        """)
        XCTAssertEqual(blocks, [.paragraph("**Bold** start, *not* a list\nsecond line\n#hashtag stays text")])
    }

    func testCodeFencesQuotesRulesAndClosingHashes() {
        let blocks = AssistantMarkdown.parse("""
        ### Steps ###
        ```swift
        let x = 1
          indented()
        ```
        ---
        > Quoted **advice**
        > - with a list
        Title
        ===
        """)
        XCTAssertEqual(blocks, [
            .heading(level: 3, text: "Steps"),
            .code(language: "swift", text: "let x = 1\n  indented()"),
            .rule,
            .quote([
                .paragraph("Quoted **advice**"),
                .listItem(depth: 0, marker: nil, task: nil, text: "with a list"),
            ]),
            .heading(level: 1, text: "Title"),
        ])
    }

    func testAStreamingAnswerShowsAnOpenFenceAsCodeSoFar() {
        XCTAssertEqual(
            AssistantMarkdown.parse("Run this:\n```bash\nswift build\nswift te"),
            [.paragraph("Run this:"), .code(language: "bash", text: "swift build\nswift te")]
        )
    }

    func testTablesNeedADelimiterRowAndPadShortRows() {
        let blocks = AssistantMarkdown.parse("""
        | Time | Event |
        | :--- | ---: |
        | 10:00 | Standup |
        | 14:00 |
        | a \\| b | c |

        Not | a table
        """)
        XCTAssertEqual(blocks, [
            .table(header: ["Time", "Event"], rows: [["10:00", "Standup"], ["14:00", ""], ["a | b", "c"]]),
            .paragraph("Not | a table"),
        ])
    }

    func testInlineStylingKeepsWebLinksAndDropsUnsafeOnes() throws {
        let styled = AssistantMarkdown.inline("[site](https://example.com), [mail](mailto:a@b.co), [file](file:///etc/hosts), [app](x-apple.systempreferences:x) and `code`")
        let links = styled.runs.compactMap(\.link)
        XCTAssertEqual(links.map(\.absoluteString), ["https://example.com", "mailto:a@b.co"])
        XCTAssertEqual(String(styled.characters), "site, mail, file, app and code")
        XCTAssertTrue(styled.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
    }
}
