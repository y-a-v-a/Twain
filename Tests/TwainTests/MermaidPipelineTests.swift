import Testing
import AppKit
import PDFKit
@testable import Twain
@testable import TwainRendering

/// Mermaid source through the preflight *and* BeautifulMermaid, for every supported diagram type.
///
/// MermaidPreflightTests checks the text handed to the library; these check that the library then
/// reads, lays out and draws what the author wrote. They are what should fail when a library bump
/// changes how it parses the preflight's output.
private enum Pipeline {
    static let flowchart = """
    graph LR
    A[Start]-->|yes|B{Choice}
    B-. maybe .->C((Round))
    C==>D & E
    A<-->E
    D---E
    """
    static let state = """
    stateDiagram
    [*]-->Idle
    Idle-->Busy : go
    state "Hard work" as Busy
    state Cooling {
    Fan --> Vent
    }
    """
    static let sequence = """
    sequenceDiagram
    participant A as Alice
    actor B as Bob
    A->>+B: ping
    loop hourly
    B-->>-A: pong
    end
    alt good
    A-)B: async
    else bad
    B->>B: retry
    end
    note over A,B: finished
    """
    static let classes = """
    classDiagram
    Animal<|--Duck : extends
    class Animal {
    +int age
    +run() void
    }
    <<interface>> Animal
    Pond "1" o-- "many" Duck
    """
    static let er = """
    erDiagram
    CUSTOMER||--o{ORDER : places
    ORDER }|..|| ADDRESS : "ships to"
    ORDER {
    int id PK, FK
    string note "free text"
    }
    """
    static let chart = """
    xychart
    title Sales
    x-axis [jan, feb, mar]
    y-axis "Euro" 0 --> 100
    bar [10, 20, 30]
    line [15, 25, 35]
    """

    /// Every supported type with the words that must be readable in the result.
    static let all: [(source: String, labels: [String])] = [
        (flowchart, ["Start", "Choice", "Round", "yes", "maybe", "D", "E"]),
        (state, ["Idle", "Hard work", "go", "Cooling", "Fan", "Vent"]),
        (sequence, ["Alice", "Bob", "ping", "pong", "hourly", "good", "bad", "async", "retry", "finished"]),
        (classes, ["Animal", "Duck", "Pond", "extends", "interface", "age", "run", "many"]),
        (er, ["CUSTOMER", "ORDER", "ADDRESS", "places", "ships to", "id", "note"]),
        (chart, ["Sales", "Euro", "jan", "feb", "mar"]),
    ]
}

struct MermaidPipelineTests {
    // MARK: - What the library read

    @Test func flowchartKeepsItsNodesAndEdges() throws {
        let graph = try #require(MermaidLayout.graph(for: Pipeline.flowchart))
        guard case .flowchart(let nodes, let edges, let groups) = graph.content else {
            Issue.record("not a flowchart")
            return
        }
        #expect(Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0.label) })
                == ["A": "Start", "B": "Choice", "C": "Round", "D": "D", "E": "E"])
        #expect(Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0.shape) })
                == ["A": "rectangle", "B": "diamond", "C": "circle", "D": "rectangle", "E": "rectangle"])
        #expect(edges.map { "\($0.hasArrowStart ? "<" : "")\($0.source) \($0.style) \($0.target)\($0.hasArrowEnd ? ">" : "") \($0.label ?? "")" }.sorted() == [
            "<A solid E> ", "A solid B> yes", "B dotted C> maybe", "C thick D> ", "C thick E> ", "D solid E ",
        ])
        #expect(groups.isEmpty)
    }

    /// Mermaid draws the last shape and label a node is given; the library alone would keep the first.
    @Test func laterNodeDeclarationsWinInTheDrawnGraph() throws {
        let graph = try #require(MermaidLayout.graph(for: "graph TD\nA --> B\nA[First]\nA(Last)"))
        guard case .flowchart(let nodes, let edges, _) = graph.content else {
            Issue.record("not a flowchart")
            return
        }
        #expect(nodes.count == 2 && edges.count == 1)
        let node = try #require(nodes.first { $0.id == "A" })
        #expect(node.label == "Last")
        #expect(node.shape == "rounded")
    }

    @Test func flowchartStylesReachTheirNodesAndEdges() throws {
        let source = "graph TD\nA:::hot --> B\nclassDef hot fill:#f9f\nstyle B fill:#123\nlinkStyle 0 stroke:rgb(255,0,0)"
        let graph = try #require(MermaidLayout.graph(for: source))
        guard case .flowchart(let nodes, let edges, _) = graph.content else {
            Issue.record("not a flowchart")
            return
        }
        let styles = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0.inlineStyle) })
        #expect(styles["A"] == ["fill": "#ff99ff", "color": "#000000"])
        #expect(styles["B"] == ["fill": "#112233", "color": "#ffffff"])
        #expect(edges.first?.inlineStyle?["stroke"] == "#ff0000")
    }

    /// Subgraph boxes coming loose from their nodes is what several preflight rules are about:
    /// the forms they let through must keep every node inside its own box.
    @Test(arguments: [
        "flowchart TD\nsubgraph S\nA --> B\nend\nC --> A",
        "flowchart LR\nsubgraph S\nsubgraph T\nA --> B\nend\nC\nend\nB --> D",
        "flowchart LR\nsubgraph S\ndirection TB\nA --> B\nend\nsubgraph T\ndirection RL\nC --> D\nend\nS --> T",
        "flowchart LR\nsubgraph S\ndirection TB\nsubgraph T\ndirection RL\nA --> B\nend\nend\nC --> S",
        "flowchart TD\nsubgraph S\nA -->|x| B\nend",
        "stateDiagram-v2\nstate S {\nA --> B : x\n}\nC --> S",
        "stateDiagram-v2\nstate S {\nstate T {\nA --> B\n}\n}",
    ])
    func subgraphBoxesEncloseTheirNodes(source: String) throws {
        let graph = try #require(MermaidLayout.graph(for: source))
        let content: (nodes: [(id: String, frame: CGRect)], boxes: [String: CGRect])
        switch graph.content {
        case .flowchart(let nodes, _, let groups), .stateDiagram(let nodes, _, let groups):
            var boxes: [String: CGRect] = [:]
            var pending = groups
            while let group = pending.popLast() {
                boxes[group.id] = CGRect(x: group.x, y: group.y, width: group.width, height: group.height)
                pending += group.children
            }
            content = (nodes.map { ($0.id, CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height)) }, boxes)
        default:
            Issue.record("no subgraphs in this type")
            return
        }

        // Expected membership, read off the source: which boxes are open where a node first appears.
        var open: [String] = []
        var home: [String: [String]] = [:]
        for line in source.components(separatedBy: "\n").dropFirst() {
            let words = line.components(separatedBy: " ")
            switch words[0] {
            case "subgraph", "state": open.append(words[1])
            case "end", "}": open.removeLast()
            case "direction": continue
            default:
                for word in words where ["A", "B", "C", "D"].contains(word) && home[word] == nil { home[word] = open }
            }
        }
        #expect(Set(content.nodes.map(\.id)) == Set(home.keys))
        for (id, frame) in content.nodes {
            for (box, boxFrame) in content.boxes {
                let inside = boxFrame.insetBy(dx: -0.5, dy: -0.5).contains(frame)
                #expect(inside == home[id]?.contains(box), "\(id) \(frame) in \(box) \(boxFrame)")
            }
        }
    }

    /// Edges around nested subgraphs, which the library lays out in pieces or relative to a parent.
    @Test(arguments: [
        // The Mermaid docs example: B1 --> B2 links two subgraphs inside a third.
        "flowchart LR\nsubgraph TOP\ndirection TB\nsubgraph B1\ndirection RL\ni1 --> f1\nend\nsubgraph B2\ndirection BT\ni2 --> f2\nend\nend\nA --> TOP --> B\nB1 --> B2",
        // Neighbours inside a subgraph, one of them a subgraph too: misplaced before 2.0.1.
        "flowchart TD\nsubgraph T\na --> B\nsubgraph B\nx --> y\nend\nend",
        "flowchart LR\nsubgraph T\nsubgraph A\nw --> x\nend\nsubgraph B\ny --> z\nend\nend\nA --> B",
        "stateDiagram-v2\nstate T {\na --> B\nstate B {\nx --> y\n}\n}",
        "flowchart TD\nsubgraph T\nsubgraph M\na --> b\nend\nend\nz --> M",
        "flowchart TD\nsubgraph T\nc --> N\nsubgraph M\nsubgraph N\na --> b\nend\nend\nend",
        "flowchart TD\nsubgraph T\nsubgraph M\na --> b\nend\na --> c\nend",
        "stateDiagram-v2\nstate S {\ndirection LR\nx --> T\nstate T {\ndirection TB\na --> b\n}\n}",
    ])
    func edgesEndAtTheirNodesAndSubgraphs(source: String) throws {
        let graph = try #require(MermaidLayout.graph(for: source))
        let edges = try #require(graph.flowchartEdges)
        var frames: [String: CGRect] = [:]
        for node in graph.flowchartNodes ?? [] {
            frames[node.id] = CGRect(x: node.x, y: node.y, width: node.width, height: node.height)
        }
        var pending = graph.flowchartGroups ?? []
        while let group = pending.popLast() {
            frames[group.id] = CGRect(x: group.x, y: group.y, width: group.width, height: group.height)
            pending += group.children
        }
        #expect(!edges.isEmpty)
        for edge in edges {
            let start = try #require(edge.points.first, "\(edge.source) --> \(edge.target) is not drawn")
            let end = try #require(edge.points.last)
            for (id, point) in [(edge.source, start), (edge.target, end)] {
                let frame = try #require(frames[id]).insetBy(dx: -4, dy: -4)
                #expect(frame.contains(CGPoint(x: point.x, y: point.y)), "\(edge.source) --> \(edge.target) misses \(id)")
            }
        }
    }

    @Test func stateDiagramKeepsItsStatesAndTransitions() throws {
        let graph = try #require(MermaidLayout.graph(for: Pipeline.state))
        guard case .stateDiagram(let nodes, let edges, let groups) = graph.content else {
            Issue.record("not a state diagram")
            return
        }
        let labels = nodes.map(\.label)
        #expect(Set(labels).isSuperset(of: ["Idle", "Hard work", "Fan", "Vent"]))
        #expect(nodes.count == 5) // and the start state
        #expect(edges.count == 3)
        #expect(edges.first { $0.target == "Busy" }?.label == "go")
        #expect(groups.map(\.label) == ["Cooling"])
    }

    @Test func sequenceDiagramKeepsItsMessagesBlocksAndNotes() throws {
        let graph = try #require(MermaidLayout.graph(for: Pipeline.sequence))
        guard case .sequenceDiagram(let actors, let messages, let blocks, _, let activations, let notes) = graph.content else {
            Issue.record("not a sequence diagram")
            return
        }
        #expect(actors.map(\.label) == ["Alice", "Bob"])
        #expect(actors.map(\.type) == ["participant", "actor"])
        #expect(messages.map { "\($0.from) \($0.lineStyle) \($0.arrowHead) \($0.to): \($0.label)" } == [
            "A solid filled B: ping", "B dashed filled A: pong", "A solid open B: async", "B solid filled B: retry",
        ])
        #expect(messages.map(\.isSelf) == [false, false, false, true])
        #expect(blocks.map { "\($0.type) \($0.label)" } == ["loop hourly", "alt good"])
        #expect(blocks.last?.dividers.map(\.label) == ["bad"])
        #expect(activations.map(\.actorId) == ["B"])
        #expect(notes.map(\.text) == ["finished"])
    }

    @Test func classDiagramKeepsItsMembersAndRelationships() throws {
        let graph = try #require(MermaidLayout.graph(for: Pipeline.classes))
        guard case .classDiagram(let classes, let relationships) = graph.content else {
            Issue.record("not a class diagram")
            return
        }
        #expect(Set(classes.map(\.label)) == ["Animal", "Duck", "Pond"])
        let animal = try #require(classes.first { $0.id == "Animal" })
        #expect(animal.annotation == "interface")
        #expect(animal.attributes.count == 1 && animal.methods.count == 1)
        #expect(relationships.map { "\($0.from) \($0.type) \($0.to)" }.sorted()
                == ["Animal inheritance Duck", "Pond aggregation Duck"])
        #expect(relationships.first { $0.from == "Animal" }?.label == "extends")
        let pond = try #require(relationships.first { $0.from == "Pond" })
        #expect(pond.fromCardinality == "1" && pond.toCardinality == "many")
    }

    /// A class with no relationships, and a generic one, are still classes to draw.
    @Test func loneAndGenericClassesAreDrawn() throws {
        let graph = try #require(MermaidLayout.graph(for: "classDiagram\nclass Lone\nclass Box~T~ {\n+T item\n}"))
        guard case .classDiagram(let classes, _) = graph.content else {
            Issue.record("not a class diagram")
            return
        }
        #expect(classes.map(\.id) == ["Lone", "Box"])
        #expect(classes.last?.label == "Box<T>")
        #expect(classes.last?.attributes.count == 1)
    }

    @Test func erDiagramKeepsItsAttributesAndCardinalities() throws {
        let graph = try #require(MermaidLayout.graph(for: Pipeline.er))
        guard case .erDiagram(let entities, let relationships) = graph.content else {
            Issue.record("not an ER diagram")
            return
        }
        #expect(Set(entities.map(\.label)) == ["CUSTOMER", "ORDER", "ADDRESS"])
        let order = try #require(entities.first { $0.id == "ORDER" })
        #expect(order.attributes.map { "\($0.type) \($0.name) \($0.keys) \($0.comment ?? "")" }
                == ["int id [\"PK\", \"FK\"] ", "string note [] free text"])
        #expect(relationships.map { "\($0.entity1) \($0.cardinality1) \($0.cardinality2) \($0.entity2): \($0.label)" }.sorted()
                == ["CUSTOMER one zero-many ORDER: places", "ORDER many one ADDRESS: ships to"])
        // `--` is drawn solid (identifying), `..` dashed.
        #expect(relationships.first { $0.entity1 == "CUSTOMER" }?.identifying == true)
        #expect(relationships.first { $0.entity1 == "ORDER" }?.identifying == false)
    }

    @Test func chartKeepsItsValuesAndCategories() throws {
        for (source, horizontal) in [
            (Pipeline.chart, false),
            (Pipeline.chart.replacingOccurrences(of: "xychart\n", with: "xychart-beta horizontal\n"), true),
        ] {
            let graph = try #require(MermaidLayout.graph(for: source))
            guard case .xyChart(let chart) = graph.content else {
                Issue.record("not an xychart")
                return
            }
            #expect(chart.horizontal == horizontal)
            #expect(chart.title?.text == "Sales")
            #expect(chart.bars.map(\.value) == [10, 20, 30])
            #expect(chart.lines.map { $0.points.map(\.value) } == [[15, 25, 35]])
            let ticks = chart.xAxis.ticks.map(\.label) + chart.yAxis.ticks.map(\.label)
            #expect(Set(ticks).isSuperset(of: ["jan", "feb", "mar", "0", "100"]))
        }
    }

    // MARK: - What gets drawn

    /// The one path that covers a type's whole renderer: labels must arrive as text in the PDF.
    @MainActor
    @Test(arguments: Pipeline.all.indices)
    func everyTypePrintsItsLabels(index: Int) async throws {
        let (source, labels) = Pipeline.all[index]
        let job = PrintJob(
            markdown: "```mermaid\n\(source)\n```\n", theme: .default, fontSize: 16, useSerifFont: false, title: "Mermaid"
        )
        let data = try #require(await DocumentPrinter.makePDFData(job: job, paperSize: CGSize(width: 595, height: 842)))
        let document = try #require(PDFDocument(data: data))
        #expect(document.pageCount == 1)
        let text = document.string ?? ""
        for label in labels { #expect(text.contains(label), "\(label) missing from: \(text)") }
        // It is the diagram that printed, not its source.
        #expect(!text.contains(source.components(separatedBy: "\n")[0]))
    }

    /// Rich-text copy draws through a flipped bitmap instead of SwiftUI's context.
    @MainActor
    @Test(arguments: Pipeline.all.indices)
    func everyTypeCopiesAsAnOpaqueImageWithInk(index: Int) throws {
        let parsed = try twainMarkdownParser(baseURL: nil)
            .attributedString(for: "```mermaid\n\(Pipeline.all[index].source)\n```\n")
        let attachment = try #require(parsed.runs.first?.textual.attachment)
        let data = try #require(attachment.pngData())
        let image = try #require(NSBitmapImageRep(data: data))
        var opaque = true
        var dark = 0
        // The size is rounded up to whole pixels, so the last column or row may be partly covered.
        for y in 0..<(image.pixelsHigh - 1) {
            for x in 0..<(image.pixelsWide - 1) {
                guard let color = image.colorAt(x: x, y: y) else { continue }
                if color.alphaComponent < 1 { opaque = false }
                if color.redComponent < 0.7 { dark += 1 }
            }
        }
        #expect(opaque)
        #expect(dark > 300)
    }

    // MARK: - In a document

    /// Replacing blocks rebuilds the string around a cursor: a block that stays code between two
    /// that are drawn must keep its place, its text and its hint.
    @MainActor
    @Test func undrawableBlockBetweenDiagramsKeepsItsPlace() throws {
        let drawn = "```mermaid\ngraph TD\nA-->B\n```\n\n"
        let markdown = "one\n\n" + drawn + "two\n\n```mermaid\npie title Pets\n```\n\nthree\n\n" + drawn + "four"
        let parsed = try twainMarkdownParser(baseURL: nil).attributedString(for: markdown)
        let text = String(parsed.characters).filter { !$0.isNewline }
        #expect(text == "one\u{FFFC}twopie title Petsthree\u{FFFC}four")
        #expect(parsed.runs.contains {
            if case .codeBlock(let hint) = $0.presentationIntent?.components.first?.kind { hint == "mermaid" } else { false }
        })
    }

    /// Layout outcomes are cached by source, failures included: asking again must not flip them.
    @Test func cachedOutcomesMatchTheFirst() throws {
        let good = "graph TD\nCached-->Twice", bad = "graph TD\nCached ~~~ Twice"
        let first = try #require(MermaidLayout.graph(for: good))
        let second = try #require(MermaidLayout.graph(for: good))
        #expect(first.width == second.width && first.height == second.height)
        #expect(MermaidLayout.graph(for: bad) == nil)
        #expect(MermaidLayout.graph(for: bad) == nil)
    }
}
