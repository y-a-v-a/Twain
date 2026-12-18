import Testing
import Foundation
import Textual
@testable import Twain
@testable import TwainRendering

/// Timings for Twain's own code paths on a large document. Not a pass/fail test: it only runs
/// with `TWAIN_BENCH=1` and prints one line per stage. Run it optimized:
///
///     TWAIN_BENCH=1 swift test -c release -Xswiftc -enable-testing --filter PerformanceBenchmarks
@MainActor
struct PerformanceBenchmarks {
    nonisolated static let enabled = ProcessInfo.processInfo.environment["TWAIN_BENCH"] == "1"

    /// A long, mixed document: front matter, headings, prose, task lists, tables and code.
    static func makeDocument(sections: Int) -> String {
        var out = "---\ntitle: Benchmark\ntags: [a, b, c]\nauthor:\n  name: Someone\n  url: https://example.com\n---\n\n"
        for section in 0..<sections {
            out += "## Section \(section) of the benchmark\n\n"
            out += "The quick brown fox jumps over the lazy dog, and **the** dog does *not* mind at all. "
            out += "See [the link](https://example.com/\(section)) or `the code` for more — naïve café 👍.\n\n"
            out += "- [x] the first task of section \(section)\n- [ ] the second task\n- a plain item with the word the\n\n"
            out += "| Name | Value |\n| --- | --- |\n| the row \(section) | one |\n| another | the two |\n\n"
            out += "```swift\nlet the = \(section)\nprint(the)\nfunc f() { return }\n```\n\n"
            out += "> A quote that mentions the fox again.\n\n"
        }
        return out
    }

    static func measure(_ label: String, runs: Int = 5, _ body: () throws -> Void) rethrows {
        var best = Double.infinity
        for _ in 0..<runs {
            let start = DispatchTime.now().uptimeNanoseconds
            try body()
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        print("BENCH \(label): \(String(format: "%.3f", best)) ms")
    }

    @Test(.enabled(if: PerformanceBenchmarks.enabled))
    func stages() throws {
        let markdown = Self.makeDocument(sections: 2000)
        print("BENCH document: \(markdown.utf8.count) bytes")

        let apple = AttributedStringMarkdownParser(baseURL: nil, syntaxExtensions: twainSyntaxExtensions)
        var baseParsed = AttributedString()
        try Self.measure("foundation parse (not Twain)", runs: 3) {
            baseParsed = try apple.attributedString(for: markdown)
        }

        // Twain's layers on top of the parse.
        Self.measure("frontMatter.extract") { _ = FrontMatter.extract(from: markdown) }
        Self.measure("expandingMermaidDiagrams") {
            _ = baseParsed.expandingMermaidDiagrams(ifPresentIn: markdown)
        }
        Self.measure("expandingTaskListMarkers") {
            _ = baseParsed.expandingTaskListMarkers(ifPresentIn: markdown)
        }
        try Self.measure("open: cache.prepare (cold, incl. foundation parse)", runs: 3) {
            try HighlightingMarkdownCache().prepare(markdown: markdown)
        }

        let cache = HighlightingMarkdownCache()
        try cache.prepare(markdown: markdown)
        let reloaded = String(decoding: Array(markdown.utf8), as: UTF8.self)
        try Self.measure("cache.prepare (warm, equal text in new buffer)") {
            try cache.prepare(markdown: reloaded)
        }

        // Extracted on first use (search or scripting); `main` did it on every parse.
        var text = ""
        Self.measure("plain text extraction", runs: 1) { text = cache.plainText }
        var matches: [Range<Int>] = []
        Self.measure("findMatches frequent ('the')") { matches = SearchState.findMatches(of: "the", in: text) }
        print("BENCH   matches: \(matches.count)")
        Self.measure("findMatches rare ('section 1999')") {
            _ = SearchState.findMatches(of: "section 1999", in: text)
        }
        Self.measure("findMatches absent") { _ = SearchState.findMatches(of: "zzzqqq", in: text) }

        // What `DocumentText` asks for on every render: the front-matter slice and the body.
        func render(matches: [Range<Int>], current: Int) throws {
            let parser = HighlightingMarkdownParser(
                markdown: markdown, cache: cache, matches: matches, currentMatchIndex: current
            )
            _ = try FrontMatterSliceParser(base: parser, slice: .frontMatter).attributedString(for: markdown)
            _ = try FrontMatterSliceParser(base: parser, slice: .body).attributedString(for: markdown)
        }
        var toggle = false
        try Self.measure("render after a new query, \(matches.count) matches") {
            toggle.toggle()
            try render(matches: toggle ? matches : Array(matches.dropLast()), current: 0)
        }
        let fewer = SearchState.findMatches(of: "section 19", in: text)
        try Self.measure("render after a new query, \(fewer.count) matches") {
            toggle.toggle()
            try render(matches: toggle ? fewer : Array(fewer.dropLast()), current: 0)
        }
        try render(matches: matches, current: 0)
        var current = 0
        try Self.measure("render after next match, \(matches.count) matches") {
            current += 1
            try render(matches: matches, current: current)
        }
        try Self.measure("render, not searching") { try render(matches: [], current: 0) }

        let state = SearchState(layout: Theme.default.blockLayout(fontSize: 16, contentWidth: 700))
        Self.measure("updateDocument (warm cache)") { state.updateDocument(markdown: markdown, using: cache) }
        Self.measure("updateQuery") {
            state.updateQuery("")
            state.updateQuery("the")
        }
        Self.measure("first match position in a document (blocks built)") {
            let fresh = SearchState(layout: Theme.default.blockLayout(fontSize: 16, contentWidth: 700))
            fresh.updateDocument(markdown: markdown, using: cache)
            fresh.updateQuery("section 1999")
            _ = fresh.currentMatchFraction
        }
        Self.measure("match position after a resize") {
            state.updateLayout(
                Theme.default.blockLayout(fontSize: 16, contentWidth: 700), markdown: markdown, using: cache
            )
            _ = state.currentMatchFraction
        }
        Self.measure("nextMatch x100 + fraction") {
            for _ in 0..<100 {
                state.nextMatch()
                _ = state.scrollTarget
                _ = state.currentMatchFraction
            }
        }
        for _ in 0..<(matches.count / 2) { state.nextMatch() }
        Self.measure("fraction mid-document x100") {
            for _ in 0..<100 { state.nextMatch(); _ = state.currentMatchFraction }
        }
    }
}
