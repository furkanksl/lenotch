import AppKit
import SwiftUI

// MARK: - Blocks

/// Markdown split into blocks the notch can lay out. Inline styling (bold, italic, `code`, links,
/// ~~strike~~) stays in each block's text and is rendered by `AssistantMarkdown.inline(_:)`.
///
/// It is built for model answers that stream in: an unclosed code fence is shown as code so far, and
/// a table appears as soon as its delimiter row arrives.
enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    /// `marker` is nil for a bullet, or the number as written ("1."); `task` is nil, or whether it's ticked.
    case listItem(depth: Int, marker: String?, task: Bool?, text: String)
    case quote([MarkdownBlock])
    case code(language: String?, text: String)
    case table(header: [String], rows: [[String]])
    case rule
}

enum AssistantMarkdown {
    static func parse(_ source: String) -> [MarkdownBlock] {
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var listIndents: [Int] = []
        var afterBlank = false
        var i = 0

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(paragraph.joined(separator: "\n")))
            paragraph = []
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                flushParagraph()
                afterBlank = true
                i += 1
                continue
            }
            defer { afterBlank = false }

            // Fenced code runs to its closing fence, or to the end while it's still streaming.
            if let fence = fenceMarker(trimmed) {
                flushParagraph()
                listIndents = []
                let language = String(trimmed.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces)
                var body: [String] = []
                let indent = leadingSpaces(line)
                i += 1
                while i < lines.count {
                    let candidate = lines[i].trimmingCharacters(in: .whitespaces)
                    if candidate.hasPrefix(fence), candidate.allSatisfy({ $0 == fence.first }) { i += 1; break }
                    body.append(String(lines[i].dropFirst(min(indent, leadingSpaces(lines[i])))))
                    i += 1
                }
                blocks.append(.code(language: language.isEmpty ? nil : language, text: body.joined(separator: "\n")))
                continue
            }

            if let heading = heading(trimmed) {
                flushParagraph()
                listIndents = []
                blocks.append(heading)
                i += 1
                continue
            }

            // `===` under a paragraph promotes it to a title; `---` is always a divider.
            if !paragraph.isEmpty, trimmed.allSatisfy({ $0 == "=" }), trimmed.count >= 2 {
                let text = paragraph.joined(separator: "\n")
                paragraph = []
                blocks.append(.heading(level: 1, text: text))
                i += 1
                continue
            }

            if isRule(trimmed) {
                flushParagraph()
                listIndents = []
                blocks.append(.rule)
                i += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                listIndents = []
                var quoted: [String] = []
                while i < lines.count {
                    let q = lines[i].trimmingCharacters(in: .whitespaces)
                    guard q.hasPrefix(">") else { break }
                    var rest = q.dropFirst()
                    if rest.first == " " { rest = rest.dropFirst() }
                    quoted.append(String(rest))
                    i += 1
                }
                blocks.append(.quote(parse(quoted.joined(separator: "\n"))))
                continue
            }

            if trimmed.contains("|"), i + 1 < lines.count, let columns = tableDelimiterColumns(lines[i + 1]) {
                let header = cells(trimmed)
                if columns == header.count {
                    flushParagraph()
                    listIndents = []
                    var rows: [[String]] = []
                    i += 2
                    while i < lines.count {
                        let row = lines[i].trimmingCharacters(in: .whitespaces)
                        guard !row.isEmpty, row.contains("|") else { break }
                        rows.append(normalized(cells(row), to: header.count))
                        i += 1
                    }
                    blocks.append(.table(header: header, rows: rows))
                    continue
                }
            }

            if let item = listItem(line) {
                flushParagraph()
                let indent = item.indent
                while let last = listIndents.last, indent < last { listIndents.removeLast() }
                if listIndents.isEmpty || indent > listIndents.last! { listIndents.append(indent) }
                let depth = min(listIndents.count - 1, 3)
                blocks.append(.listItem(depth: depth, marker: item.marker, task: item.task, text: item.text))
                i += 1
                continue
            }

            // A line under a list item belongs to it: right away, or after a blank line when indented.
            if case .listItem(let depth, let marker, let task, let text)? = blocks.last, paragraph.isEmpty,
               !afterBlank || leadingSpaces(line) >= 2 {
                blocks[blocks.count - 1] = .listItem(
                    depth: depth, marker: marker, task: task,
                    text: text + (afterBlank ? "\n\n" : "\n") + trimmed
                )
                i += 1
                continue
            }

            listIndents = []
            paragraph.append(trimmed)
            i += 1
        }
        flushParagraph()
        return blocks
    }

    // MARK: Inline

    /// Inline Markdown as styled text. Code reads as code, and links open only for web and mail
    /// addresses: anything else (file:, app schemes) stays plain text.
    static func inline(_ text: String, codeSize: CGFloat = 12.5) -> AttributedString {
        guard var styled = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        ) else { return AttributedString(text) }

        let runs = styled.runs.map { (range: $0.range, link: $0.link, code: $0.inlinePresentationIntent?.contains(.code) == true) }
        for run in runs {
            if let link = run.link, !isSafeLink(link) {
                styled[run.range].link = nil
            }
            if run.code {
                styled[run.range].font = Font.system(size: codeSize, design: .monospaced)
                styled[run.range].backgroundColor = Color.white.opacity(0.1)
            }
        }
        return styled
    }

    static func isSafeLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "https" || scheme == "http" || scheme == "mailto"
    }

    // MARK: Line Shapes

    private static func fenceMarker(_ trimmed: String) -> String? {
        for fence in ["```", "~~~"] where trimmed.hasPrefix(fence) {
            let marker = String(trimmed.prefix { $0 == fence.first })
            return marker
        }
        return nil
    }

    private static func heading(_ trimmed: String) -> MarkdownBlock? {
        let hashes = trimmed.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        // Optional closing hashes: "## Title ##".
        if let closing = text.range(of: #"\s+#+$"#, options: .regularExpression) {
            text = String(text[..<closing.lowerBound])
        } else if text.allSatisfy({ $0 == "#" }) {
            text = ""
        }
        return .heading(level: hashes, text: text)
    }

    private static func isRule(_ trimmed: String) -> Bool {
        let marks = trimmed.filter { $0 != " " }
        guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else { return false }
        return marks.allSatisfy { $0 == first }
    }

    private struct ListLine {
        let indent: Int
        let marker: String?
        let task: Bool?
        let text: String
    }

    private static func listItem(_ line: String) -> ListLine? {
        let indent = leadingSpaces(line)
        let body = line.drop { $0 == " " || $0 == "\t" }
        var marker: String?
        var rest: Substring

        if let first = body.first, "-*+".contains(first), body.dropFirst().first == " " {
            rest = body.dropFirst(2)
        } else {
            let digits = body.prefix { $0.isNumber }
            guard (1...9).contains(digits.count) else { return nil }
            let after = body.dropFirst(digits.count)
            guard let punct = after.first, punct == "." || punct == ")", after.dropFirst().first == " " else { return nil }
            marker = digits + "."
            rest = after.dropFirst(2)
        }

        var task: Bool?
        let lower = rest.prefix(4).lowercased()
        if lower == "[ ] " || lower == "[x] " {
            task = lower == "[x] "
            rest = rest.dropFirst(4)
        } else if rest == "[ ]" || rest.lowercased() == "[x]" {
            task = rest.lowercased() == "[x]"
            rest = ""
        }
        return ListLine(indent: indent, marker: marker, task: task, text: rest.trimmingCharacters(in: .whitespaces))
    }

    /// Number of columns when `line` is a table delimiter row such as `| --- | :---: |`.
    private static func tableDelimiterColumns(_ line: String) -> Int? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-") else { return nil }
        let parts = cells(trimmed)
        guard !parts.isEmpty else { return nil }
        for part in parts {
            let core = part.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else { return nil }
        }
        // A lone `---` is a divider, not a table.
        guard trimmed.contains("|") else { return nil }
        return parts.count
    }

    private static func cells(_ row: String) -> [String] {
        var text = row.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("|") { text.removeFirst() }
        if text.hasSuffix("|"), !text.hasSuffix("\\|") { text.removeLast() }
        var result: [String] = []
        var current = ""
        var escaped = false
        for ch in text {
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                result.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        result.append(current.trimmingCharacters(in: .whitespaces))
        return result
    }

    private static func normalized(_ row: [String], to count: Int) -> [String] {
        if row.count >= count { return Array(row.prefix(count)) }
        return row + Array(repeating: "", count: count - row.count)
    }

    private static func leadingSpaces(_ line: String) -> Int {
        var n = 0
        for ch in line {
            if ch == " " { n += 1 } else if ch == "\t" { n += 4 } else { break }
        }
        return n
    }
}

// MARK: - View

/// An answer's Markdown, laid out for the notch: readable body text, quiet structure.
struct AssistantMarkdownView: View {
    let text: String
    var bodySize: CGFloat = 14

    var body: some View {
        MarkdownBlocksView(blocks: AssistantMarkdown.parse(text), bodySize: bodySize)
            .tint(IslandColor.brand)
    }
}

private struct MarkdownBlocksView: View {
    let blocks: [MarkdownBlock]
    let bodySize: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                MarkdownBlockView(block: block, bodySize: bodySize)
                    .padding(.top, index == 0 ? 0 : spacing(before: block, after: blocks[index - 1]))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func spacing(before block: MarkdownBlock, after previous: MarkdownBlock) -> CGFloat {
        switch (previous, block) {
        case (.listItem, .listItem): return 4
        case (_, .heading(let level, _)): return level <= 2 ? 16 : 12
        case (.heading, _): return 6
        default: return 10
        }
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let bodySize: CGFloat

    var body: some View {
        switch block {
        case .heading(let level, let text):
            styledText(text)
                .font(.system(size: headingSize(level), weight: .semibold))
                .foregroundStyle(.white.opacity(level >= 4 ? 0.6 : 0.97))

        case .paragraph(let text):
            styledText(text)
                .font(.system(size: bodySize))
                .foregroundStyle(.white.opacity(0.92))

        case .listItem(let depth, let marker, let task, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                listMarker(depth: depth, marker: marker, task: task)
                styledText(text)
                    .font(.system(size: bodySize))
                    .foregroundStyle(.white.opacity(task == true ? 0.45 : 0.92))
                    .strikethrough(task == true, color: .white.opacity(0.35))
            }
            .padding(.leading, CGFloat(depth) * 18)

        case .quote(let inner):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(.white.opacity(0.2))
                    .frame(width: 2.5)
                AnyView(MarkdownBlocksView(blocks: inner, bodySize: bodySize))
                    .opacity(0.72)
            }
            .fixedSize(horizontal: false, vertical: true)

        case .code(let language, let text):
            CodeBlockView(language: language, code: text)

        case .table(let header, let rows):
            TableBlockView(header: header, rows: rows, bodySize: bodySize)

        case .rule:
            Rectangle()
                .fill(.white.opacity(0.1))
                .frame(height: 1)
                .padding(.vertical, 2)
        }
    }

    private func styledText(_ text: String) -> some View {
        Text(AssistantMarkdown.inline(text, codeSize: bodySize - 1.5))
            .lineSpacing(3)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: bodySize + 3
        case 2: bodySize + 1
        case 3: bodySize
        default: bodySize - 1
        }
    }

    @ViewBuilder private func listMarker(depth: Int, marker: String?, task: Bool?) -> some View {
        if let task {
            Text(Image(systemName: task ? "checkmark.circle.fill" : "circle"))
                .font(.system(size: bodySize - 1))
                .foregroundStyle(task ? IslandColor.brand : .white.opacity(0.4))
                .frame(minWidth: 14, alignment: .leading)
        } else if let marker {
            Text(marker)
                .font(.system(size: bodySize - 0.5).monospacedDigit())
                .foregroundStyle(.white.opacity(0.45))
                .frame(minWidth: 16, alignment: .trailing)
        } else {
            Text(depth == 0 ? "•" : depth == 1 ? "◦" : "▪")
                .font(.system(size: bodySize, weight: .bold))
                .foregroundStyle(.white.opacity(0.4))
                .frame(minWidth: 10, alignment: .leading)
        }
    }
}

private struct CodeBlockView: View {
    let language: String?
    let code: String

    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        ScrollView(.horizontal) {
            Text(code)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.white.opacity(0.88))
                .lineSpacing(2.5)
                .textSelection(.enabled)
                .fixedSize()
                .padding(.horizontal, 12).padding(.vertical, 10)
        }
        .scrollIndicators(.never)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(alignment: .topTrailing) {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
                copied = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.2))
                    copied = false
                }
            } label: {
                HStack(spacing: 4) {
                    if let language { Text(language) }
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .contentTransition(.symbolEffect(.replace))
                }
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
                .padding(.horizontal, 8).frame(height: 22)
                .background(.black.opacity(0.55), in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(6)
            .opacity(hovering || copied ? 1 : 0)
            .help("Copy code")
        }
        .onHover { hovering = $0 }
    }
}

private struct TableBlockView: View {
    let header: [String]
    let rows: [[String]]
    let bodySize: CGFloat

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
            GridRow {
                ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                    Text(AssistantMarkdown.inline(cell))
                        .font(.system(size: bodySize - 1.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            Rectangle()
                .fill(.white.opacity(0.1))
                .frame(height: 1)
                .gridCellUnsizedAxes(.horizontal)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                        Text(AssistantMarkdown.inline(cell, codeSize: bodySize - 2))
                            .font(.system(size: bodySize - 1))
                            .foregroundStyle(.white.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
