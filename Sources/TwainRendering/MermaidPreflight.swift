import Foundation

// PLACEHOLDER — not the real preflight. BeautifulMermaid can trap (crash the process) on some
// malformed input, and the real `MermaidPreflight` rejects or rewrites such sources before the
// library sees them. This stub only trims whitespace and rejects empty input so the rest of the
// Mermaid support builds; it gives no crash protection and must be replaced before release.
enum MermaidPreflight {
    /// The source to hand to BeautifulMermaid, or nil when it must not be laid out (the block
    /// then stays an ordinary code block).
    static func prepare(_ source: String) -> String? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
