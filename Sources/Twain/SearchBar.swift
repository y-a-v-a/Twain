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
    private(set) var plainText: String = ""

    func prepare(markdown: String) throws {
        guard markdown != self.markdown else { return }

        let parsed = try baseParser.attributedString(for: markdown)
            .expandingTaskListMarkers(ifPresentIn: markdown)
        self.markdown = markdown
        attributedString = parsed
        plainText = String(parsed.characters)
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
        var result = cache.attributedString

        guard !matches.isEmpty else { return result }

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
        var ranges: [(matchIndex: Int, range: Range<AttributedString.Index>)] = []
        var cursor = result.startIndex
        var cursorOffset = 0
        for (index, match) in matches.enumerated() {
            guard match.lowerBound >= cursorOffset,
                  match.upperBound <= charCount,
                  match.lowerBound < match.upperBound
            else { continue }

            let lowerBound = result.characters.index(cursor, offsetBy: match.lowerBound - cursorOffset)
            let upperBound = result.characters.index(lowerBound, offsetBy: match.upperBound - match.lowerBound)
            ranges.append((index, lowerBound..<upperBound))
            cursor = upperBound
            cursorOffset = match.upperBound
        }

        for (matchIndex, range) in ranges {
            result[range].swiftUI.backgroundColor =
                matchIndex == currentMatchIndex ? .orange.opacity(0.5) : .yellow.opacity(0.25)
        }

        return result
    }
}

// MARK: - Search State

struct SearchScrollTarget: Equatable {
    let query: String
    let lowerBound: Int?
    let documentRevision: Int
    let layoutRevision: Int
}

private struct RenderedBlock {
    enum LayoutModel {
        case character
        case explicitLines(lineStartOffsets: [Int])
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

    func localFraction(for offset: Int) -> CGFloat {
        guard weight > 0 else { return 0 }
        let localOffset = max(0, min(offset - range.lowerBound, max(range.count - 1, 0)))

        let positionWithinContent: CGFloat = {
            switch layoutModel {
            case .character:
                let denom = CGFloat(max(range.count, 1))
                return contentHeight * CGFloat(localOffset) / denom
            case .explicitLines(let lineStartOffsets):
                guard !lineStartOffsets.isEmpty else { return 0 }
                let lineIndex = CGFloat(lineStartOffsets.lastIndex(where: { $0 <= localOffset }) ?? 0)
                let lineCount = CGFloat(lineStartOffsets.count)
                return contentHeight * (lineIndex + 0.5) / lineCount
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

@MainActor @Observable
final class SearchState {
    /// Mutated only through `updateQuery` / `reset` so that `matches` always reflects `query`.
    private(set) var query: String = ""

    private(set) var matches: [Range<Int>] = []
    private(set) var currentMatchIndex: Int = 0

    private var renderedText: String = ""
    /// Parsed document the block estimate is derived from. Blocks are only needed to position a
    /// match, so they're built lazily in `currentMatchFraction` instead of on every document load
    /// and layout change — the latter fires per frame during a live window resize.
    @ObservationIgnored private var renderedAttributedString = AttributedString()
    @ObservationIgnored private var cachedBlocks: [RenderedBlock]?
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

        do {
            try cache.prepare(markdown: markdown)
            renderedText = cache.plainText
            renderedAttributedString = cache.attributedString
            cachedBlocks = nil
            // No rebuildMatches here: layout (font size, width, theme) can't change the
            // rendered text, so existing match offsets and the selection stay valid.
            layoutRevision += 1
        } catch {
            renderedText = ""
            renderedAttributedString = AttributedString()
            cachedBlocks = nil
            matches = []
            currentMatchIndex = 0
            layoutRevision += 1
        }
    }

    func updateDocument(markdown: String, using cache: HighlightingMarkdownCache) {
        do {
            try cache.prepare(markdown: markdown)
            renderedText = cache.plainText
            renderedAttributedString = cache.attributedString
            cachedBlocks = nil
            documentRevision += 1
            rebuildMatches(resetSelection: false)
            renderRevision += 1
        } catch {
            renderedText = ""
            renderedAttributedString = AttributedString()
            cachedBlocks = nil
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
        guard hasMatches, !renderedText.isEmpty else { return nil }

        let blocks = cachedBlocks ?? Self.makeBlocks(from: renderedAttributedString, layout: layout)
        cachedBlocks = blocks
        let matchOffset = matches[currentMatchIndex].lowerBound

        guard let blockIndex = Self.blockIndex(containing: matchOffset, in: blocks) else {
            return CGFloat(matchOffset) / CGFloat(max(renderedText.count, 1))
        }

        let totalWeight = blocks.reduce(CGFloat.zero) { $0 + $1.weight }
        guard totalWeight > 0 else {
            return CGFloat(matchOffset) / CGFloat(max(renderedText.count, 1))
        }

        let block = blocks[blockIndex]
        let weightBefore = blocks[..<blockIndex].reduce(CGFloat.zero) { $0 + $1.weight }
        let localFraction = block.localFraction(for: matchOffset)
        let weightedFraction = (weightBefore + (localFraction * block.weight)) / totalWeight

        // Pure estimated position; the caller turns this into a scroll anchor using the measured
        // content/viewport heights. (A fractional bias here is wrong: it shifts the match by a
        // fraction of the *whole document*, which is huge on long documents.)
        return min(max(weightedFraction, 0), 1)
    }

    private func rebuildMatches(resetSelection: Bool) {
        guard !query.isEmpty, !renderedText.isEmpty else {
            matches = []
            currentMatchIndex = 0
            return
        }

        let previousLowerBound = hasMatches ? matches[currentMatchIndex].lowerBound : nil
        matches = Self.findMatches(of: query, in: renderedText)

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

    static func findMatches(of query: String, in text: String) -> [Range<Int>] {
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

    private static func makeBlocks(
        from attributedString: AttributedString,
        layout: BlockLayoutMetrics
    ) -> [RenderedBlock] {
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

        let blocks = runs.compactMap { run -> RenderedBlock? in
            let lowerBound = offset(of: run.range.lowerBound)
            let upperBound = offset(of: run.range.upperBound)

            guard upperBound > lowerBound else { return nil }

            let blockText = String(attributedString[run.range].characters)
            // Mermaid diagrams are one character in the text but a picture on screen; size them
            // with the same rule their attachment uses.
            let diagramWidth = layout.contentWidth > 0 ? layout.contentWidth : nil
            let diagramHeight = attributedString.runs[run.range.lowerBound].twain.mermaidDiagram?
                .fitted(toWidth: diagramWidth).height ?? 0
            return makeRenderedBlock(
                range: lowerBound..<upperBound,
                text: blockText,
                diagramHeight: diagramHeight,
                intent: run.intent,
                tableRowRanges: run.tableRowRanges.compactMap { rowRange in
                    let rowLowerBound = offset(of: rowRange.lowerBound)
                    let rowUpperBound = offset(of: rowRange.upperBound)

                    guard rowUpperBound > rowLowerBound else { return nil }
                    return rowLowerBound..<rowUpperBound
                },
                layout: layout
            )
        }

        if blocks.isEmpty, !attributedString.characters.isEmpty {
            let text = String(attributedString.characters)
            return [
                makeRenderedBlock(
                    range: 0..<text.count,
                    text: text,
                    diagramHeight: 0,
                    intent: nil,
                    tableRowRanges: [],
                    layout: layout
                )
            ]
        }

        return blocks
    }

    private static func blockIndex(containing offset: Int, in blocks: [RenderedBlock]) -> Int? {
        guard !blocks.isEmpty else { return nil }

        if let exactIndex = blocks.firstIndex(where: { $0.contains(offset) }) {
            return exactIndex
        }

        if let nearestPreviousIndex = blocks.lastIndex(where: { $0.range.lowerBound <= offset }) {
            return nearestPreviousIndex
        }

        return blocks.startIndex
    }

    private static func makeRenderedBlock(
        range: Range<Int>,
        text: String,
        diagramHeight: CGFloat,
        intent: PresentationIntent.IntentType?,
        tableRowRanges: [Range<Int>],
        layout: BlockLayoutMetrics
    ) -> RenderedBlock {
        let pt = layout.pointsPerLineUnit

        // Wrapped text lines, or the fitted height of a Mermaid diagram, which always has a
        // block of its own (see `topLevelBlockRuns`).
        func proseLineUnits() -> CGFloat {
            diagramHeight > 0
                ? diagramHeight / pt
                : estimatedLineUnits(for: text, charactersPerLine: layout.charactersPerLine())
        }

        switch intent?.kind {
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
                contentHeight: estimatedLineUnits(for: text, charactersPerLine: layout.charactersPerLine(fontScale: scale)) * scale,
                bottomSurround: (layout.headingBottomSpacing + dividerExtra) / pt,
                layoutModel: .character
            )
        case .codeBlock:
            let offsets = lineStartOffsets(for: text)
            let lineCount = CGFloat(max(offsets.count, 1))
            let codeBlockLineHeightPoints =
                layout.baseFontSize * (layout.codeBlockFontScale + layout.codeBlockLineSpacingScale)
            return RenderedBlock(
                range: range,
                topSurround: layout.codeBlockPadding / pt,
                contentHeight: lineCount * (codeBlockLineHeightPoints / pt),
                bottomSurround: (layout.codeBlockPadding + layout.codeBlockBottomSpacing) / pt,
                layoutModel: .explicitLines(lineStartOffsets: offsets)
            )
        case .table:
            // Row-based: each row's wrapped text lines + cell vertical padding + row divider. The
            // row text concatenates its cells, so the wrap estimate spans the full content width;
            // that undercounts wide multi-column tables slightly but tracks tall key/value rows.
            let rowChrome = (2 * layout.tableCellVerticalPadding) + layout.tableCellSpacing
            let rows = tableRowRanges.map { rowRange -> RenderedBlock.TableRow in
                let start = text.index(text.startIndex, offsetBy: max(rowRange.lowerBound - range.lowerBound, 0))
                let end = text.index(text.startIndex, offsetBy: min(rowRange.upperBound - range.lowerBound, text.count))
                let lines = estimatedLineUnits(for: String(text[start..<end]), charactersPerLine: layout.charactersPerLine())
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

    private static func estimatedLineUnits(for text: String, charactersPerLine: CGFloat) -> CGFloat {
        // Approximate the rendered line count by wrapping each hard line at `charactersPerLine`,
        // which the layout derives from the measured content width and font size. This feeds the
        // scroll-position estimate only, so the residual error is a small scroll offset, never a
        // correctness issue. Glyph widths vary, so this is an average, not an exact wrap.
        let perLine = Double(max(charactersPerLine, 1))
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)

        let wrappedLineCount = lines.reduce(into: 0) { total, line in
            total += max(Int(ceil(Double(max(line.count, 1)) / perLine)), 1)
        }

        return CGFloat(max(wrappedLineCount, 1))
    }

    private static func lineStartOffsets(for text: String) -> [Int] {
        guard !text.isEmpty else { return [0] }

        // `text.count` is O(n) on String; hoisted so the scan stays linear.
        let count = text.count
        var offsets: [Int] = [0]
        for (offset, character) in text.enumerated() where character.isNewline {
            let nextOffset = offset + 1
            if nextOffset < count {
                offsets.append(nextOffset)
            }
        }

        return offsets
    }

    static func topLevelBlockRuns(
        in attributedString: AttributedString
    ) -> [(
        intent: PresentationIntent.IntentType?,
        range: Range<AttributedString.Index>,
        tableRowRanges: [Range<AttributedString.Index>]
    )] {
        struct Boundary {
            let index: AttributedString.Runs.Index
            let intent: PresentationIntent.IntentType?
        }

        struct TableRowBoundary {
            let identity: Int
            let lowerBound: AttributedString.Index
            var upperBound: AttributedString.Index
        }

        let runs = attributedString.runs
        var boundaries: [Boundary] = []
        var lastIntent: PresentationIntent.IntentType?
        var lastWasDiagram = false

        for index in runs.indices {
            // Prefer the enclosing table (if any) over the innermost intent so that every
            // cell of a table collapses into one block — otherwise each cell becomes its
            // own vertically-stacked block and the table's height is wildly overcounted.
            let components = runs[index].presentationIntent?.components
            let tableIntent = components?.first { component in
                if case .table = component.kind { return true }
                return false
            }
            let intent = tableIntent ?? components?.last

            // A diagram inside a list or quote gets its own block: it is one character but most
            // of the height, which would otherwise be spread over the text around it.
            let isDiagram = runs[index].twain.mermaidDiagram != nil

            if boundaries.isEmpty || intent != lastIntent || isDiagram || lastWasDiagram {
                boundaries.append(Boundary(index: index, intent: intent))
                lastIntent = intent
            }
            lastWasDiagram = isDiagram
        }

        return boundaries.enumerated().map { offset, boundary in
            let nextRunIndex =
                (offset + 1 < boundaries.count)
                ? boundaries[offset + 1].index
                : runs.endIndex
            let lastRunIndex = runs.index(before: nextRunIndex)
            let lowerBound = runs[boundary.index].range.lowerBound
            let upperBound = runs[lastRunIndex].range.upperBound

            var tableRowBoundaries: [TableRowBoundary] = []
            if case .table = boundary.intent?.kind {
                var rowIndexByIdentity: [Int: Int] = [:]
                var cursor = boundary.index
                while cursor < nextRunIndex {
                    if let components = runs[cursor].presentationIntent?.components {
                        let rowComponent = components.first { component in
                            switch component.kind {
                            case .tableHeaderRow, .tableRow:
                                return true
                            default:
                                return false
                            }
                        }

                        if let rowComponent {
                            let runRange = runs[cursor].range
                            if let existingIndex = rowIndexByIdentity[rowComponent.identity] {
                                tableRowBoundaries[existingIndex].upperBound = runRange.upperBound
                            } else {
                                rowIndexByIdentity[rowComponent.identity] = tableRowBoundaries.count
                                tableRowBoundaries.append(
                                    TableRowBoundary(
                                        identity: rowComponent.identity,
                                        lowerBound: runRange.lowerBound,
                                        upperBound: runRange.upperBound
                                    )
                                )
                            }
                        }
                    }
                    cursor = runs.index(after: cursor)
                }
            }

            return (
                boundary.intent,
                lowerBound..<upperBound,
                tableRowBoundaries.map { $0.lowerBound..<$0.upperBound }
            )
        }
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
