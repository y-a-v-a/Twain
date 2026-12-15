import Foundation
import Textual

/// Textual syntax extensions every Twain parse enables — document windows, print/PDF export
/// and the Quick Look preview alike, so the three renderings can't drift apart.
///
/// `.math` renders `$…$` / `$$…$$` and ```` ```math ```` blocks with SwiftUIMath, whose fonts
/// load from `swiftui-math_SwiftUIMath.bundle` — build.sh must copy that bundle into both the
/// app and the appex, or formulas draw blank.
public var twainSyntaxExtensions: [AttributedStringMarkdownParser.SyntaxExtension] { [.math] }

/// The Markdown parser every Twain render site uses — document windows (with search highlights
/// layered on top), print/PDF export and the Quick Look preview — so the three can't drift
/// apart: Apple's parser with `twainSyntaxExtensions`, then Mermaid diagrams, then front matter.
///
/// `diagramMaxHeight` caps a diagram's height (print keeps diagrams within a page); it is part
/// of each diagram attachment's identity, so it must be a constant per render site.
public typealias TwainMarkdownParser = FrontMatterParser<MermaidDiagramParser<AttributedStringMarkdownParser>>

@MainActor
public func twainMarkdownParser(baseURL: URL?, diagramMaxHeight: CGFloat? = nil) -> TwainMarkdownParser {
    FrontMatterParser(base: MermaidDiagramParser(
        base: AttributedStringMarkdownParser(baseURL: baseURL, syntaxExtensions: twainSyntaxExtensions),
        maxHeight: diagramMaxHeight
    ))
}
