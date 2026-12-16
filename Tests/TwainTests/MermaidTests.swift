import Testing
import AppKit
import PDFKit
import SwiftUI
import Textual
@testable import Twain
@testable import TwainRendering

// Well-formed samples only (direction given, spaces around arrows): the preflight that guards
// BeautifulMermaid against crashing input is not what these tests are about.
private enum Samples {
    static let flowchart = "flowchart TD\n    A[Start here] --> B{Decide}\n    B --> C[Ship it]\n"
    static let sequence = "sequenceDiagram\n    Alice ->> Bob: Hello Bob\n    Bob -->> Alice: Hi Alice\n"

    static func fenced(_ source: String, hint: String = "mermaid") -> String {
        "```\(hint)\n\(source)```\n"
    }

    /// A vertical chain far taller than a page at its natural size.
    static let tallChain: String = {
        var lines = ["flowchart TD"]
        for index in 0..<40 {
            lines.append("    N\(index)[Chain node \(index)] --> N\(index + 1)[Chain node \(index + 1)]")
        }
        return lines.joined(separator: "\n") + "\n"
    }()
}

@MainActor
struct MermaidParsingTests {
    private func parse(_ markdown: String) throws -> AttributedString {
        let cache = HighlightingMarkdownCache()
        try cache.prepare(markdown: markdown)
        return cache.attributedString
    }

    private func diagramRuns(_ string: AttributedString) -> [AttributedString.Runs.Run] {
        string.runs.filter { $0.twain.mermaidDiagram != nil }
    }

    @Test func mermaidBlockBecomesOneAttachmentParagraph() throws {
        let parsed = try parse("Intro.\n\n" + Samples.fenced(Samples.flowchart) + "\nOutro.")
        let text = String(parsed.characters)

        let runs = diagramRuns(parsed)
        #expect(runs.count == 1)
        let run = try #require(runs.first)
        #expect(String(parsed[run.range].characters) == "\u{FFFC}")
        #expect(run.textual.attachment != nil)
        #expect(run.textual.attachment?.accessibilityLabel == "Mermaid diagram")
        #expect(run.textual.attachment?.description == "```mermaid\n\(Samples.flowchart)```")
        guard case .paragraph = run.presentationIntent?.components.first?.kind else {
            Issue.record("diagram run is not a paragraph")
            return
        }
        // The drawn diagram's source is not text: search can't match what isn't painted.
        #expect(!text.contains("Start here"))
        #expect(text.contains("Intro.") && text.contains("Outro."))
    }

    @Test func unsupportedOrBrokenDiagramsStayCodeBlocks() throws {
        for source in [
            "pie title Pets\n    \"Dogs\" : 386\n",
            "gantt\n    title A plan\n",
            "not a diagram at all\n",
            "\n",
        ] {
            let parsed = try parse(Samples.fenced(source))
            #expect(diagramRuns(parsed).isEmpty, "\(source)")
            #expect(!String(parsed.characters).contains("\u{FFFC}"))
            let kind = parsed.runs.first?.presentationIntent?.components.first?.kind
            guard case .codeBlock = kind else {
                Issue.record("\(source) did not stay a code block")
                continue
            }
        }
        let pie = try parse(Samples.fenced("pie title Pets\n"))
        #expect(String(pie.characters).contains("pie title Pets"))
    }

    @Test func languageHintIsCaseInsensitive() throws {
        for hint in ["Mermaid", "MERMAID", "mermaid"] {
            #expect(diagramRuns(try parse(Samples.fenced(Samples.flowchart, hint: hint))).count == 1, "\(hint)")
        }
        // Other hints, and no hint at all, are left alone.
        #expect(diagramRuns(try parse(Samples.fenced(Samples.flowchart, hint: "text"))).isEmpty)
        #expect(diagramRuns(try parse("```\n\(Samples.flowchart)```\n")).isEmpty)
    }

    @Test func adjacentDiagramsStaySeparateBlocks() throws {
        let parsed = try parse(Samples.fenced(Samples.flowchart) + "\n" + Samples.fenced(Samples.sequence))
        let runs = diagramRuns(parsed)
        #expect(runs.count == 2)
        let identities = Set(runs.compactMap { $0.presentationIntent?.components.first?.identity })
        #expect(identities.count == 2)
        #expect(SearchState.topLevelBlockRuns(in: parsed).count == 2)
    }

    @Test func diagramsKeepTheirListAndQuoteParents() throws {
        let markdown = """
        - item one

          ```mermaid
          flowchart TD
              A[Start] --> B[End]
          ```

        > ```mermaid
        > flowchart LR
        >     X[In] --> Y[Out]
        > ```
        """
        let runs = diagramRuns(try parse(markdown))
        #expect(runs.count == 2)
        let parents = runs.map { run in
            (run.presentationIntent?.components ?? []).dropFirst().map(\.kind)
        }
        #expect(parents[0].contains { if case .listItem = $0 { true } else { false } })
        #expect(parents[1].contains { if case .blockQuote = $0 { true } else { false } })
    }

    @Test func worksAlongsideFrontMatterAndTaskLists() throws {
        let markdown = "---\ntitle: Diagrams\n---\n\n- [x] done\n- [ ] todo\n\n" + Samples.fenced(Samples.flowchart)
        let parsed = try parse(markdown)
        let text = String(parsed.characters)
        #expect(parsed.runs.contains { $0.twain.frontMatter == true })
        #expect(text.contains("☑") && text.contains("☐"))
        #expect(diagramRuns(parsed).count == 1)
    }

    @Test func allRenderSitesShareOneParse() throws {
        let markdown = "---\nk: v\n---\n\n- [x] task\n\n" + Samples.fenced(Samples.flowchart)
            + "\n" + Samples.fenced("pie title Pets\n")
        let window = try parse(markdown)
        let print = try PrintMarkdownParser(baseURL: nil).attributedString(for: markdown)
        let preview = try twainMarkdownParser(baseURL: nil).attributedString(for: markdown)
            .expandingTaskListMarkers(ifPresentIn: markdown)

        #expect(String(window.characters) == String(print.characters))
        #expect(String(window.characters) == String(preview.characters))
        #expect(diagramRuns(window).count == 1)
        #expect(diagramRuns(print).count == 1)
        #expect(diagramRuns(preview).count == 1)
    }
}

// MARK: - Sizing

struct MermaidSizingTests {
    private let size = MermaidDiagramSize(natural: CGSize(width: 400, height: 200), maxHeight: nil)

    @Test func fitsNarrowerWidthsKeepingAspect() {
        #expect(size.fitted(toWidth: 200) == CGSize(width: 200, height: 100))
    }

    @Test func neverScalesUp() {
        #expect(size.fitted(toWidth: 1000) == CGSize(width: 400, height: 200))
        #expect(size.fitted(toWidth: nil) == CGSize(width: 400, height: 200))
        #expect(size.fitted(toWidth: .infinity) == CGSize(width: 400, height: 200))
    }

    @Test func maxHeightCaps() {
        let capped = MermaidDiagramSize(natural: CGSize(width: 400, height: 200), maxHeight: 50)
        #expect(capped.fitted(toWidth: 1000) == CGSize(width: 100, height: 50))
        #expect(capped.fitted(toWidth: 50) == CGSize(width: 50, height: 25))
    }

    @MainActor
    @Test func printCapsDiagramsButWindowsDoNot() throws {
        let markdown = Samples.fenced(Samples.tallChain)
        let window = try twainMarkdownParser(baseURL: nil).attributedString(for: markdown)
        let print = try PrintMarkdownParser(baseURL: nil, diagramMaxHeight: 300).attributedString(for: markdown)
        let windowSize = try #require(window.runs.first?.twain.mermaidDiagram)
        let printSize = try #require(print.runs.first?.twain.mermaidDiagram)
        #expect(windowSize.maxHeight == nil)
        #expect(windowSize.fitted(toWidth: 500).height > 300)
        #expect(printSize.fitted(toWidth: 500).height <= 300)
    }

    @MainActor
    @Test func pngDataIsBoundedAndDecodes() throws {
        let parsed = try twainMarkdownParser(baseURL: nil).attributedString(for: Samples.fenced(Samples.tallChain))
        let attachment = try #require(parsed.runs.first?.textual.attachment)
        let data = try #require(attachment.pngData())
        let image = try #require(NSBitmapImageRep(data: data))
        #expect(max(image.pixelsWide, image.pixelsHigh) <= 2048)
        #expect(image.pixelsWide > 0 && image.pixelsHigh > 0)
    }
}

// MARK: - Search

@MainActor
struct MermaidSearchTests {
    @Test func matchesAndHighlightsStayAlignedAroundDiagrams() throws {
        let markdown = "Before the diagram.\n\n" + Samples.fenced(Samples.flowchart)
            + "\nAfter the diagram, and Ship it after.\n\n" + Samples.fenced("pie title Ship it\n")
        let cache = HighlightingMarkdownCache()
        let state = SearchState(layout: Theme.default.blockLayout(fontSize: 16))
        state.updateDocument(markdown: markdown, using: cache)

        // "Ship it" is a node label in the drawn flowchart (not text) and literal text twice:
        // once in prose, once in the pie chart that stays a code block.
        state.updateQuery("ship it")
        #expect(state.matchCount == 2)

        let parser = HighlightingMarkdownParser(
            markdown: markdown, cache: cache, matches: state.matches, currentMatchIndex: 0
        )
        let painted = try parser.attributedString(for: markdown)
        let highlighted = painted.runs.filter { $0.swiftUI.backgroundColor != nil }
            .map { String(painted[$0.range].characters).lowercased() }
        #expect(highlighted == ["ship it", "ship it"])

        state.updateQuery("after")
        let characters = Array(cache.plainText)
        #expect(state.matchCount == 2)
        for match in state.matches {
            #expect(String(characters[match]).lowercased() == "after")
        }
    }

    @Test func scrollEstimateCountsDiagramsAtTheirFittedHeight() throws {
        let markdown = "Alpha marker.\n\n" + Samples.fenced(Samples.tallChain) + "\nOmega marker."
        let layout = Theme.default.blockLayout(fontSize: 16, contentWidth: 600)
        let state = SearchState(layout: layout)
        let cache = HighlightingMarkdownCache()
        state.updateDocument(markdown: markdown, using: cache)

        let diagram = try #require(cache.attributedString.runs.compactMap { $0.twain.mermaidDiagram }.first)
        let diagramLines = diagram.fitted(toWidth: 600).height / layout.pointsPerLineUnit
        #expect(diagramLines > 20)

        // The diagram dominates the document, so the paragraph above it sits near the top
        // and the one below it near the bottom; counted as one line it would sit mid-way.
        state.updateQuery("alpha marker")
        let alpha = try #require(state.currentMatchFraction)
        state.updateQuery("omega marker")
        let omega = try #require(state.currentMatchFraction)
        #expect(alpha < 0.1)
        #expect(omega > 0.9)
    }

    /// A list or quote is one block, so its diagram's height must not spread over its text.
    @Test(arguments: ["- ", "> "])
    func scrollEstimateKeepsTextAroundNestedDiagramsInPlace(marker: String) throws {
        let indent = marker == "> " ? "> " : "  "
        let body = "Opening words that go on for a while before the alpha marker.\n\n"
            + Samples.fenced(Samples.tallChain) + "\nOmega marker, then some closing words."
        let lines = body.components(separatedBy: "\n")
        let markdown = marker + lines[0] + "\n" + lines.dropFirst().map { indent + $0 }.joined(separator: "\n")
        let state = SearchState(layout: Theme.default.blockLayout(fontSize: 16, contentWidth: 600))
        let cache = HighlightingMarkdownCache()
        state.updateDocument(markdown: markdown, using: cache)
        #expect(cache.attributedString.runs.contains { $0.twain.mermaidDiagram != nil })

        state.updateQuery("alpha marker")
        #expect(try #require(state.currentMatchFraction) < 0.1)
        state.updateQuery("omega marker")
        #expect(try #require(state.currentMatchFraction) > 0.9)
    }
}

// MARK: - Drawing

@MainActor
struct MermaidDrawingTests {
    @Observable final class ThemeBox {
        var theme = Theme.default
    }

    struct Content: View {
        let markdown: String
        let box: ThemeBox

        var body: some View {
            DocumentText(markdown, parser: twainMarkdownParser(baseURL: nil), theme: box.theme)
                .frame(width: 500, alignment: .leading)
        }
    }

    /// RGBA bytes of a render of a diagram-only document — no background is drawn, so every
    /// painted pixel is the diagram's.
    private func pixels(_ renderer: ImageRenderer<some View>) throws -> [UInt8] {
        let image = try #require(renderer.cgImage)
        let context = try #require(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try #require(context.data)
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: image.width * image.height * 4))
    }

    /// Bytes that differ between two same-size renders (all of them when the sizes differ).
    private func differingBytes(_ a: [UInt8], _ b: [UInt8]) -> Int {
        a.count == b.count ? zip(a, b).count { $0 != $1 } : max(a.count, b.count)
    }

    private func paintedCount(_ bytes: [UInt8]) -> Int {
        stride(from: 3, to: bytes.count, by: 4).count { bytes[$0] > 0 }
    }

    @Test func colorSchemeAndThemeChangeTheDrawnPixels() throws {
        let markdown = Samples.fenced(Samples.flowchart)
        let box = ThemeBox()

        func render(_ scheme: ColorScheme) throws -> [UInt8] {
            let renderer = ImageRenderer(content: Content(markdown: markdown, box: box).environment(\.colorScheme, scheme))
            return try pixels(renderer)
        }

        let light = try render(.light)
        let dark = try render(.dark)
        #expect(paintedCount(light) > 1000)
        #expect(differingBytes(light, dark) > 1000)

        box.theme.colors.primary = ThemeColor(light: "#ff0000", dark: "#ff0000")
        box.theme.colors.link = ThemeColor(light: "#00ff00", dark: "#00ff00")
        let recolored = try render(.light)
        #expect(differingBytes(recolored, light) > 1000)
    }

    // A live theme reload changes the theme under an existing view; the diagram must repaint
    // without a re-parse (the theme is read at draw time, never captured at parse time).
    @Test func liveThemeChangeRepaintsAnExistingDiagram() async throws {
        let box = ThemeBox()
        let renderer = ImageRenderer(content: Content(markdown: Samples.fenced(Samples.flowchart), box: box))
        let before = try pixels(renderer)
        box.theme.colors.link = ThemeColor(light: "#ff00ff", dark: "#ff00ff")
        box.theme.colors.primary = ThemeColor(light: "#00aa00", dark: "#00aa00")
        // ImageRenderer picks up observed changes across a suspension, like a window would on
        // its next frame. How long that takes varies (a fixed 50 ms was too short on a busy
        // CI runner), so poll with a generous deadline instead of guessing one delay.
        var after = before
        for _ in 0..<40 where differingBytes(before, after) <= 1000 {
            try await Task.sleep(for: .milliseconds(50))
            after = try pixels(renderer)
        }
        #expect(differingBytes(before, after) > 1000)
    }
}

// MARK: - Print

@MainActor
struct MermaidPrintTests {
    private let a4 = CGSize(width: 595, height: 842)

    private func makeJob(_ markdown: String) -> PrintJob {
        PrintJob(markdown: markdown, theme: .default, fontSize: 16, useSerifFont: false, title: "Mermaid")
    }

    private func raster(_ page: PDFPage) throws -> (bytes: [UInt8], width: Int, height: Int) {
        let bounds = page.bounds(for: .mediaBox)
        let width = Int(bounds.width), height = Int(bounds.height)
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        page.draw(with: .mediaBox, to: context)
        let data = try #require(context.data)
        let bytes = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
        return (bytes, width, height)
    }

    @Test func printedDiagramKeepsTextLabelsAndInk() async throws {
        // BeautifulMermaid draws labels into NSGraphicsContext.current when one is set. Make an
        // unrelated one current, as AppKit may have while SwiftUI draws: labels must still
        // land in the PDF, which only holds if the diagram points it at its own context.
        let foreign = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: foreign, flipped: false)
        defer { NSGraphicsContext.current = previous }

        let data = try #require(await DocumentPrinter.makePDFData(
            job: makeJob(Samples.fenced(Samples.flowchart)), paperSize: a4
        ))
        let document = try #require(PDFDocument(data: data))
        #expect(document.pageCount == 1)
        let page = try #require(document.page(at: 0))

        // Labels are real text (vector), not pixels or nothing.
        let text = page.string ?? ""
        #expect(text.contains("Start here"))
        #expect(text.contains("Decide"))
        #expect(text.contains("Ship it"))

        // And the shapes and arrows are drawn: plenty of non-white pixels, some of them the
        // theme's link-blue arrowheads.
        let (bytes, width, height) = try raster(page)
        var ink = 0, blue = 0
        for index in 0..<(width * height) {
            let r = Int(bytes[index * 4]), g = Int(bytes[index * 4 + 1]), b = Int(bytes[index * 4 + 2])
            if r < 200 || g < 200 || b < 200 { ink += 1 }
            if b > 150, b - r > 60 { blue += 1 }
        }
        #expect(ink > 1500)
        #expect(blue > 10)
    }

    @Test func tallDiagramPrintsWholeOnOnePage() async throws {
        // Enough prose that the diagram starts a third of the way down the first page: no clean
        // row near the natural break, which would otherwise land inside the diagram.
        let prose = (1...4).map { "Paragraph \($0) of the introduction, long enough to wrap onto a second line at page width." }
            .joined(separator: "\n\n")
        let data = try #require(await DocumentPrinter.makePDFData(
            job: makeJob(prose + "\n\n" + Samples.fenced(Samples.tallChain) + "\nThe end."), paperSize: a4
        ))
        let document = try #require(PDFDocument(data: data))
        let pages = (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }

        let first = "Chain node 0", last = "Chain node 40"
        let pagesWithFirst = pages.indices.filter { pages[$0].contains(first) }
        let pagesWithLast = pages.indices.filter { pages[$0].contains(last) }
        #expect(pagesWithFirst.count == 1)
        #expect(pagesWithFirst == pagesWithLast)
        // Moving the diagram to its own page never orphans an empty page before it.
        #expect(pages.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    }

    @Test func pageBreaksMoveAboveKeptTogetherExtents() {
        // Natural break at 100 lands inside 80...150; it moves up to 80.
        let bottoms = PrintPagination.pageBottoms(
            contentHeight: 250, pageHeight: 100, keepTogether: [80...150]
        ) { _ in false }
        #expect(bottoms == [80, 180, 250])
    }

    @Test func extentsTallerThanAPageAreSplitAnyway() {
        let bottoms = PrintPagination.pageBottoms(
            contentHeight: 300, pageHeight: 100, keepTogether: [50...250]
        ) { _ in false }
        #expect(bottoms == [100, 200, 300])
    }

    @Test func blankRowsAboveAnExtentDontMakeAnEmptyPage() {
        // Rows 0..<10 are blank; the extent 10...105 doesn't fit at a page start either way.
        let bottoms = PrintPagination.pageBottoms(
            contentHeight: 200, pageHeight: 100, keepTogether: [10...105]
        ) { y in y < 10 }
        #expect(bottoms.first == 100)
    }

    @Test func fullWidthDiagramAboveAnExtentCountsAsContent() {
        // Every row scans clean: the first diagram is uniform black across the page.
        let bottoms = PrintPagination.pageBottoms(
            contentHeight: 160, pageHeight: 100, keepTogether: [0...50, 70...150]
        ) { _ in true }
        #expect(bottoms == [70, 160])
    }

    /// A long chain is scaled down to a strip narrower than the horizontal scan threshold.
    @Test func narrowTallDiagramPrintsWholeOnOnePage() async throws {
        let chain = (0..<99).map { "N\($0) --> N\($0 + 1)" }.joined(separator: "\n")
        let prose = (0..<12).map { "Paragraph \($0)." }.joined(separator: "\n\n")
        let markdown = "\(prose)\n\n" + Samples.fenced("flowchart TD\n\(chain)\n")
        let data = try #require(await DocumentPrinter.makePDFData(job: makeJob(markdown), paperSize: a4))
        let document = try #require(PDFDocument(data: data))
        let pages = (0..<document.pageCount).compactMap { document.page(at: $0)?.string }
        #expect(pages.contains { $0.contains("N0") && $0.contains("N99") })
        #expect(!pages.contains { $0.contains("N0") && !$0.contains("N99") })
    }

    @Test func solidBlockRowsFindNarrowTallBlocks() throws {
        let context = try #require(CGContext(
            data: nil, width: 64, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 120))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 4, y: 10, width: 8, height: 80))   // raster rows 30..<110
        context.fill(CGRect(x: 30, y: 95, width: 8, height: 20))  // a glyph-sized one
        let rows = DocumentPrinter.solidBlockRows(in: try #require(context.makeImage()))
        #expect(rows.indices.filter { rows[$0] } == Array(30..<110))
    }

    @Test func solidBlockRowsFindOnlyLongBlackRuns() throws {
        // 64×6 white gray bitmap: row 1 has a 40-px black run, row 3 a 10-px one.
        let context = try #require(CGContext(
            data: nil, width: 64, height: 6, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 6))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 4, y: 4, width: 40, height: 1))   // raster row 1
        context.fill(CGRect(x: 4, y: 2, width: 10, height: 1))   // raster row 3
        let rows = DocumentPrinter.solidBlockRows(in: try #require(context.makeImage()))
        #expect(rows == [false, true, false, false, false, false])
        #expect(DocumentPrinter.extents(of: [false, true, true, false, true]) == [1...3, 4...5])
    }
}
