import Foundation

struct MessageMarkdown {
    enum Style: Hashable { case bold, italic, strike, code }
    struct Run: Equatable {
        var text: String
        var styles: Set<Style> = []
        var link: URL?
    }
    enum Column: Equatable { case leading, center, trailing }
    enum Content: Equatable {
        case prose([Run])
        case code(String)
        case table([[[Run]]], [Column])
        case source(String)
    }
    struct Block: Equatable {
        var content: Content
        var heading = 0
        var quotes = 0
        var indent = 0
        var marker = ""
    }

    static func web(_ target: String) -> URL? {
        guard target.utf8.allSatisfy({ (33...126).contains($0) }),
              let url = URL(string: target, encodingInvalidCharacters: false),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else { return nil }
        return url
    }

    static func parse(_ source: String) -> [Block] {
        let fallback = [Block(content: .source(source))]
        guard source.utf16.count <= 16_384, source.utf8.filter({ $0 == 91 }).count <= 500 else { return fallback }
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var parser = MessageMarkdown()
        var result = parser.blocks(lines, tables: true)
        let tables = !parser.hugeTable
        if !tables {
            parser = MessageMarkdown()
            result = parser.blocks(lines, tables: false)
        }
        if !parser.references.isEmpty {
            parser = MessageMarkdown(references: parser.references)
            result = parser.blocks(lines, tables: tables)
        }
        guard !result.isEmpty, result.count <= 200, parser.marks <= 1000, parser.expanded <= 16_384 else { return fallback }
        return result
    }

    private var references: [String: Substring] = [:]
    private var expanded = 0
    private var marks = 0
    private var cells = 0
    private var hugeTable = false

    private static func unquote(_ line: Substring) -> (Int, Substring) {
        var rest = line
        var depth = 0
        while rest.first == ">" {
            depth += 1
            rest = rest.dropFirst()
            if rest.first == " " { rest = rest.dropFirst() }
        }
        return (depth, rest)
    }

    private mutating func blocks(_ lines: [Substring], tables: Bool) -> [Block] {
        var result: [Block] = []
        var i = 0
        var list: (depth: Int, spaces: Int, indent: Int)?
        while i < lines.count && result.count <= 200 && marks <= 1000 {
            let start = i
            let (depth, body) = Self.unquote(lines[i])
            i += 1
            var line = body.drop(while: \.isWhitespace)
            if line.isEmpty { continue }
            var block = Block(content: .prose([]), quotes: min(6, depth))
            marks += block.quotes
            let spaces = body.count - line.count
            while let item = line.prefixMatch(of: /([-+*]|[0-9]{1,9}[.)])(?:[ \t]+|$)/) {
                block.indent = min(5, block.marker.isEmpty ? spaces / 2 : block.indent + 1)
                if !block.marker.isEmpty { block.marker += " " }
                block.marker += item.1.count == 1 ? "•" : String(item.1)
                line = line[item.range.upperBound...]
            }
            let padding = body.count - line.count
            if !block.marker.isEmpty {
                list = (depth, padding, min(6, block.indent + 1))
                marks += 1
            } else if let item = list, item.depth == depth, spaces >= item.spaces {
                block.indent = item.indent
                marks += 1
            } else {
                list = nil
            }
            let fence = line.prefix { $0 == line.first && ($0 == "`" || $0 == "~") }
            if fence.count >= 3 {
                var code: [Substring] = []
                while i < lines.count {
                    let (level, value) = depth == 0 ? (0, lines[i]) : Self.unquote(lines[i])
                    guard level == depth else { break }
                    i += 1
                    let trimmed = value.drop(while: \.isWhitespace)
                    if trimmed.hasPrefix(fence) && trimmed.drop(while: { $0 == fence.first }).allSatisfy(\.isWhitespace) { break }
                    code.append(value.dropFirst(value.prefix(padding).prefix(while: \.isWhitespace).count))
                }
                block.content = .code(code.joined(separator: "\n"))
            } else if tables, line.contains("|"), i < lines.count, Self.unquote(lines[i]).0 == depth,
                      let alignment = Self.tableAlignment(line, separator: Self.unquote(lines[i]).1) {
                let width = alignment.count
                i += 1
                var rows = [Self.columns(line)]
                while i < lines.count {
                    let (level, row) = Self.unquote(lines[i])
                    guard level == depth, row.contains("|") else { break }
                    rows.append(Self.columns(row))
                    i += 1
                }
                let size = width * rows.count
                if size > 10_000 { hugeTable = true; return [] }
                cells += size
                if cells > 500 || rows.contains(where: { $0.count > width }) {
                    block = Block(content: .code(lines[start..<i].joined(separator: "\n")))
                } else {
                    block.content = .table(rows.map { row in
                        (0..<width).map { column in column < row.count ? runs(row[column][...]) : [] }
                    }, alignment)
                }
            } else if let definition = line.wholeMatch(of: /\[([^\[\]]+)\]:[ \t]*(<[^<>]+>|\S+)(?:[ \t]+(?:"[^"]*"|'[^']*'|\([^)]*\)))?[ \t]*/),
                      !definition.1.allSatisfy(\.isWhitespace) {
                let key = Self.referenceKey(definition.1)
                let target = definition.2
                if references[key] == nil {
                    references[key] = target.first == "<" && target.last == ">" ? target.dropFirst().dropLast() : target
                }
                block.content = .prose([Run(text: String(line))])
            } else {
                if let title = line.prefixMatch(of: /(#{1,6})[ \t]+/) {
                    block.heading = title.1.count
                    marks += 1
                    line = line[title.range.upperBound...]
                }
                var paragraph = String(line)
                if block.heading == 0 {
                    while i < lines.count {
                        let (level, next) = Self.unquote(lines[i])
                        guard level == depth, !next.allSatisfy(\.isWhitespace),
                              next.prefixMatch(of: /[ \t]*(?:#{1,6}\s|```|~~~|(?:[-+*]|[0-9]{1,9}[.)])(?:\s|$))/) == nil,
                              !(tables && next.contains("|")) else { break }
                        paragraph += "\n" + (list == nil ? next : next.drop(while: \.isWhitespace))
                        i += 1
                    }
                }
                block.content = .prose(runs(paragraph[...]))
            }
            result.append(block)
        }
        return result
    }

    private static func columns(_ text: Substring) -> [String] {
        var row = text.trimmingCharacters(in: .whitespaces)[...]
        if row.first == "|" { row = row.dropFirst() }
        var cells: [String] = []
        var cell = ""
        while let c = row.popFirst() {
            if c == "|" {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else if c == "\\", row.first == "|" {
                cell.append("|")
                row = row.dropFirst()
            } else {
                cell.append(c)
            }
        }
        if !cell.isEmpty { cells.append(cell.trimmingCharacters(in: .whitespaces)) }
        return cells
    }

    private static func tableAlignment(_ header: Substring, separator: Substring) -> [Column]? {
        let parts = columns(separator)
        guard !parts.isEmpty, parts.count == columns(header).count,
              parts.allSatisfy({ $0.wholeMatch(of: /:?-+:?/) != nil }) else { return nil }
        return parts.map { part in
            guard part.last == ":" else { return .leading }
            return part.first == ":" ? .center : .trailing
        }
    }

    private static func pair(_ text: Substring, open: Character, close: Character) -> (Substring, Substring)? {
        guard text.first == open else { return nil }
        var depth = 1
        let body = text.dropFirst()
        for index in body.indices {
            if body[index] == open { depth += 1 }
            if body[index] == close { depth -= 1 }
            if depth == 0 { return (body[..<index], body[index...].dropFirst()) }
        }
        return nil
    }

    private static func referenceKey(_ label: Substring) -> String {
        label.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    private mutating func destination(_ label: Substring, suffix: Substring) -> (Substring, Substring)? {
        if let pair = Self.pair(suffix, open: "(", close: ")") { return pair }
        guard !references.isEmpty else { return nil }
        let (id, after) = Self.pair(suffix, open: "[", close: "]") ?? (label, suffix)
        guard let target = references[Self.referenceKey(id.isEmpty ? label : id)] else { return nil }
        expanded += target.utf16.count
        guard expanded <= 16_384 else { return nil }
        return (target, after)
    }
    private mutating func runs(_ input: Substring, styles: Set<Style> = [], link: URL? = nil, depth: Int = 0) -> [Run] {
        guard depth < 12 else { return [Run(text: String(input), styles: styles, link: link)] }
        var text = input
        var result: [Run] = []
        var plain = ""
        func flush() {
            if !plain.isEmpty { result.append(Run(text: plain, styles: styles, link: link)); plain = "" }
        }
        while let c = text.first, marks <= 1000 {
            let image = text.hasPrefix("![")
            if (image || c == "["), let (label, suffix) = Self.pair(text.dropFirst(image ? 1 : 0), open: "[", close: "]"),
               let (target, after) = destination(label, suffix: suffix), !target.isEmpty {
                flush()
                let url = Self.web(String(target))
                if url != nil && link == nil { marks += 1 }
                let destination = link ?? url
                if label.allSatisfy(\.isWhitespace) {
                    result.append(Run(text: String(target), styles: styles, link: destination))
                } else {
                    result += runs(label, styles: styles, link: destination, depth: depth + 1)
                    if (url == nil || (link != nil && !image)) && target != label { plain += " (\(target))" }
                }
                text = after
                continue
            }
            if c == "<" {
                guard let end = text.firstIndex(of: ">") else { plain += text; break }
                let value = String(text[text.index(after: text.startIndex)..<end])
                if let url = Self.web(value) {
                    flush()
                    marks += 1
                    result.append(Run(text: value, styles: styles, link: link ?? url))
                } else {
                    plain += text[...end]
                }
                text = text[end...].dropFirst()
                continue
            }
            if "*_~`".contains(c), !(c == "_" && plain.last?.isLetter == true) {
                let count = text.prefix(while: { $0 == c }).count
                let length = c == "`" ? count : min(count, 2)
                let delimiter = String(repeating: String(c), count: length)
                let body = text.dropFirst(length)
                if (c != "~" || length == 2), (c == "`" || body.first?.isWhitespace == false),
                   var end = body.range(of: delimiter), end.lowerBound != body.startIndex,
                   c == "`" || body[..<end.lowerBound].last?.isWhitespace == false {
                    if length == 2 && (c == "*" || c == "_"), body[end.upperBound...].first == c {
                        end = body.index(after: end.lowerBound)..<body.index(after: end.upperBound)
                    }
                    flush()
                    marks += 1
                    let value = body[..<end.lowerBound]
                    if c == "`" {
                        result.append(Run(text: String(value), styles: styles.union([.code]), link: link))
                    } else {
                        let style: Style = c == "~" ? .strike : length == 2 ? .bold : .italic
                        result += runs(value, styles: styles.union([style]), link: link, depth: depth + 1)
                    }
                    text = body[end.upperBound...]
                    continue
                }
                plain += text.prefix(count)
                text = text.dropFirst(count)
                continue
            }
            plain.append(c)
            text = text.dropFirst()
        }
        flush()
        return result
    }
}

#if os(iOS)
import SwiftUI

struct MarkdownView: View {
    let text: String
    @Environment(\.openURL) private var openURL
    @State private var pending: URL?

    var body: some View {
        let blocks = MessageMarkdown.parse(text)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks.indices, id: \.self) { index in
                let block = blocks[index]
                HStack(alignment: .top, spacing: 6) {
                    ForEach(0..<block.quotes, id: \.self) { _ in
                        Rectangle().fill(.secondary).frame(width: 2)
                    }
                    if !block.marker.isEmpty { Text(verbatim: block.marker) }
                    content(block)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, CGFloat(block.indent * 12))
                .textSelection(.enabled)
            }
        }
        .id(text)
        .environment(\.openURL, OpenURLAction { url in
            guard let target = MessageMarkdown.web(url.absoluteString) else { return .discarded }
            pending = target
            return .handled
        })
        .alert("Open link?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { url in
            Button("Open in browser") { openURL(url) }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text(verbatim: url.absoluteString)
        }
    }

    @ViewBuilder private func content(_ block: MessageMarkdown.Block) -> some View {
        switch block.content {
        case .source(let value): Text(verbatim: value)
        case .prose(let runs):
            styled(runs)
                .font(block.heading == 0 ? .body : block.heading == 1 ? .title2 : .headline)
                .accessibilityAddTraits(block.heading == 0 ? [] : .isHeader)
        case .code(let value):
            ScrollView(.horizontal) {
                Text(verbatim: value).font(.system(.callout, design: .monospaced)).fixedSize().padding(8)
            }
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        case .table(let rows, let alignment):
            ScrollView(.horizontal) {
                Grid(alignment: .leading) {
                    ForEach(rows.indices, id: \.self) { y in
                        GridRow {
                            ForEach(rows[y].indices, id: \.self) { x in
                                styled(rows[y][x]).fontWeight(y == 0 ? .bold : .regular).padding(4)
                                    .gridCellAnchor(anchor(alignment[x]))
                            }
                        }
                    }
                }
            }
        }
    }

    private func anchor(_ alignment: MessageMarkdown.Column) -> UnitPoint {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
    private func styled(_ runs: [MessageMarkdown.Run]) -> Text {
        var text = AttributedString()
        for run in runs {
            var part = AttributedString(run.text)
            var intent: InlinePresentationIntent = []
            if run.styles.contains(.bold) { intent.insert(.stronglyEmphasized) }
            if run.styles.contains(.italic) { intent.insert(.emphasized) }
            if run.styles.contains(.strike) { intent.insert(.strikethrough) }
            if run.styles.contains(.code) { intent.insert(.code) }
            part.inlinePresentationIntent = intent
            if let url = run.link {
                part.link = url
                part.underlineStyle = .single
            }
            text.append(part)
        }
        return Text(text)
    }
}
#endif
