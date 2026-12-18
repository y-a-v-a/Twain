import Foundation
import TwainRendering

// GFM task-list markers (`- [x]` / `- [ ]`) are not part of CommonMark, and Apple's
// AttributedString Markdown parser (which Textual builds on) leaves them as literal list-item
// text. Textual's own post-parse hook for this kind of rewrite (SyntaxExtension) is not publicly
// constructible, so Twain applies the same post-parse substitution itself.
extension AttributedString {
    /// Replaces literal GFM task-list markers (`[x]`, `[X]`, `[ ]`) at the start of list items
    /// with checkbox glyphs (☑ / ☐), preserving each run's attributes. Returns `self` unchanged
    /// when the document contains no task items.
    /// Raw-source gate for `expandingTaskListMarkers()`: a document whose Markdown contains no
    /// marker text skips the run-by-run rebuild entirely. False positives (a `[x]` in prose or
    /// code) are harmless — they just fall through to the full scan below.
    func expandingTaskListMarkers(ifPresentIn markdown: String) -> AttributedString {
        guard markdown.containsASCII(caseInsensitive: "[x]") || markdown.containsASCII(caseInsensitive: "[ ]")
        else { return self }
        return expandingTaskListMarkers()
    }

    func expandingTaskListMarkers() -> AttributedString {
        var seenListItems: Set<Int> = []
        var markers: [(offset: Int, glyph: String, attributes: AttributeContainer)] = []
        var cursor = startIndex
        var cursorOffset = 0
        for run in runs {
            guard let glyph = Self.taskMarkerGlyph(for: run, in: self, seenListItems: &seenListItems)
            else { continue }
            // Runs ascend, so each offset is counted from the previous marker.
            cursorOffset += characters.distance(from: cursor, to: run.range.lowerBound)
            cursor = run.range.lowerBound
            markers.append((cursorOffset, glyph, run.attributes))
        }
        guard !markers.isEmpty else { return self }

        // One edit per marker, so the cost follows the number of task items rather than the
        // number of runs. Last marker first: an edit shortens the text, which leaves the
        // offsets of the markers before it alone. Indices are looked up again for every edit
        // because an edit invalidates the ones taken earlier.
        var output = self
        for marker in markers.reversed() {
            let start = output.characters.index(output.startIndex, offsetBy: marker.offset)
            let end = output.characters.index(start, offsetBy: Self.taskMarkerLength)
            output.replaceSubrange(start..<end, with: AttributedString(marker.glyph, attributes: marker.attributes))
        }
        return output
    }

    /// Every marker (`[x]`, `[X]`, `[ ]`) is this many characters.
    private static let taskMarkerLength = 3

    /// The glyph that replaces the marker opening `run`, or nil when the run does not open a
    /// task item. The run's text is only read for runs that can be a marker.
    private static func taskMarkerGlyph(
        for run: Runs.Run,
        in string: AttributedString,
        seenListItems: inout Set<Int>
    ) -> String? {
        // GFM only recognizes a marker directly after the list bullet: the run must sit in a
        // paragraph that is the innermost block of a list item.
        guard let components = run.presentationIntent?.components,
              case .paragraph = components.first?.kind,
              let listItem = components.first(where: {
                  if case .listItem = $0.kind { return true }
                  return false
              })
        else { return nil }

        // Only the first run of each list item is eligible; later runs (bold spans, a loose
        // item's second paragraph) are content even if they happen to start with `[x]`.
        guard seenListItems.insert(listItem.identity).inserted else { return nil }

        // A literal `[x]` in inline code is content, not a marker.
        if run.inlinePresentationIntent?.contains(.code) == true { return nil }

        // The marker is the whole run or is followed by a space.
        let opening = String(string[run.range].characters.prefix(taskMarkerLength + 1))
        for (marker, glyph) in [("[x]", "☑"), ("[X]", "☑"), ("[ ]", "☐")]
        where opening == marker || opening == marker + " " {
            return glyph
        }

        return nil
    }
}
