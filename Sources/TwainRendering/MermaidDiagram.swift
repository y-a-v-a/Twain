import AppKit
import BeautifulMermaid
import SwiftUI
import Textual

// Fenced ```` ```mermaid ```` blocks render as diagrams drawn by BeautifulMermaid. The decision
// is made once, at parse time: a block whose source lays out becomes a single U+FFFC attachment
// run in the parsed string; anything else (unsupported diagram types, syntax errors, sources the
// preflight rejects) stays an ordinary code block, so its source remains visible, searchable and
// copyable. Search, the scroll estimator, print and Quick Look all see that one string.

// MARK: - Layout

/// Parses and lays out Mermaid sources, remembering every outcome (failures too) by source so a
/// re-parse — every reload, every print — doesn't redo the work. Thread-safe and bounded.
enum MermaidLayout {
    private final class Outcome {
        let graph: PositionedGraph?
        init(_ graph: PositionedGraph?) { self.graph = graph }
    }

    nonisolated(unsafe) private static let cache: NSCache<NSString, Outcome> = {
        let cache = NSCache<NSString, Outcome>()
        cache.countLimit = 128
        return cache
    }()

    /// The laid-out diagram, or nil when the block must stay a code block.
    static func graph(for source: String) -> PositionedGraph? {
        if let hit = cache.object(forKey: source as NSString) { return hit.graph }
        let graph = layout(source)
        cache.setObject(Outcome(graph), forKey: source as NSString)
        return graph
    }

    private static func layout(_ source: String) -> PositionedGraph? {
        // BeautifulMermaid can trap on some malformed input, which no `try` catches; the
        // preflight is the only guard, so the library is never called without it.
        guard let prepared = MermaidPreflight.prepare(source),
              let graph = try? GraphLayout().layout(MermaidParser.parse(prepared)),
              graph.width >= 1, graph.height >= 1
        else { return nil }

        let isEmpty = switch graph.content {
        case .flowchart(let nodes, _, let groups), .stateDiagram(let nodes, _, let groups):
            nodes.isEmpty && groups.isEmpty
        case .sequenceDiagram(let actors, _, _, _, _, _): actors.isEmpty
        case .classDiagram(let classes, _): classes.isEmpty
        case .erDiagram(let entities, _): entities.isEmpty
        case .xyChart(let chart): chart.bars.isEmpty && chart.lines.isEmpty
        }
        return isEmpty ? nil : graph
    }
}

// MARK: - Sizing

/// A diagram's size rules, shared by the attachment (layout) and the search scroll estimator so
/// the two can't disagree. The size depends on the source's natural size, the available width
/// and the optional height cap only — never on the theme or anything that loads later.
public struct MermaidDiagramSize: Hashable, Sendable {
    public let natural: CGSize
    /// Caps the height (print passes the page body height, so no diagram outgrows a page).
    public let maxHeight: CGFloat?

    /// The natural size scaled down — never up — to fit `width` and `maxHeight`, keeping the
    /// aspect ratio. A nil or non-finite width means unconstrained.
    public func fitted(toWidth width: CGFloat?) -> CGSize {
        var scale: CGFloat = 1
        if let width, width.isFinite, width > 0 {
            scale = min(scale, width / natural.width)
        }
        if let maxHeight, maxHeight > 0 {
            scale = min(scale, maxHeight / natural.height)
        }
        return CGSize(width: natural.width * scale, height: natural.height * scale)
    }
}

extension AttributeScopes.TwainAttributes {
    /// Set on the attachment run of a rendered Mermaid diagram, so code outside Textual (the
    /// scroll estimator) can size it: Textual's type-erased attachment hides the concrete type.
    public enum MermaidDiagramAttribute: AttributedStringKey {
        public typealias Value = MermaidDiagramSize
        public static let name = "Twain.MermaidDiagram"
    }
}

// MARK: - Attachment

struct MermaidAttachment: Attachment {
    /// The fenced block's content exactly as written; identity, and what copying emits.
    let source: String
    let languageHint: String
    let graph: PositionedGraph
    let size: MermaidDiagramSize

    var description: String {
        let body = source.hasSuffix("\n") ? source : source + "\n"
        return "```\(languageHint)\n\(body)```"
    }

    var accessibilityLabel: String? { "Mermaid diagram" }

    var body: some View {
        MermaidDiagramView(graph: graph)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, in _: TextEnvironmentValues) -> CGSize {
        size.fitted(toWidth: proposal.width)
    }

    /// Light-theme PNG for rich-text copy. Rendered on demand at up to 2× and at most
    /// `maxPixelDimension` pixels on the long side: an unbounded raster of a large diagram
    /// takes tens of seconds.
    func pngData() -> Data? {
        let maxPixelDimension: CGFloat = 2048
        let natural = size.natural
        let scale = min(2, maxPixelDimension / max(natural.width, natural.height))
        let width = Int((natural.width * scale).rounded(.up))
        let height = Int((natural.height * scale).rounded(.up))
        guard width > 0, height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }

        // Bitmap contexts are y-up; the renderer draws y-down.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        let theme = Theme.default.diagramTheme(for: .light).withTransparent(false)
        MermaidDiagramView.draw(graph, theme: theme, in: context, size: CGSize(width: width, height: height))

        guard let image = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source && lhs.languageHint == rhs.languageHint && lhs.size == rhs.size
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(source)
        hasher.combine(languageHint)
        hasher.combine(size)
    }
}

/// Draws the diagram as vectors, synchronously (no `.task`: print and the first frame must see
/// it), in the document theme's colors for the current color scheme.
struct MermaidDiagramView: View {
    let graph: PositionedGraph

    @Environment(\.twainTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.mermaidScanMode) private var scanMode

    var body: some View {
        let diagramTheme = theme.diagramTheme(for: colorScheme)
        let solid = scanMode?.isActive == true
        Canvas { context, size in
            if solid {
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))
                return
            }
            context.withCGContext { cgContext in
                Self.draw(graph, theme: diagramTheme, in: cgContext, size: size)
            }
        }
        .accessibilityLabel("Mermaid diagram")
    }

    /// Draws `graph` scaled to fit `size` into a y-down context (SwiftUI's, or a flipped bitmap).
    nonisolated static func draw(_ graph: PositionedGraph, theme: DiagramTheme, in context: CGContext, size: CGSize) {
        let natural = CGSize(width: graph.width, height: graph.height)
        let scale = min(size.width / natural.width, size.height / natural.height)
        guard scale.isFinite, scale > 0 else { return }

        context.saveGState()
        context.scaleBy(x: scale, y: scale)
        // Labels are drawn with NSAttributedString, which targets NSGraphicsContext.current;
        // without pointing it at this context they land elsewhere or nowhere. `flipped: false`
        // because the renderer already expects the y-down space it is given.
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        DiagramRenderer(theme: theme).render(graph, in: context, bounds: CGRect(origin: .zero, size: natural))
        NSGraphicsContext.restoreGraphicsState()
        context.restoreGState()
    }
}

/// Print's page-break scan needs to know where diagrams sit, but they are drawn inside Textual's
/// attachment canvas, out of reach of preferences and geometry readers. While `isActive`, every
/// diagram draws as a solid black block of its exact frame instead, which the scan finds in its
/// raster; sizes never depend on this, so the layout is the one the pages draw.
@MainActor @Observable public final class MermaidScanMode {
    public var isActive = false
    public init() {}
}

extension EnvironmentValues {
    @Entry public var mermaidScanMode: MermaidScanMode? = nil
}

// MARK: - Theme

extension EnvironmentValues {
    /// The document theme, injected by `DocumentText` so attachments drawn inside Textual (which
    /// only hands them a `TextEnvironmentValues`) can style themselves. Read at draw time, so a
    /// live theme reload repaints diagrams; never captured at parse time.
    @Entry public var twainTheme: Theme = .default
}

extension Theme {
    /// Diagram colors from the document theme. No dedicated theme keys: diagrams follow the
    /// text, link and surface colors the rest of the document already uses.
    func diagramTheme(for colorScheme: ColorScheme) -> DiagramTheme {
        func color(_ value: ThemeColor) -> NSColor {
            NSColor(Color(hex: colorScheme == .dark ? value.dark : value.light))
        }
        return DiagramTheme(
            // Not drawn (transparent), but the renderer fills shapes that must hide what lies
            // beneath them — sequence activations, labels on edges — with it.
            background: color(colors.background),
            foreground: color(colors.primary),
            line: color(colors.secondary),
            accent: color(colors.link),
            muted: color(colors.secondary),
            surface: color(colors.secondaryBackground),
            border: color(colors.tertiary),
            transparent: true
        )
    }
}

// MARK: - Parsing

/// Wraps a Markdown parser so fenced `mermaid` blocks that lay out become diagram attachments.
public struct MermaidDiagramParser<Base: MarkupParser>: MarkupParser {
    private let base: Base
    private let maxHeight: CGFloat?

    public init(base: Base, maxHeight: CGFloat? = nil) {
        self.base = base
        self.maxHeight = maxHeight
    }

    public func attributedString(for input: String) throws -> AttributedString {
        try base.attributedString(for: input).expandingMermaidDiagrams(ifPresentIn: input, maxHeight: maxHeight)
    }
}

extension AttributedString {
    /// Replaces every fenced `mermaid` code block (case-insensitive hint) that lays out with one
    /// U+FFFC run carrying a `MermaidAttachment`. The run becomes a paragraph that keeps the code
    /// block's identity and parent chain, so a diagram inside a list item or quote stays there
    /// and adjacent diagrams stay separate blocks. Raw-source gate first: documents that never
    /// mention "mermaid" skip the run scan entirely.
    func expandingMermaidDiagrams(ifPresentIn markdown: String, maxHeight: CGFloat? = nil) -> AttributedString {
        guard markdown.range(of: "mermaid", options: .caseInsensitive) != nil else { return self }

        // Each mermaid code block as (its intent, its range); a block may span several runs.
        var blocks: [(intent: PresentationIntent, languageHint: String, range: Range<Index>)] = []
        for run in runs {
            guard let intent = run.presentationIntent,
                  let block = intent.components.first,
                  case .codeBlock(let hint?) = block.kind,
                  hint.lowercased() == "mermaid"
            else { continue }
            if let last = blocks.last,
               last.intent.components.first?.identity == block.identity,
               last.range.upperBound == run.range.lowerBound {
                blocks[blocks.count - 1].range = last.range.lowerBound..<run.range.upperBound
            } else {
                blocks.append((intent, hint, run.range))
            }
        }
        guard !blocks.isEmpty else { return self }

        var output = AttributedString()
        var cursor = startIndex
        var didReplace = false
        for block in blocks {
            let source = String(self[block.range].characters)
            guard let graph = MermaidLayout.graph(for: source) else { continue }

            output.append(self[cursor..<block.range.lowerBound])
            let attachment = MermaidAttachment(
                source: source,
                languageHint: block.languageHint,
                graph: graph,
                size: MermaidDiagramSize(natural: CGSize(width: graph.width, height: graph.height), maxHeight: maxHeight)
            )
            var attributes = AttributeContainer()
            attributes.presentationIntent = Self.paragraph(replacing: block.intent)
            attributes.textual.attachment = AnyAttachment(attachment)
            attributes.twain.mermaidDiagram = attachment.size
            output.append(AttributedString("\u{FFFC}", attributes: attributes))
            cursor = block.range.upperBound
            didReplace = true
        }
        guard didReplace else { return self }
        output.append(self[cursor..<endIndex])
        return output
    }

    /// A paragraph with the code block's identity, nested in the code block's parents.
    private static func paragraph(replacing codeBlock: PresentationIntent) -> PresentationIntent {
        let components = codeBlock.components
        let parent = components.dropFirst().reversed().reduce(nil as PresentationIntent?) { parent, component in
            PresentationIntent(component.kind, identity: component.identity, parent: parent)
        }
        return PresentationIntent(.paragraph, identity: components.first?.identity ?? 0, parent: parent)
    }
}
