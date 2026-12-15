# Twain

A minimal, read-only Markdown viewer for macOS, built with SwiftUI and the [Textual](https://github.com/gonzalezreal/textual) library.

## Code style

- Keep the codebase small and flat — no unnecessary abstractions.
- Follow the existing patterns: `@State` for view state, `FocusedValue` for menu commands, `Theme` for all visual styling.

## Docs site

- **`docs/index.html` is the GitHub Pages site (https://y-a-v-a.github.io/Twain/) and must stay on par with `README.md`.** Whenever `README.md` changes, check `docs/index.html` and update it in the same change: features, install steps, keyboard shortcuts, theme keys, URL scheme, CLI and AppleScript examples. The theme JSON block on the page must match `docs/theme.json`.

## Before writing code

When implementing a non-trivial feature, briefly describe:
1. **Data flow** — where does each piece of state live, what mutates it, what observes it?
2. **Invariants** — what properties must always hold? (e.g. "match count shown in UI equals highlights rendered")
3. **Failure modes** — what inputs or interactions would break the naive approach?

Do this before producing implementation code. A few sentences is fine — the goal is to catch design issues early, not to write a document.

## Print/PDF gotchas

- **`ImageRenderer` needs a warm-up pass, and each pass's draw closure is single-shot.** The first render pass reports a pre-settlement layout (text measured unwrapped — a fraction of the real height), so `DocumentPrinter.makePDFData` discards it and measures on the second pass. Calling a pass's `draw(context)` more than once drops text runs and drifts positions; every drawing operation (break scan, each page) gets its own render pass. Symptoms of regressing this: exported pages start mid-document, or only monospaced text survives.
- **Waiting for Textual's async syntax highlighting must suspend, not spin.** The highlight `.task` does run under `ImageRenderer` and later passes do reflect it — but only across a real suspension (`await Task.sleep`). A nested `RunLoop.main.run` starves the chain and code prints uncolored. Regression check: `printedCodeKeepsHighlightColorsWhenPrismIsAvailable` in PrintTests.swift (needs `PACKAGE_RESOURCE_BUNDLE_PATH` — see the comment there).
- **Don't route print output through an intermediate PDF or `NSView` machinery.** Drawing a rendered PDF into a print context (PDF-in-PDF) loses text extractability, `NSHostingView.dataWithPDF` produces an empty shell, and `NSPrintOperation`'s view pagination (`knowsPageRange`/`rectForPage`) mis-places slices of ImageRenderer-backed content. Compose pages directly into a `CGContext` and hand the finished PDF to PDFKit's print operation.

## Quick Look gotchas

- **The appex is hand-assembled — SPM cannot build `.appex` targets.** `TwainQuickLook` is a plain SPM executable whose entry point is swapped to Foundation's `_NSExtensionMain` at link time (`Package.swift` linker flags); `build.sh` bundles it into `Contents/PlugIns` with `packaging/quicklook/Info.plist` and signs it with `packaging/quicklook/TwainQuickLook.entitlements` *before* re-signing the outer app. The appex must stay sandboxed and must carry its own copies of the Textual and SwiftUIMath resource bundles (it is its own main bundle — without Textual's, code blocks print uncolored; without SwiftUIMath's, formulas draw blank). Math and Mermaid are enabled everywhere through `twainMarkdownParser` (Sources/TwainRendering/MarkdownSyntax.swift), which every render site must use. `Tests/quicklook/verify-bundle.sh` (run in CI) checks all of this. `Tests/quicklook/verify-math-launch.sh` (also in CI, needs a GUI session) opens a formula document with the build directory's bundle hidden, because SwiftPM's `Bundle.module` falls back to that absolute path and hides lookups that only work on the build machine.
- **Never assign the preview controller's `view` in `preparePreviewOfFile`.** Quick Look attaches the controller's original view to its remote bridge before that method runs; a replaced view silently never renders and Finder shows "Extension … failed during preview". Install the hosting view as a subview (clearing previous subviews for controller reuse) — see PreviewViewController.swift.
- **The extension renders with `Theme.default`, never the user theme.** The sandbox blocks `~/.config/twain/theme.json`; don't "fix" the preview by loading it.
- **Theme/style types live in `Sources/TwainRendering`** (shared by app and appex). New members used from the app or appex need `public`; tests reach internals via `@testable import TwainRendering`.

## Front matter gotchas

- **The front-matter table is part of the parsed `AttributedString`, not a separate view.** `FrontMatterParser` (TwainRendering) splits the leading `---` block off, parses the body, and prepends a hand-built table carrying Foundation table presentation intents (negative identities, so they never collide with the body's) plus the `twain.frontMatter` marker attribute. Search offsets, highlight painting, the scroll estimator, print and Quick Look all work on that one string. Don't render front matter with its own SwiftUI view — it would drop out of search and skew the scroll estimate.
- **The table still needs its own `StructuredText` instance.** Textual bolds row 0 of every table and passes cell styles only `row`/`column`, so a header-less key/value table can't be told apart inside the document. `DocumentText` renders the marked slice in a second instance with `ThemedTableCellStyle(emphasis: .keyColumn)`; use `DocumentText` (not `StructuredText`) at every render site — app, print, appex.
- **Nested YAML renders as indented text inside the value cell.** GitHub nests tables; Textual cells are inline-only. Values are literal (no Markdown parsing) like GitHub; only a bare URL scalar becomes a link.

## Mermaid gotchas

- **Diagrams are decided at parse time, and a failure must stay a code block.** `MermaidDiagramParser` (inside `twainMarkdownParser`) turns each ```` ```mermaid ```` block that lays out into one U+FFFC paragraph run carrying a `MermaidAttachment` (keeping the code block's identity and parent chain); anything else is left untouched, so unsupported types (pie, gantt, mindmap…) and broken sources stay visible, searchable and copyable. Search, the scroll estimator, print and Quick Look all see that one string, so the drawn diagram's source is never in the searchable text.
- **BeautifulMermaid can crash the process on malformed input; `MermaidPreflight.prepare` is the only guard.** Call the library (`MermaidParser`, `GraphLayout`, `DiagramRenderer`) only through `MermaidLayout.graph(for:)`, which runs the preflight first and caches every outcome by source. The preflight is an allow-list written against exactly 1.0.4: never crash or hang, then never show a wrong diagram, then draw as much as possible. Anything it doesn't recognise returns nil (source shown). Don't loosen a rule or bump the library without fuzzing parse + layout + draw in separate processes — traps and endless loops can't be caught.
- **Size depends on the source, the width and the height cap only — never the theme.** `MermaidDiagramSize` is the one rule, used by the attachment and (through the `twain.mermaidDiagram` attribute, because Textual's `AnyAttachment` hides the concrete type) by the scroll estimator. The theme reaches the drawing through `\.twainTheme`, injected by `DocumentText` and read at draw time, so live reload repaints diagrams; don't capture it at parse time or put it in the attachment (it is the attachment's identity).
- **Labels need `NSGraphicsContext.current` pointed at the drawing context** (`flipped: false`; SwiftUI's context is already y-down as the library expects). Otherwise the library draws text into whatever context is current, or none. Regression check: `printedDiagramKeepsTextLabelsAndInk` in MermaidTests.swift.
- **Print keeps diagrams on one page without knowing where they are.** Diagrams are capped at 90% of the page body height (`DocumentPrinter.diagramMaxHeight`). Textual draws attachments as `Canvas` symbols whose drawing is recorded once with a local transform, so neither preferences, geometry readers nor the CG context can report a diagram's position; instead the row-scan pass flips `MermaidScanMode` so every diagram draws as a solid black block, and pagination moves a break that would land inside one up to its top. The toggle is an `@Observable` read in the diagram's body; suspend after flipping it.

## Theme gotchas

- **Every new key added to an existing `Theme` section must be an optional Codable field** with a fallback accessor (`resolvedX` / `?? default`), even when it lands in the same commit as its section. Dev builds are installed via `install.sh` against the live `~/.config/twain/theme.json`, so that file can be written by intermediate build states. A required field makes older files fail to decode, which silently reverts the app to the default theme *and* blocks `syncUserThemeFile`'s decode gate from topping the file up. Entirely new sections may use required fields internally, but the section itself must be optional on `Theme`. Add a decode-fallback test (see `listSectionWithoutItemSpacingStillDecodes` in ThemeTests.swift).
- **Theme values wired through Textual *environment modifiers* (e.g. `.textual.listItemSpacing`) don't update on live theme reload** — Textual caches the resolved value in view `@State` and only re-resolves on a block-spacing preference change. Values wired through Textual *styles* update for free. When adding such a key, also key the `StructuredText` subtree's identity on the value (`.id(<value>)` inside the `.id("content")` used by search scrolling in ContentView.swift), and verify with a live-edit screenshot diff (launch with `TWAIN_CONFIG_DIR` pointing at a scratch config, edit the value while running, capture before/after — see Tests/screenshots/run-tests.sh for the capture pattern).

## App icon

- **`packaging/Twain.icon` (Icon Composer) is the source; `packaging/Twain.icns` and `docs/twain-icon.png` are generated** by `packaging/make-icon.swift` (needs Xcode 26's `ictool`). Don't edit the outputs by hand. The `.icns` stays committed because CI builds with Xcode 16, which can't compile `.icon` documents.
