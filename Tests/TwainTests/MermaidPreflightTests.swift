import Testing
@testable import TwainRendering

/// `MermaidPreflight.prepare` stands between a ```mermaid block and BeautifulMermaid 1.0.4.
/// Policy, in order: never crash > never show a wrong diagram silently > render as much as possible.
///
/// Every input here was checked against the library (parse + layout + draw) while writing the
/// preflight. Inputs marked "crash" trap the process inside the library if they reach it.
@Suite struct MermaidPreflightTests {
    private func prepared(_ source: String) -> String? { MermaidPreflight.prepare(source) }

    // MARK: - Crash repros: these must never reach the library unchanged.

    @Test(arguments: [
        // xychart: range trap in _matchXAxisCategories when "]" precedes "[".
        "xychart-beta\nx-axis] [a, b]",
        "xychart-beta\nx-axis \"]\" [a, b]",
        // elk-swift index out of range: unclosed subgraph at EOF.
        "flowchart BT\nsubgraph S5\ndirection BT\nS1 --> N4\nend\nsubgraph S1",
        // elk-swift: direction inside subgraphs plus edges across levels.
        "flowchart LR\nsubgraph S5\nS18 --> N10\ndirection TD\nend\nsubgraph S18",
        "flowchart RL\nsubgraph S9\ndirection BT\nend\nsubgraph S0\nS0 --> N3",
        "flowchart LR\nN2 ==> N0\nsubgraph S7\nS9 --> N11\nsubgraph S0\nN11 -.-> N19\nN12 --> N2\ndirection RL\nsubgraph S4\nS7 --> N20\nend\nend\nend",
        "flowchart LR\nsubgraph S15\nsubgraph S1\ndirection RL\nS12 --> N9\nN14 --- N8\nN7 -- txt --> N2\nsubgraph S13\nN5 -- txt --> N14\nsubgraph S12\nN7 -->|lbl| N5\nend\nend\nend\nend",
        "flowchart BT\nN6 -->|lbl| N8\nsubgraph S13\nsubgraph S14\nsubgraph S10\nN6 <--> N10\nend\nN10 -.-> N13\nsubgraph S11\nN10 -->|lbl| N4\nend\ndirection TD\nend\nend",
        // elk-swift: a subgraph linked to itself and onward, nested (found by the fuzzer).
        "flowchart TB\nsubgraph S0\nsubgraph S1\nS1 -.- S1 --> B\nend\nend",
        // elk-swift: direction on a nested subgraph that has a subgraph inside (found by the fuzzer).
        "flowchart TD\nsubgraph S0\nsubgraph S1\ndirection BT\nsubgraph S2\nN1 --> N5 --> n4 --> Ab0\nend\nnode-5 & node-3 --- Ab0 --> Ab4 --> Ab0\nend\nend",
        // elk-swift: a state shared between composites.
        "stateDiagram-v2\nstate A {\nX --> Y\n}\nstate B {\nY --> Y\n}",
        "stateDiagram-v2\nstate S6 {\nN9 --> N9 : t\n}\nstate S4 {\nstate S6 {\n}\nN9 --> N8 : t\n}",
        // elk-swift: a nested composite linked to itself (found by the fuzzer).
        "stateDiagram-v2\nstate C0 {\nstate C1 {\n}\nC1 --> C1\nS1 --> S8\n}",
    ])
    func crashReprosAreRejected(source: String) {
        #expect(prepared(source) == nil)
    }

    // MARK: - Flowchart normalisation

    @Test func arrowsWithoutSpacesAreSplit() {
        // The library reads `A-->B` as one node called "A--".
        #expect(prepared("graph TD\nA-->B") == "flowchart TD\nA --> B")
        #expect(prepared("graph TD\nA-->B-->C") == "flowchart TD\nA --> B --> C")
        #expect(prepared("graph TD\nA-->|yes|B") == "flowchart TD\nA -->|yes| B")
        #expect(prepared("graph TD\nA --> |yes| B") == "flowchart TD\nA -->|yes| B")
        #expect(prepared("graph TD\nA & B-->C") == "flowchart TD\nA & B --> C")
        #expect(prepared("graph TD\nnode-1-->node-2") == "flowchart TD\nnode-1 --> node-2")
    }

    @Test func textLinksBecomePipeLabels() {
        #expect(prepared("graph TD\nA-- text -->B") == "flowchart TD\nA -->|text| B")
        #expect(prepared("graph TD\nA -. maybe .-> B") == "flowchart TD\nA -.->|maybe| B")
        #expect(prepared("graph TD\nA == strong ==> B") == "flowchart TD\nA ==>|strong| B")
        #expect(prepared("graph TD\nA -- two words --- B") == "flowchart TD\nA ---|two words| B")
        #expect(prepared("graph TD\nA--text-->B") == "flowchart TD\nA -->|text| B")
        #expect(prepared("graph TD\nA-.maybe.->B") == "flowchart TD\nA -.->|maybe| B")
        #expect(prepared("graph TD\nA--xB") == nil) // a cross link in Mermaid, dropped by the library
    }

    @Test func longArrowsAreCanonical() {
        // The library's `-.->` pattern has an unescaped dot, so `--->` would become dotted.
        #expect(prepared("graph TD\nA ---> B") == "flowchart TD\nA --> B")
        #expect(prepared("graph TD\nA ---- B") == "flowchart TD\nA --- B")
        #expect(prepared("graph TD\nA -..-> B") == "flowchart TD\nA -.-> B")
        #expect(prepared("graph TD\nA ====> B") == "flowchart TD\nA ==> B")
        #expect(prepared("graph TD\nA <--> B") == "flowchart TD\nA <--> B")
    }

    @Test func arrowsInsideLabelsStayInLabels() {
        #expect(prepared("graph TD\nA[\"a --> b\"]-->B") == "flowchart TD\nA[\"a --> b\"] --> B")
        #expect(prepared("graph TD\nA(x)-->B{y?}") == "flowchart TD\nA(x) --> B{y?}")
        #expect(prepared("graph TD\nA([go])-->B[(db)]") == "flowchart TD\nA([go]) --> B[(db)]")
        // Unquoted arrows in a label are ambiguous to the library's lazy label match.
        #expect(prepared("graph TD\nA[a --> b] --> B") == nil)
    }

    @Test func headerDirectionDefaultsToTopDown() {
        #expect(prepared("graph\nA --> B") == "flowchart TD\nA --> B")
        #expect(prepared("flowchart\nA --> B") == "flowchart TD\nA --> B")
        #expect(prepared("graph lr\nA --> B") == "flowchart LR\nA --> B")
        #expect(prepared("graph TD;A-->B;B-->C;") == "flowchart TD\nA --> B\nB --> C")
    }

    @Test func frontMatterDirectivesCommentsAndLineEndingsAreDropped() {
        let source = "---\r\nconfig:\r\n  look: classic\r\n---\r\n%%{init: {'theme':'dark'}}%%\r\ngraph LR\r\n%% note\r\n\tA-->B;\r\n"
        #expect(prepared(source) == "flowchart LR\nA --> B")
        #expect(prepared("---\ntitle: never closed\ngraph LR\nA --> B") == nil)
        #expect(prepared("graph LR\naccTitle: T\naccDescr {\nlong\n}\nA --> B") == "flowchart LR\nA --> B")
    }

    @Test func subgraphsGetExplicitIDs() {
        #expect(prepared("graph TD\nsubgraph one\nA --> B\nend") == "flowchart TD\nsubgraph one[one]\nA --> B\nend")
        #expect(prepared("graph TD\nsubgraph s1 [Title]\nA\nend") == "flowchart TD\nsubgraph s1[Title]\nA\nend")
        #expect(prepared("graph TD\nsubgraph s1\nA\nend\nB --> s1") == "flowchart TD\nsubgraph s1[s1]\nA\nend\nB --> s1")
    }

    @Test func subgraphDirectionIsKeptOnlyWhenMermaidHonoursIt() {
        // No edge crosses the boundary: Mermaid uses the direction, and so does the library.
        #expect(prepared("flowchart LR\nsubgraph S\ndirection TB\nA --> B\nend")
                == "flowchart LR\nsubgraph S[S]\ndirection TB\nA --> B\nend")
        // An edge crosses it: Mermaid ignores the direction, so it is dropped.
        #expect(prepared("flowchart LR\nsubgraph S\ndirection TB\nA --> B\nend\nC --> A")
                == "flowchart LR\nsubgraph S[S]\ndirection TB\nA --> B\nend\nC --> A".replacingOccurrences(of: "direction TB\n", with: ""))
        // Kept on a top-level subgraph with nested ones (the Mermaid docs example)...
        #expect(prepared("flowchart LR\nsubgraph S\ndirection TB\nsubgraph T\ndirection RL\nA --> B\nend\nend\nC --> S")
                == "flowchart LR\nsubgraph S[S]\ndirection TB\nsubgraph T[T]\ndirection RL\nA --> B\nend\nend\nC --> S")
        // ...but elk-swift crashes on some nested subgraphs that set a direction and contain subgraphs.
        #expect(prepared("flowchart LR\nsubgraph R\nsubgraph S\ndirection TB\nsubgraph T\nA --> B\nend\nend\nend") == nil)
        // At top level the library makes it a node.
        #expect(prepared("flowchart LR\ndirection TB\nA --> B") == nil)
    }

    @Test func clickIsDroppedAndStylesAreKept() {
        #expect(prepared("graph TD\nA --> B\nclick A callback") == "flowchart TD\nA --> B")
        #expect(prepared("graph TD\nA:::hot --> B\nclassDef hot stroke-width:2px")
                == "flowchart TD\nA:::hot --> B\nclassDef hot stroke-width:2px")
        #expect(prepared("graph TD\nA --> B\nclass A,B hot\nlinkStyle 0 stroke:#f00")
                == "flowchart TD\nA --> B\nclass A,B hot\nlinkStyle 0 stroke:#ff0000")
    }

    @Test func labelsAreUnwrappedOrRejected() {
        // Mermaid markdown strings: the library would draw <b> literally.
        #expect(prepared("graph TD\nA[\"`**bold** text`\"]") == "flowchart TD\nA[\"bold text\"]")
        #expect(prepared("graph TD\nA[<b>bold</b>]") == "flowchart TD\nA[bold]")
        #expect(prepared("graph TD\nA[a<br/>b]") == "flowchart TD\nA[a<br/>b]")
        #expect(prepared("graph TD\nA[**bold**]") == nil)
        #expect(prepared("graph TD\nA[fa:fa-car Car]") == nil)
        #expect(prepared("graph TD\nA[<span>x</span>]") == nil)
        #expect(prepared("graph TD\nA[\"x]y\"]") == nil) // the library's label match stops at the first "]"
        #expect(prepared("graph TD\nA[x;y]") == nil)    // the library splits statements on every ";"
        #expect(prepared("graph TD\nA[#quot;]") == nil)
    }

    // MARK: - Flowchart rejections

    @Test(arguments: [
        "graph TD\nA ~~~ B",        // invisible link: dropped by the library
        "graph TD\nA --o B",        // circle end: dropped
        "graph TD\nA --x B",        // cross end: dropped
        "graph TD\nA o--o B",
        "graph TD\nA[/lean/] --> B", // lean shapes keep their slashes as a rectangle label
        "graph TD\nA[\\lean\\] --> B",
        "graph TD\nA@{ shape: rect }",
        "graph TD\nA --> B\nend",   // unbalanced
        "graph TD\nsubgraph S\nA",  // unclosed
        "graph TD\nsubgraph S\nA\nend\nsubgraph S\nB\nend", // duplicate subgraph id
        "graph TD\nA --> B\nsubgraph S\nA --> C\nend",      // Mermaid moves A into S; the library does not
        "graph XY\nA --> B",
        "flowchart-elk TD\nA --> B",
        "graph TD\nA -> B",
        "graph TD\nend --> B",
        "",
        "   \n\n",
        "pie\n\"a\" : 1",
        "gantt\ntitle x",
    ])
    func unsupportedFlowchartsAreRejected(source: String) {
        #expect(prepared(source) == nil)
    }

    // MARK: - Colours

    @Test func fillsGetReadableTextColours() {
        #expect(prepared("graph TD\nA\nstyle A fill:#f9f") == "flowchart TD\nA\nstyle A fill:#ff99ff,color:#000000")
        #expect(prepared("graph TD\nA\nstyle A fill:#123") == "flowchart TD\nA\nstyle A fill:#112233,color:#ffffff")
        #expect(prepared("graph TD\nA\nclassDef dark fill:rgb(0,0,40)")
                == "flowchart TD\nA\nclassDef dark fill:#000028,color:#ffffff")
        // An explicit text colour wins.
        #expect(prepared("graph TD\nA\nstyle A fill:#000,color:#ccc") == "flowchart TD\nA\nstyle A fill:#000000,color:#cccccc")
    }

    @Test func coloursTheLibraryCannotReadAreDropped() {
        // BMColor(hex:) reads only 6/8-digit hex and draws anything else black.
        #expect(prepared("graph TD\nA\nstyle A fill:red,stroke:#333") == "flowchart TD\nA\nstyle A stroke:#333333")
        #expect(prepared("graph TD\nA\nstyle A stroke:hsl(1,2%,3%),stroke-width:2px") == "flowchart TD\nA\nstyle A stroke-width:2px")
        #expect(prepared("graph TD\nA\nstyle A fill:red") == "flowchart TD\nA")
        #expect(prepared("graph TD\nA\nstyle A fill:rgba(255,0,0,1.5)") == "flowchart TD\nA")
        #expect(prepared("graph TD\nA\nstyle A fill:rgb(256,0,0)") == "flowchart TD\nA")
    }

    @Test func translucentColoursKeepTheirAlpha() {
        #expect(prepared("graph TD\nA\nstyle A fill:rgba(255,255,255,0.5)")
                == "flowchart TD\nA\nstyle A fill:#ffffff80,color:#000000")
        #expect(prepared("graph TD\nA\nstyle A fill:#fff8") == "flowchart TD\nA\nstyle A fill:#ffffff88,color:#000000")
    }

    // MARK: - State diagrams

    @Test func stateDiagramsAreNormalised() {
        #expect(prepared("stateDiagram\n[*]-->Idle\nIdle-->Busy : go") == "stateDiagram-v2\n[*] --> Idle\nIdle --> Busy : go")
        // The library keeps the first label a state gets, so labels move before first use.
        #expect(prepared("stateDiagram-v2\nA --> B\nB : Second\nstate \"First\" as A")
                == "stateDiagram-v2\nA : First\nB : Second\nA --> B")
        #expect(prepared("stateDiagram-v2\nstate C {\n[*] --> X\n}\nC --> D")
                == "stateDiagram-v2\nstate C {\n[*] --> X\n}\nC --> D")
        #expect(prepared("stateDiagram-v2\nA:::hot --> B\nclassDef hot fill:#f00") == "stateDiagram-v2\nA --> B")
    }

    @Test(arguments: [
        "stateDiagram-v2\nstate F <<fork>>\nA --> F",
        "stateDiagram-v2\nstate C <<choice>>",
        "stateDiagram-v2\nnote right of A : n",
        "stateDiagram-v2\nstate C {\nA --> B\n--\nD --> E\n}",
        "stateDiagram-v2\nstate C {\nA --> B\n}\nA --> D",        // A belongs to C; Mermaid draws it there, the library splits it
        "stateDiagram-v2\nstate C {\nC --> A\n}",                // composite linked from inside itself
        "stateDiagram-v2\nstate C {\nA --> B",                   // unclosed
        "stateDiagram-v2\nA --> B\n}",
    ])
    func unsupportedStateDiagramsAreRejected(source: String) {
        #expect(prepared(source) == nil)
    }

    // MARK: - Sequence diagrams

    @Test func sequenceDiagramsAreNormalised() {
        let source = "sequenceDiagram\nparticipant A as <b>Alice</b>\nA->>+B: hi\nloop every minute\nB-->>A: ok\nend\nalt yes\nA-)B: async\nelse no\nnote over A,B: done\nend"
        #expect(prepared(source) == "sequenceDiagram\nparticipant A as Alice\nA->>+B: hi\nloop every minute\nB-->>A: ok\nend\nalt yes\nA-)B: async\nelse no\nNote over A,B: done\nend")
    }

    @Test(arguments: [
        "sequenceDiagram\nA->B: open arrow",      // drawn with an arrowhead
        "sequenceDiagram\nA-->B: open arrow",
        "sequenceDiagram\nA-xB: cross",           // drawn as a filled arrow
        "sequenceDiagram\nA->>B",                 // no label: dropped
        "sequenceDiagram\noptimizer->>B: x",      // starts an `opt` block in the library
        "sequenceDiagram\nrect rgb(0,0,0)\nA->>B: x\nend",
        "sequenceDiagram\nactivate A",
        "sequenceDiagram\nautonumber",
        "sequenceDiagram\nloop x\nA->>B: y",      // unclosed
        "sequenceDiagram\nopt x\nelse y\nend",    // else outside alt
    ])
    func unsupportedSequenceDiagramsAreRejected(source: String) {
        #expect(prepared(source) == nil)
    }

    // MARK: - Class diagrams

    @Test func classDiagramsAreNormalised() {
        #expect(prepared("classDiagram\nAnimal<|--Duck\nDuck : +swim()\n<<interface>> Animal")
                == "classDiagram\nAnimal <|-- Duck\nDuck : +swim()\nclass Animal { <<interface>> }")
        #expect(prepared("classDiagram\nclass A {\n+int x\n}\nA \"1\" --> \"*\" B : has")
                == "classDiagram\nclass A {\n+int x\n}\nA \"1\" --> \"*\" B : has")
        #expect(prepared("classDiagram-v2\ndirection LR\nA ..> B") == "classDiagram\nA ..> B")
        #expect(prepared("classDiagram\nclass Lone\nclass Box~T~") == "classDiagram\nclass Lone\nclass Box~T~")
    }

    @Test(arguments: [
        "classDiagram\nA -- B",          // drawn with an arrowhead
        "classDiagram\nA .. B",          // dropped
        "classDiagram\nFoo--Bar",
        "classDiagram\nnamespace N {\nclass A\n}",  // parsed but not drawn
        "classDiagram\nclass A {\n+x",   // unclosed body swallows the rest
        "classDiagram\nclass A {\nclass B {\n}\n}",
        "classDiagram\nnote for A \"n\"",
        "classDiagram\nA <|--|> B",
        "classDiagram\nA:::hot",
    ])
    func unsupportedClassDiagramsAreRejected(source: String) {
        #expect(prepared(source) == nil)
    }

    // MARK: - ER diagrams

    @Test func erDiagramsAreNormalised() {
        #expect(prepared("erDiagram\nCUSTOMER||--o{ORDER : places\nORDER {\nint id PK, FK\nstring note \"free text\"\n}\nITEM")
                == "erDiagram\nCUSTOMER ||--o{ ORDER : \"places\"\nORDER {\nint id PK FK\nstring note \"free text\"\n}\nITEM {\n}")
        #expect(prepared("erDiagram\ndirection LR\nA ||--|| B : x") == "erDiagram\nA ||--|| B : \"x\"")
    }

    @Test(arguments: [
        "erDiagram\nA one or more -- many B : x",  // word cardinalities
        "erDiagram\nA ||--o{ B",                   // no label: dropped
        "erDiagram\nA }o--o{ B : x",               // left side is read reversed
        "erDiagram\nA {\nint id NOT_NULL\n}",
        "erDiagram\nA {\nint id",
        "erDiagram\nA[\"Alias\"] {\n}",
    ])
    func unsupportedERDiagramsAreRejected(source: String) {
        #expect(prepared(source) == nil)
    }

    // MARK: - XY charts

    @Test func xyChartsAreNormalised() {
        #expect(prepared("xychart\ntitle Sales\nx-axis [\"jan\", feb]\ny-axis \"EUR\" 0 --> 100\nbar [1, 2]\nline [3,4]")
                == "xychart-beta\ntitle \"Sales\"\nx-axis [jan, feb]\ny-axis \"EUR\" 0 --> 100\nbar [1, 2]\nline [3, 4]")
    }

    @Test(arguments: [
        "xychart-beta\nx-axis [a, b]\nbar [1, 2, 3]",      // the third value is silently dropped
        "xychart-beta\nbar [1, x]",                         // non-numbers are silently dropped
        "xychart-beta\nbar [1, nan]",
        "xychart-beta\ny-axis 10 --> 0\nbar [1]",
        "xychart-beta\nx-axis [a, b]",                      // no series
        "xychartfoo\nbar [1]",
        "xychart-beta\ntitle \"a\" \"b\"\nbar [1]",
    ])
    func unsupportedXYChartsAreRejected(source: String) {
        #expect(prepared(source) == nil)
    }

    // MARK: - Limits and invariants

    @Test func largeGraphsAreRejected() {
        let small = "graph TD\n" + (0..<100).map { "N\($0) --> N\($0 + 1)" }.joined(separator: "\n")
        let large = "graph TD\n" + (0..<MermaidPreflight.maxGraphElements).map { "N\($0) --> N\($0 + 1)" }.joined(separator: "\n")
        #expect(prepared(small) != nil)
        #expect(prepared(large) == nil)
        #expect(prepared("graph TD\nA[" + String(repeating: "x", count: MermaidPreflight.maxCharacters) + "]") == nil)
        // Dense graphs cost ELK most: edges are capped on their own.
        let dense = "graph TD\n" + (0..<(MermaidPreflight.maxEdges + 1)).map { "N\($0 % 20) --> N\($0 % 7)" }.joined(separator: "\n")
        #expect(prepared(dense) == nil)
        let er = "erDiagram\n" + (0...MermaidPreflight.maxERRelationships).map { "E\($0 % 30) ||--o{ E\($0 % 11) : has" }.joined(separator: "\n")
        #expect(prepared(er) == nil)
        let classes = "classDiagram\n" + (0..<MermaidPreflight.maxEdges).map { "C\($0 % 30) --> C\($0 % 11)" }.joined(separator: "\n")
        #expect(prepared(classes) != nil)
        #expect(prepared(classes + "\nC0 --> C1") == nil)
        let states = "stateDiagram-v2\n" + (0..<MermaidPreflight.maxEdges).map { "S\($0 % 30) --> S\($0 % 11)" }.joined(separator: "\n")
        #expect(prepared(states) != nil)
        #expect(prepared(states + "\nS0 --> S1") == nil)
        let messages = "sequenceDiagram\n" + (0..<MermaidPreflight.maxRows).map { _ in "A->>B: x" }.joined(separator: "\n")
        #expect(prepared(messages) != nil)
        #expect(prepared(messages + "\nA->>B: x") == nil)
        let points = (0..<MermaidPreflight.maxRows).map(String.init).joined(separator: ", ")
        #expect(prepared("xychart-beta\nline [\(points)]") != nil)
        #expect(prepared("xychart-beta\nline [\(points), 1000]") == nil)
    }

    @Test(arguments: [
        "graph\nA-->B & C--text-->D\nsubgraph s\nE\nend\nstyle E fill:#abc",
        "stateDiagram\nA --> B : go\nB : label\nstate C {\n[*] --> D\n}",
        "sequenceDiagram\nA->>B: hi\nalt x\nB-->>A: yo\nend",
        "classDiagram\nA<|--B : x\n<<enum>> B",
        "erDiagram\nA||--|{B : has\nA {\nint id PK, FK\n}",
        "xychart\ntitle T\nx-axis [a,b]\nbar [1,2]",
    ])
    func outputIsStable(source: String) throws {
        let once = try #require(prepared(source))
        #expect(prepared(once) == once)
    }

    @Test(arguments: ["graph TD\nA\u{0}B --> C", "graph TD\nA\u{2028} --> B", "graph TD\nA[&amp;lt;] --> B"])
    func controlCharactersAndDoubleEscapesAreRejected(source: String) {
        #expect(prepared(source) == nil)
    }

    // MARK: - Found in review

    /// The library's tick loop never ends when the interval is below the values' precision.
    @Test(arguments: [
        "xychart-beta\ny-axis 1 --> 1.0000000000000002\nbar [1]",
        "xychart-beta\nbar [1, 1.0000000000000002]",
        "xychart-beta\nbar [100000000000000, 100000000000000.02]",
    ])
    func axisRangesThatHangAreRejected(_ source: String) {
        #expect(prepared(source) == nil)
    }

    /// Ticks at 10, 10.5, 11 would all be labelled without their decimals.
    @Test func axisRangesWithRepeatedLabelsAreRejected() {
        #expect(prepared("xychart-beta\nbar [10, 11, 12]") == nil)
        #expect(prepared("xychart-beta\ny-axis 0 --> 0.1\nbar [0.05]") == nil)
        #expect(prepared("xychart-beta\nbar [1, 2, 3]") != nil)
        #expect(prepared("xychart-beta\ny-axis 4000 --> 11000\nbar [5000, 6000]") != nil)
    }

    @Test func statesWithoutTransitionsAreKept() throws {
        let source = try #require(prepared("stateDiagram-v2\nstate Isolated\nA --> B"))
        #expect(source.contains("Isolated : Isolated"))
        let graph = try #require(MermaidLayout.graph(for: "stateDiagram-v2\nstate Isolated\nA --> B"))
        guard case .stateDiagram(let nodes, _, _) = graph.content else {
            Issue.record("not a state diagram")
            return
        }
        #expect(nodes.count == 3)
    }

    // MARK: - Regressions from the Codex review and the ground-truth fuzzing

    @Test(arguments: [
        // `_niceTickValues` loops forever when the tick interval is below the values' precision.
        "xychart-beta\ny-axis 1 --> 1.0000000000000002\nbar [1]",
        "xychart-beta\nbar [1e14, 1.00000000000001e14]",
        // Repeated tick labels: a 0.2 span above 10 shows "100" twice; equal values span 0.2.
        "xychart-beta\nbar [100, 101]",
        "xychart-beta\nbar [5]",
        // Values outside an explicit y range are drawn over the title, legend and labels.
        "xychart-beta\nx-axis [a, b]\ny-axis 0 --> 10\nbar [20, 5]",
        "xychart-beta\ny-axis 0 --> 10\nline [5, -1]",
        // Without categories the first series sets the count; the rest of a longer one is dropped.
        "xychart-beta\nbar [1, 2]\nline [1, 2, 3]",
        // Category labels derived from a numeric x range would repeat ("1.0" three times).
        "xychart-beta\nx-axis 1 --> 1.0001\nbar [1, 2, 3]",
        // Which of two x-axis lines wins is not relied on.
        "xychart-beta\nx-axis [a, b]\nx-axis 0 --> 5\nbar [1, 2]",
    ])
    func xyChartsTheLibraryWouldHangOnOrMisdrawAreRejected(source: String) {
        #expect(prepared(source) == nil)
    }

    @Test func xyChartsWithinTheirRangesStillRender() {
        #expect(prepared("xychart-beta\nbar [1, 2, 3]") == "xychart-beta\nbar [1, 2, 3]")
        #expect(prepared("xychart-beta\ny-axis 0 --> 10\nbar [0, 10]\nline [2, 3]") != nil)
        #expect(prepared("xychart-beta\nx-axis 0 --> 100\nbar [1, 2, 3]") != nil)
        #expect(prepared("xychart-beta\nbar [-5000, 2.5e3, 1e4]") != nil)
        // An empty axis title is dropped rather than left as a bare `y-axis` the next pass rejects.
        #expect(prepared("xychart-beta\nline [1, 2]\ny-axis \"\"") == "xychart-beta\nline [1, 2]")
    }

    @Test func loneStatesAreKept() {
        // The library ignores a bare `state X`; Mermaid draws it.
        #expect(prepared("stateDiagram-v2\nstate X\nA --> B") == "stateDiagram-v2\nX : X\nA --> B")
        #expect(prepared("stateDiagram-v2\nstate C {\nstate X\n}") == "stateDiagram-v2\nstate C {\nX : X\n}")
        // Mentioned before, or twice: nothing extra, and the output is stable.
        let used = "stateDiagram-v2\nA --> B\nstate A\nstate A"
        #expect(prepared(used) == "stateDiagram-v2\nA --> B")
        let twice = prepared("stateDiagram-v2\nstate X\nstate X")
        #expect(twice == "stateDiagram-v2\nX : X")
        #expect(twice.flatMap { prepared($0) } == twice)
    }

    @Test func flowchartNodesGetTheirLastShapeAndLabel() {
        // Mermaid draws the last shape and label a node is given; the library keeps the first.
        #expect(prepared("graph TD\nA --> B\nA[Start]") == "flowchart TD\nA[Start]\nA --> B\nA[Start]")
        #expect(prepared("graph TD\nA[x] --> B\nA(y)") == "flowchart TD\nA(y)\nA[x] --> B\nA(y)")
        #expect(prepared("graph TD\nA[x] --> A[x]") == "flowchart TD\nA[x] --> A[x]")
    }

    @Test func styleCreatesTheNodeItNames() {
        // Mermaid's `style` adds the vertex; the library would draw nothing for it.
        #expect(prepared("graph TD\nA --> B\nstyle Q fill:#ffffff")
                == "flowchart TD\nA --> B\nstyle Q fill:#ffffff,color:#000000\nQ")
        // `class` does not create one, in either.
        #expect(prepared("graph TD\nA --> B\nclass Q hot") == "flowchart TD\nA --> B\nclass Q hot")
    }

    @Test(arguments: [
        // The library draws empty subgraphs and composites at zero size, losing the title.
        "graph TD\nA --> B\nsubgraph S[Title]\nend",
        "graph TD\nsubgraph S\nsubgraph T\nend\nend\nA",
        "stateDiagram-v2\nA --> B\nstate C {\n}",
        // With an edge label anywhere, nested subgraph and composite boxes come loose from their nodes.
        "flowchart TD\nA -->|x| B\nsubgraph C0\nsubgraph C1\nS3 --> S6\nend\nend",
        "stateDiagram-v2\nA --> B : x\nstate C0 {\nstate C1 {\nS3 --> S6\n}\n}",
        // Once one subgraph or composite sets a direction, the library lays out the others left to right.
        "flowchart TD\nsubgraph S0\nC --> D\nend\nsubgraph S3\ndirection TB\nE --> F\nend",
        "stateDiagram-v2\nstate C {\nX --> Y\n}\nstate D {\ndirection LR\nP --> Q\n}",
        // ...and with directions everywhere, edge labels or self-loops still shift boxes off their nodes.
        "flowchart BT\nsubgraph S0\ndirection BT\nA -->|x| B\nend\nsubgraph S1\ndirection LR\nC --> D\nend",
        "flowchart BT\nsubgraph S0\ndirection BT\nA --> A\nend\nX --> Y",
        "stateDiagram-v2\nstate C {\ndirection TB\n[*] --> S1\n}\nS3 --> S2 : go",
        // A front-matter title is drawn by Mermaid; the library has nowhere to put it.
        "---\ntitle: Flow\n---\ngraph TD\nA --> B",
        // Nothing to draw.
        "sequenceDiagram\nloop x\nend",
        "sequenceDiagram",
        "stateDiagram-v2",
        "classDiagram\ndirection LR",
        "erDiagram",
        "graph TD\nclassDef a fill:#f00",
    ])
    func diagramsThatWouldLoseContentAreRejected(source: String) {
        #expect(prepared(source) == nil)
    }

    @Test func directionsOnEverySubgraphAreKept() {
        let docs = "flowchart LR\nsubgraph TOP\ndirection TB\nsubgraph B1\ndirection RL\ni1 --> f1\nend\nsubgraph B2\ndirection BT\ni2 --> f2\nend\nend\nA --> TOP --> B\nB1 --> B2"
        #expect(prepared(docs) != nil)
        // Directions Mermaid ignores (an edge leaves the subgraph) are dropped and do not count.
        #expect(prepared("flowchart TD\nsubgraph S\ndirection LR\nA --> B\nend\nB --> C")
                == "flowchart TD\nsubgraph S[S]\nA --> B\nend\nB --> C")
    }

    /// 4,000 × 4,000 edges from under 20,000 characters: rejected before they are built.
    @Test func hugeNodeGroupsAreRejectedWithoutExpanding() {
        let group = Array(repeating: "A", count: 4000).joined(separator: "&")
        let elapsed = ContinuousClock().measure {
            #expect(prepared("graph TD\n\(group)-->\(group)") == nil)
        }
        #expect(elapsed < .seconds(1))
    }
}
