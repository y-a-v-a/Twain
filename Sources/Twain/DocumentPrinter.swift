import AppKit
import TwainRendering
import PDFKit
import SwiftUI
import Textual
import UniformTypeIdentifiers

// MARK: - Print Job

/// Everything needed to reproduce a document window's on-screen rendering for printing,
/// captured as plain values so the print pipeline doesn't reach back into live view state.
struct PrintJob {
    var markdown: String
    /// The document's own URL; relative image paths resolve against it. Nil (e.g. an
    /// untitled window) leaves relative images unresolved — absolute URLs still work.
    var baseURL: URL?
    var theme: Theme
    var fontSize: Double
    var useSerifFont: Bool
    /// Shown in the print queue and used as the suggested PDF file name.
    var title: String
}

// MARK: - Print Markdown Parser

/// The same parse the document windows use (`twainMarkdownParser` plus Twain's task-list
/// marker expansion), without the search-highlight overlay.
struct PrintMarkdownParser: MarkupParser {
    var baseURL: URL?
    /// Caps Mermaid diagrams (see `DocumentPrinter.diagramMaxHeight`) so none outgrows a page.
    var diagramMaxHeight: CGFloat?

    func attributedString(for input: String) throws -> AttributedString {
        try twainMarkdownParser(baseURL: baseURL, diagramMaxHeight: diagramMaxHeight)
            .attributedString(for: input)
            .expandingTaskListMarkers(ifPresentIn: input)
    }
}

// MARK: - Attachment load tracking

/// Thread-safe tally of completed attachment loads (successes and failures alike).
final class AttachmentLoadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// Wraps an attachment loader and counts every finished load, so the print pipeline can
/// wait until each image reference has actually resolved (or failed) instead of guessing
/// with a fixed sleep — a slow load landing between the measurement pass and the page
/// draws would shift content against the computed page breaks.
struct CountingAttachmentLoader<Base: AttachmentLoader>: AttachmentLoader {
    let base: Base
    let counter: AttachmentLoadCounter

    func attachment(
        for url: URL,
        text: String,
        environment: ColorEnvironmentValues
    ) async throws -> Base.Attachment {
        defer { counter.increment() }
        return try await base.attachment(for: url, text: text, environment: environment)
    }
}

// MARK: - Pagination

/// Chooses page-break positions in content coordinates (y grows downward, 0 = content top).
/// Pure logic, separated from the rendering machinery so it can be unit tested.
enum PrintPagination {
    /// How far above the natural page bottom a break may move while hunting for a clean row.
    /// A page never shrinks below this fraction of the full page height.
    static let minPageFraction: CGFloat = 0.7

    /// Returns the bottom edge of every page; the last entry is always `contentHeight`.
    ///
    /// `isCleanRow(y)` reports whether the 1-point row at `y` renders as uniform background —
    /// a break placed there cannot slice a line of text. When no clean row exists in the
    /// allowed window (e.g. inside a code block taller than a page), the break falls back to
    /// the natural page bottom.
    ///
    /// `keepTogether` lists vertical extents (Mermaid diagrams) that must not be split: a break
    /// that would land inside one moves up to its top instead — even past the minimum page
    /// fraction — as long as the extent fits on a page and doesn't start the page already.
    static func pageBottoms(
        contentHeight: CGFloat,
        pageHeight: CGFloat,
        keepTogether: [ClosedRange<CGFloat>] = [],
        isCleanRow: (CGFloat) -> Bool
    ) -> [CGFloat] {
        let contentHeight = max(contentHeight, 1)
        guard pageHeight > 0 else { return [contentHeight] }

        var bottoms: [CGFloat] = []
        var top: CGFloat = 0
        while contentHeight - top > pageHeight {
            let proposed = top + pageHeight
            let limit = top + pageHeight * minPageFraction
            var bottom = snappedBottom(proposed: proposed, limit: limit, isCleanRow: isCleanRow)
                ?? proposed
            if let extent = keepTogether.first(where: { $0.lowerBound < bottom && bottom < $0.upperBound }),
               extent.upperBound - extent.lowerBound <= pageHeight {
                let extentTop = extent.lowerBound.rounded(.down)
                // Moving the break is pointless when nothing but blank rows precede the extent
                // on this page: that would emit an empty page and the extent still wouldn't fit.
                // A diagram filling the width scans as clean rows, so it counts separately.
                let hasContentAbove = keepTogether.contains { $0.upperBound > top && $0.upperBound <= extentTop }
                    || stride(from: top, to: extentTop, by: 1).contains { !isCleanRow($0) }
                if extentTop > top, hasContentAbove {
                    bottom = extentTop
                }
            }
            bottoms.append(bottom)
            top = bottom
        }
        bottoms.append(contentHeight)
        return bottoms
    }

    /// The clean row nearest to (at or above) `proposed`, but never above `limit`.
    static func snappedBottom(
        proposed: CGFloat,
        limit: CGFloat,
        isCleanRow: (CGFloat) -> Bool
    ) -> CGFloat? {
        var y = proposed.rounded(.down)
        while y >= limit {
            if isCleanRow(y) { return y }
            y -= 1
        }
        return nil
    }
}

// MARK: - Document Printer

/// Renders a document to paginated, vector PDF output. The whole document is laid out once
/// with `ImageRenderer` and composed into PDF pages directly (`makePDFData`), so text in the
/// output stays real, selectable text. `runPrintPanel` shows the native print panel for that
/// PDF (whose PDF menu covers "Save as PDF" and friends); `exportPDF` writes a file directly
/// for the Export as PDF… menu item.
@MainActor
enum DocumentPrinter {
    /// Page margins for printed output, standing in for the theme's on-screen `contentInset`.
    static let pageMargin: CGFloat = 54

    /// Row scans above this many points of content are skipped (the raster would be too
    /// large); page breaks then fall back to natural page-height positions.
    static let maxScanHeight: CGFloat = 100_000

    // MARK: Entry points

    static func runPrintPanel(job: PrintJob, attachedTo window: NSWindow?) async {
        guard let data = await makePDFData(job: job, paperSize: defaultPaperSize()),
              let document = PDFDocument(data: data)
        else { return }

        let info = NSPrintInfo.shared.copy() as? NSPrintInfo ?? NSPrintInfo()
        // Pages are pre-composed with their own margins; print them 1:1.
        info.topMargin = 0
        info.bottomMargin = 0
        info.leftMargin = 0
        info.rightMargin = 0

        guard let operation = document.printOperation(
            for: info,
            scalingMode: .pageScaleDownToFit,
            autoRotate: false
        ) else { return }

        operation.jobTitle = job.title
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        if let window {
            operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            operation.run()
        }
    }

    static func presentPDFExportPanel(job: PrintJob, attachedTo window: NSWindow?) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = job.title + ".pdf"
        let export: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await exportPDF(job: job, to: url) }
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: export)
        } else {
            export(panel.runModal())
        }
    }

    @discardableResult
    static func exportPDF(job: PrintJob, to url: URL, paperSize: CGSize? = nil) async -> Bool {
        guard let data = await makePDFData(job: job, paperSize: paperSize ?? defaultPaperSize())
        else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    /// The tallest a printed Mermaid diagram may be: most of a page, leaving room for the
    /// heading or spacing above it so a diagram moved to a fresh page fits there whole.
    static func diagramMaxHeight(bodyHeight: CGFloat) -> CGFloat {
        (bodyHeight * 0.9).rounded(.down)
    }

    /// The user's default paper size, from the system print settings.
    static func defaultPaperSize() -> CGSize {
        NSPrintInfo.shared.paperSize
    }

    // MARK: PDF composition

    /// Lays the document out once at the paper's body width, splits it at clean rows, and
    /// draws each page slice into a PDF context (translate + clip per page).
    static func makePDFData(
        job: PrintJob,
        paperSize: CGSize,
        margin: CGFloat = pageMargin
    ) async -> Data? {
        let bodyWidth = paperSize.width - 2 * margin
        let bodyHeight = paperSize.height - 2 * margin
        guard bodyWidth > 0, bodyHeight > 0 else { return nil }

        let counter = AttachmentLoadCounter()
        let imageLoader = CountingAttachmentLoader(base: URLAttachmentLoader.image(), counter: counter)
        let scanMode = MermaidScanMode()
        let renderer = ImageRenderer(
            content: AnyView(
                printContent(
                    job: job,
                    width: bodyWidth,
                    diagramMaxHeight: diagramMaxHeight(bodyHeight: bodyHeight),
                    imageLoader: imageLoader
                )
                    .environment(\.mermaidScanMode, scanMode)
            )
        )
        renderer.proposedSize = ProposedViewSize(width: bodyWidth, height: nil)

        // Two ImageRenderer quirks shape the structure here, both found empirically:
        // - The very first render pass reports a pre-settlement layout (text measured
        //   unwrapped), so a warm-up pass runs first and all measurements come from the
        //   second pass. Passes after the first are stable and identical.
        // - The draw closure a render pass hands out renders correctly only on its first
        //   invocation — repeated calls within one pass drop text runs and drift. So the
        //   break scan and every page each run in their own render pass.
        renderer.render { _, _ in }

        // Textual tokenizes code blocks for syntax highlighting in an async `.task`, which
        // ImageRenderer does host — but only if we actually suspend (a nested RunLoop.run
        // starves the chain and the colors never land). Wait a beat scaled to the number of
        // fenced blocks so the passes below draw highlighted code; stragglers in enormous
        // documents degrade to plain text, never broken layout.
        let fences = job.markdown.components(separatedBy: "```").count - 1
        let codeBlocks = max(fences / 2, job.markdown.contains("~~~") ? 1 : 0)
        if codeBlocks > 0 {
            let wait = min(0.5 + 0.05 * Double(codeBlocks), 3.0)
            try? await Task.sleep(for: .seconds(wait))
        }

        // Image attachments load in an async `.task` too, and they change layout when they
        // land — a load finishing after the measurement pass below would shift content
        // against the computed page breaks. Rather than guessing with a fixed sleep, count
        // the document's image references from the same parse the renderer uses and suspend
        // until the counting loader reports every one resolved or failed, with a deadline
        // so a hung remote image degrades to a missing image, never broken layout.
        let expectedImages = (try? PrintMarkdownParser(baseURL: job.baseURL)
            .attributedString(for: job.markdown))
            .map { parsed in parsed.runs.count(where: { $0.imageURL != nil }) } ?? 0
        if expectedImages > 0 {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while counter.value < expectedImages, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            // The counter ticks when the loads finish; give the resolved string one more
            // beat to make it through Textual's task group and back into the view.
            try? await Task.sleep(for: .milliseconds(200))
        }

        // The scan pass draws diagrams as solid blocks (see MermaidScanMode), so their rows
        // can be told apart from text and kept on one page.
        var contentSize = CGSize.zero
        var scan = RowScan(clean: [], diagram: [])
        // Suspend after each toggle: ImageRenderer was seen to pick up an observed change only
        // across a real suspension (render() itself did not need it, but nothing promises that).
        scanMode.isActive = true
        try? await Task.sleep(for: .milliseconds(20))
        renderer.render { size, draw in
            contentSize = size
            scan = rowScan(contentSize: size, draw: draw)
        }
        scanMode.isActive = false
        try? await Task.sleep(for: .milliseconds(20))
        guard contentSize.width > 0 else { return nil }
        let cleanRows = scan.clean

        let bottoms = PrintPagination.pageBottoms(
            contentHeight: contentSize.height,
            pageHeight: bodyHeight,
            keepTogether: Self.extents(of: scan.diagram)
        ) { y in
            let index = Int(y.rounded(.down))
            return cleanRows.indices.contains(index) && cleanRows[index]
        }

        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData) else { return nil }
        var mediaBox = CGRect(origin: .zero, size: paperSize)
        let metadata = [kCGPDFContextTitle: job.title] as CFDictionary
        guard let pdf = CGContext(consumer: consumer, mediaBox: &mediaBox, metadata)
        else { return nil }

        // The renderer draws the content in Core Graphics coordinates (y up), spanning
        // 0...contentHeight with the content's top at y = contentHeight. Each page
        // translates the content so its slice lands in the page body, then clips to it.
        var top: CGFloat = 0
        for bottom in bottoms {
            renderer.render { _, draw in
                pdf.beginPDFPage(nil)
                pdf.saveGState()
                pdf.clip(to: CGRect(
                    x: margin,
                    y: paperSize.height - margin - (bottom - top),
                    width: bodyWidth,
                    height: bottom - top
                ))
                pdf.translateBy(
                    x: margin,
                    y: paperSize.height - margin - contentSize.height + top
                )
                draw(pdf)
                pdf.restoreGState()
                pdf.endPDFPage()
            }
            top = bottom
        }
        pdf.closePDF()
        return data as Data
    }

    struct RowScan {
        /// Rows of uniform background — where page breaks may land.
        var clean: [Bool]
        /// Rows crossed by a Mermaid diagram (drawn as a solid block during the scan).
        var diagram: [Bool]
    }

    /// Rasterizes the content once at 1× into a grayscale bitmap and classifies its rows. Row
    /// indices count down from the content top, matching the pagination coordinates.
    private static func rowScan(
        contentSize: CGSize,
        draw: (CGContext) -> Void
    ) -> RowScan {
        let width = Int(contentSize.width.rounded())
        let height = Int(contentSize.height.rounded(.up))
        guard width > 0, height > 0, contentSize.height <= maxScanHeight,
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGImageAlphaInfo.none.rawValue
              )
        else { return RowScan(clean: [], diagram: []) }

        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(context)

        guard let image = context.makeImage() else { return RowScan(clean: [], diagram: []) }
        return RowScan(clean: uniformRows(in: image), diagram: solidBlockRows(in: image))
    }

    /// Marks each pixel row of `image` crossed by a run of pure-black pixels at least `minRun`
    /// wide or `minColumnRun` tall: the scan-pass stand-ins for Mermaid diagrams. The second
    /// finds long chains, which the height cap scales down to a narrow strip. Glyphs never make
    /// runs that long; a long black rule would make a one-row band, which no break can land
    /// strictly inside.
    static func solidBlockRows(in image: CGImage, minRun: Int = 32, minColumnRun: Int = 64) -> [Bool] {
        guard let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data)
        else { return [] }

        let bytesPerPixel = image.bitsPerPixel / 8
        guard image.width > 0, image.height > 0, bytesPerPixel > 0 else { return [] }

        var rows = [Bool](repeating: false, count: image.height)
        var columnRuns = [Int](repeating: 0, count: image.width)
        for y in 0..<image.height {
            let row = bytes + y * image.bytesPerRow
            var run = 0
            var tallest = 0
            for x in 0..<image.width {
                // The scan raster is grayscale: the first byte is the pixel's gray value.
                let isBlack = row[x * bytesPerPixel] == 0
                run = isBlack ? run + 1 : 0
                columnRuns[x] = isBlack ? columnRuns[x] + 1 : 0
                if run >= minRun { rows[y] = true }
                tallest = max(tallest, columnRuns[x])
            }
            if tallest == minColumnRun {
                for above in (y - minColumnRun + 1)...y { rows[above] = true }
            } else if tallest > minColumnRun {
                rows[y] = true
            }
        }
        return rows
    }

    /// Consecutive `true` rows as content extents (top...bottom, in points at 1×).
    static func extents(of rows: [Bool]) -> [ClosedRange<CGFloat>] {
        var extents: [ClosedRange<CGFloat>] = []
        var start: Int?
        for (index, flagged) in (rows + [false]).enumerated() {
            if flagged, start == nil { start = index }
            if !flagged, let top = start {
                extents.append(CGFloat(top)...CGFloat(index))
                start = nil
            }
        }
        return extents
    }

    /// Marks each pixel row of `image` that is a single uniform color; those rows are safe
    /// page-break positions because no glyph or decoration crosses them. Row 0 is the top.
    static func uniformRows(in image: CGImage) -> [Bool] {
        guard let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data)
        else { return [] }

        let width = image.width
        let height = image.height
        let bytesPerRow = image.bytesPerRow
        let bytesPerPixel = image.bitsPerPixel / 8
        guard width > 0, height > 0, bytesPerPixel > 0 else { return [] }

        var rows = [Bool](repeating: false, count: height)
        for y in 0..<height {
            let row = bytes + y * bytesPerRow
            var clean = true
            for x in 1..<width where memcmp(row, row + x * bytesPerPixel, bytesPerPixel) != 0 {
                clean = false
                break
            }
            rows[y] = clean
        }
        return rows
    }

    // MARK: Content

    /// The document view rebuilt for paper: the same parse and themed styles as ContentView's
    /// on-screen stack (keep the modifiers in sync), minus search, with overflowing code blocks
    /// wrapped instead of scrolled, Mermaid diagrams no taller than `diagramMaxHeight`, and
    /// always in the light color scheme — printing a dark theme's background would be
    /// unreadable on paper.
    static func printContent(
        job: PrintJob,
        width: CGFloat,
        diagramMaxHeight: CGFloat,
        imageLoader: some AttachmentLoader
    ) -> some View {
        let theme = job.theme
        let family = job.useSerifFont ? theme.serifFontFamily : theme.sansSerifFontFamily
        let font: Font = family.map { .custom($0, size: job.fontSize) }
            ?? .system(size: job.fontSize)

        return DocumentText(
            job.markdown,
            parser: PrintMarkdownParser(baseURL: job.baseURL, diagramMaxHeight: diagramMaxHeight),
            theme: theme
        )
            .textual.imageAttachmentLoader(imageLoader)
            .font(font)
            .fontDesign(job.useSerifFont && theme.serifFontFamily == nil ? .serif : .default)
            .textual.highlighterTheme(theme.highlighterTheme)
            .textual.structuredTextStyle(ThemedStructuredTextStyle(theme: theme))
            .textual.listItemSpacing(.fontScaled(top: theme.resolvedList.resolvedItemSpacing))
            .textual.overflowMode(.wrap)
            .foregroundStyle(theme.colors.primary.dynamicColor)
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(theme.colors.background.dynamicColor)
            .environment(\.colorScheme, .light)
    }
}
