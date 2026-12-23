import Foundation

/// Gatekeeper between a ```mermaid block and BeautifulMermaid 2.0.1.
///
/// The library crashes the process on some inputs (traps inside its xychart parser and inside
/// elk-swift) and silently misparses or misdraws others. `prepare` accepts only statement forms
/// it recognises and that the library is known to parse and draw correctly. It rewrites them so
/// that the library reads them the way Mermaid does: spaces around arrows, an explicit flowchart
/// direction, no front matter or directives, text colours on custom fills, and so on. Anything
/// else returns nil, and the caller shows the source instead.
///
/// Rules and the reasons for them are in MermaidPreflightTests.swift.
public enum MermaidPreflight {
    /// Longest source accepted, in characters.
    static let maxCharacters = 20_000
    /// Layout caps for the diagrams elk-swift lays out (flowchart, state, class, ER): nodes +
    /// subgraphs + edges, and edges alone, since dense graphs cost most. Measured in release on
    /// an M-series Mac, worst case of random graphs at the cap, layout + draw: flowchart ~240 ms
    /// (20 nodes, 175 edges), state ~200 ms, class ~125 ms, ER ~225 ms (40 entities, 120 links).
    static let maxGraphElements = 300
    static let maxEdges = 175
    static let maxERRelationships = 120
    /// Most statements in a sequence, class or ER diagram, and most data points in an xychart.
    static let maxRows = 1_000

    /// Returns text that is safe and faithful to hand to `MermaidParser.parse`, or nil when
    /// the source should be shown as code instead.
    public static func prepare(_ source: String) -> String? {
        guard source.count <= maxCharacters, let lines = logicalLines(source),
              let header = lines.first else { return nil }
        let body = Array(lines.dropFirst())
        let keyword = String(header.prefix { $0.isLetter || $0.isNumber || $0 == "-" }).lowercased()
        let exact = header.count == keyword.count
        let output: [String]?
        switch keyword {
        case "graph", "flowchart": output = flowchart(header, body)
        case "statediagram", "statediagram-v2": output = exact ? state(body) : nil
        case "sequencediagram": output = exact ? sequence(body) : nil
        case "classdiagram", "classdiagram-v2": output = exact ? classDiagram(body) : nil
        case "erdiagram": output = exact ? erDiagram(body) : nil
        case "xychart", "xychart-beta": output = xychart(header, body)
        default: output = nil
        }
        return output?.joined(separator: "\n")
    }

    // MARK: - Lines

    /// Splits into trimmed, non-empty lines without comments, directives, front matter or
    /// accessibility text. Decodes the five entities the library decodes itself, so what we
    /// check is what it parses.
    static func logicalLines(_ source: String) -> [String]? {
        // The library decodes in sequence, so `&amp;lt;` would show as "<" rather than "&lt;".
        guard match(#"&amp;(amp|lt|gt|quot|#39);"#, source) == nil else { return nil }
        var text = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for (entity, character) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'")] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        guard !["&amp;", "&lt;", "&gt;", "&quot;", "&#39;"].contains(where: text.contains) else { return nil }
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where scalar != "\u{FEFF}" {
            if scalar == "\t" || (scalar != "\n" && CharacterSet.whitespaces.contains(scalar)) {
                scalars.append(" ")
            } else if scalar.value < 0x20 && scalar != "\n" || [0x7F, 0x85, 0x2028, 0x2029].contains(scalar.value) {
                return nil
            } else {
                scalars.append(scalar)
            }
        }
        var lines = String(scalars).components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        if let first = lines.firstIndex(where: { !$0.isEmpty }), lines[first] == "---" {
            guard let close = lines[(first + 1)...].firstIndex(of: "---") else { return nil }
            // Mermaid draws a front-matter title; the library has nowhere to put it.
            guard !lines[(first + 1)..<close].contains(where: { $0.hasPrefix("title:") }) else { return nil }
            lines.removeSubrange(first...close)
        }
        var output: [String] = []
        var inDescription = false
        for line in lines {
            if inDescription {
                if line.hasSuffix("}") { inDescription = false }
                continue
            }
            if line.isEmpty || line.hasPrefix("%%") { continue }
            if match(#"^accTitle\s*:"#, line) != nil || match(#"^accDescr\s*:"#, line) != nil { continue }
            if match(#"^accDescr\s*\{"#, line) != nil {
                inDescription = !line.hasSuffix("}")
                continue
            }
            output.append(line)
        }
        return output
    }

    // MARK: - Flowchart

    private static func flowchart(_ header: String, _ body: [String]) -> [String]? {
        let headerParts = header.split(separator: ";", omittingEmptySubsequences: false)
        let words = headerParts[0].split(separator: " ")
        guard words.count <= 2 else { return nil }
        let direction = words.count == 2 ? words[1].uppercased() : "TD"
        guard ["TD", "TB", "LR", "BT", "RL"].contains(direction) else { return nil }
        // The library splits statements on every ";", including inside labels. Splitting the
        // same way here means a label with ";" shows up as a broken statement and is rejected.
        let statements = (headerParts.dropFirst() + body.flatMap { $0.split(separator: ";", omittingEmptySubsequences: false) })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

        var output = ["flowchart \(direction)"]
        var stack: [String] = []
        var subgraphPath: [String: [String]] = [:]
        var directionLine: [String: Int] = [:]
        var mentions: [(id: String, path: [String], shape: String?, line: Int)] = []
        var edges: [(String, String)] = []
        var styled: [String] = []

        for statement in statements {
            if statement == "end" {
                guard stack.popLast() != nil else { return nil }
                output.append("end")
            } else if let m = match(#"^subgraph\s+(.+)$"#, statement) {
                guard let (id, label) = subgraphHeader(m[1]), subgraphPath[id] == nil else { return nil }
                subgraphPath[id] = stack
                stack.append(id)
                output.append("subgraph \(id)[\(label)]")
            } else if let m = match(#"^direction\s+(TB|TD|LR|BT|RL)$"#, statement) {
                // A top-level `direction` becomes a node in the library.
                guard let current = stack.last, directionLine[current] == nil else { return nil }
                directionLine[current] = output.count
                output.append("direction \(m[1])")
            } else if let m = match(#"^classDef\s+(\w+(?:\s*,\s*\w+)*)\s+(.+)$"#, statement) {
                guard let props = styleProperties(m[2], addTextColor: true) else { return nil }
                for name in idList(m[1]) where !props.isEmpty { output.append("classDef \(name) \(props)") }
            } else if let m = match(#"^class\s+([\w-]+(?:\s*,\s*[\w-]+)*)\s+(\w+)$"#, statement) {
                output.append("class \(idList(m[1]).joined(separator: ",")) \(m[2])")
            } else if let m = match(#"^style\s+([\w-]+(?:\s*,\s*[\w-]+)*)\s+(.+)$"#, statement) {
                guard let props = styleProperties(m[2], addTextColor: true) else { return nil }
                styled += idList(m[1]) // Mermaid's `style` creates the node it names
                if !props.isEmpty { output.append("style \(idList(m[1]).joined(separator: ",")) \(props)") }
            } else if let m = match(#"^linkStyle\s+(default|\d+(?:\s*,\s*\d+)*)\s+(.+)$"#, statement) {
                guard let props = styleProperties(m[2], addTextColor: false) else { return nil }
                if !props.isEmpty { output.append("linkStyle \(idList(m[1]).joined(separator: ",")) \(props)") }
            } else if match(#"^click\s"#, statement) != nil {
                continue // interactive only
            } else {
                guard let parsed = FlowStatement(statement) else { return nil }
                output.append(parsed.text)
                mentions += parsed.mentions.map { ($0.id, stack, $0.shape, output.count - 1) }
                edges += parsed.edges
            }
        }
        guard stack.isEmpty else { return nil }

        // A node belongs to the subgraph where it is first mentioned (the library tracks bare
        // mentions only the first time). Later mentions must come from that subgraph or one of
        // its ancestors, as when a node declared inside a subgraph is linked from outside.
        // Anything else is ambiguous between the library and Mermaid.
        var home: [String: [String]] = [:]
        var firstMention: [String: (shape: String?, line: Int)] = [:]
        var lastShape: [String: String] = [:]
        for mention in mentions {
            if subgraphPath[mention.id] != nil {
                guard mention.shape == nil else { return nil }
                continue
            }
            if let shape = mention.shape { lastShape[mention.id] = shape }
            guard let first = home[mention.id] else {
                home[mention.id] = mention.path
                firstMention[mention.id] = (mention.shape, mention.line)
                continue
            }
            guard mention.path.count <= first.count, Array(first.prefix(mention.path.count)) == mention.path,
                  mention.shape == nil || mention.path == first else { return nil }
        }
        // Mermaid draws a node with the last shape and label it is given; the library keeps the
        // first mention's. Declare the final one just before the first mention (same scope).
        var inserts: [Int: [String]] = [:]
        for (id, first) in firstMention.sorted(by: { $0.key < $1.key }) {
            if let shape = lastShape[id], shape != first.shape { inserts[first.line, default: []].append(id + shape) }
        }
        let styleOnly = Array(Set(styled.filter { home[$0] == nil && subgraphPath[$0] == nil })).sorted()
        for id in styleOnly { home[id] = [] }
        guard !home.isEmpty || !subgraphPath.isEmpty else { return nil }
        // The library draws a subgraph without nodes at zero size, losing its title.
        for id in subgraphPath.keys where !home.values.contains(where: { $0.contains(id) }) { return nil }
        // With an edge label anywhere, elk-swift places nested subgraph boxes off their nodes.
        if subgraphPath.values.contains(where: { !$0.isEmpty }),
           output.contains(where: { match(#"(-->|---|-\.->|-\.-|==>|===)\|"#, $0) != nil }) { return nil }
        guard home.count + subgraphPath.count + edges.count <= maxGraphElements, edges.count <= maxEdges else { return nil }

        // An edge between a subgraph and itself or anything inside it crashes elk-swift.
        func path(_ id: String) -> [String] { (home[id] ?? subgraphPath[id] ?? []) + [id] }
        for (a, b) in edges {
            if subgraphPath[a] != nil, path(b).contains(a) { return nil }
            if subgraphPath[b] != nil, path(a).contains(b) { return nil }
        }

        // Mermaid ignores a subgraph's direction when any edge crosses its boundary: drop those
        // (faithful, and the case that crashes elk-swift most). A direction Mermaid would honour
        // is kept on a top-level subgraph or one without nested subgraphs; elk-swift crashes on
        // a nested subgraph that has subgraphs of its own (none in 100k fuzzed otherwise).
        for (subgraph, line) in directionLine {
            let inside = Set(home.filter { $0.value.contains(subgraph) }.keys)
                .union(subgraphPath.filter { $0.value.contains(subgraph) }.keys)
            if edges.contains(where: { inside.contains($0.0) != inside.contains($0.1) }) {
                output[line] = ""
            } else if subgraphPath[subgraph]?.isEmpty == false, subgraphPath.values.contains(where: { $0.contains(subgraph) }) {
                return nil
            }
        }
        // Once any direction is kept the library switches to a layout where every subgraph
        // without its own direction is drawn left to right, whatever the graph's direction.
        // That layout also shifts subgraph boxes off their nodes when edges carry labels or loop.
        let kept = Set(directionLine.filter { !output[$0.value].isEmpty }.keys)
        let labelled = output.contains { match(#"(-->|---|-\.->|-\.-|==>|===)\|"#, $0) != nil }
        guard kept.isEmpty || kept.count == subgraphPath.count && !labelled && !edges.contains(where: { $0.0 == $0.1 })
        else { return nil }
        var result: [String] = []
        for (index, line) in output.enumerated() {
            result += inserts[index] ?? []
            if !line.isEmpty { result.append(line) }
        }
        return result + styleOnly
    }

    /// `subgraph id[Label]`, `subgraph id`, or `subgraph Some title` (id derived as the library does).
    private static func subgraphHeader(_ rest: String) -> (String, String)? {
        if let m = match(#"^([\w-]+)\s*\[(.+)\]$"#, rest) {
            guard let label = cleanLabel(m[2], forbidden: "[]\"") else { return nil }
            return (m[1], label)
        }
        let id = rest.replacingOccurrences(of: #"\s+"#, with: "_", options: .regularExpression)
            .replacingOccurrences(of: #"[^\w]"#, with: "", options: .regularExpression)
        guard !id.isEmpty, let label = cleanLabel(rest, forbidden: "[]\"") else { return nil }
        return (id, label)
    }

    /// One node/edge statement, tokenised and re-emitted with canonical spacing and arrows.
    private struct FlowStatement {
        var text = ""
        var mentions: [(id: String, shape: String?)] = []
        var edges: [(String, String)] = []
        private let c: [Character]
        private var i = 0

        init?(_ statement: String) {
            c = Array(statement)
            guard let first = group(), !Self.keywords.contains(first.ids[0]) else { return nil }
            text = first.text
            var previous = first.ids
            while true {
                skipSpaces()
                if i == c.count { break }
                guard let arrow = link() else { return nil }
                skipSpaces()
                guard let next = group() else { return nil }
                text += " \(arrow) \(next.text)"
                // Before expanding: two long `&` groups multiply into millions of edges.
                guard edges.count + previous.count * next.ids.count <= maxEdges else { return nil }
                for a in previous { for b in next.ids { edges.append((a, b)) } }
                previous = next.ids
            }
        }

        static let keywords: Set<String> = ["end", "subgraph", "classDef", "class", "style", "linkStyle",
                                            "click", "direction", "graph", "flowchart", "call", "href"]

        private static func isID(_ ch: Character) -> Bool { ch.isLetter || ch.isASCII && ch.isNumber || ch == "_" }

        private mutating func skipSpaces() { while i < c.count, c[i] == " " { i += 1 } }

        private func has(_ s: String, at index: Int) -> Bool {
            let chars = Array(s)
            return index + chars.count <= c.count && Array(c[index..<index + chars.count]) == chars
        }

        /// Identifier characters, with "-" allowed only between word characters (so `A-->B` stops at `A`).
        private mutating func word() -> String? {
            let start = i
            while i < c.count, Self.isID(c[i]) || (c[i] == "-" && i > start && i + 1 < c.count && Self.isID(c[i + 1])) {
                i += 1
            }
            return i > start ? String(c[start..<i]) : nil
        }

        /// `node (& node)*`
        private mutating func group() -> (ids: [String], text: String)? {
            var ids: [String] = []
            var parts: [String] = []
            while true {
                guard let (id, nodeText, shape) = node(), id != "end" else { return nil }
                ids.append(id)
                parts.append(nodeText)
                mentions.append((id, shape))
                let save = i
                skipSpaces()
                guard i < c.count, c[i] == "&" else { i = save; break }
                i += 1
                skipSpaces()
            }
            return (ids, parts.joined(separator: " & "))
        }

        private mutating func node() -> (String, String, String?)? {
            guard let id = word() else { return nil }
            var nodeText = id
            var shaped: String?
            if i < c.count, "[({>@".contains(c[i]) {
                guard let shape = shape() else { return nil }
                nodeText += shape
                shaped = shape
            }
            if has(":::", at: i) {
                i += 3
                guard let name = word() else { return nil }
                nodeText += ":::" + name
            }
            return (id, nodeText, shaped)
        }

        /// The library's shape patterns, in its own priority order, with the label ending at the
        /// first occurrence of the closer (its regexes are lazy). Lean shapes and `@{}` are not drawn.
        private mutating func shape() -> String? {
            let shapes: [(String, [String])] = [("(((", [")))"]), ("([", ["])"]), ("((", ["))"]), ("[[", ["]]"]),
                                                ("[(", [")]"]), ("[/", ["\\]", "/]"]), ("[\\", ["/]", "\\]"]),
                                                ("{{", ["}}"]), ("[", ["]"]), ("(", [")"]), ("{", ["}"]), (">", ["]"])]
            guard let (open, closers) = shapes.first(where: { has($0.0, at: i) }) else { return nil }
            let start = i + open.count
            guard start < c.count else { return nil }
            var end = start + 1
            while end < c.count, !closers.contains(where: { has($0, at: end) }) { end += 1 }
            // Unquoted labels may not contain brackets (Mermaid rejects them too). After cleaning,
            // the library's lazy match must still end exactly where this label ends.
            guard end < c.count, has(closers[0], at: end),
                  let label = cleanLabel(String(c[start..<end]), forbidden: "[](){}\""),
                  Self.firstCloser(closers[0], in: Array(label + closers[0])) == label.count,
                  label.hasPrefix("\"") || !(label.contains("--") || label.contains("==")) else { return nil }
            i = end + closers[0].count
            return open + label + closers[0]
        }

        /// A link, as `op` or `op|label|` with op one of the library's six (plus `<` for both ends).
        private mutating func link() -> String? {
            let rest = String(c[i...])
            if let m = match(#"^(<?)(-{2,}>|-{3,}|-\.+->|-\.+-|={2,}>|={3,})"#, rest) {
                let op = canonical(m[2])
                guard m[1].isEmpty || op.hasSuffix(">") else { return nil }
                i += m[0].count
                // `A---oB` is a circle-ended link in Mermaid.
                if !op.hasSuffix(">"), i < c.count, c[i] == "o" || c[i] == "x" { return nil }
                let save = i
                skipSpaces()
                guard i < c.count, c[i] == "|" else { i = save; return m[1] + op }
                guard let close = c[(i + 1)...].firstIndex(of: "|"),
                      let label = cleanLabel(String(c[(i + 1)..<close]), forbidden: "\"|") else { return nil }
                i = close + 1
                return "\(m[1])\(op)|\(label)|"
            }
            if let m = match(#"^(<?)(--|==|-\.)(\s*)([^\s.=>-].*?)\s*(-{2,}>|-{3,}|\.+->|\.+-|={2,}>|={3,})"#, rest) {
                // `A--xB` / `A--o B` are cross and circle links in Mermaid, not text.
                guard !m[3].isEmpty || !(m[4].hasPrefix("x") || m[4].hasPrefix("o")) else { return nil }
                let op: String
                switch (m[2], m[5].first!, m[5].last!) {
                case ("--", "-", ">"): op = "-->"
                case ("--", "-", "-"): op = "---"
                case ("-.", ".", ">"): op = "-.->"
                case ("-.", ".", "-"): op = "-.-"
                case ("==", "=", ">"): op = "==>"
                case ("==", "=", "="): op = "==="
                default: return nil
                }
                guard m[1].isEmpty || op.hasSuffix(">"),
                      let label = cleanLabel(m[4], forbidden: "\"|") else { return nil }
                i += m[0].count
                if !op.hasSuffix(">"), i < c.count, c[i] == "o" || c[i] == "x" { return nil }
                return "\(m[1])\(op)|\(label)|"
            }
            return nil
        }

        private static func firstCloser(_ closer: String, in chars: [Character]) -> Int? {
            let target = Array(closer)
            guard chars.count > target.count else { return nil }
            return (1...(chars.count - target.count)).first { Array(chars[$0..<$0 + target.count]) == target }
        }

        private func canonical(_ op: String) -> String {
            if op.hasPrefix("=") { return op.hasSuffix(">") ? "==>" : "===" }
            if op.contains(".") { return op.hasSuffix(">") ? "-.->" : "-.-" }
            return op.hasSuffix(">") ? "-->" : "---"
        }
    }

    // MARK: - State diagram

    private static func state(_ body: [String]) -> [String]? {
        enum Statement { case open(String), close, transition(String, String, String?), state(String), direction(String) }
        let id = #"[\w\p{L}]+(?:-[\w\p{L}]+)*"#
        var statements: [(Statement, [String])] = []
        var labels: [String: [String]] = [:]
        var stack: [String] = []
        var scope: [String: [String]] = [:]       // simple state -> the one scope it may appear in
        var compositeScope: [String: [String]] = [:]
        var compositeReferences: [(String, [String])] = []

        func use(_ name: String) -> Bool {
            if name == "[*]" { return true }
            if compositeScope[name] != nil { compositeReferences.append((name, stack)); return true }
            if let existing = scope[name] { return existing == stack }
            scope[name] = stack
            return true
        }

        let lines = body.flatMap { $0.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) } }
            .map { // drop `:::class` after either state id, never inside a label
                $0.replacingOccurrences(of: #"^([\w\p{L}-]+):::[\w-]+"#, with: "$1", options: .regularExpression)
                    .replacingOccurrences(of: #"^([^:]*?-->\s*[\w\p{L}-]+):::[\w-]+"#, with: "$1", options: .regularExpression)
            }
            .filter { !$0.isEmpty }
        let composite = #"^state\s+(?:"([^"]+)"\s+as\s+)?([\w\p{L}]+)\s*\{$"#
        for line in lines {   // composites first, so links written before the block are recognised
            if line == "}" {
                guard stack.popLast() != nil else { return nil }
            } else if let m = match(composite, line) {
                guard compositeScope[m[2]] == nil else { return nil }
                compositeScope[m[2]] = stack
                stack.append(m[2])
            }
        }
        guard stack.isEmpty else { return nil }
        for line in lines {
            if line == "}" {
                stack.removeLast()
                statements.append((.close, stack))
            } else if let m = match(#"^direction\s+(TB|TD|LR|BT|RL)$"#, line) {
                statements.append((.direction(m[1]), stack))
            } else if let m = match(composite, line) {
                let name = m[2]
                if !m[1].isEmpty { guard cleanLabel(m[1]) != nil else { return nil } }
                statements.append((.open(m[1].isEmpty ? "state \(name) {" : "state \"\(m[1])\" as \(name) {"), stack))
                stack.append(name)
            } else if let m = match(#"^state\s+"([^"]+)"\s+as\s+(\#(id))$"#, line) {
                guard let label = cleanLabel(m[1]), use(m[2]), compositeScope[m[2]] == nil else { return nil }
                labels[m[2], default: []].insert(label, at: 0)
                statements.append((.state(m[2]), stack))
            } else if let m = match(#"^state\s+(\#(id))$"#, line) {
                guard use(m[1]), compositeScope[m[1]] == nil else { return nil }
                statements.append((.state(m[1]), stack))
            } else if let m = match(#"^(\[\*\]|\#(id))\s*-->\s*(\[\*\]|\#(id))(?:\s*:(.*))?$"#, line) {
                let text = m[3].trimmingCharacters(in: .whitespaces)
                let label = text.isEmpty ? nil : cleanLabel(text)
                // A composite linked to itself crashes elk-swift.
                guard text.isEmpty || label != nil, use(m[1]), use(m[2]),
                      m[1] != m[2] || compositeScope[m[1]] == nil else { return nil }
                statements.append((.transition(m[1], m[2], label), stack))
            } else if let m = match(#"^(\#(id))\s*:\s*(.+)$"#, line) {
                guard let label = cleanLabel(m[2]), use(m[1]), compositeScope[m[1]] == nil else { return nil }
                labels[m[1], default: []].append(label)
                statements.append((.state(m[1]), stack))
            } else if match(#"^(classDef|class|style)\s"#, line) != nil {
                continue // the library does not draw state styles
            } else {
                return nil // notes, forks, choices, concurrency, unknown syntax
            }
        }
        // A composite may only be linked from the scope it is declared in.
        for (name, from) in compositeReferences {
            guard compositeScope[name] == from, labels[name] == nil else { return nil }
        }
        let transitions = statements.filter { if case .transition = $0.0 { true } else { false } }.count
        guard transitions > 0 || !scope.isEmpty || !compositeScope.isEmpty else { return nil }
        // Once a composite sets a direction the library draws every composite without one left
        // to right, whatever the diagram's direction.
        let directed = Set(statements.compactMap { if case .direction = $0.0 { $0.1.last } else { nil } })
        // That layout also shifts composite boxes off their states when transitions carry labels or loop.
        let awkward = statements.contains { if case .transition(let a, let b, let label) = $0.0 { label != nil || a == b } else { false } }
        guard directed.isEmpty || directed.count == compositeScope.count && !awkward else { return nil }
        // With a transition label anywhere, elk-swift places nested composite boxes off their states.
        if compositeScope.values.contains(where: { !$0.isEmpty }),
           statements.contains(where: { if case .transition(_, _, let label) = $0.0 { label != nil } else { false } }) { return nil }
        // The library draws a composite without states at zero size, losing its title.
        for name in compositeScope.keys
        where !scope.values.contains(where: { $0.contains(name) }) && !compositeScope.values.contains(where: { $0.contains(name) }) {
            return nil
        }
        guard scope.count + compositeScope.count + transitions <= maxGraphElements, transitions <= maxEdges else { return nil }

        // The library keeps the first label a state gets, so emit `id : label` before its first use.
        var output = ["stateDiagram-v2"]
        var introduced = Set<String>()
        func introduce(_ name: String) {
            guard let parts = labels[name], introduced.insert(name).inserted else { return }
            // The library strips the outer quotes of the whole label, so drop them per part.
            let unquoted = parts.map { $0.hasPrefix("\"") ? String($0.dropFirst().dropLast()) : $0 }
            output.append("\(name) : \(unquoted.joined(separator: "<br>"))")
        }
        for (statement, _) in statements {
            switch statement {
            case .open(let text): output.append(text)
            case .close: output.append("}")
            case .direction(let d): output.append("direction \(d)")
            case .state(let name):
                // The library ignores a bare `state X`, which would lose a state no transition uses.
                if labels[name] != nil { introduce(name) } else if introduced.insert(name).inserted { output.append("\(name) : \(name)") }
            case .transition(let a, let b, let label):
                introduce(a)
                introduce(b)
                introduced.formUnion([a, b])
                output.append("\(a) --> \(b)" + (label.map { " : \($0)" } ?? ""))
            }
        }
        return output
    }

    // MARK: - Sequence diagram

    private static func sequence(_ body: [String]) -> [String]? {
        let actor = #"[\w\p{L}]+"#
        var output = ["sequenceDiagram"]
        var blocks: [String] = []
        // The library tests block keywords as prefixes before it tries a message, so an actor
        // called `optimizer` or `parser` would start a block.
        func safe(_ name: String) -> Bool {
            match(#"^(loop|alt|opt|par|critical|break|rect|else|and|end$)"#, name) == nil
        }
        let lines = body.flatMap { $0.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) } }.filter { !$0.isEmpty }
        guard lines.count <= maxRows else { return nil }
        for line in lines {
            if let m = match(#"^(participant|actor)\s+(\#(actor))(?:\s+as\s+(.+))?$"#, line) {
                let alias = m[3].isEmpty ? "" : cleanLabel(m[3], forbidden: "", markdown: false)
                guard safe(m[2]), let alias else { return nil }
                output.append("\(m[1]) \(m[2])" + (alias.isEmpty ? "" : " as \(alias)"))
            } else if let m = match(#"^(?i:note)\s+(left of|right of|over)\s+(\#(actor)(?:\s*,\s*\#(actor))?)\s*:\s*(.+)$"#, line) {
                guard idList(m[2]).allSatisfy(safe), let text = cleanLabel(m[3], forbidden: "", markdown: false) else { return nil }
                output.append("Note \(m[1]) \(idList(m[2]).joined(separator: ",")): \(text)")
            } else if let m = match(#"^(loop|alt|opt|par|critical|break)(?:\s+(.*))?$"#, line) {
                blocks.append(m[1])
                output.append(m[2].isEmpty ? m[1] : "\(m[1]) \(m[2])")
            } else if let m = match(#"^(else|and)(?:\s+(.*))?$"#, line) {
                guard blocks.last == (m[1] == "else" ? "alt" : "par") else { return nil }
                output.append(m[2].isEmpty ? m[1] : "\(m[1]) \(m[2])")
            } else if line == "end" {
                guard blocks.popLast() != nil else { return nil }
                output.append("end")
            } else if let m = match(#"^(\#(actor))\s*(-->>|->>|--\)|-\))\s*([+-]?)\s*(\#(actor))\s*:(.*)$"#, line) {
                // `->`/`-->` (no head) and `-x` (cross) are drawn with arrowheads; rejected.
                guard safe(m[1]), safe(m[4]), let label = cleanLabel(m[5], forbidden: "", markdown: false) else { return nil }
                output.append("\(m[1])\(m[2])\(m[3])\(m[4]): \(label)")
            } else {
                return nil // activate, autonumber, title, box, rect, option, create, unknown arrows ...
            }
        }
        // Without a participant the library draws nothing, not even the blocks.
        let hasActor = output.contains { match(#"^(participant |actor |Note |[\w\p{L}]+(-|\)))"#, $0) != nil }
        return blocks.isEmpty && hasActor ? output : nil
    }

    // MARK: - Class diagram

    private static func classDiagram(_ body: [String]) -> [String]? {
        let arrow = #"<\|--|--\|>|<\|\.\.|\.\.\|>|\*--|--\*|o--|--o|-->|<--|\.\.>|<\.\."#
        var output = ["classDiagram"]
        var inBody = false
        guard body.count <= maxRows, !body.contains(where: { $0.contains(";") || $0.contains(":::") }) else { return nil }
        for line in body {
            if inBody {
                if line == "}" {
                    inBody = false
                    output.append("}")
                } else if line.contains("{") || line.contains("}") {
                    return nil
                } else {
                    output.append(line) // members and <<annotations>> are taken literally
                }
            } else if let m = match(#"^class\s+(\w+)(~\w+~)?\s*\{$"#, line) {
                inBody = true
                output.append("class \(m[1])\(m[2]) {")
            } else if let m = match(#"^class\s+(\w+)(~\w+~)?$"#, line) {
                output.append("class \(m[1])\(m[2])")
            } else if let m = match(#"^<<(\w+)>>\s+(\w+)$"#, line) ?? match(#"^class\s+(\w+)\s*\{\s*<<(\w+)>>\s*\}$"#, line).map({ [$0[0], $0[2], $0[1]] }) {
                output.append("class \(m[2]) { <<\(m[1])>> }")
            } else if let m = match(#"^(\w+)\s*(?:"([^"]*)"\s*)?(\#(arrow))\s*(?:"([^"]*)"\s*)?(\w+)\s*(?::(.*))?$"#, line) {
                // `Foo--Bar` must not become `Fo o-- Bar`.
                guard match(#"[^\s"]o--|--o[^\s"]"#, line) == nil else { return nil }
                let text = m[6].trimmingCharacters(in: .whitespaces)
                guard let from = cardinality(m[2]), let to = cardinality(m[4]),
                      text.isEmpty || cleanLabel(text) != nil else { return nil }
                output.append("\(m[1]) \(from)\(m[3]) \(to)\(m[5])" + (text.isEmpty ? "" : " : \(cleanLabel(text)!)"))
            } else if let m = match(#"^(\w+)\s*:\s*(.+)$"#, line) {
                guard match(#"<\|--|--|\*--|o--|-->|\.\.>|\.\.\|>"#, m[2]) == nil else { return nil }
                output.append("\(m[1]) : \(m[2])")
            } else if match(#"^(direction|style|classDef|cssClass|click|link|callback)\s"#, line) != nil {
                continue // layout hint and styling the library ignores, or interactive only
            } else {
                return nil // notes, namespaces, `--`, `..`, lollipops, two-way relations ...
            }
        }
        let relations = output.filter { match(#"^\w+ (\"[^\"]*\" )?(\#(arrow)) "#, $0) != nil }.count
        let classes = Set(output.dropFirst().compactMap { match(#"^(?:class\s+)?(\w+)"#, $0)?[1] }).count
        guard !inBody, classes > 0, relations <= maxEdges, classes + relations <= maxGraphElements else { return nil }
        return output
    }

    private static func cardinality(_ text: String) -> String? {
        if text.isEmpty { return "" }
        guard let clean = cleanLabel(text) else { return nil }
        return "\"\(clean)\" "
    }

    // MARK: - ER diagram

    private static func erDiagram(_ body: [String]) -> [String]? {
        var output = ["erDiagram"]
        var inEntity = false
        guard body.count <= maxRows, !body.contains(where: { $0.contains(";") }) else { return nil }
        for line in body {
            if inEntity {
                if line == "}" {
                    inEntity = false
                    output.append("}")
                } else if let m = match(#"^([^\s"{}]+)\s+([^\s"{}]+)((?:[\s,]+(?:PK|FK|UK))*)\s*(?:"([^"]*)")?$"#, line) {
                    let keys = m[3].split(whereSeparator: { $0 == " " || $0 == "," }).joined(separator: " ")
                    var attribute = "\(m[1]) \(m[2])" + (keys.isEmpty ? "" : " \(keys)")
                    if !m[4].isEmpty { guard let c = cleanLabel(m[4]) else { return nil }; attribute += " \"\(c)\"" }
                    output.append(attribute)
                } else {
                    return nil
                }
            } else if let m = match(#"^([\w-]+)\s*\{$"#, line) {
                inEntity = true
                output.append("\(m[1]) {")
            } else if let m = match(#"^([\w-]+)\s*\{\s*\}$|^([\w-]+)$"#, line) {
                output += ["\(m[1] + m[2]) {", "}"]
            } else if let m = match(#"^([\w-]+)\s*(\|o|\|\||\}\|)(--|\.\.)(o\||\|\||o\{|\|\{)\s*([\w-]+)\s*:\s*(.+)$"#, line) {
                var label = m[6]
                if label.count >= 2, label.hasPrefix("\""), label.hasSuffix("\"") { label = String(label.dropFirst().dropLast()) }
                guard !label.contains("\""), label.isEmpty || cleanLabel(label) != nil else { return nil }
                output.append("\(m[1]) \(m[2])\(m[3])\(m[4]) \(m[5]) : \"\(label.isEmpty ? "" : cleanLabel(label)!)\"")
            } else if match(#"^(direction|style|classDef)\s"#, line) != nil {
                continue
            } else {
                return nil
            }
        }
        let relations = output.filter { $0.hasSuffix("\"") && $0.contains(" : \"") && !$0.hasPrefix("  ") }.count
        let entities = Set(output.dropFirst().compactMap { match(#"^([\w-]+) (\{|[|}])"#, $0)?[1] }).count
        guard !inEntity, entities > 0, relations <= maxERRelationships, entities + relations <= maxGraphElements else { return nil }
        return output
    }

    // MARK: - XY chart

    private static func xychart(_ header: String, _ body: [String]) -> [String]? {
        guard let h = match(#"^xychart(?:-beta)?(\s+horizontal)?$"#, header) else { return nil }
        var output = ["xychart-beta" + (h[1].isEmpty ? "" : " horizontal")]
        var categories: Int?
        var points = 0
        var lengths: [Int] = []
        var plotted: [Double] = []
        var valueRange: (lo: Double, hi: Double)?
        var xRange: (lo: Double, hi: Double)?
        let title = #"(?:"([^"\[\]]*)"|([^\s"\[\]]+))"#
        func number(_ s: String) -> Double? {
            guard let v = Double(s.trimmingCharacters(in: .whitespaces)), v.isFinite, abs(v) < 1e15 else { return nil }
            return v
        }
        func range(_ a: String, _ b: String) -> String? {
            guard let lo = number(a), let hi = number(b), lo < hi else { return nil }
            return "\(a.trimmingCharacters(in: .whitespaces)) --> \(b.trimmingCharacters(in: .whitespaces))"
        }
        // One x-axis line: which of several the library keeps is not something to rely on.
        guard !body.contains(where: { $0.contains(";") }), body.filter({ $0.hasPrefix("x-axis") }).count <= 1 else { return nil }
        for line in body {
            if let m = match(#"^title\s+(?:"([^"]+)"|([^"]+))$"#, line) {
                output.append("title \"\(m[1] + m[2])\"")
            } else if let m = match(#"^x-axis(?:\s+\#(title))?\s*\[([^\[\]]*)\]$"#, line) {
                var names: [String] = []
                for raw in m[3].split(separator: ",", omittingEmptySubsequences: false) {
                    var name = raw.trimmingCharacters(in: .whitespaces)
                    if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") {
                        name = String(name.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                    }
                    guard !name.isEmpty, !name.contains("\"") else { return nil }
                    names.append(name)
                }
                categories = names.count
                xRange = nil
                output.append("x-axis" + quoted(m[1] + m[2]) + " [\(names.joined(separator: ", "))]")
            } else if let m = match(#"^([xy])-axis(?:\s+\#(title))?\s+([^\s"]+)\s*-->\s*([^\s"]+)$"#, line) {
                guard let r = range(m[4], m[5]) else { return nil }
                let lo = number(m[4])!, hi = number(m[5])!
                if m[1] == "y" { valueRange = (lo, hi) } else { xRange = (lo, hi); categories = nil }
                output.append("\(m[1])-axis" + quoted(m[2] + m[3]) + " \(r)")
            } else if let m = match(#"^y-axis\s+\#(title)$"#, line) {
                // An empty title draws nothing, and a bare `y-axis` would not pass again.
                if !(m[1] + m[2]).isEmpty { output.append("y-axis" + quoted(m[1] + m[2])) }
            } else if let m = match(#"^(bar|line)\s*\[([^\[\]]+)\]$"#, line) {
                let values = m[2].split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                guard values.allSatisfy({ number($0) != nil }) else { return nil }
                plotted += values.compactMap(number)
                lengths.append(values.count)
                points += values.count
                output.append("\(m[1]) [\(values.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ", "))]")
            } else {
                return nil
            }
        }
        // Values past the last category are silently dropped by the library; without categories
        // the first series sets the count.
        guard let first = lengths.first, points <= maxRows, lengths.allSatisfy({ $0 <= (categories ?? first) }) else { return nil }
        // Values outside an explicit range are drawn across the title, legend and labels.
        if let valueRange, !plotted.allSatisfy({ $0 >= valueRange.lo && $0 <= valueRange.hi }) { return nil }
        // Category labels derived from a numeric x range must stay distinct.
        if categories == nil, let xRange, first > 1 {
            let step = (xRange.hi - xRange.lo) / Double(first - 1)
            let labels = (0..<first).map { tickLabel(xRange.lo + step * Double($0)) }
            guard Set(labels).count == labels.count else { return nil }
        }

        // Without a y-axis range the library derives one from the data, like this.
        if valueRange == nil, let lo = plotted.min(), let hi = plotted.max() {
            let span = hi == lo ? 1 : hi - lo
            let padded = lo - span * 0.1
            valueRange = (padded > 0 && padded < span * 0.5 ? 0 : padded, hi + span * 0.1)
        }
        guard let valueRange, hasReadableTicks(valueRange.lo, valueRange.hi) else { return nil }
        return output
    }

    /// Whether the library's value axis (about 6 ticks) works for this range. Stricter than 2.0.0
    /// needs: before it, a very small interval made the tick loop spin forever, and a merely small
    /// one repeated labels.
    private static func hasReadableTicks(_ lo: Double, _ hi: Double) -> Bool {
        let interval = (hi - lo) / 6
        // It rounds to 1, 2, 5 or 10 times a power of ten: 0.7 up becomes 1, 0.07 up becomes 0.1.
        return interval > 0.7 || (interval > 0.07 && max(abs(lo), abs(hi)) <= 10)
    }

    /// Coarser than the library's labels, which get as many decimals as it takes to tell them apart,
    /// so a range that passes here is always readable.
    private static func tickLabel(_ v: Double) -> String {
        if v == v.rounded() && abs(v) < 1e15 { return String(Int(v)) }
        return abs(v) < 10 ? String(format: "%.1f", v) : String(format: "%.0f", v)
    }

    private static func quoted(_ title: String) -> String { title.isEmpty ? "" : " \"\(title)\"" }

    // MARK: - Labels and styles

    /// Strips Markdown-string backticks and simple formatting, then rejects anything the library
    /// would show as markup, cut short, or misread. Quotes are kept (the library removes them).
    /// `markdown`: the library turns `**x**`, `*x*` and `~~x~~` into tags it then draws literally
    /// (everywhere except sequence diagrams), so those are rejected unless inside a Mermaid
    /// markdown string, which is unwrapped to plain text.
    static func cleanLabel(_ raw: String, forbidden: String = "\"", markdown: Bool = true) -> String? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        let quoted = text.count >= 2 && text.hasPrefix("\"") && text.hasSuffix("\"")
        if quoted { text = String(text.dropFirst().dropLast()) }
        guard !text.contains(where: (quoted ? "\"" : forbidden).contains), !text.contains("|") || !forbidden.contains("|")
        else { return nil }
        if markdown, quoted, text.count >= 2, text.hasPrefix("`"), text.hasSuffix("`") {
            text = String(text.dropFirst().dropLast())
                .replacingOccurrences(of: #"\*\*(.+?)\*\*"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: #"\*([^*]+?)\*"#, with: "$1", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: #"(?i)</?(b|strong|i|em|u|s|del)\s*>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty, !text.contains("fa:fa-"),
              !markdown || !text.contains("`") && match(#"\*\*.+?\*\*|\*[^\s*](?:[^*]*[^\s*])?\*|~~.+?~~"#, text) == nil,
              match(#"(?i)<(?!/?(br|sub|sup|small|mark)\b)[a-z/!]"#, text) == nil
        else { return nil }
        return quoted ? "\"\(text)\"" : text
    }

    /// Normalises colours to the 6/8-digit hex the library reads (it draws anything else black),
    /// drops properties it cannot express, and adds a readable text colour to fills that lack one.
    static func styleProperties(_ raw: String, addTextColor: Bool) -> String? {
        var properties: [(String, String)] = []
        var unreadable = false
        var depth = 0
        var current = ""
        for ch in raw + "," {
            if ch == "(" { depth += 1 } else if ch == ")" { depth -= 1 }
            if ch == ",", depth == 0 {
                let parts = current.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                current = ""
                guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { continue }
                if ["fill", "stroke", "color"].contains(parts[0]) {
                    if let hex = hexColor(parts[1]) { properties.append((parts[0], hex)) } else { unreadable = unreadable || parts[0] != "stroke" }
                } else if !parts[1].contains(where: "(),".contains) {
                    properties.append((parts[0], parts[1]))
                }
            } else {
                current.append(ch)
            }
        }
        // A fill or text colour we cannot express would leave the other one unreadable: drop both.
        if unreadable { properties.removeAll { $0.0 == "fill" || $0.0 == "color" } }
        guard depth == 0 else { return nil }
        if addTextColor, let fill = properties.first(where: { $0.0 == "fill" })?.1, !properties.contains(where: { $0.0 == "color" }) {
            properties.append(("color", luminance(fill) > 0.179 ? "#000000" : "#ffffff"))
        }
        return properties.map { "\($0.0):\($0.1)" }.joined(separator: ",")
    }

    static func hexColor(_ value: String) -> String? {
        if let m = match(#"^#([0-9a-fA-F]{3,4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$"#, value) {
            let digits = m[1]
            return "#" + (digits.count <= 4 ? digits.map { "\($0)\($0)" }.joined() : digits).lowercased()
        }
        if let m = match(#"^rgba?\(\s*(\d{1,3})\s*,\s*(\d{1,3})\s*,\s*(\d{1,3})\s*(?:,\s*([\d.]+)\s*)?\)$"#, value) {
            let rgb = m[1...3].compactMap { Int($0) }
            guard rgb.count == 3, rgb.allSatisfy({ $0 <= 255 }) else { return nil }
            var hex = rgb.map { String(format: "%02x", $0) }.joined()
            if !m[4].isEmpty {
                guard let alpha = Double(m[4]), alpha <= 1 else { return nil }
                hex += String(format: "%02x", Int((alpha * 255).rounded()))
            }
            return "#" + hex
        }
        return nil
    }

    private static func luminance(_ hex: String) -> Double {
        let value = Int(hex.dropFirst().prefix(6), radix: 16) ?? 0
        let channels = [value >> 16 & 0xFF, value >> 8 & 0xFF, value & 0xFF].map { (c: Int) -> Double in
            let s = Double(c) / 255
            return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
    }

    // MARK: - Helpers

    private static func idList(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: NSRegularExpression] = [:]

    /// Whole-match and capture groups ("" for groups that did not take part), or nil.
    static func match(_ pattern: String, _ text: String) -> [String]? {
        cacheLock.lock()
        let regex = cache[pattern] ?? {
            let compiled = try! NSRegularExpression(pattern: pattern)
            cache[pattern] = compiled
            return compiled
        }()
        cacheLock.unlock()
        let ns = text as NSString
        guard let result = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<result.numberOfRanges).map {
            let range = result.range(at: $0)
            return range.location == NSNotFound ? "" : ns.substring(with: range)
        }
    }
}
