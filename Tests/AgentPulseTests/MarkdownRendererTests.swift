import SwiftUI
import Testing
@testable import AgentPulse

@Suite("MarkdownBlockParser")
struct MarkdownBlockParserTests {
    @Test func parsesHeadingsAndParagraphs() {
        let md = """
        # 总览
        ### 第二节 ###

        第一行
        第二行

        #123 不是标题
        """
        let blocks = MarkdownBlockParser.parseUncached(md)
        #expect(blocks == [
            .heading(level: 1, text: "总览"),
            .heading(level: 3, text: "第二节"),
            .paragraph(text: "第一行\n第二行"),
            .paragraph(text: "#123 不是标题")
        ])
    }

    @Test func parsesFencedCodeBlocksIncludingUnclosed() {
        let md = """
        ```swift
        let x = 1
        print(x)
        ```

        ~~~bash
        echo "truncated"
        """
        let blocks = MarkdownBlockParser.parseUncached(md)
        #expect(blocks == [
            .codeBlock(language: "swift", code: "let x = 1\nprint(x)"),
            .codeBlock(language: "bash", code: "echo \"truncated\"")
        ])
    }

    @Test func parsesListsWithNestingAndTasks() {
        let md = """
        - 第一项
          - 子项 A
          - 子项 B
        - [x] 已完成
        - [ ] 待处理

        1. 步骤一
        2. 步骤二
        """
        let blocks = MarkdownBlockParser.parseUncached(md)
        #expect(blocks == [
            .list([
                MarkdownListItem(indent: 0, marker: .bullet, text: "第一项"),
                MarkdownListItem(indent: 1, marker: .bullet, text: "子项 A"),
                MarkdownListItem(indent: 1, marker: .bullet, text: "子项 B"),
                MarkdownListItem(indent: 0, marker: .task(checked: true), text: "已完成"),
                MarkdownListItem(indent: 0, marker: .task(checked: false), text: "待处理"),
                MarkdownListItem(indent: 0, marker: .ordered(1), text: "步骤一"),
                MarkdownListItem(indent: 0, marker: .ordered(2), text: "步骤二")
            ])
        ])
    }

    @Test func parsesBlockquotesAndThematicBreaks() {
        let md = """
        > 引用第一行
        > 引用第二行

        ---

        后续正文
        """
        let blocks = MarkdownBlockParser.parseUncached(md)
        #expect(blocks == [
            .blockquote(text: "引用第一行\n引用第二行"),
            .thematicBreak,
            .paragraph(text: "后续正文")
        ])
    }

    @Test func parsesPipeTablesWithAlignmentsAndEscapes() {
        let md = """
        | 项目 | 状态 | 进度 |
        | :--- | :---: | ---: |
        | `agent-pulse` | **推进中** | 80% |
        | foo \\| bar | `a | b` | 100% |
        """
        let blocks = MarkdownBlockParser.parseUncached(md)
        #expect(blocks == [
            .table(
                headers: ["项目", "状态", "进度"],
                alignments: [.leading, .center, .trailing],
                rows: [
                    ["`agent-pulse`", "**推进中**", "80%"],
                    ["foo | bar", "`a | b`", "100%"]
                ]
            )
        ])
    }
    @Test func formatsPeekExcerptsSoLeadingMarkdownBlocksParse() {
        let single = TriageEngine.formatExcerpt(label: "回复原文片段", text: "要我运行测试吗？")
        #expect(single == "回复原文片段 · 要我运行测试吗？")

        let heading = TriageEngine.formatExcerpt(label: "回复原文片段", text: "### 改动总结\n- 修复了 **渲染**")
        let blocks = MarkdownBlockParser.parseUncached(heading)
        #expect(blocks == [
            .paragraph(text: "回复原文片段"),
            .heading(level: 3, text: "改动总结"),
            .list([MarkdownListItem(indent: 0, marker: .bullet, text: "修复了 **渲染**")])
        ])
    }
}

@Suite("MarkdownInlineRenderer")
struct MarkdownInlineRendererTests {
    @Test func rendersBoldItalicCodeStrikeAndLinks() {
        let attr = MarkdownInlineRenderer.attributedString(
            "普通 **加粗** *斜体* `git status` ~~删除~~ [文档](https://example.com)",
            fontSize: 11.5,
            baseColor: .white
        )

        #expect(String(attr.characters) == "普通 加粗 斜体 git status 删除 文档")

        let boldRun = attr.runs.first { String(attr[$0.range].characters) == "加粗" }
        #expect(boldRun?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)

        let italicRun = attr.runs.first { String(attr[$0.range].characters) == "斜体" }
        #expect(italicRun?.inlinePresentationIntent?.contains(.emphasized) == true)

        let codeRun = attr.runs.first { String(attr[$0.range].characters) == "git status" }
        #expect(codeRun?.inlinePresentationIntent?.contains(.code) == true)

        let strikeRun = attr.runs.first { String(attr[$0.range].characters) == "删除" }
        #expect(strikeRun?.inlinePresentationIntent?.contains(.strikethrough) == true)

        let linkRun = attr.runs.first { String(attr[$0.range].characters) == "文档" }
        #expect(linkRun?.link == URL(string: "https://example.com"))
    }

    @Test func disablesLinksWhenRequested() {
        let attr = MarkdownInlineRenderer.attributedString(
            "查看 [README](https://example.com)",
            fontSize: 11.5,
            baseColor: .white,
            allowLinks: false
        )
        #expect(String(attr.characters) == "查看 README")
        #expect(attr.runs.allSatisfy { $0.link == nil })
    }

    @Test func handlesCJKPunctuationAdjacentBoldWithoutLeakingZeroWidthSpaces() {
        let attr = MarkdownInlineRenderer.attributedString(
            "请选择**方案 A（推荐）**直接继续，以及中文**（说明）**测试",
            fontSize: 11.5,
            baseColor: .white
        )
        let rendered = String(attr.characters)
        #expect(rendered == "请选择方案 A（推荐）直接继续，以及中文（说明）测试")
        #expect(!rendered.contains("\u{200A}"))

        let boldTexts = attr.runs
            .filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
            .map { String(attr[$0.range].characters) }
        #expect(boldTexts == ["方案 A（推荐）", "（说明）"])
    }

    @Test func preservesCodeSpansAndIntrawordUnderscores() {
        let attr = MarkdownInlineRenderer.attributedString(
            "检查 `**not_bold**` 和 foo_bar_baz",
            fontSize: 11.5,
            baseColor: .white
        )
        #expect(String(attr.characters) == "检查 **not_bold** 和 foo_bar_baz")
        let codeRun = attr.runs.first { String(attr[$0.range].characters) == "**not_bold**" }
        #expect(codeRun?.inlinePresentationIntent?.contains(.code) == true)
        #expect(codeRun?.inlinePresentationIntent?.contains(.stronglyEmphasized) != true)
    }

    @Test func plainTextFastPathPreservesNewlines() {
        let attr = MarkdownInlineRenderer.attributedString(
            "第一行\n第二行",
            fontSize: 11.5,
            baseColor: .white
        )
        #expect(String(attr.characters) == "第一行\n第二行")
    }
}
