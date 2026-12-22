import SwiftUI
import TwainRendering
import Textual

// MARK: - Highlighting Markdown Parser

@MainActor
final class HighlightingMarkdownCache {
    /// The document's own URL. Foundation's parser resolves relative image destinations
    /// against it at parse time, so document-relative images come out as absolute file URLs
    /// that Textual's default attachment loader can fetch.
    private let baseParser: TwainMarkdownParser

    init(baseURL: URL? = nil) {
        baseParser = twainMarkdownParser(baseURL: baseURL)
    }

    private(set) var markdown: String = ""
    private(set) var attributedString = AttributedString()
    /// Counts parses, so derived data kept elsewhere can tell when it has gone stale.
    private(set) var revision = 0

    private var cachedPlainText: String?
    private var highlight: Highlight?

    /// The parsed document with every match painted, kept so that stepping to the next match
    /// repaints two ranges instead of all of them, and so the two `StructuredText` instances
    /// of `DocumentText` share one overlay per render.
    private struct Highlight {
        let matches: [Range<Int>]
        /// Each match's range in `attributedString`; nil for a match that doesn't fit it.
        let ranges: [Range<AttributedString.Index>?]
        /// Every match painted as a non-current match.
        let allMatches: AttributedString
        var current: (matchIndex: Int, result: AttributedString)?
    }

    /// The rendered text search runs against. Extracted on first use: it costs a full walk of
    /// the document, and a window that is never searched or scripted doesn't need it.
    var plainText: String {
        if let cachedPlainText { return cachedPlainText }
        // Same characters as `String(attributedString.characters)`, built several times faster.
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: attributedString.unicodeScalars)
        let text = String(scalars)
        cachedPlainText = text
        return text
    }

    func prepare(markdown: String) throws {
        guard markdown != self.markdown else { return }

        let parsed = try baseParser.attributedString(for: markdown)
            .expandingTaskListMarkers(ifPresentIn: markdown)
        self.markdown = markdown
        attributedString = parsed
        cachedPlainText = nil
        highlight = nil
        revision += 1
    }

    /// `attributedString` with `matches` (character offsets, ascending) highlighted.
    func highlighted(matches: [Range<Int>], currentMatchIndex: Int) -> AttributedString {
        guard !matches.isEmpty else {
            highlight = nil
            return attributedString
        }

        var highlight: Highlight
        if let existing = self.highlight, existing.matches == matches {
            highlight = existing
        } else {
            highlight = makeHighlight(matches: matches)
        }

        if let current = highlight.current, current.matchIndex == currentMatchIndex {
            self.highlight = highlight
            return current.result
        }

        var result = highlight.allMatches
        if matches.indices.contains(currentMatchIndex), let range = highlight.ranges[currentMatchIndex] {
            result[range].swiftUI.backgroundColor = .orange.opacity(0.5)
        }
        highlight.current = (currentMatchIndex, result)
        self.highlight = highlight
        return result
    }

    private func makeHighlight(matches: [Range<Int>]) -> Highlight {
        var result = attributedString

        // `matches` may be stale relative to `result` — e.g. cmd-R while searching re-renders
        // with the new document before `SearchState` has re-run the query. Skip matches that
        // don't fit inside the freshly parsed string rather than trapping on `offsetBy:`.
        //
        // Index ranges are resolved in one forward pass before any mutation: `matches` is
        // ascending and non-overlapping (findMatches scans forward), so each range starts from
        // the previous one instead of walking from the string start per match — which made
        // frequent-match queries quadratic. The `>= cursorOffset` guard also drops any stale
        // match that would break the ascending order the cursor relies on.
        let charCount = result.characters.count
        var ranges: [Range<AttributedString.Index>?] = []
        ranges.reserveCapacity(matches.count)
        var cursor = result.startIndex
        var cursorOffset = 0
        for match in matches {
            guard match.lowerBound >= cursorOffset,
                  match.upperBound <= charCount,
                  match.lowerBound < match.upperBound
            else {
                ranges.append(nil)
                continue
            }

            let lowerBound = result.characters.index(cursor, offsetBy: match.lowerBound - cursorOffset)
            let upperBound = result.characters.index(lowerBound, offsetBy: match.upperBound - match.lowerBound)
            ranges.append(lowerBound..<upperBound)
            cursor = upperBound
            cursorOffset = match.upperBound
        }

        let color = Color.yellow.opacity(0.25)
        for case let range? in ranges {
            result[range].swiftUI.backgroundColor = color
        }

        return Highlight(matches: matches, ranges: ranges, allMatches: result, current: nil)
    }
}

struct HighlightingMarkdownParser: MarkupParser {
    /// Private Use Area character appended (with the render revision) to the markup string handed
    /// to `StructuredText`, purely so its `onChange(of: markup)` fires when the query or current
    /// match changes. It is never parsed — see `attributedString(for:)`.
    static let separator: Character = "\u{E000}"

    /// The real document markdown to render. Passed in directly rather than recovered from the
    /// `input` string, so a document that legitimately contains `separator` (U+E000) is not
    /// truncated at that character while searching.
    let markdown: String

    /// The shared parse cache. Highlights are overlaid on the *same* `AttributedString` that
    /// `SearchState` derived its match offsets from, so the offsets are aligned by construction
    /// rather than by coincidence of two parsers producing identical output. The cache also
    /// short-circuits when the markdown is unchanged, so a query or current-match change repaints
    /// without re-parsing the document.
    let cache: HighlightingMarkdownCache
    let matches: [Range<Int>]
    let currentMatchIndex: Int

    func attributedString(for input: String) throws -> AttributedString {
        // `input` carries the re-render trigger suffix and is intentionally ignored; we parse the
        // real `markdown` instead.
        try cache.prepare(markdown: markdown)
        return cache.highlighted(matches: matches, currentMatchIndex: currentMatchIndex)
    }
}

// MARK: - Search State

struct SearchScrollTarget: Equatable {
    let query: String
    let lowerBound: Int?
    let documentRevision: Int
    let layoutRevision: Int
}

/// One top-level block of the rendered document, as far as the scroll estimate cares. Nothing
/// here depends on the window: it is built once per parse and reused for every width and font
/// size, so a live resize while searching only redoes arithmetic.
private struct DocumentBlock {
    let range: Range<Int>
    let intent: PresentationIntent.IntentType?
    /// Set when the block is a drawn Mermaid diagram: one character, but a picture on screen.
    let diagram: MermaidDiagramSize?
    let tableRowRanges: [Range<Int>]
}

private struct DocumentBlocks {
    let blocks: [DocumentBlock]
    /// Character offset of every newline in the rendered text, ascending. Hard line lengths —
    /// all the estimate needs to know about a block's text — are the gaps between them.
    let newlines: [Int]

    /// Number of newlines before `offset`.
    func newlineCount(before offset: Int) -> Int {
        var low = 0
        var high = newlines.count
        while low < high {
            let mid = (low + high) / 2
            if newlines[mid] < offset { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func newlineCount(in range: Range<Int>) -> Int {
        newlineCount(before: range.upperBound) - newlineCount(before: range.lowerBound)
    }

    /// Approximate rendered line count of the text in `range`: each hard line wrapped at
    /// `charactersPerLine`, which the layout derives from the measured content width and font
    /// size. This feeds the scroll-position estimate only, so the residual error is a small
    /// scroll offset, never a correctness issue. Glyph widths vary, so this is an average, not
    /// an exact wrap.
    func estimatedLineUnits(in range: Range<Int>, charactersPerLine: CGFloat) -> CGFloat {
        let perLine = Double(max(charactersPerLine, 1))
        func wrapped(_ length: Int) -> Int {
            max(Int(ceil(Double(max(length, 1)) / perLine)), 1)
        }

        var total = 0
        var lineStart = range.lowerBound
        var index = newlineCount(before: range.lowerBound)
        while index < newlines.count, newlines[index] < range.upperBound {
            total += wrapped(newlines[index] - lineStart)
            lineStart = newlines[index] + 1
            index += 1
        }
        total += wrapped(range.upperBound - lineStart)

        return CGFloat(max(total, 1))
    }
}

private struct RenderedBlock {
    enum LayoutModel {
        case character
        /// A code block: every hard line is one rendered line.
        case explicitLines(lineCount: Int)
        case tableRows(rows: [TableRow])
    }

    /// One table row: its character range and estimated height in line units. Rows are sized
    /// individually because cells wrap — a front-matter description is a paragraph, not a line.
    struct TableRow {
        let range: Range<Int>
        let height: CGFloat
    }

    let range: Range<Int>
    let topSurround: CGFloat
    let contentHeight: CGFloat
    let bottomSurround: CGFloat
    let layoutModel: LayoutModel

    var weight: CGFloat { topSurround + contentHeight + bottomSurround }

    func contains(_ offset: Int) -> Bool {
        range.contains(offset)
    }

    func localFraction(for offset: Int, in document: DocumentBlocks) -> CGFloat {
        guard weight > 0 else { return 0 }
        let localOffset = max(0, min(offset - range.lowerBound, max(range.count - 1, 0)))

        let positionWithinContent: CGFloat = {
            switch layoutModel {
            case .character:
                let denom = CGFloat(max(range.count, 1))
                return contentHeight * CGFloat(localOffset) / denom
            case .explicitLines(let lineCount):
                // The line holding the offset is the number of newlines before it.
                let precedingLines = range.lowerBound..<(range.lowerBound + localOffset)
                let lineIndex = CGFloat(document.newlineCount(in: precedingLines))
                return contentHeight * (lineIndex + 0.5) / CGFloat(lineCount)
            case .tableRows(let rows):
                guard !rows.isEmpty else { return 0 }

                let rowIndex =
                    rows.firstIndex(where: { $0.range.contains(offset) })
                    ?? rows.lastIndex(where: { $0.range.lowerBound <= offset })
                    ?? rows.startIndex
                let row = rows[rowIndex]
                let rowLocalOffset = max(0, min(offset - row.range.lowerBound, max(row.range.count - 1, 0)))
                let rowLocalFraction = CGFloat(rowLocalOffset) / CGFloat(max(row.range.count, 1))
                let heightAbove = rows[..<rowIndex].reduce(0) { $0 + $1.height }

                return heightAbove + row.height * (0.2 + (0.6 * rowLocalFraction))
            }
        }()

        return (topSurround + positionWithinContent) / weight
    }
}

/// The blocks sized for one layout, with running totals so a match is placed without summing
/// the document again.
private struct BlockEstimate {
    let document: DocumentBlocks
    let blocks: [RenderedBlock]
    /// `weightBefore[i]` is the summed weight of the blocks ahead of block `i`; one extra
    /// entry at the end holds the total.
    let weightBefore: [CGFloat]

    var totalWeight: CGFloat { weightBefore.last ?? 0 }

    /// The block holding `offset`, else the nearest one starting before it, else the first.
    /// Blocks are ascending and disjoint, so both are the last block starting at or before it.
    func blockIndex(containing offset: Int) -> Int? {
        guard !blocks.isEmpty else { return nil }

        var low = 0
        var high = blocks.count
        while low < high {
            let mid = (low + high) / 2
            if blocks[mid].range.lowerBound <= offset { low = mid + 1 } else { high = mid }
        }
        return max(low - 1, 0)
    }
}

@MainActor @Observable
final class SearchState {
    /// Mutated only through `updateQuery` / `reset` so that `matches` always reflects `query`.
    private(set) var query: String = ""

    private(set) var matches: [Range<Int>] = []
    private(set) var currentMatchIndex: Int = 0

    /// The parsed document, or nil before the first load and after a failed parse. Its plain
    /// text and the block estimate are only needed while searching, so both are derived lazily
    /// instead of on every document load and layout change — the latter fires per frame during
    /// a live window resize.
    @ObservationIgnored private var document: HighlightingMarkdownCache?
    @ObservationIgnored private var cachedDocumentBlocks: (revision: Int, blocks: DocumentBlocks)?
    @ObservationIgnored private var cachedScrollTargets: (revision: Int, targets: [(id: String, range: Range<Int>)])?
    @ObservationIgnored private var cachedEstimate: (revision: Int, estimate: BlockEstimate)?
    private var documentRevision: Int = 0
    private var layoutRevision: Int = 0
    private(set) var renderRevision: Int = 0

    private var layout: BlockLayoutMetrics

    init(layout: BlockLayoutMetrics) {
        self.layout = layout
    }

    var matchCount: Int { matches.count }
    var hasMatches: Bool { !matches.isEmpty }

    var scrollTarget: SearchScrollTarget {
        SearchScrollTarget(
            query: query,
            lowerBound: hasMatches ? matches[currentMatchIndex].lowerBound : nil,
            documentRevision: documentRevision,
            layoutRevision: layoutRevision
        )
    }

    func updateLayout(
        _ layout: BlockLayoutMetrics,
        markdown: String,
        using cache: HighlightingMarkdownCache
    ) {
        self.layout = layout
        cachedEstimate = nil

        do {
            try cache.prepare(markdown: markdown)
            document = cache
            // No rebuildMatches here: layout (font size, width, theme) can't change the
            // rendered text, so existing match offsets and the selection stay valid.
            layoutRevision += 1
        } catch {
            document = nil
            matches = []
            currentMatchIndex = 0
            layoutRevision += 1
        }
    }

    func updateDocument(markdown: String, using cache: HighlightingMarkdownCache) {
        cachedEstimate = nil

        do {
            try cache.prepare(markdown: markdown)
            document = cache
            documentRevision += 1
            rebuildMatches(resetSelection: false)
            renderRevision += 1
        } catch {
            document = nil
            matches = []
            currentMatchIndex = 0
            documentRevision += 1
            renderRevision += 1
        }
    }

    func updateQuery(_ query: String) {
        guard self.query != query else { return }
        self.query = query
        rebuildMatches(resetSelection: true)
        renderRevision += 1
    }

    func nextMatch() {
        guard hasMatches else { return }
        currentMatchIndex = (currentMatchIndex + 1) % matchCount
        renderRevision += 1
    }

    func previousMatch() {
        guard hasMatches else { return }
        currentMatchIndex = (currentMatchIndex - 1 + matchCount) % matchCount
        renderRevision += 1
    }

    func reset() {
        query = ""
        matches = []
        currentMatchIndex = 0
        renderRevision += 1
    }

    /// Approximate vertical position (0.0–1.0) of the current match within the rendered document.
    var currentMatchFraction: CGFloat? {
        guard hasMatches, let document else { return nil }
        let characterCount = document.attributedString.characters.count
        guard characterCount > 0 else { return nil }

        let estimate = blockEstimate(for: document)
        let matchOffset = matches[currentMatchIndex].lowerBound

        guard let blockIndex = estimate.blockIndex(containing: matchOffset), estimate.totalWeight > 0 else {
            return CGFloat(matchOffset) / CGFloat(characterCount)
        }

        let block = estimate.blocks[blockIndex]
        let localFraction = block.localFraction(for: matchOffset, in: estimate.document)
        let weightedFraction =
            (estimate.weightBefore[blockIndex] + (localFraction * block.weight)) / estimate.totalWeight

        // Pure estimated position; the caller turns this into a scroll anchor using the measured
        // content/viewport heights. (A fractional bias here is wrong: it shifts the match by a
        // fraction of the *whole document*, which is huge on long documents.)
        return min(max(weightedFraction, 0), 1)
    }

    /// The block that holds the current match, with estimates of its height and of how far down
    /// the match is in it. Nil for a match in the front matter, which is at the top.
    struct MatchTarget: Equatable {
        let id: String
        let height: CGFloat
        let matchY: CGFloat
    }

    var currentMatchTarget: MatchTarget? {
        guard hasMatches, let document else { return nil }
        let matchOffset = matches[currentMatchIndex].lowerBound

        guard let target = scrollTargets(for: document).last(where: { $0.range.lowerBound <= matchOffset }),
              target.range.contains(matchOffset)
        else { return nil }

        let estimate = blockEstimate(for: document)
        let lineHeight = layout.pointsPerLineUnit
        func y(_ offset: Int) -> CGFloat {
            guard let index = estimate.blockIndex(containing: offset) else { return 0 }
            let block = estimate.blocks[index]
            let position = block.localFraction(for: offset, in: estimate.document) * block.weight
            return (estimate.weightBefore[index] + position) * lineHeight
        }
        let top = y(target.range.lowerBound)
        return MatchTarget(
            id: target.id,
            height: y(target.range.upperBound - 1) - top + lineHeight,
            matchY: y(matchOffset) - top
        )
    }

    private func scrollTargets(for document: HighlightingMarkdownCache) -> [(id: String, range: Range<Int>)] {
        if let cachedScrollTargets, cachedScrollTargets.revision == document.revision {
            return cachedScrollTargets.targets
        }

        // The body renders in a `StructuredText` of its own
        let (frontMatter, body) = document.attributedString.splitFrontMatter()
        var offset = frontMatter.characters.count
        let targets = StructuredText.scrollTargets(in: body).map { target in
            let start = offset
            offset += body[target.range].characters.count
            return (id: target.id, range: start..<offset)
        }
        cachedScrollTargets = (document.revision, targets)
        return targets
    }

    /// The block estimate for the current document and layout, reusing whatever is still valid:
    /// the document's blocks survive layout changes, the sized blocks survive match changes.
    private func blockEstimate(for document: HighlightingMarkdownCache) -> BlockEstimate {
        if let cachedEstimate, cachedEstimate.revision == document.revision {
            return cachedEstimate.estimate
        }

        let documentBlocks: DocumentBlocks
        if let cachedDocumentBlocks, cachedDocumentBlocks.revision == document.revision {
            documentBlocks = cachedDocumentBlocks.blocks
        } else {
            documentBlocks = Self.makeDocumentBlocks(
                from: document.attributedString,
                plainText: document.plainText
            )
            cachedDocumentBlocks = (document.revision, documentBlocks)
        }

        let blocks = documentBlocks.blocks.map {
            Self.makeRenderedBlock($0, in: documentBlocks, layout: layout)
        }
        var weightBefore: [CGFloat] = [0]
        weightBefore.reserveCapacity(blocks.count + 1)
        var total = CGFloat.zero
        for block in blocks {
            total += block.weight
            weightBefore.append(total)
        }

        let estimate = BlockEstimate(document: documentBlocks, blocks: blocks, weightBefore: weightBefore)
        cachedEstimate = (document.revision, estimate)
        return estimate
    }

    private func rebuildMatches(resetSelection: Bool) {
        guard !query.isEmpty, let document, document.attributedString.characters.count > 0 else {
            matches = []
            currentMatchIndex = 0
            return
        }

        let previousLowerBound = hasMatches ? matches[currentMatchIndex].lowerBound : nil
        matches = Self.findMatches(of: query, in: document.plainText)

        guard hasMatches else {
            currentMatchIndex = 0
            return
        }

        if resetSelection {
            currentMatchIndex = 0
            return
        }

        if let previousLowerBound,
           let existingIndex = matches.firstIndex(where: { $0.lowerBound >= previousLowerBound })
        {
            currentMatchIndex = existingIndex
        } else {
            currentMatchIndex = min(currentMatchIndex, matches.count - 1)
        }
    }

    /// Case-insensitive, non-overlapping matches of `query`, as character offsets into `text`.
    static func findMatches(of query: String, in text: String) -> [Range<Int>] {
        asciiMatches(of: query, in: text) ?? foundationMatches(of: query, in: text)
    }

    /// `findMatches` through Foundation's string search: the reference behaviour, and the path
    /// for everything the byte scan declines.
    static func foundationMatches(of query: String, in text: String) -> [Range<Int>] {
        var found: [Range<Int>] = []
        var searchRange = text.startIndex..<text.endIndex
        // Offsets accumulate from the previous match instead of being measured from the string
        // start each time, which made frequent-match queries quadratic.
        var cursor = text.startIndex
        var cursorOffset = 0

        while let range = text.range(of: query, options: .caseInsensitive, range: searchRange) {
            let lowerBound = cursorOffset + text.distance(from: cursor, to: range.lowerBound)
            let upperBound = lowerBound + text.distance(from: range.lowerBound, to: range.upperBound)

            found.append(lowerBound..<upperBound)
            cursor = range.upperBound
            cursorOffset = upperBound
            searchRange = range.upperBound..<text.endIndex
        }

        return found
    }

    /// `findMatches` for the usual case of an ASCII query, as a scan over the text's UTF-8
    /// bytes: Foundation's search costs tens of milliseconds per megabyte on every keystroke.
    /// Returns nil when only Foundation can give the answer — a non-ASCII query, or text
    /// holding one of the few non-ASCII characters that Foundation matches against ASCII text
    /// (see `equalsASCIIText`).
    static func asciiMatches(of query: String, in text: String) -> [Range<Int>]? {
        let needle = query.utf8.map(ASCIISearch.folded)
        // CR and LF are excluded because "\r\n" is one character: a match could split it.
        guard !needle.isEmpty, needle.allSatisfy({ $0 < 0x80 && $0 != 0x0A && $0 != 0x0D }) else { return nil }

        var text = text
        text.makeContiguousUTF8()
        let utf8 = text.utf8

        func isCharacterBoundary(_ byteOffset: Int) -> Bool {
            let index = utf8.index(utf8.startIndex, offsetBy: byteOffset)
            guard index < text.endIndex else { return true }
            // String index navigation rounds down to a character boundary first, so stepping
            // forward and back returns to `index` only when it is one.
            return text.index(before: text.index(after: index)) == index
        }

        return text.withUTF8Bytes { bytes -> [Range<Int>]? in
            var found: [Range<Int>] = []
            var cursor = text.startIndex
            var cursorOffset = 0
            let first = needle[0]
            let count = bytes.count
            var position = 0

            while position < count {
                let byte = bytes[position]

                if byte >= 0x80 {
                    let next = position + 1 < count ? bytes[position + 1] : 0
                    let afterNext = position + 2 < count ? bytes[position + 2] : 0
                    if equalsASCIIText(byte, next, afterNext) { return nil }
                    position += 1
                    continue
                }

                guard ASCIISearch.folded(byte) == first,
                      ASCIISearch.matches(needle, in: bytes, at: position)
                else {
                    position += 1
                    continue
                }

                // ASCII characters stand alone next to other ASCII, but a neighbouring
                // non-ASCII scalar can join them into one character (a combining accent after
                // the last letter, a keycap emoji); such a hit is not a match of whole
                // characters.
                let end = position + needle.count
                if (position > 0 && bytes[position - 1] >= 0x80 && !isCharacterBoundary(position))
                    || (end < count && bytes[end] >= 0x80 && !isCharacterBoundary(end))
                {
                    position += 1
                    continue
                }

                let start = utf8.index(utf8.startIndex, offsetBy: position)
                let lowerBound = cursorOffset + text.distance(from: cursor, to: start)
                // Every byte of the match is its own character.
                let upperBound = lowerBound + needle.count
                found.append(lowerBound..<upperBound)
                cursor = utf8.index(start, offsetBy: needle.count)
                cursorOffset = upperBound
                position = end
            }

            return found
        }
    }

    /// Whether the UTF-8 sequence starting with these bytes is one of the non-ASCII characters
    /// Foundation's case-insensitive search treats as ASCII text: by full case folding, ß and ẞ
    /// ("ss"), ſ ("s"), K the Kelvin sign ("k") and the ligatures ﬀ ﬁ ﬂ ﬃ ﬄ ﬅ ﬆ; by canonical
    /// equivalence, U+037E (";") and U+1FEF ("`"). The list is every such scalar in Unicode,
    /// found by asking Foundation about each one; `SearchFastPathTests` re-checks it.
    private static func equalsASCIIText(_ lead: UInt8, _ next: UInt8, _ afterNext: UInt8) -> Bool {
        switch lead {
        case 0xC3: next == 0x9F                                         // ß
        case 0xC5: next == 0xBF                                         // ſ
        case 0xCD: next == 0xBE                                         // U+037E
        case 0xE1: (next == 0xBA && afterNext == 0x9E)                  // ẞ
            || (next == 0xBF && afterNext == 0xAF)                      // U+1FEF
        case 0xE2: next == 0x84 && afterNext == 0xAA                    // K
        case 0xEF: next == 0xAC && (0x80...0x86).contains(afterNext)    // ﬀ … ﬆ
        default: false
        }
    }

    /// Character offsets of every newline (`Character.isNewline`) in `text`.
    private static func newlineOffsets(in text: String) -> [Int] {
        var text = text
        text.makeContiguousUTF8()
        let utf8 = text.utf8

        return text.withUTF8Bytes { bytes in
            var offsets: [Int] = []
            var cursor = text.startIndex
            var cursorOffset = 0
            let count = bytes.count
            var position = 0

            while position < count {
                let byte = bytes[position]
                var length = 0
                if byte &- 0x0A < 4 {
                    // LF, VT, FF, CR; "\r\n" is a single character.
                    length = (byte == 0x0D && position + 1 < count && bytes[position + 1] == 0x0A) ? 2 : 1
                } else if byte == 0xC2, position + 1 < count, bytes[position + 1] == 0x85 {
                    length = 2 // U+0085
                } else if byte == 0xE2, position + 2 < count, bytes[position + 1] == 0x80,
                          bytes[position + 2] == 0xA8 || bytes[position + 2] == 0xA9 {
                    length = 3 // U+2028, U+2029
                }

                guard length > 0 else {
                    position += 1
                    continue
                }

                // Counted from the previous newline, not from the start of the text.
                let index = utf8.index(utf8.startIndex, offsetBy: position)
                cursorOffset += text.distance(from: cursor, to: index)
                cursor = index
                offsets.append(cursorOffset)
                position += length
            }

            return offsets
        }
    }

    private static func makeDocumentBlocks(
        from attributedString: AttributedString,
        plainText: String
    ) -> DocumentBlocks {
        let runs = topLevelBlockRuns(in: attributedString)

        // Runs and table rows are ascending, so offsets are measured from the previous boundary
        // rather than from the string start each time.
        let characters = attributedString.characters
        var cursor = attributedString.startIndex
        var cursorOffset = 0
        func offset(of index: AttributedString.Index) -> Int {
            if index >= cursor {
                cursorOffset += characters.distance(from: cursor, to: index)
            } else {
                cursorOffset -= characters.distance(from: index, to: cursor)
            }
            cursor = index
            return cursorOffset
        }

        var blocks = runs.compactMap { run -> DocumentBlock? in
            let lowerBound = offset(of: run.range.lowerBound)
            let upperBound = offset(of: run.range.upperBound)

            guard upperBound > lowerBound else { return nil }

            return DocumentBlock(
                range: lowerBound..<upperBound,
                intent: run.intent,
                diagram: run.diagram,
                tableRowRanges: run.tableRowRanges.compactMap { rowRange in
                    let rowLowerBound = offset(of: rowRange.lowerBound)
                    let rowUpperBound = offset(of: rowRange.upperBound)

                    guard rowUpperBound > rowLowerBound else { return nil }
                    return rowLowerBound..<rowUpperBound
                }
            )
        }

        if blocks.isEmpty, !attributedString.characters.isEmpty {
            blocks = [
                DocumentBlock(
                    range: 0..<attributedString.characters.count,
                    intent: nil,
                    diagram: nil,
                    tableRowRanges: []
                )
            ]
        }

        return DocumentBlocks(blocks: blocks, newlines: newlineOffsets(in: plainText))
    }

    private static func makeRenderedBlock(
        _ block: DocumentBlock,
        in document: DocumentBlocks,
        layout: BlockLayoutMetrics
    ) -> RenderedBlock {
        let pt = layout.pointsPerLineUnit
        let range = block.range

        // Wrapped text lines, or the fitted height of a Mermaid diagram, which always has a
        // block of its own (see `topLevelBlockRuns`) and is sized with the same rule its
        // attachment uses.
        func proseLineUnits() -> CGFloat {
            let diagramWidth = layout.contentWidth > 0 ? layout.contentWidth : nil
            let diagramHeight = block.diagram?.fitted(toWidth: diagramWidth).height ?? 0
            return diagramHeight > 0
                ? diagramHeight / pt
                : document.estimatedLineUnits(in: range, charactersPerLine: layout.charactersPerLine())
        }

        switch block.intent?.kind {
        case .header(let level):
            let scales = layout.headingScales
            let clamped = max(1, min(level, max(scales.count, 1)))
            let scale = scales.isEmpty ? 1.0 : scales[clamped - 1]
            let dividerExtra: CGFloat = (level <= layout.headingDividerMaxLevel)
                ? (layout.headingDividerGap + layout.headingDividerThickness)
                : 0
            return RenderedBlock(
                range: range,
                topSurround: layout.headingTopSpacing / pt,
                contentHeight: document.estimatedLineUnits(
                    in: range,
                    charactersPerLine: layout.charactersPerLine(fontScale: scale)
                ) * scale,
                bottomSurround: (layout.headingBottomSpacing + dividerExtra) / pt,
                layoutModel: .character
            )
        case .codeBlock:
            // A newline that ends the block doesn't start another line.
            let lineCount = 1 + document.newlineCount(in: range.lowerBound..<(range.upperBound - 1))
            let codeBlockLineHeightPoints =
                layout.baseFontSize * (layout.codeBlockFontScale + layout.codeBlockLineSpacingScale)
            return RenderedBlock(
                range: range,
                topSurround: layout.codeBlockPadding / pt,
                contentHeight: CGFloat(lineCount) * (codeBlockLineHeightPoints / pt),
                bottomSurround: (layout.codeBlockPadding + layout.codeBlockBottomSpacing) / pt,
                layoutModel: .explicitLines(lineCount: lineCount)
            )
        case .table:
            // Row-based: each row's wrapped text lines + cell vertical padding + row divider. The
            // row text concatenates its cells, so the wrap estimate spans the full content width;
            // that undercounts wide multi-column tables slightly but tracks tall key/value rows.
            let rowChrome = (2 * layout.tableCellVerticalPadding) + layout.tableCellSpacing
            let rows = block.tableRowRanges.map { rowRange -> RenderedBlock.TableRow in
                let lines = document.estimatedLineUnits(
                    in: rowRange.clamped(to: range),
                    charactersPerLine: layout.charactersPerLine()
                )
                return RenderedBlock.TableRow(range: rowRange, height: lines + rowChrome / pt)
            }
            let frame = layout.tableInnerPadding + layout.tableOuterBorderWidth
            return RenderedBlock(
                range: range,
                topSurround: frame / pt,
                contentHeight: rows.isEmpty ? (pt + rowChrome) / pt : rows.reduce(0) { $0 + $1.height },
                bottomSurround: (frame + layout.tableBottomSpacing) / pt,
                layoutModel: .tableRows(rows: rows)
            )
        case .thematicBreak:
            return RenderedBlock(
                range: range,
                topSurround: layout.thematicBreakTopSpacing / pt,
                contentHeight: layout.thematicBreakRuleFontScale,
                bottomSurround: layout.thematicBreakBottomSpacing / pt,
                layoutModel: .character
            )
        case .paragraph, nil:
            return RenderedBlock(
                range: range,
                topSurround: 0,
                contentHeight: proseLineUnits(),
                bottomSurround: layout.paragraphBottomSpacing / pt,
                layoutModel: .character
            )
        case .blockQuote, .orderedList, .unorderedList, .listItem,
             .tableHeaderRow, .tableRow, .tableCell:
            return RenderedBlock(
                range: range,
                topSurround: 0,
                contentHeight: proseLineUnits(),
                bottomSurround: 0,
                layoutModel: .character
            )
        @unknown default:
            return RenderedBlock(
                range: range,
                topSurround: 0,
                contentHeight: proseLineUnits(),
                bottomSurround: 0,
                layoutModel: .character
            )
        }
    }

    static func topLevelBlockRuns(
        in attributedString: AttributedString
    ) -> [(
        intent: PresentationIntent.IntentType?,
        range: Range<AttributedString.Index>,
        tableRowRanges: [Range<AttributedString.Index>],
        diagram: MermaidDiagramSize?
    )] {
        typealias Block = (
            intent: PresentationIntent.IntentType?,
            range: Range<AttributedString.Index>,
            tableRowRanges: [Range<AttributedString.Index>],
            diagram: MermaidDiagramSize?
        )
        var blocks: [Block] = []
        // The block being read; appended once the next one starts, so extending it and its
        // rows never copies anything already collected.
        var open: Block?
        var lastWasDiagram = false
        // Position of each row of the open table, by the row intent's identity.
        var rowIndexByIdentity: [Int: Int] = [:]

        // One pass: each run either opens a block or extends the open one.
        for run in attributedString.runs {
            // Prefer the enclosing table (if any) over the innermost intent so that every
            // cell of a table collapses into one block — otherwise each cell becomes its
            // own vertically-stacked block and the table's height is wildly overcounted.
            let components = run.presentationIntent?.components
            let tableIntent = components?.first { component in
                if case .table = component.kind { return true }
                return false
            }
            let intent = tableIntent ?? components?.last

            // A diagram inside a list or quote gets its own block: it is one character but most
            // of the height, which would otherwise be spread over the text around it.
            let diagram = run.twain.mermaidDiagram
            let isDiagram = diagram != nil
            let runRange = run.range

            if open != nil, intent == open?.intent, !isDiagram, !lastWasDiagram {
                open!.range = open!.range.lowerBound..<runRange.upperBound
            } else {
                if let open { blocks.append(open) }
                open = (intent, runRange, [], diagram)
                rowIndexByIdentity.removeAll(keepingCapacity: true)
            }
            lastWasDiagram = isDiagram

            guard tableIntent != nil,
                  let rowComponent = components?.first(where: { component in
                      switch component.kind {
                      case .tableHeaderRow, .tableRow:
                          return true
                      default:
                          return false
                      }
                  })
            else { continue }

            if let existingIndex = rowIndexByIdentity[rowComponent.identity] {
                let lowerBound = open!.tableRowRanges[existingIndex].lowerBound
                open!.tableRowRanges[existingIndex] = lowerBound..<runRange.upperBound
            } else {
                rowIndexByIdentity[rowComponent.identity] = open!.tableRowRanges.count
                open!.tableRowRanges.append(runRange)
            }
        }
        if let open { blocks.append(open) }

        return blocks
    }
}

struct SearchBar: View {
    @Bindable var searchState: SearchState
    @FocusState private var isFieldFocused: Bool
    var onDismiss: () -> Void

    private var queryBinding: Binding<String> {
        Binding(
            get: { searchState.query },
            set: { searchState.updateQuery($0) }
        )
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))

                TextField("Search…", text: queryBinding)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($isFieldFocused)
                    .onKeyPress { keyPress -> KeyPress.Result in
                        // Read the modifier from the delivered key event rather than
                        // NSApp.currentEvent (global mutable state). Shift+Return goes backwards;
                        // every other key (including a plain Return, left for onSubmit to advance)
                        // is ignored so normal typing is unaffected.
                        guard keyPress.key == .return,
                              keyPress.modifiers.contains(.shift)
                        else {
                            return .ignored
                        }
                        searchState.previousMatch()
                        return .handled
                    }
                    .onSubmit { searchState.nextMatch() }

                if !searchState.query.isEmpty {
                    Text(matchLabel)
                        .foregroundStyle(.secondary)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .layoutPriority(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.thickMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(.quaternary, lineWidth: 0.5)
            )

            Button(action: { searchState.previousMatch() }) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderless)
            .disabled(!searchState.hasMatches)

            Button(action: { searchState.nextMatch() }) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderless)
            .disabled(!searchState.hasMatches)

            Button("", systemImage: "xmark", action: onDismiss)
                .buttonStyle(.borderless)
                .font(.system(size: 11, weight: .medium))
                .labelStyle(.iconOnly)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
        .onAppear { isFieldFocused = true }
    }

    private var matchLabel: String {
        // The count reflects `matches`; the highlighter skips any match that no longer fits the
        // freshly parsed document (see HighlightingMarkdownParser). During the brief window after
        // a cmd-R refresh while searching — new document parsed, query not yet re-run — the count
        // here can momentarily exceed the highlights drawn. It self-corrects on the next render
        // once SearchState re-runs the query against the new document.
        if searchState.matches.isEmpty {
            return "No matches"
        }

        return "\(searchState.currentMatchIndex + 1) of \(searchState.matchCount)"
    }
}
