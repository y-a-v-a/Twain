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
/// apart: Apple's parser with `twainSyntaxExtensions`, then front matter.
public typealias TwainMarkdownParser = FrontMatterParser<AttributedStringMarkdownParser>

@MainActor
public func twainMarkdownParser(baseURL: URL?) -> TwainMarkdownParser {
    FrontMatterParser(base: AttributedStringMarkdownParser(baseURL: baseURL, syntaxExtensions: twainSyntaxExtensions))
}
