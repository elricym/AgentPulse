import AppKit
import SwiftUI

// MARK: - Block AST

enum MarkdownTableAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing

    var horizontalAlignment: HorizontalAlignment {
        switch self {
        case .leading:  return .leading
        case .center:   return .center
        case .trailing: return .trailing
        }
    }

    var textAlignment: TextAlignment {
        switch self {
        case .leading:  return .leading
        case .center:   return .center
        case .trailing: return .trailing
        }
    }

    var frameAlignment: Alignment {
        switch self {
        case .leading:  return .leading
        case .center:   return .center
        case .trailing: return .trailing
        }
    }
}

struct MarkdownListItem: Equatable, Sendable {
    enum Marker: Equatable, Sendable {
        case bullet
        case ordered(Int)
        case task(checked: Bool)
    }

    let indent: Int
    let marker: Marker
    let text: String
}

enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(text: String)
    case codeBlock(language: String?, code: String)
    case list([MarkdownListItem])
    case blockquote(text: String)
    case table(headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]])
    case thematicBreak
}

// MARK: - Block Parser

enum MarkdownBlockParser {
    private final class CachedBlocks: NSObject {
        let blocks: [MarkdownBlock]
        init(_ blocks: [MarkdownBlock]) { self.blocks = blocks }
    }

    private static let cache: NSCache<NSString, CachedBlocks> = {
        let c = NSCache<NSString, CachedBlocks>()
        c.countLimit = 256
        return c
    }()

    static func parse(_ source: String) -> [MarkdownBlock] {
        let key = source as NSString
        if let hit = cache.object(forKey: key) {
            return hit.blocks
        }
        let blocks = parseUncached(source)
        cache.setObject(CachedBlocks(blocks), forKey: key)
        return blocks
    }

    static func parseUncached(_ source: String) -> [MarkdownBlock] {
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [MarkdownBlock] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]

            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                i += 1
                continue
            }

            // 1. Fenced code block (``` or ~~~)
            if let fence = parseOpeningFence(line) {
                i += 1
                var codeLines: [String] = []
                while i < lines.count {
                    if isClosingFence(lines[i], char: fence.char, minCount: fence.count) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")))
                continue
            }

            // 2. ATX heading (# ... ######)
            if let heading = parseHeading(line) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                i += 1
                continue
            }

            // 3. GFM pipe table (header row + delimiter row)
            if i + 1 < lines.count,
               let tableHeader = parseTableHeaderAndDelimiter(headerLine: line, delimiterLine: lines[i + 1]) {
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowLine = lines[i]
                    if rowLine.trimmingCharacters(in: .whitespaces).isEmpty { break }
                    if isBlockStart(lines: lines, index: i, checkTable: false) { break }
                    guard rowLine.contains("|") else { break }
                    var cells = splitTableRow(rowLine)
                    if cells.count < tableHeader.headers.count {
                        cells.append(contentsOf: Array(repeating: "", count: tableHeader.headers.count - cells.count))
                    } else if cells.count > tableHeader.headers.count {
                        cells = Array(cells.prefix(tableHeader.headers.count))
                    }
                    rows.append(cells)
                    i += 1
                }
                blocks.append(.table(headers: tableHeader.headers, alignments: tableHeader.alignments, rows: rows))
                continue
            }

            // 4. Thematic break (---, ***, ___)
            if isThematicBreak(line) {
                blocks.append(.thematicBreak)
                i += 1
                continue
            }

            // 5. Blockquote (> ...)
            if isBlockquoteLine(line) {
                var quoteLines: [String] = []
                while i < lines.count, let stripped = stripBlockquotePrefix(lines[i]) {
                    quoteLines.append(stripped)
                    i += 1
                }
                blocks.append(.blockquote(text: quoteLines.joined(separator: "\n")))
                continue
            }

            // 6. List (unordered, ordered, task)
            if parseListItem(line) != nil {
                var items: [MarkdownListItem] = []
                while i < lines.count {
                    if let parsed = parseListItem(lines[i]) {
                        var bodyLines = [parsed.text]
                        i += 1
                        while i < lines.count {
                            let next = lines[i]
                            if next.trimmingCharacters(in: .whitespaces).isEmpty { break }
                            if parseListItem(next) != nil { break }
                            if isBlockStart(lines: lines, index: i, checkTable: true) { break }
                            let nextLeading = leadingSpaceCount(next)
                            if nextLeading >= 2 {
                                bodyLines.append(next.trimmingCharacters(in: .whitespaces))
                                i += 1
                            } else {
                                break
                            }
                        }
                        items.append(MarkdownListItem(
                            indent: parsed.indent,
                            marker: parsed.marker,
                            text: bodyLines.joined(separator: "\n")
                        ))
                    } else if lines[i].trimmingCharacters(in: .whitespaces).isEmpty,
                              i + 1 < lines.count,
                              parseListItem(lines[i + 1]) != nil {
                        // Loose list: single blank line between consecutive list items.
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.list(items))
                continue
            }

            // 7. Paragraph (collect consecutive non-block lines, preserving line breaks)
            var paraLines: [String] = [line]
            i += 1
            while i < lines.count {
                let next = lines[i]
                if next.trimmingCharacters(in: .whitespaces).isEmpty { break }
                if isBlockStart(lines: lines, index: i, checkTable: true) { break }
                paraLines.append(next)
                i += 1
            }
            blocks.append(.paragraph(text: paraLines.joined(separator: "\n")))
        }

        return blocks
    }

    // MARK: Line-level matchers

    private static func isBlockStart(lines: [String], index: Int, checkTable: Bool) -> Bool {
        let line = lines[index]
        if parseOpeningFence(line) != nil { return true }
        if parseHeading(line) != nil { return true }
        if checkTable, index + 1 < lines.count,
           parseTableHeaderAndDelimiter(headerLine: line, delimiterLine: lines[index + 1]) != nil {
            return true
        }
        if isThematicBreak(line) { return true }
        if isBlockquoteLine(line) { return true }
        if parseListItem(line) != nil { return true }
        return false
    }

    private static func leadingSpaceCount(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 2 }
            else { break }
        }
        return count
    }

    private static func dropUpToThreeSpaces(_ line: String) -> Substring? {
        var idx = line.startIndex
        var spaces = 0
        while idx < line.endIndex && line[idx] == " " && spaces < 4 {
            spaces += 1
            idx = line.index(after: idx)
        }
        guard spaces <= 3 else { return nil }
        return line[idx...]
    }

    private static func parseOpeningFence(_ line: String) -> (char: Character, count: Int, language: String?)? {
        guard let rest = dropUpToThreeSpaces(line), let first = rest.first, first == "`" || first == "~" else {
            return nil
        }
        var idx = rest.startIndex
        var count = 0
        while idx < rest.endIndex && rest[idx] == first {
            count += 1
            idx = rest.index(after: idx)
        }
        guard count >= 3 else { return nil }
        let info = rest[idx...].trimmingCharacters(in: .whitespaces)
        if first == "`" && info.contains("`") { return nil }
        let lang = info.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        return (first, count, (lang?.isEmpty == false) ? lang : nil)
    }

    private static func isClosingFence(_ line: String, char: Character, minCount: Int) -> Bool {
        guard let rest = dropUpToThreeSpaces(line), rest.first == char else { return false }
        var idx = rest.startIndex
        var count = 0
        while idx < rest.endIndex && rest[idx] == char {
            count += 1
            idx = rest.index(after: idx)
        }
        guard count >= minCount else { return false }
        return rest[idx...].trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
        guard let rest = dropUpToThreeSpaces(line), rest.first == "#" else { return nil }
        var idx = rest.startIndex
        var level = 0
        while idx < rest.endIndex && rest[idx] == "#" {
            level += 1
            idx = rest.index(after: idx)
        }
        guard (1...6).contains(level) else { return nil }
        if idx < rest.endIndex && rest[idx] != " " && rest[idx] != "\t" {
            return nil
        }
        var content = rest[idx...].trimmingCharacters(in: .whitespaces)
        // Strip optional closing ### sequence preceded by whitespace
        if content.hasSuffix("#") {
            let trimmedHashes = content.reversed().drop(while: { $0 == "#" })
            if trimmedHashes.isEmpty {
                content = ""
            } else if trimmedHashes.first == " " || trimmedHashes.first == "\t" {
                content = String(trimmedHashes.reversed()).trimmingCharacters(in: .whitespaces)
            }
        }
        return (level, content)
    }

    private static func isThematicBreak(_ line: String) -> Bool {
        guard let rest = dropUpToThreeSpaces(line) else { return false }
        let compact = rest.filter { $0 != " " && $0 != "\t" }
        guard compact.count >= 3, let first = compact.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == first }
    }

    private static func isBlockquoteLine(_ line: String) -> Bool {
        guard let rest = dropUpToThreeSpaces(line) else { return false }
        return rest.first == ">"
    }

    private static func stripBlockquotePrefix(_ line: String) -> String? {
        guard let rest = dropUpToThreeSpaces(line), rest.first == ">" else { return nil }
        let after = rest.dropFirst()
        if after.first == " " {
            return String(after.dropFirst())
        }
        return String(after)
    }

    private static func parseListItem(_ line: String) -> (indent: Int, marker: MarkdownListItem.Marker, text: String)? {
        let spaces = leadingSpaceCount(line)
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = trimmed.first else { return nil }
        let indent = min(spaces / 2, 4)

        // Unordered: -, *, + followed by space/tab
        if first == "-" || first == "*" || first == "+" {
            let afterMarker = trimmed.dropFirst()
            guard let sep = afterMarker.first, sep == " " || sep == "\t" else { return nil }
            let body = afterMarker.drop(while: { $0 == " " || $0 == "\t" })
            if body.hasPrefix("[ ] ") || body == "[ ]" {
                let text = body.count > 4 ? String(body.dropFirst(4)) : ""
                return (indent, .task(checked: false), text)
            }
            if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") || body == "[x]" || body == "[X]" {
                let text = body.count > 4 ? String(body.dropFirst(4)) : ""
                return (indent, .task(checked: true), text)
            }
            return (indent, .bullet, String(body))
        }

        // Ordered: 1. or 1) followed by space/tab
        if first.isASCII && first.isNumber {
            var idx = trimmed.startIndex
            var digits = ""
            while idx < trimmed.endIndex && trimmed[idx].isASCII && trimmed[idx].isNumber && digits.count < 9 {
                digits.append(trimmed[idx])
                idx = trimmed.index(after: idx)
            }
            guard !digits.isEmpty, idx < trimmed.endIndex, trimmed[idx] == "." || trimmed[idx] == ")" else {
                return nil
            }
            let afterDelim = trimmed.index(after: idx)
            guard afterDelim < trimmed.endIndex, trimmed[afterDelim] == " " || trimmed[afterDelim] == "\t" else {
                return nil
            }
            guard let number = Int(digits) else { return nil }
            let body = trimmed[afterDelim...].drop(while: { $0 == " " || $0 == "\t" })
            return (indent, .ordered(number), String(body))
        }

        return nil
    }

    private static func parseTableHeaderAndDelimiter(
        headerLine: String,
        delimiterLine: String
    ) -> (headers: [String], alignments: [MarkdownTableAlignment])? {
        guard headerLine.contains("|"), delimiterLine.contains("|") else { return nil }
        let headers = splitTableRow(headerLine)
        let delimiters = splitTableRow(delimiterLine)
        guard !headers.isEmpty, headers.count == delimiters.count else { return nil }

        var alignments: [MarkdownTableAlignment] = []
        alignments.reserveCapacity(delimiters.count)
        for cell in delimiters {
            let trimmed = cell.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            let leftColon = trimmed.hasPrefix(":")
            let rightColon = trimmed.hasSuffix(":")
            var core = Substring(trimmed)
            if leftColon { core = core.dropFirst() }
            if rightColon && !core.isEmpty { core = core.dropLast() }
            guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else { return nil }
            if leftColon && rightColon {
                alignments.append(.center)
            } else if rightColon {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return (headers, alignments)
    }

    static func splitTableRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") {
            trimmed.removeFirst()
        }
        if trimmed.hasSuffix("|") && !trimmed.hasSuffix("\\|") {
            trimmed.removeLast()
        }

        var cells: [String] = []
        var current = ""
        var inCode = false
        var escaped = false

        for ch in trimmed {
            if escaped {
                if ch == "|" {
                    current.append("|")
                } else {
                    current.append("\\")
                    current.append(ch)
                }
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if ch == "`" {
                inCode.toggle()
                current.append(ch)
                continue
            }
            if ch == "|" && !inCode {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped {
            current.append("\\")
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }
}

// MARK: - Inline Markdown Renderer

enum MarkdownInlineRenderer {
    /// Converts inline Markdown (`**bold**`, `*italic*`, `` `code` ``, `~~strike~~`, `[link](url)`)
    /// into a styled `AttributedString` tuned for the dark island surface.
    static func attributedString(
        _ source: String,
        fontSize: CGFloat,
        weight: Font.Weight = .regular,
        baseColor: Color,
        boldColor: Color? = nil,
        codeColor: Color = Nocturne.info,
        linkColor: Color = Nocturne.info,
        allowLinks: Bool = true
    ) -> AttributedString {
        guard !source.isEmpty else { return AttributedString() }

        let needsMarkdownParsing = source.contains(where: { "*_~`[\\<&".contains($0) })
        if !needsMarkdownParsing {
            var plain = AttributedString(source)
            plain.font = .system(size: fontSize, weight: weight)
            plain.foregroundColor = baseColor
            return plain
        }

        let sentinel: Character = "\u{200A}"
        let canStripSentinel = !source.contains(sentinel)
        let preprocessed = preprocessCJKEmphasis(source, sentinel: sentinel)
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        options.failurePolicy = .returnPartiallyParsedIfPossible

        var attributed = (try? AttributedString(markdown: preprocessed, options: options)) ?? AttributedString(source)

        if canStripSentinel && preprocessed.contains(sentinel) {
            let sentinelStr = String(sentinel)
            while let range = attributed.range(of: sentinelStr) {
                attributed.removeSubrange(range)
            }
        }

        for run in attributed.runs {
            let range = run.range
            let intent = run.inlinePresentationIntent ?? []
            let isCode = intent.contains(.code)
            let isBold = intent.contains(.stronglyEmphasized)
            let isItalic = intent.contains(.emphasized)
            let isStrike = intent.contains(.strikethrough)
            let hasLink = run.link != nil

            if isCode {
                var font = Font.system(size: max(9, fontSize - 0.5), weight: isBold ? .semibold : .regular, design: .monospaced)
                if isItalic { font = font.italic() }
                attributed[range].font = font
                attributed[range].foregroundColor = codeColor
                attributed[range].backgroundColor = Nocturne.cardHover
            } else {
                let effectiveWeight: Font.Weight = isBold ? .bold : weight
                var font = Font.system(size: fontSize, weight: effectiveWeight)
                if isItalic { font = font.italic() }
                attributed[range].font = font

                if hasLink {
                    attributed[range].foregroundColor = linkColor
                    if allowLinks {
                        attributed[range].underlineStyle = .single
                    } else {
                        attributed[range].link = nil
                    }
                } else if isBold, let boldColor {
                    attributed[range].foregroundColor = boldColor
                } else {
                    attributed[range].foregroundColor = baseColor
                }
            }

            if isStrike {
                attributed[range].strikethroughStyle = .single
            }
        }

        return attributed
    }

    /// CommonMark right-flanking rules reject `**中文（括号）**后续文字` because CJK punctuation
    /// before `**` followed by a CJK character fails punctuation flanking checks. Inserting a
    /// temporary Unicode `Zs` space sentinel outside code spans lets Foundation's parser recognize
    /// the emphasis cleanly, and the caller strips it back out so copied text stays clean.
    static func preprocessCJKEmphasis(_ input: String, sentinel: Character = "\u{200A}") -> String {
        guard input.contains("**") else { return input }

        let chars = Array(input)
        var out = ""
        out.reserveCapacity(input.count + 8)

        var i = 0
        var inCode = false
        var codeTickCount = 0

        while i < chars.count {
            let ch = chars[i]
            if ch == "`" {
                var ticks = 0
                while i + ticks < chars.count && chars[i + ticks] == "`" {
                    ticks += 1
                }
                for _ in 0..<ticks { out.append("`") }
                if !inCode {
                    inCode = true
                    codeTickCount = ticks
                } else if ticks == codeTickCount {
                    inCode = false
                    codeTickCount = 0
                }
                i += ticks
                continue
            }

            if !inCode && ch == "*" {
                var stars = 0
                while i + stars < chars.count && chars[i + stars] == "*" {
                    stars += 1
                }
                if stars == 2 || stars == 3 {
                    let prev: Character? = i > 0 ? chars[i - 1] : nil
                    let next: Character? = i + stars < chars.count ? chars[i + stars] : nil
                    let prevIsPunct = prev.map(isCJKOrClosingPunctuation) ?? false
                    let nextIsPunct = next.map(isCJKOrOpeningPunctuation) ?? false
                    let prevIsWord = prev.map(isCJKOrWordChar) ?? false
                    let nextIsWord = next.map(isCJKOrWordChar) ?? false
                    let run = String(repeating: "*", count: stars)

                    if prevIsWord && nextIsPunct {
                        out.append(sentinel)
                        out.append(run)
                    } else if prevIsPunct && nextIsWord {
                        out.append(run)
                        out.append(sentinel)
                    } else {
                        out.append(run)
                    }
                } else {
                    out.append(String(repeating: "*", count: stars))
                }
                i += stars
                continue
            }

            out.append(ch)
            i += 1
        }

        return out
    }

    private static func isCJKOrClosingPunctuation(_ ch: Character) -> Bool {
        let punct = "）)】】》〉」』”’！!？?。.,，、；;：:…~～%％"
        return punct.contains(ch)
    }

    private static func isCJKOrOpeningPunctuation(_ ch: Character) -> Bool {
        let punct = "（(【[《〈「『“‘@#¥￥$"
        return punct.contains(ch)
    }

    private static func isCJKOrWordChar(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x3040...0x30FF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
            || ch.isLetter
            || ch.isNumber
    }
}

// MARK: - SwiftUI Message View

struct MarkdownMessageView: View {
    let text: String
    var fontSize: CGFloat = 11.5
    var textColor: Color = Nocturne.title.opacity(0.92)
    var boldColor: Color = Nocturne.title
    var compact: Bool = false
    var readingMode: Bool = false
    var expandsWidth: Bool = false
    var allowLinks: Bool = true
    var depth: Int = 0

    private var blockSpacing: CGFloat { readingMode ? Space.m : compact ? Space.xs : Space.s }
    private var paragraphLineSpacing: CGFloat { readingMode ? Space.xs : Space.none }
    private var listItemSpacing: CGFloat { readingMode ? Space.s : Space.xs }
    private var listLineSpacing: CGFloat { readingMode ? Space.xs : Space.none }

    private var blocks: [MarkdownBlock] {
        MarkdownBlockParser.parse(text)
    }

    private var needsFullWidth: Bool {
        if expandsWidth { return true }
        return blocks.contains { block in
            switch block {
            case .codeBlock, .table, .thematicBreak, .blockquote:
                return true
            case .heading, .paragraph, .list:
                return false
            }
        }
    }

    var body: some View {
        let parsed = blocks
        VStack(alignment: .leading, spacing: blockSpacing) {
            ForEach(Array(parsed.enumerated()), id: \.offset) { index, block in
                blockView(block, isFirst: index == 0)
            }
        }
        .frame(maxWidth: needsFullWidth ? .infinity : nil, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock, isFirst: Bool) -> some View {
        switch block {
        case let .heading(level, content):
            let size = headingFontSize(for: level)
            let weight: Font.Weight = level <= 2 ? .bold : .semibold
            Text(inline(content, fontSize: size, weight: weight, baseColor: Nocturne.title, boldColor: Nocturne.title))
                .lineSpacing(readingMode ? Space.xs : 0)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, isFirst ? 0 : (readingMode ? (level <= 2 ? Space.s : Space.xs) : Space.xs))

        case let .paragraph(content):
            Text(inline(content, fontSize: fontSize, weight: .regular, baseColor: textColor, boldColor: boldColor))
                .lineSpacing(paragraphLineSpacing)
                .fixedSize(horizontal: false, vertical: true)

        case let .codeBlock(language, code):
            MarkdownCodeBlockView(
                language: language,
                code: code,
                fontSize: readingMode ? max(11.5, fontSize - 1.5) : max(9.5, fontSize - 1),
                compact: compact,
                readingMode: readingMode
            )

        case let .list(items):
            VStack(alignment: .leading, spacing: listItemSpacing) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: readingMode ? Space.s : Space.xs) {
                        listMarkerView(item.marker, indent: item.indent)
                        Text(inline(item.text, fontSize: fontSize, weight: .regular, baseColor: textColor, boldColor: boldColor))
                            .lineSpacing(listLineSpacing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.indent) * (readingMode ? Space.l : Space.m))
                }
            }

        case let .blockquote(content):
            HStack(alignment: .top, spacing: readingMode ? Space.m : Space.s) {
                Capsule(style: .continuous)
                    .fill(Nocturne.info.opacity(0.55))
                    .frame(width: Stroke.accent)
                if depth < 2 {
                    MarkdownMessageView(
                        text: content,
                        fontSize: fontSize,
                        textColor: Nocturne.secondary,
                        boldColor: Nocturne.title.opacity(0.9),
                        compact: compact,
                        readingMode: readingMode,
                        expandsWidth: true,
                        allowLinks: allowLinks,
                        depth: depth + 1
                    )
                } else {
                    Text(inline(content, fontSize: fontSize, weight: .regular, baseColor: Nocturne.secondary, boldColor: Nocturne.title.opacity(0.9)))
                        .lineSpacing(listLineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, readingMode ? Space.xs : 0)

        case let .table(headers, alignments, rows):
            MarkdownTableView(
                headers: headers,
                alignments: alignments,
                rows: rows,
                fontSize: readingMode ? max(11.5, fontSize - 1) : max(10, fontSize - 0.5),
                textColor: textColor,
                boldColor: boldColor,
                allowLinks: allowLinks,
                readingMode: readingMode
            )

        case .thematicBreak:
            Rectangle()
                .fill(Nocturne.lineStrong)
                .frame(height: Stroke.hair)
                .padding(.vertical, readingMode ? Space.s : Space.xs)
        }
    }

    @ViewBuilder
    private func listMarkerView(_ marker: MarkdownListItem.Marker, indent: Int) -> some View {
        switch marker {
        case .bullet:
            Text(indent == 0 ? "•" : "◦")
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundColor(Nocturne.info.opacity(0.85))
                .fixedSize()
        case let .ordered(number):
            Text("\(number).")
                .font(.system(size: fontSize - 0.5, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(Nocturne.info.opacity(0.85))
                .fixedSize()
        case let .task(checked):
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: fontSize - 1, weight: .semibold))
                .foregroundColor(checked ? Nocturne.settled : Nocturne.faint)
        }
    }

    private func headingFontSize(for level: Int) -> CGFloat {
        let delta: CGFloat
        if readingMode {
            switch level {
            case 1: delta = 4.5
            case 2: delta = 2.5
            case 3: delta = 1.2
            default: delta = 0.5
            }
        } else {
            switch level {
            case 1: delta = compact ? 2.0 : 3.0
            case 2: delta = compact ? 1.5 : 2.0
            case 3: delta = compact ? 0.5 : 1.0
            default: delta = 0
            }
        }
        return fontSize + delta
    }

    private func inline(
        _ content: String,
        fontSize: CGFloat,
        weight: Font.Weight,
        baseColor: Color,
        boldColor: Color
    ) -> AttributedString {
        MarkdownInlineRenderer.attributedString(
            content,
            fontSize: fontSize,
            weight: weight,
            baseColor: baseColor,
            boldColor: boldColor,
            allowLinks: allowLinks
        )
    }
}

/// Blocks clip their own rows, so the ground has no inset of its own.
private struct BlockGround: ViewModifier {
    let role: SurfaceRole
    @Environment(\.corner) private var corner
    func body(content: Content) -> some View {
        let radius = corner?.inner ?? Radius.s
        content.clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous)).surface(role, inset: Space.none, radius: radius)
    }
}

// MARK: - Code Block View

private struct MarkdownCodeBlockView: View {
    let language: String?
    let code: String
    let fontSize: CGFloat
    let compact: Bool
    var readingMode: Bool = false

    @State private var didCopy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !compact || (language != nil && !(language?.isEmpty ?? true)) {
                HStack(spacing: Space.xs) {
                    Text(language ?? "code")
                        .type(readingMode ? .caption : .micro, .medium, design: .monospaced)
                        .foregroundColor(Nocturne.faint)
                    Spacer(minLength: Space.s)
                    Button {
                        copyCode()
                    } label: {
                        HStack(spacing: Space.xs) {
                            Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                                .type(.micro, .semibold)
                            Text(didCopy ? T("已复制", "Copied") : T("复制", "Copy"))
                                .type(readingMode ? .caption : .micro, .medium)
                        }
                        .foregroundColor(didCopy ? Nocturne.settled : Nocturne.secondary)
                        .padding(.horizontal, Space.s)
                        .padding(.vertical, Space.xs)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(Pressable(wide: true))
                    .help(T("复制代码块", "Copy code"))
                }
                .padding(.horizontal, readingMode ? Space.m : Space.s)
                .padding(.vertical, readingMode ? Space.s : Space.xs)
                .background(Nocturne.card)

                Rectangle()
                    .fill(Nocturne.line)
                    .frame(height: Stroke.hair)
            }

            ScrollView(.horizontal, showsIndicators: readingMode) {
                Text(verbatim: code)
                    .font(.system(size: fontSize, design: .monospaced))
                    .lineSpacing(readingMode ? Space.xs : Space.none)
                    .foregroundColor(Nocturne.title.opacity(0.92))
                    .fixedSize(horizontal: true, vertical: true)
                    .textSelection(.enabled)
                    .padding(.horizontal, readingMode ? Space.m : Space.s)
                    .padding(.vertical, readingMode ? Space.m : Space.s)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(BlockGround(role: .well))
    }

    private func copyCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        didCopy = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            didCopy = false
        }
    }
}

// MARK: - Table View

private struct MarkdownTableView: View {
    let headers: [String]
    let alignments: [MarkdownTableAlignment]
    let rows: [[String]]
    let fontSize: CGFloat
    let textColor: Color
    let boldColor: Color
    let allowLinks: Bool
    var readingMode: Bool = false

    var body: some View {
        Group {
            if headers.count <= 4 {
                tableGrid(maxCellWidth: nil)
            } else {
                ScrollView(.horizontal, showsIndicators: readingMode) {
                    tableGrid(maxCellWidth: readingMode ? 240 : 200)
                }
            }
        }
        .modifier(BlockGround(role: .card))
    }

    private func tableGrid(maxCellWidth: CGFloat?) -> some View {
        let hPad: CGFloat = readingMode ? Space.m : Space.s
        let headerVPad = readingMode ? Space.s : Space.xs
        let cellVPad = readingMode ? Space.s : Space.xs
        return Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(headers.enumerated()), id: \.offset) { col, title in
                    let align = col < alignments.count ? alignments[col] : .leading
                    Text(MarkdownInlineRenderer.attributedString(
                        title,
                        fontSize: fontSize,
                        weight: .semibold,
                        baseColor: Nocturne.title,
                        boldColor: Nocturne.title,
                        allowLinks: allowLinks
                    ))
                    .multilineTextAlignment(align.textAlignment)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, hPad)
                    .padding(.vertical, headerVPad)
                    .frame(maxWidth: maxCellWidth ?? .infinity, alignment: align.frameAlignment)
                }
            }
            .background(Nocturne.cardHover)

            ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                Rectangle()
                    .fill(Nocturne.line)
                    .frame(height: Stroke.hair)
                    .gridCellUnsizedAxes(.horizontal)

                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { col, cell in
                        let align = col < alignments.count ? alignments[col] : .leading
                        Text(MarkdownInlineRenderer.attributedString(
                            cell,
                            fontSize: fontSize,
                            weight: .regular,
                            baseColor: textColor,
                            boldColor: boldColor,
                            allowLinks: allowLinks
                        ))
                        .multilineTextAlignment(align.textAlignment)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, hPad)
                        .padding(.vertical, cellVPad)
                        .frame(maxWidth: maxCellWidth ?? .infinity, alignment: align.frameAlignment)
                    }
                }
                .background(rowIdx % 2 == 1 ? Nocturne.card : Color.clear)
            }
        }
    }
}
