import Foundation
import Testing
@testable import StrapsMessages

private typealias Markdown = MessageMarkdown

private func prose(_ text: String) -> [Markdown.Run] {
    guard case .prose(let runs) = Markdown.parse(text).first?.content else { return [] }
    return runs
}

@Test func markdownStyles() {
    let runs = prose("**a *b*** ~~c~~ `**d**`")
    #expect(runs.map(\.text).joined() == "a b c **d**")
    #expect(runs.first?.styles == [.bold])
    #expect(runs.dropFirst().first?.styles == [.bold, .italic])
    #expect(runs.first(where: { $0.text == "c" })?.styles == [.strike])
    #expect(runs.last?.styles == [.code])
    let literal = "a <b>c</b> <!-- d --> snake_case 2 * 3 * 4\n[a]: https://example.com"
    #expect(prose(literal).map(\.text).joined() == literal)
}

@Test func markdownDestinations() {
    let web = "https://example.org/a(b)"
    #expect(prose("[docs](\(web))").first?.link?.absoluteString == web)
    #expect(prose("<HTTP://example.org>").first?.link?.host == "example.org")
    #expect(prose("![](\(web))").first?.text == web)
    #expect(prose("![description](\(web))").first?.link?.absoluteString == web)
    let nested = prose("[![description](https://image.org)](\(web))")
    #expect(nested.first?.text == "description")
    #expect(nested.first?.link?.absoluteString == web)
    for target in ["file:///a", "intent://a", "src/a", "https://example.org/\u{202e}gpj", "http://a/ b", "http://a/é"] {
        let blocked = prose("[x](\(target))")
        #expect(blocked.allSatisfy { $0.link == nil })
        #expect(blocked.map(\.text).joined() == "x (\(target))")
    }
}

@Test func markdownReferences() {
    let web = "https://example.org/docs"
    let definition = "[a b]: <\(web)> \"title\""
    let blocks = Markdown.parse("[docs][A  B] [a b][] ![a b]\n\n\(definition)\n[a b]: https://other.org")
    #expect(blocks.first?.content == .prose([.init(text: "docs", link: URL(string: web)), .init(text: " "),
                                           .init(text: "a b", link: URL(string: web)), .init(text: " "),
                                           .init(text: "a b", link: URL(string: web))]))
    #expect(blocks.dropFirst().first?.content == .prose([.init(text: definition)]))
    #expect(prose("[x]\n\n[x]: file:///a") == [.init(text: "x"), .init(text: " (file:///a)")])
    #expect(prose("[x]\n\n```\n[x]: \(web)\n```") == [.init(text: "[x]")])
    let expansion = String(repeating: "[x] ", count: 100) + "\n\n[x]: " + String(repeating: "a", count: 200)
    #expect(Markdown.parse(expansion).first?.content == .source(expansion))
}

@Test func markdownListContinuation() {
    let blocks = Markdown.parse("3. a\n   more\n   - b\nlazy\n4. c\n\n   next\n\noutside")
    #expect(blocks.map(\.marker) == ["3.", "•", "4.", "", ""])
    #expect(blocks.map(\.indent) == [0, 1, 0, 1, 0])
    #expect(blocks.first?.content == .prose([.init(text: "a\nmore")]))
    #expect(blocks.dropFirst().first?.content == .prose([.init(text: "b\nlazy")]))
    #expect(Markdown.parse("- ```\n  x\n  ```").first?.content == .code("x"))
}
@Test func markdownStructure() {
    let blocks = Markdown.parse("## Title\n> 1. a\n>   - b\n> ```swift\n> **literal**\n> ```")
    #expect(Markdown.parse("- -5").first?.content == .prose([.init(text: "-5")]))
    #expect(Markdown.parse("- - 5").first?.marker == "• •")
    #expect(Markdown.parse("* * *").first?.marker == "• • •")
    #expect(blocks.first?.heading == 2)
    #expect(blocks.map(\.quotes) == [0, 1, 1, 1])
    #expect(blocks.map(\.marker) == ["", "1.", "•", ""])
    #expect(blocks.map(\.indent) == [0, 0, 1, 0])
    #expect(blocks.last?.content == .code("**literal**"))
    #expect(Markdown.parse("~~~~~~~~\nx").first?.content == .code("x"))
    #expect(Markdown.parse(">>>>>>>>>> x").first?.quotes == 6)
    #expect(Markdown.parse(String(repeating: "- ", count: 30) + "x").first?.indent == 5)
}

@Test func markdownTables() {
    let table = "a | b\n---|:-:\n**1**|2\\|3"
    let first = Markdown.parse(table).first?.content
    let header = [[Markdown.Run(text: "a")], [Markdown.Run(text: "b")]]
    let row = [[Markdown.Run(text: "1", styles: [.bold])], [Markdown.Run(text: "2|3")]]
    #expect(first == .table([header, row], [.leading, .center]))
    #expect(Markdown.parse("a|b\n:-|-:").first?.content == .table([header], [.leading, .trailing]))
    let nested = "- a|b\n  -|-\n  1|2|3"
    #expect(Markdown.parse(nested).first?.marker == "")
    #expect(Markdown.parse(nested).first?.content == .code(nested))
    let wide = table + "|extra"
    #expect(Markdown.parse(wide).first?.content == .code(wide))
    let grid = String(repeating: "|a", count: 200) + "|\n" + String(repeating: "|-", count: 200) + "|\n1|"
    let grids = Markdown.parse(grid + "\n\n" + grid)
    #expect(grids.last?.content == .code(grid))
    let huge = grid + String(repeating: "\n1|", count: 60)
    #expect(prose(huge).first?.text == huge)
}

@Test func markdownLimits() {
    let boundary = "**a**" + String(repeating: "x", count: 16_379)
    #expect(prose(boundary).first?.styles == [.bold])
    let brackets = String(repeating: "[", count: 501)
    let blocks = String(repeating: "# x\n", count: 201)
    let styles = String(repeating: "**a** b ", count: 1001)
    for source in [boundary + "x", brackets, blocks, styles, " \n"] {
        #expect(Markdown.parse(source).first?.content == .source(source))
    }
}
