import Testing
import Foundation
import SwiftUI
@testable import Twain
@testable import TwainRendering

/// The shortcuts search takes for speed must give exactly what the plain route gives.
@MainActor
struct SearchFastPathTests {
    // MARK: - Byte search

    @Test func containsASCIIIgnoresASCIICaseOnly() {
        #expect("a ```Mermaid block".containsASCII(caseInsensitive: "mermaid"))
        #expect("- [X] done".containsASCII(caseInsensitive: "[x]"))
        #expect(!"mermai d".containsASCII(caseInsensitive: "mermaid"))
        #expect(!"".containsASCII(caseInsensitive: "x"))
        #expect(!"abc".containsASCII(caseInsensitive: ""))
        // Bytes of other characters are never letters.
        #expect(!"é".containsASCII(caseInsensitive: "e"))
    }

    /// Texts where a byte match is not a match of whole characters, where character and byte
    /// offsets part ways, or where Foundation folds a non-ASCII character onto an ASCII one.
    private static let trickyTexts = [
        "The the THE tHe",
        "naïve café — the “the” ’the’ 👍the the👍",
        "line one the\r\nline two the\r\n\r\nthe",
        "decomposed e\u{301} the\u{301} cafe\u{301}s a\u{308}the",
        "keycap 1\u{FE0F}\u{20E3} plain 1 and 1\u{20E3}1",
        "joiner the\u{200D}x x\u{200D}the variation the\u{FE0F} t\u{FE0E}he",
        "prepend \u{0600}1 \u{0600}the",
        "flags 🇳🇱🇧🇪 the family 👨‍👩‍👧‍👦 the",
        "Kelvin \u{212A} long \u{17F} sign: ask task desk",
        "Greek question \u{37E} mark; and \u{1FEF} grave `",
        "strasse STRASSE straße STRAẞE İstanbul i\u{307}",
        "ligatures oﬀice ﬁne ﬂow aﬃx baﬄe ﬅ ﬆop",
        "한글the the한글 กำthe कthe\u{94D}",
        "aaaa aAaA",
        "",
    ]

    private static let asciiQueries = [
        "the", "THE", "e", "1", "k", "s", "ss", ";", "`", " ", "a", "aa", "the ", "x",
        "f", "ff", "fi", "ffi", "st", "office", "strasse", "i", "n",
    ]

    @Test func byteScanAgreesWithFoundation() {
        for text in Self.trickyTexts {
            for query in Self.asciiQueries {
                let reference = SearchState.foundationMatches(of: query, in: text)
                #expect(
                    SearchState.findMatches(of: query, in: text) == reference,
                    "query \(query.debugDescription) in \(text.debugDescription)"
                )
            }
        }
    }

    /// Every character of the Basic Multilingual Plane that case folding or canonical
    /// decomposition turns into ASCII text must still be found by a search for that text.
    @Test func charactersEqualToASCIITextAreStillFound() {
        var checked = 0
        for value in UInt32(0x80)...0xFFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let character = String(Character(scalar))
            for query in [
                character.folding(options: .caseInsensitive, locale: nil),
                character.decomposedStringWithCanonicalMapping,
            ] where query.utf8.allSatisfy({ $0 < 0x80 }) {
                let text = "a \(character) z"
                #expect(
                    SearchState.findMatches(of: query, in: text) == SearchState.foundationMatches(of: query, in: text),
                    "U+\(String(value, radix: 16, uppercase: true))"
                )
                checked += 1
            }
        }
        #expect(checked >= 13)
    }

    @Test func byteScanDeclinesWhatOnlyFoundationCanAnswer() {
        #expect(SearchState.asciiMatches(of: "é", in: "café") == nil)
        #expect(SearchState.asciiMatches(of: "a\nb", in: "a\nb") == nil)
        #expect(SearchState.asciiMatches(of: "", in: "abc") == nil)
        #expect(SearchState.asciiMatches(of: "k", in: "\u{212A}elvin") == nil)
        #expect(SearchState.asciiMatches(of: "the", in: "naïve the") == [6..<9])
    }

    // MARK: - Highlight cache

    private func background(_ string: AttributedString, at offset: Int) -> Color? {
        let index = string.characters.index(string.startIndex, offsetBy: offset)
        return string.runs[index].swiftUI.backgroundColor
    }

    @Test func steppingMatchesRepaintsLikeAFreshOverlay() throws {
        let markdown = "one two one three one"
        let matches = [0..<3, 8..<11, 18..<21]
        let cache = HighlightingMarkdownCache()
        try cache.prepare(markdown: markdown)

        for current in [0, 1, 2, 1, 0] {
            let fresh = HighlightingMarkdownCache()
            try fresh.prepare(markdown: markdown)
            let stepped = cache.highlighted(matches: matches, currentMatchIndex: current)
            #expect(stepped == fresh.highlighted(matches: matches, currentMatchIndex: current))
            for (index, match) in matches.enumerated() {
                let expected: Color = index == current ? .orange.opacity(0.5) : .yellow.opacity(0.25)
                #expect(background(stepped, at: match.lowerBound) == expected)
            }
            #expect(background(stepped, at: 4) == nil)
        }
        // The parsed document itself is never painted.
        #expect(background(cache.attributedString, at: 0) == nil)
        #expect(cache.highlighted(matches: [], currentMatchIndex: 0) == cache.attributedString)
    }

    @Test func highlightFollowsTheDocumentAndTheMatches() throws {
        let cache = HighlightingMarkdownCache()
        try cache.prepare(markdown: "abc abc")
        #expect(background(cache.highlighted(matches: [0..<3], currentMatchIndex: 0), at: 4) == nil)
        // New matches for the same document.
        #expect(background(cache.highlighted(matches: [0..<3, 4..<7], currentMatchIndex: 0), at: 4) != nil)

        // New document, same matches: nothing of the old overlay may survive, and a match
        // that no longer fits is skipped rather than trapping.
        try cache.prepare(markdown: "xyz")
        let repainted = cache.highlighted(matches: [0..<3, 4..<7], currentMatchIndex: 1)
        #expect(String(repainted.characters) == "xyz")
        #expect(background(repainted, at: 0) == .yellow.opacity(0.25))
    }

    // MARK: - Plain text

    @Test func plainTextMatchesTheParsedCharacters() throws {
        let cache = HighlightingMarkdownCache()
        for markdown in ["", "# Title\n\nnaïve e\u{301} 👨‍👩‍👧‍👦 🇳🇱 text\r\n\r\n- [x] done\n", "---\na: 1\n---\nbody"] {
            try cache.prepare(markdown: markdown)
            #expect(cache.plainText == String(cache.attributedString.characters))
        }
    }

    // MARK: - Scroll estimate

    private static let estimateDocument = """
        # Title the

        Paragraph one with the word.\u{2028}Second visual line the.

        ```
        code the
        more code the

        last the
        ```

        | a | b |
        | --- | --- |
        | the | 2 |
        | 3 | the |

        - item the
        - [x] task the

        > quote the

        Final the.
        """

    private func fractions(_ state: SearchState) -> [CGFloat] {
        (0..<state.matchCount).map { _ in
            defer { state.nextMatch() }
            return state.currentMatchFraction ?? -1
        }
    }

    @Test func estimateReusedAcrossLayoutsMatchesAFreshOne() throws {
        for markdown in [Self.estimateDocument, Self.estimateDocument.replacingOccurrences(of: "\n", with: "\r\n")] {
            let cache = HighlightingMarkdownCache()
            let reused = SearchState(layout: Theme.default.blockLayout(fontSize: 16))
            reused.updateDocument(markdown: markdown, using: cache)
            reused.updateQuery("the")
            #expect(reused.matchCount > 8)

            for (fontSize, width) in [(16.0, 0.0), (12, 300), (24, 1400), (16, 700)] {
                let layout = Theme.default.blockLayout(fontSize: fontSize, contentWidth: width)
                reused.updateLayout(layout, markdown: markdown, using: cache)

                let fresh = SearchState(layout: layout)
                fresh.updateDocument(markdown: markdown, using: HighlightingMarkdownCache())
                fresh.updateQuery("the")

                let values = fractions(reused)
                #expect(values == fractions(fresh))
                #expect(values == values.sorted())
                #expect(values.allSatisfy { (0...1).contains($0) })
            }
        }
    }

    @Test func estimateFollowsAReloadedDocument() throws {
        let cache = HighlightingMarkdownCache()
        let state = SearchState(layout: Theme.default.blockLayout(fontSize: 16, contentWidth: 700))
        state.updateDocument(markdown: "needle\n\n" + String(repeating: "filler\n\n", count: 50), using: cache)
        state.updateQuery("needle")
        let atTop = try #require(state.currentMatchFraction)

        state.updateDocument(markdown: String(repeating: "filler\n\n", count: 50) + "needle", using: cache)
        let atBottom = try #require(state.currentMatchFraction)
        #expect(atTop < 0.1)
        #expect(atBottom > 0.9)
    }

    // MARK: - Scripting

    @Test func renderedTextIsReadFromItsSourceWhenAsked() {
        let document = ScriptableDocument(name: "a.md", path: nil)
        #expect(document.renderedText == "")
        var text = "first"
        document.renderedTextSource = { text }
        #expect(document.renderedText == "first")
        text = "second"
        #expect(document.renderedText == "second")
    }
}
