//
//  KnowledgeMapView.swift
//  Hootz
//
//  Knowledge Map: a local, deterministic two-dimensional projection of the
//  links already stored in meetings and notes, plus an explicitly confirmed
//  suggestion surface in the accessible List.
//
//  Data contract:
//  * Stored edges are authoritative and live in two places: `NoteRecord.links`
//    ([MemoryLink]) and, for meeting↔meeting confirmations only, the optional
//    `MeetingRecord.linkedMeetingIDs`. Rendering never writes links; only the
//    explicit Confirm action calls the parent's typed callback.
//  * Suggested relationships are deterministic local derivations from shared
//    distinctive terms in stored titles, bodies, summaries, and excerpts.
//    They are not stored edges and never appear on the canvas; the List shows
//    the evidence and requires an explicit Confirm. Dismissal stores only an
//    unordered pair key in MeetingStore, so regeneration cannot resurrect it.
//  * Projection rules: links that target a missing record (dangling) or the
//    record itself (self) are dropped; duplicate links are deduplicated; a
//    stored A→B plus B→A pair is drawn once as a reciprocal edge. Because
//    the view is a pure projection, deleting a note or meeting in the parent
//    removes its node and its links on the next update.
//  * Node identity is stable: "note:<uuid>" / "meeting:<uuid>", derived from
//    the record's kind and UUID, never from titles or array positions.
//
//  Omi architecture parity (docs/omi-parity.md "Knowledge graph" row, and
//  upstream app/docs/mind-map-recovery.md at the pinned commit):
//  * Bounded visible neighborhood: the canvas shows the focus record's
//    two-link neighborhood, capped at 60 visible nodes (Omi's mobile canvas
//    keeps a 200-entity bound; this prototype stays under it for a narrow
//    iPhone). Truncation is reported, never hidden.
//  * Graph separate from usable accessible list: the canvas is the visual
//    surface; a separate List mode is the guaranteed-accessible catalog of
//    every stored record. Unsupported (link-less) records stay readable
//    there without synthesized nodes or edges, like Omi's catalog records.
//  * Isolated roots remain browsable: they can be chosen as the focus, they
//    appear in the List, and tapping opens their record.
//  * Projection-first: refresh/re-render never mutates meetings, notes, or
//    links. Only an explicit Confirm or Dismiss button calls the parent.
//  * The layout is deterministic (radial rings, no force simulation) and the
//    initial view fits the viewport, so identical data renders identically.
//
//  Build 40 (presentation only): the map joins the indigo field notebook —
//  shared page header, paper composer-style controls, canvas page, and node
//  tones drawn from the shared palette (notes on the accent wash with the
//  indigo icon, meetings on paper with ink icons, focus ring in the
//  accent). The projection, suggestion engine, layout math, callbacks and
//  self-checks are untouched; rendering still never writes links.
//
//  Parent integration contract (the Graph tab passes live probe data):
//
//      KnowledgeMapView(
//          meetings: probe.meetings,
//          notes: probe.notes,
//          dismissedSuggestionKeys: probe.dismissedSuggestedRelationshipKeys,
//          onOpenMeeting: { id in /* e.g. libraryPath.append(LibraryRoute(meetingID: id)) */ },
//          onOpenNote: { id in /* e.g. push BetaNoteDetail(noteID: id, probe: probe) */ },
//          onConfirmSuggestion: { suggestion in /* probe.confirmSuggestedRelationship(…) */ },
//          onDismissSuggestion: { suggestion in /* probe.dismissSuggestedRelationship(…) */ }
//      )
//
//  Embed it directly in the parent's NavigationStack (not inside a parent
//  ScrollView): List mode scrolls internally and graph mode fills remaining
//  space. Every callback is typed and defaults to a no-op, so the component
//  also previews standalone. Alternatively the parent can keep its own routes
//  and only pass the callbacks.
//
//  Testing: `KnowledgeGraph.runSelfChecks()` (DEBUG) is the host-side check
//  entry point in the MemorySearch.runSelfChecks() style; it builds
//  fixtures only through the shared public contracts.
//

import Foundation
import SwiftUI

// MARK: - Node identity

/// Stable identity of one graph node: the record kind plus the record UUID.
/// The string form is stable across sessions and renders, and never depends
/// on titles, dates, or array order, so focus state and future persistence
/// can rely on it.
struct KnowledgeNodeID: Hashable, Comparable, Identifiable, Sendable, CustomStringConvertible {
    let kind: MemoryKind
    let recordID: UUID

    init(kind: MemoryKind, recordID: UUID) {
        self.kind = kind
        self.recordID = recordID
    }

    /// The matching node ID for one stored link.
    init(_ link: MemoryLink) {
        self.init(kind: link.kind, recordID: link.id)
    }

    /// Stable key, e.g. "note:47AE74E8-…". Note and meeting are separate
    /// namespaces: the same UUID stored as both kinds is two distinct nodes.
    var id: String { "\(kind.rawValue):\(recordID.uuidString)" }

    var description: String { id }

    /// Total deterministic order used everywhere nodes are sorted.
    static func < (lhs: KnowledgeNodeID, rhs: KnowledgeNodeID) -> Bool {
        lhs.id < rhs.id
    }

    /// Stable unordered-pair key, e.g. "meeting:…|note:…". The same token
    /// format is used by MeetingStore's dismissal list, so a dismissed pair
    /// stays hidden no matter which endpoint the user tapped first.
    static func unorderedPairKey(_ a: KnowledgeNodeID, _ b: KnowledgeNodeID) -> String {
        a.id < b.id ? "\(a.id)|\(b.id)" : "\(b.id)|\(a.id)"
    }

    /// Display name for the kind, matching the note-link rows.
    var kindName: String { kind == .note ? "Note" : "Meeting" }

    /// Row icon for the kind, matching betaLinkDisplay's icons.
    var systemImage: String { kind == .note ? "note.text" : "waveform" }
}

// MARK: - Node

/// One record projected into the map. Pure data; derived counts describe
/// only stored, resolved links.
struct KnowledgeNode: Identifiable, Equatable, Sendable {
    let id: KnowledgeNodeID
    let title: String
    /// Note `modifiedAt` or meeting `createdAt`; display and tie-breaking.
    let timestamp: Date
    /// Distinct stored outgoing links that resolve to existing records.
    /// Both notes and meetings can originate links in the stored model.
    let outgoingCount: Int
    /// Distinct incoming stored links from other records (backlinks).
    let backlinkCount: Int
    /// Distinct neighbors over the undirected view of stored links
    /// (outgoing plus backlinks). Isolated means degree zero.
    let degree: Int

    var isIsolated: Bool { degree == 0 }
}

// MARK: - Edge

/// One deduplicated graph edge. `source` is the stored-link origin (a note,
/// or a meeting for meeting↔meeting links) and `target` the linked record,
/// so the stored direction stays visible; `isReciprocal` marks a stored pair
/// in both directions.
struct KnowledgeEdge: Identifiable, Hashable, Sendable {
    let source: KnowledgeNodeID
    let target: KnowledgeNodeID
    let isReciprocal: Bool

    /// Canonical direction-independent identity, so a stored A→B plus B→A
    /// collapses into one edge and exact duplicates deduplicate.
    var id: String {
        let a = source.id
        let b = target.id
        return a < b ? "\(a)|\(b)" : "\(b)|\(a)"
    }

    func connects(_ node: KnowledgeNodeID) -> Bool {
        source == node || target == node
    }

    func otherEnd(from node: KnowledgeNodeID) -> KnowledgeNodeID? {
        if source == node { return target }
        if target == node { return source }
        return nil
    }
}

/// One stored directed link, internal to this file. The source is a note or
/// a meeting; the target may be either kind.
private struct KnowledgeDirectedLink: Hashable {
    let source: KnowledgeNodeID
    let target: KnowledgeNodeID
}

// MARK: - Suggested relationships

/// One record cited by a suggested relationship, with a short verbatim
/// snippet drawn from its own stored title/body/summary/excerpt text.
struct KnowledgeSuggestionRecord: Equatable, Sendable {
    let id: KnowledgeNodeID
    let title: String
    let snippet: String
}

/// A deterministic, local-only suggestion that two stored records may be
/// related because they share distinctive terms. Nothing is stored until the
/// user confirms it; dismissing persists only the unordered pair key in
/// MeetingStore. Suggestions never appear on the graph canvas.
struct KnowledgeRelationshipSuggestion: Identifiable, Equatable, Sendable {
    let first: KnowledgeSuggestionRecord
    let second: KnowledgeSuggestionRecord
    let sharedTerms: [String]

    var id: String { KnowledgeNodeID.unorderedPairKey(first.id, second.id) }

    var sourceID: KnowledgeNodeID { first.id }
    var targetID: KnowledgeNodeID { second.id }
}

/// Deterministic suggestion derivation. It reads only stored text, never the
/// model or the network, and it never mutates a record.
private enum KnowledgeSuggestionEngine {
    static let maximumSuggestions = 20
    static let minimumSharedTerms = 2
    static let minimumTermLength = 4
    static let maximumTermLength = 40
    static let snippetLength = 140

    private struct Document {
        let id: KnowledgeNodeID
        let title: String
        let content: String
        let terms: Set<String>
    }

    static func suggestions(
        meetings: [MeetingRecord],
        notes: [NoteRecord],
        existingEdgeKeys: Set<String>,
        dismissedKeys: Set<String>,
        limit: Int = KnowledgeSuggestionEngine.maximumSuggestions
    ) -> [KnowledgeRelationshipSuggestion] {
        var documents: [Document] = []
        for meeting in meetings {
            if Task.isCancelled { return [] }
            let content = ([meeting.title, meeting.displaySummary ?? ""] + meeting.excerptLines)
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            documents.append(
                Document(
                    id: KnowledgeNodeID(kind: .meeting, recordID: meeting.id),
                    title: meeting.title,
                    content: content,
                    terms: terms(in: content)
                )
            )
        }
        for note in notes {
            if Task.isCancelled { return [] }
            let content = "\(note.title)\n\(note.body)"
            documents.append(
                Document(
                    id: KnowledgeNodeID(kind: .note, recordID: note.id),
                    title: note.title,
                    content: content,
                    terms: terms(in: content)
                )
            )
        }
        // One document per stable node identity, matching the graph's node
        // catalog even if a store ever contains duplicate records.
        var uniqueDocuments: [KnowledgeNodeID: Document] = [:]
        for document in documents {
            uniqueDocuments[document.id] = document
        }
        documents = uniqueDocuments.values.sorted { $0.id < $1.id }

        // Document frequency removes terms that are too common to be
        // distinctive (for example a word repeated in most records).
        var documentFrequency: [String: Int] = [:]
        for document in documents {
            for term in document.terms {
                documentFrequency[term, default: 0] += 1
            }
        }
        let maximumDocumentFrequency = max(
            2,
            Int((Double(documents.count) * 0.2).rounded(.up))
        )

        let distinctiveTerms = Set(documentFrequency.compactMap { term, frequency in
            frequency <= maximumDocumentFrequency ? term : nil
        })
        var postings: [String: [Int]] = [:]
        for (index, document) in documents.enumerated() {
            for term in document.terms where distinctiveTerms.contains(term) {
                postings[term, default: []].append(index)
            }
        }

        var candidates: [(first: Int, second: Int, key: String, shared: [String])] = []
        for (first, document) in documents.enumerated() {
            if Task.isCancelled { return [] }
            var sharedByDocument: [Int: [String]] = [:]
            for term in document.terms {
                for second in postings[term] ?? [] where second > first {
                    sharedByDocument[second, default: []].append(term)
                }
            }
            for (second, shared) in sharedByDocument where shared.count >= minimumSharedTerms {
                let key = KnowledgeNodeID.unorderedPairKey(document.id, documents[second].id)
                guard !existingEdgeKeys.contains(key), !dismissedKeys.contains(key) else { continue }
                candidates.append((first, second, key, shared))
            }
        }
        candidates.sort { lhs, rhs in
            if lhs.shared.count != rhs.shared.count { return lhs.shared.count > rhs.shared.count }
            return lhs.key < rhs.key
        }
        return candidates.prefix(max(0, limit)).map { candidate in
            let shared = candidate.shared.sorted()
            func suggestionRecord(for document: Document) -> KnowledgeSuggestionRecord {
                KnowledgeSuggestionRecord(
                    id: document.id,
                    title: document.title,
                    snippet: snippet(in: document.content, matching: shared)
                )
            }
            return KnowledgeRelationshipSuggestion(
                first: suggestionRecord(for: documents[candidate.first]),
                second: suggestionRecord(for: documents[candidate.second]),
                sharedTerms: shared
            )
        }
    }

    private static func terms(in text: String) -> Set<String> {
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
        return Set(words.compactMap { word -> String? in
            guard word.count >= minimumTermLength,
                  word.count <= maximumTermLength,
                  !word.allSatisfy({ $0.isNumber }),
                  !stopWords.contains(word)
            else { return nil }
            return word
        })
    }

    private static func snippet(in content: String, matching terms: [String]) -> String {
        let flattened = content
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !flattened.isEmpty else { return "No text available." }

        var match: Range<String.Index>?
        for term in terms {
            if let range = flattened.range(of: term, options: [.caseInsensitive]) {
                match = range
                break
            }
        }
        guard let match else {
            return String(flattened.prefix(snippetLength))
        }

        let start = flattened.index(
            match.lowerBound,
            offsetBy: -50,
            limitedBy: flattened.startIndex
        ) ?? flattened.startIndex
        let end = flattened.index(
            match.upperBound,
            offsetBy: 90,
            limitedBy: flattened.endIndex
        ) ?? flattened.endIndex
        var text = String(flattened[start..<end])
        if start != flattened.startIndex { text = "…" + text }
        if end != flattened.endIndex { text += "…" }
        return text
    }

    private static let stopWords: Set<String> = [
        "about", "after", "again", "against", "almost", "although", "always",
        "among", "another", "because", "been", "before", "being", "between",
        "both", "cannot", "could", "does", "doing", "done", "down", "during",
        "each", "even", "ever", "from", "further", "have", "having", "here",
        "hers", "herself", "himself", "into", "itself", "just", "like", "made",
        "make", "many", "meeting", "meetings", "might", "more", "most", "much",
        "must", "need", "needs", "never", "next", "note", "notes", "only",
        "other", "ours", "ourselves", "over", "record", "records", "same",
        "said", "says", "should", "some", "such", "summary", "take", "takes",
        "than", "that", "the", "their", "theirs", "them", "themselves", "then",
        "there", "these", "they", "thing", "things", "this", "those", "through",
        "today", "transcript", "transcripts", "under", "until", "used", "user",
        "users", "using", "very", "were", "what", "when", "where", "which",
        "while", "will", "with", "would", "your", "yours", "yourself",
        "yourselves"
    ]
}

// MARK: - Graph

/// The full read-only projection of every stored meeting and note plus the
/// links between them. Building is pure and deterministic: the same records
/// in any array order produce an equal graph, and no record is ever mutated.
struct KnowledgeGraph: Equatable, Sendable {
    /// Bounded-neighborhood defaults. Depth 2 keeps the visible graph small
    /// and legible on a narrow iPhone; the 60-node cap stays far under Omi
    /// mobile's 200-entity canvas bound and is reported, never hidden.
    static let neighborhoodDepthDefault = 2
    static let visibleNodeLimitDefault = 60

    /// Every stored record, sorted by stable node id.
    let nodes: [KnowledgeNode]
    /// Deduplicated edges, sorted by canonical edge id.
    let edges: [KnowledgeEdge]
    /// Undirected adjacency over stored links (outgoing plus reversed
    /// backlinks); each neighbor list is sorted and duplicate-free.
    let neighbors: [KnowledgeNodeID: [KnowledgeNodeID]]
    /// O(1) lookup companion to `nodes`.
    let nodesByID: [KnowledgeNodeID: KnowledgeNode]

    var isEmpty: Bool { nodes.isEmpty }

    init(meetings: [MeetingRecord], notes: [NoteRecord]) {
        // Nodes: every stored record, link-less ones included (the catalog).
        var base: [KnowledgeNodeID: (title: String, timestamp: Date)] = [:]
        for meeting in meetings {
            base[KnowledgeNodeID(kind: .meeting, recordID: meeting.id)] =
                (meeting.title, meeting.createdAt)
        }
        for note in notes {
            base[KnowledgeNodeID(kind: .note, recordID: note.id)] =
                (note.title, note.modifiedAt)
        }

        // Directed stored links, deduplicated; self and dangling dropped.
        // Notes own their links in NoteRecord.links; confirmed meeting↔meeting
        // links live on one meeting's optional linkedMeetingIDs field.
        var directed = Set<KnowledgeDirectedLink>()
        for note in notes {
            let source = KnowledgeNodeID(kind: .note, recordID: note.id)
            for link in note.links {
                let target = KnowledgeNodeID(link)
                guard target != source, base[target] != nil else { continue }
                directed.insert(KnowledgeDirectedLink(source: source, target: target))
            }
        }
        for meeting in meetings {
            let source = KnowledgeNodeID(kind: .meeting, recordID: meeting.id)
            for targetID in meeting.linkedMeetingIDs ?? [] {
                let target = KnowledgeNodeID(kind: .meeting, recordID: targetID)
                guard target != source, base[target] != nil else { continue }
                directed.insert(KnowledgeDirectedLink(source: source, target: target))
            }
        }

        // Deduplicated undirected edges with reciprocity from the stored set.
        // For reciprocal pairs only the ascending orientation is kept (the
        // descending one is skipped), so iteration order of the set cannot
        // affect which direction survives; one-way links keep their stored
        // direction. The directed set already deduplicates exact links, so
        // no extra pair bookkeeping is needed.
        var edges: [KnowledgeEdge] = []
        for link in directed {
            let reciprocal = directed.contains(
                KnowledgeDirectedLink(source: link.target, target: link.source)
            )
            if reciprocal && link.target < link.source {
                continue
            }
            edges.append(
                KnowledgeEdge(
                    source: link.source,
                    target: link.target,
                    isReciprocal: reciprocal
                )
            )
        }
        edges.sort { $0.id < $1.id }

        // Adjacency and per-node counts from the stored links only.
        var neighbors: [KnowledgeNodeID: Set<KnowledgeNodeID>] = [:]
        var outgoing: [KnowledgeNodeID: Int] = [:]
        var backlinks: [KnowledgeNodeID: Int] = [:]
        for link in directed {
            outgoing[link.source, default: 0] += 1
            backlinks[link.target, default: 0] += 1
            neighbors[link.source, default: []].insert(link.target)
            neighbors[link.target, default: []].insert(link.source)
        }

        var nodesByID: [KnowledgeNodeID: KnowledgeNode] = [:]
        for (id, record) in base {
            nodesByID[id] = KnowledgeNode(
                id: id,
                title: record.title,
                timestamp: record.timestamp,
                outgoingCount: outgoing[id] ?? 0,
                backlinkCount: backlinks[id] ?? 0,
                degree: neighbors[id]?.count ?? 0
            )
        }

        self.nodes = nodesByID.values.sorted { $0.id < $1.id }
        self.edges = edges
        self.neighbors = neighbors.mapValues { $0.sorted() }
        self.nodesByID = nodesByID
    }

    init() {
        self.init(meetings: [], notes: [])
    }

    func node(_ id: KnowledgeNodeID) -> KnowledgeNode? {
        nodesByID[id]
    }

    /// The deterministic default focus. Ranking: most distinct connections
    /// first; ties toward the more referenced (backlinks), then the most
    /// recent, then the smallest stable id — a total order, so the choice
    /// never depends on array order or hash iteration.
    var defaultRoot: KnowledgeNodeID? {
        guard let first = nodes.first else { return nil }
        return nodes.dropFirst().reduce(first) { best, candidate in
            Self.rankedHigher(candidate, best) ? candidate : best
        }.id
    }

    private static func rankedHigher(_ a: KnowledgeNode, _ b: KnowledgeNode) -> Bool {
        if a.degree != b.degree { return a.degree > b.degree }
        if a.backlinkCount != b.backlinkCount { return a.backlinkCount > b.backlinkCount }
        if a.timestamp != b.timestamp { return a.timestamp > b.timestamp }
        return a.id < b.id
    }

    /// The bounded visible neighborhood of one focus record: breadth-first
    /// over the undirected adjacency (stored links plus their reversals),
    /// ring by ring, neighbors visited in stable-id order. Returns nil when
    /// the root is not in the graph, so a stale focus degrades to the
    /// default instead of drawing a dangling node.
    func neighborhood(
        of root: KnowledgeNodeID,
        depth: Int = KnowledgeGraph.neighborhoodDepthDefault,
        nodeLimit: Int = KnowledgeGraph.visibleNodeLimitDefault
    ) -> KnowledgeNeighborhood? {
        guard nodesByID[root] != nil else { return nil }
        let effectiveDepth = max(0, depth)
        let limit = max(1, nodeLimit)

        // Full deterministic BFS to the depth bound (arrival order: ring,
        // then discovery order, which follows sorted neighbor lists).
        var arrival: [KnowledgeNodeID] = [root]
        var depthMap: [KnowledgeNodeID: Int] = [root: 0]
        var parentMap: [KnowledgeNodeID: KnowledgeNodeID] = [root: root]
        var ring = [root]
        var ringIndex = 0
        while ringIndex < effectiveDepth {
            var next: [KnowledgeNodeID] = []
            var nextSeen = Set<KnowledgeNodeID>()
            for node in ring {
                for neighbor in neighbors[node] ?? [] {
                    guard depthMap[neighbor] == nil,
                          nextSeen.insert(neighbor).inserted else { continue }
                    next.append(neighbor)
                    depthMap[neighbor] = ringIndex + 1
                    parentMap[neighbor] = node
                }
            }
            guard !next.isEmpty else { break }
            arrival.append(contentsOf: next)
            ring = next
            ringIndex += 1
        }

        // Apply the visible-node cap in arrival order, then keep only the
        // edges whose endpoints are both visible.
        let visible = Array(arrival.prefix(limit))
        let visibleSet = Set(visible)
        let visibleEdges = edges.filter {
            visibleSet.contains($0.source) && visibleSet.contains($0.target)
        }

        var visibleDepths: [KnowledgeNodeID: Int] = [:]
        var visibleParents: [KnowledgeNodeID: KnowledgeNodeID] = [:]
        for id in visible {
            visibleDepths[id] = depthMap[id]
            visibleParents[id] = parentMap[id]
        }
        return KnowledgeNeighborhood(
            root: root,
            nodes: visible.compactMap { nodesByID[$0] },
            edges: visibleEdges,
            depthByNode: visibleDepths,
            parentByNode: visibleParents,
            truncatedCount: arrival.count - visible.count
        )
    }
}

// MARK: - Neighborhood

/// The bounded visible subgraph around one focus record. `nodes` is in BFS
/// arrival order (distance first, then deterministic discovery order).
struct KnowledgeNeighborhood: Equatable, Sendable {
    let root: KnowledgeNodeID
    let nodes: [KnowledgeNode]
    /// Edges between visible nodes only, in canonical order.
    let edges: [KnowledgeEdge]
    /// Distance in stored links from the root (root = 0), visible nodes only.
    let depthByNode: [KnowledgeNodeID: Int]
    /// The node whose neighbor scan discovered each node; the root maps to
    /// itself. Used to cluster the layout, never to alter data.
    let parentByNode: [KnowledgeNodeID: KnowledgeNodeID]
    /// Records reachable within the depth bound but omitted by the node cap.
    let truncatedCount: Int

    var visibleNodeIDs: [KnowledgeNodeID] { nodes.map(\.id) }

    var isComplete: Bool { truncatedCount == 0 }
}

// MARK: - Layout

/// Deterministic radial layout: the focus record at the center, its direct
/// connections on ring 1, two-link connections on ring 2 (and so on for
/// deeper neighborhoods). Ring 1 spreads evenly starting at the top; outer
/// rings cluster children around their BFS parent's angle. No simulation,
/// no randomness: identical input produces identical positions.
enum KnowledgeMapLayout {
    /// Distance between ring centers, in graph points.
    static let ringRadius: CGFloat = 130
    /// Angular spacing between same-parent children on outer rings (radians).
    static let childSpacing: Double = 0.55
    /// Node circle radii by depth: root, ring 1, outer rings.
    static let rootRadius: CGFloat = 21
    static let innerRadius: CGFloat = 15
    static let outerRadius: CGFloat = 12
    /// Half the reserved label width (labels sit under the circles).
    static let labelHalfWidth: CGFloat = 46
    /// Extra height under a circle reserved for its label.
    static let labelMargin: CGFloat = 16

    struct Result: Equatable {
        let positions: [KnowledgeNodeID: CGPoint]
        /// Union of every node's drawn extent; the view fits this to the
        /// viewport on first display.
        let contentBounds: CGRect
    }

    static func nodeRadius(depth: Int) -> CGFloat {
        if depth <= 0 { return rootRadius }
        if depth == 1 { return innerRadius }
        return outerRadius
    }

    /// The drawn extent of one node: circle plus reserved label space.
    static func nodeRect(position: CGPoint, radius: CGFloat) -> CGRect {
        CGRect(
            x: position.x - radius - labelHalfWidth,
            y: position.y - radius,
            width: 2 * (radius + labelHalfWidth),
            height: 2 * radius + labelMargin
        )
    }

    static func layout(
        root: KnowledgeNodeID,
        nodes: [KnowledgeNodeID],
        depthByNode: [KnowledgeNodeID: Int],
        parentByNode: [KnowledgeNodeID: KnowledgeNodeID]
    ) -> Result {
        var positions: [KnowledgeNodeID: CGPoint] = [root: .zero]
        var angles: [KnowledgeNodeID: Double] = [root: -Double.pi / 2]
        let maxDepth = depthByNode.values.max() ?? 0

        if maxDepth >= 1 {
            for ring in 1...maxDepth {
                let members = nodes.filter { depthByNode[$0] == ring }
                guard !members.isEmpty else { continue }

                if ring == 1 {
                    // Even spread around the circle, top first, stable order.
                    let sorted = members.sorted { $0 < $1 }
                    let count = Double(sorted.count)
                    for (index, id) in sorted.enumerated() {
                        angles[id] = -Double.pi / 2 + 2 * Double.pi * Double(index) / count
                    }
                } else {
                    // Cluster children around each parent's angle; groups in
                    // parent-angle order, children in stable-id order.
                    let groups = Dictionary(grouping: members, by: { parentByNode[$0] ?? root })
                    let orderedParents = groups.keys.sorted { lhs, rhs in
                        (angles[lhs] ?? 0, lhs) < (angles[rhs] ?? 0, rhs)
                    }
                    for parent in orderedParents {
                        let children = (groups[parent] ?? []).sorted { $0 < $1 }
                        let parentAngle = angles[parent] ?? 0
                        let offset = Double(children.count - 1) / 2 * childSpacing
                        for (index, child) in children.enumerated() {
                            angles[child] = parentAngle - offset + Double(index) * childSpacing
                        }
                    }
                }

                for id in members {
                    let radius = Double(ringRadius) * Double(ring)
                    let angle = angles[id] ?? 0
                    positions[id] = CGPoint(x: radius * cos(angle), y: radius * sin(angle))
                }
            }
        }

        var bounds: CGRect?
        for (id, position) in positions {
            let rect = nodeRect(
                position: position,
                radius: nodeRadius(depth: depthByNode[id] ?? 0)
            )
            bounds = bounds?.union(rect) ?? rect
        }
        return Result(positions: positions, contentBounds: bounds ?? .zero)
    }
}

// MARK: - View

/// The Knowledge Map component: a bounded 2D graph of the stored links
/// around a chosen focus, a guaranteed-accessible List catalog of every
/// record, and a focus picker that includes isolated records. Projection is
/// read-only; opening, confirming a suggestion, and dismissing a suggestion
/// are delegated to the parent through typed callbacks.
struct KnowledgeMapView: View {
    /// Stored records to project. Pure inputs: the view never mutates them,
    /// and deleting a record in the parent updates the map automatically.
    let meetings: [MeetingRecord]
    let notes: [NoteRecord]
    let libraryRevision: UInt64
    /// Pair keys the parent already persisted as dismissed. The engine filters
    /// them on every recompute so a dismissed suggestion never returns.
    let dismissedSuggestionKeys: Set<String>
    /// Optional downstream layer: reconciled occurrences and their supported
    /// relations, already projected by `DownstreamKnowledgeGraph`. Empty by
    /// default, so the existing meeting/note map is unchanged when the parent
    /// passes nothing. Projected read-only in the accessible List as
    /// "Decisions & Tasks" (grouped by state) plus cited relations; the
    /// canvas stays bound to stored meeting/note record links.
    let downstreamNodes: [DownstreamGraphNode]
    let downstreamEdges: [DownstreamGraphEdge]

    /// Parent-supplied open handlers, typed by record kind. Defaults are
    /// no-ops so the component also runs standalone; the Graph tab supplies
    /// the real navigation (see the header integration contract).
    var onOpenMeeting: (UUID) -> Void
    var onOpenNote: (UUID) -> Void
    /// Explicit user actions. The view never writes a link by itself; these
    /// callbacks are invoked only from the Confirm and Dismiss buttons.
    var onConfirmSuggestion: (KnowledgeRelationshipSuggestion) -> Void
    var onDismissSuggestion: (KnowledgeRelationshipSuggestion) -> Void

    @State private var mode: KnowledgeViewMode = .graph
    /// nil = use the deterministic default root. A focus that later dangles
    /// (record deleted) silently falls back to the default — never a
    /// dangling node.
    @State private var focus: KnowledgeNodeID?
    @State private var projection: Projection?

    private struct Request: Equatable, Sendable {
        let revision: UInt64
        let dismissed: Set<String>
    }

    private struct Projection: Sendable {
        let request: Request
        let graph: KnowledgeGraph
        let suggestions: [KnowledgeRelationshipSuggestion]
    }

    init(
        meetings: [MeetingRecord],
        notes: [NoteRecord],
        libraryRevision: UInt64,
        dismissedSuggestionKeys: Set<String> = [],
        downstreamNodes: [DownstreamGraphNode] = [],
        downstreamEdges: [DownstreamGraphEdge] = [],
        onOpenMeeting: @escaping (UUID) -> Void = { _ in },
        onOpenNote: @escaping (UUID) -> Void = { _ in },
        onConfirmSuggestion: @escaping (KnowledgeRelationshipSuggestion) -> Void = { _ in },
        onDismissSuggestion: @escaping (KnowledgeRelationshipSuggestion) -> Void = { _ in }
    ) {
        self.meetings = meetings
        self.notes = notes
        self.libraryRevision = libraryRevision
        self.dismissedSuggestionKeys = dismissedSuggestionKeys
        self.downstreamNodes = downstreamNodes
        self.downstreamEdges = downstreamEdges
        self.onOpenMeeting = onOpenMeeting
        self.onOpenNote = onOpenNote
        self.onConfirmSuggestion = onConfirmSuggestion
        self.onDismissSuggestion = onDismissSuggestion
    }

    private var request: Request {
        Request(revision: libraryRevision, dismissed: dismissedSuggestionKeys)
    }

    private var currentProjection: Projection? {
        guard projection?.request == request else { return nil }
        return projection
    }

    @MainActor
    private func loadProjection(_ request: Request) async {
        let meetings = meetings
        let notes = notes
        let worker = Task.detached(priority: .userInitiated) {
            let graph = KnowledgeGraph(meetings: meetings, notes: notes)
            let suggestions = KnowledgeSuggestionEngine.suggestions(
                meetings: meetings,
                notes: notes,
                existingEdgeKeys: Set(graph.edges.map(\.id)),
                dismissedKeys: request.dismissed
            )
            return Projection(request: request, graph: graph, suggestions: suggestions)
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled, self.request == request else { return }
        projection = result
    }

    private var graph: KnowledgeGraph {
        currentProjection?.graph ?? KnowledgeGraph()
    }

    private var suggestions: [KnowledgeRelationshipSuggestion] {
        currentProjection?.suggestions ?? []
    }

    private var effectiveRoot: KnowledgeNodeID? {
        if let focus, graph.nodesByID[focus] != nil { return focus }
        return graph.defaultRoot
    }

    private var effectiveRootNode: KnowledgeNode? {
        effectiveRoot.flatMap { graph.nodesByID[$0] }
    }

    private var currentNeighborhood: KnowledgeNeighborhood? {
        effectiveRoot.flatMap { graph.neighborhood(of: $0) }
    }

    var body: some View {
        let request = request
        Group {
            if currentProjection == nil {
                ProgressView("Loading map…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if graph.isEmpty && downstreamNodes.isEmpty {
                emptyState
            } else {
                VStack(spacing: 10) {
                    pageHeader
                    controls
                    content
                    if let footnote, mode == .graph {
                        Text(footnote)
                            .font(.caption2)
                            .foregroundStyle(PopiStyle.secondaryInk)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 8)
            }
        }
        .background(PopiStyle.canvas)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: request) {
            if currentProjection == nil { await loadProjection(request) }
        }
    }

    /// Shared page heading; the parent's navigation bar keeps the short
    /// "Map" title inline above it.
    private var pageHeader: some View {
        HootzPageHeader(
            kicker: "Library tools",
            title: "Knowledge map",
            subtitle: "The links saved in your notes and meetings, around one focus record.",
            symbol: "point.3.connected.trianglepath.dotted"
        )
    }

    private var controls: some View {
        VStack(spacing: 8) {
            Picker("View mode", selection: $mode) {
                Text("Graph").tag(KnowledgeViewMode.graph)
                Text("List").tag(KnowledgeViewMode.list)
            }
            .pickerStyle(.segmented)

            if !graph.isEmpty {
                focusMenu
            }
        }
    }

    /// Every record can become the focus, including isolated ones; the
    /// current selection is check-marked and echoed in the menu label.
    private var focusMenu: some View {
        Menu {
            let options = focusOptions
            if !options.notes.isEmpty {
                Section("Notes") {
                    focusButtons(for: options.notes)
                }
            }
            if !options.meetings.isEmpty {
                Section("Meetings") {
                    focusButtons(for: options.meetings)
                }
            }
        } label: {
            HStack(spacing: 8) {
                Label("Focus", systemImage: "scope")
                    .foregroundStyle(PopiStyle.ink)
                Spacer(minLength: 8)
                Text(effectiveRootNode?.title ?? "None")
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .lineLimit(1)
            }
            .frame(minHeight: 44)
            .padding(.horizontal, 12)
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(PopiStyle.rule)
            }
        }
        .accessibilityLabel("Focus record: \(effectiveRootNode?.title ?? "none")")
        .accessibilityHint("Chooses which record the map is centered on.")
    }

    @ViewBuilder
    private func focusButtons(for options: [KnowledgeNode]) -> some View {
        ForEach(options) { node in
            Button {
                setFocus(node.id)
            } label: {
                if node.id == effectiveRoot {
                    Label(node.title, systemImage: "checkmark")
                } else {
                    Text(node.title)
                }
            }
        }
    }

    /// Focus-menu records: most recent first, then stable id — deterministic.
    private var focusOptions: (notes: [KnowledgeNode], meetings: [KnowledgeNode]) {
        let sorted = graph.nodes.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
            return lhs.id < rhs.id
        }
        return (
            notes: sorted.filter { $0.id.kind == .note },
            meetings: sorted.filter { $0.id.kind == .meeting }
        )
    }

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .graph:
            if let neighborhood = currentNeighborhood {
                KnowledgeGraphCanvasView(
                    neighborhood: neighborhood,
                    onOpen: { open($0) },
                    onFocus: { setFocus($0) }
                )
            } else if !downstreamNodes.isEmpty {
                downstreamOnlyList
            } else {
                emptyState
            }
        case .list:
            KnowledgeMapListView(
                graph: graph,
                neighborhood: currentNeighborhood,
                suggestions: suggestions,
                downstreamNodes: downstreamNodes,
                downstreamEdges: downstreamEdges,
                onOpen: { open($0) },
                onFocus: { setFocus($0) },
                onConfirmSuggestion: onConfirmSuggestion,
                onDismissSuggestion: onDismissSuggestion
            )
        }
    }

    /// Downstream-only fallback when there are no stored meeting/note records
    /// to draw: the same accessible "Decisions & Tasks" catalog the List mode
    /// shows, so the overlay never hides reachable content behind an empty
    /// canvas.
    private var downstreamOnlyList: some View {
        List {
            knowledgeDownstreamSections(nodes: downstreamNodes, edges: downstreamEdges)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(PopiStyle.canvas)
    }

    /// One-line status under the graph: bounded neighborhood, truncation,
    /// or the no-links-yet state — always stating what the view omits.
    private var footnote: String? {
        guard let neighborhood = currentNeighborhood else { return nil }
        var lines: [String] = []
        if graph.edges.isEmpty {
            lines.append("No saved links yet.")
        } else if !neighborhood.isComplete {
            lines.append("Some links are hidden. Open List to see all records.")
        }
        if !suggestions.isEmpty {
            let count = suggestions.count
            lines.append("\(count) suggested \(count == 1 ? "link" : "links") in List.")
        }
        if !downstreamNodes.isEmpty {
            let count = downstreamNodes.count
            lines.append("\(count) decision\(count == 1 ? "" : "s") & task\(count == 1 ? "" : "s") in List.")
        }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("Nothing to map yet", systemImage: "point.3.connected.trianglepath.dotted")
        } description: {
            Text("Add a conversation or a note.")
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    private func open(_ id: KnowledgeNodeID) {
        switch id.kind {
        case .meeting:
            onOpenMeeting(id.recordID)
        case .note:
            onOpenNote(id.recordID)
        }
    }

    private func setFocus(_ id: KnowledgeNodeID) {
        guard focus != id else { return }
        focus = id
        // Re-centering starts from the fitted view: the canvas resets its
        // own zoom/pan when its neighborhood root changes, so the new root
        // lands centered without any hidden state handoff.
    }
}

private enum KnowledgeViewMode: Hashable {
    case graph
    case list
}

// MARK: - Graph canvas

/// The bounded 2D surface: edges drawn in a Canvas (arrowheads mark stored
/// direction; reciprocal pairs get both), nodes as buttons positioned by the
/// deterministic layout. Zoom and pan are clamped so the map can never be
/// lost off-screen, and the initial view fits the viewport.
private struct KnowledgeGraphCanvasView: View {
    let neighborhood: KnowledgeNeighborhood
    let onOpen: (KnowledgeNodeID) -> Void
    let onFocus: (KnowledgeNodeID) -> Void

    @State private var zoom: CGFloat = 1
    @State private var steadyZoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var steadyPan: CGSize = .zero

    private static let zoomRange: ClosedRange<CGFloat> = 0.5...4

    private var layoutResult: KnowledgeMapLayout.Result {
        KnowledgeMapLayout.layout(
            root: neighborhood.root,
            nodes: neighborhood.visibleNodeIDs,
            depthByNode: neighborhood.depthByNode,
            parentByNode: neighborhood.parentByNode
        )
    }

    var body: some View {
        let result = layoutResult
        GeometryReader { geo in
            let fit = Self.fitScale(for: result.contentBounds, in: geo.size)
            let scale = fit * zoom
            ZStack {
                Canvas { context, size in
                    Self.drawEdges(
                        into: &context,
                        neighborhood: neighborhood,
                        positions: result.positions,
                        scale: scale,
                        offset: pan,
                        size: size
                    )
                }
                .accessibilityHidden(true)

                ForEach(neighborhood.nodes) { node in
                    KnowledgeNodeButton(
                        node: node,
                        depth: neighborhood.depthByNode[node.id] ?? 0,
                        isRoot: node.id == neighborhood.root,
                        action: { onOpen(node.id) },
                        focusAction: { onFocus(node.id) }
                    )
                    .position(
                        Self.transformed(
                            result.positions[node.id] ?? .zero,
                            scale: scale,
                            offset: pan,
                            in: geo.size
                        )
                    )
                }
            }
            .contentShape(Rectangle())
            .gesture(panGesture(in: geo.size))
            .simultaneousGesture(zoomGesture)
        }
        .frame(minHeight: 340)
        .overlay(alignment: .bottomTrailing) {
            if zoom != 1 || pan != .zero {
                resetButton
            }
        }
        // A new focus refits the map: reset the transform so the new root
        // starts centered at the fitted zoom.
        .onChange(of: neighborhood.root) { _, _ in
            resetTransformLocally()
        }
    }

    private var resetButton: some View {
        Button {
            resetTransformLocally()
        } label: {
            Label("Reset View", systemImage: "arrow.counterclockwise")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("Reset map view")
        .padding(8)
    }

    private func resetTransformLocally() {
        zoom = 1
        steadyZoom = 1
        pan = .zero
        steadyPan = .zero
    }

    private func panGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                pan = Self.clampedPan(
                    CGSize(
                        width: steadyPan.width + value.translation.width,
                        height: steadyPan.height + value.translation.height
                    ),
                    in: size
                )
            }
            .onEnded { _ in
                steadyPan = pan
            }
    }

    private var zoomGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                zoom = Self.clampedZoom(steadyZoom * value)
            }
            .onEnded { _ in
                steadyZoom = zoom
            }
    }

    // MARK: Transform math

    /// Fit scale so the bounded layout fits the viewport on first display.
    static func fitScale(for bounds: CGRect, in size: CGSize) -> CGFloat {
        guard bounds.width > 0, bounds.height > 0,
              size.width > 0, size.height > 0 else { return 1 }
        let fit = min(size.width / bounds.width, size.height / bounds.height) * 0.9
        return min(max(fit, 0.05), 2)
    }

    static func clampedZoom(_ value: CGFloat) -> CGFloat {
        min(max(value, zoomRange.lowerBound), zoomRange.upperBound)
    }

    /// Bounded pan: the focus node stays inside an inset of the viewport.
    static func clampedPan(_ value: CGSize, in size: CGSize) -> CGSize {
        let limitX = max(size.width / 2 - 40, 0)
        let limitY = max(size.height / 2 - 40, 0)
        return CGSize(
            width: min(max(value.width, -limitX), limitX),
            height: min(max(value.height, -limitY), limitY)
        )
    }

    static func transformed(
        _ point: CGPoint,
        scale: CGFloat,
        offset: CGSize,
        in size: CGSize
    ) -> CGPoint {
        CGPoint(
            x: size.width / 2 + point.x * scale + offset.width,
            y: size.height / 2 + point.y * scale + offset.height
        )
    }

    // MARK: Edge drawing

    private static func drawEdges(
        into context: inout GraphicsContext,
        neighborhood: KnowledgeNeighborhood,
        positions: [KnowledgeNodeID: CGPoint],
        scale: CGFloat,
        offset: CGSize,
        size: CGSize
    ) {
        let visible = Set(neighborhood.visibleNodeIDs)
        for edge in neighborhood.edges {
            guard visible.contains(edge.source), visible.contains(edge.target),
                  let a = positions[edge.source], let b = positions[edge.target],
                  a != b else { continue }

            let pa = transformed(a, scale: scale, offset: offset, in: size)
            let pb = transformed(b, scale: scale, offset: offset, in: size)
            let ra = KnowledgeMapLayout.nodeRadius(
                depth: neighborhood.depthByNode[edge.source] ?? 0
            ) * scale
            let rb = KnowledgeMapLayout.nodeRadius(
                depth: neighborhood.depthByNode[edge.target] ?? 0
            ) * scale

            let dx = pb.x - pa.x
            let dy = pb.y - pa.y
            let length = hypot(dx, dy)
            guard length > ra + rb + 2 else { continue }
            let ux = dx / length
            let uy = dy / length
            let start = CGPoint(x: pa.x + ux * (ra + 1), y: pa.y + uy * (ra + 1))
            let end = CGPoint(x: pb.x - ux * (rb + 1), y: pb.y - uy * (rb + 1))

            // Stored direction points from source to target: the arrowhead
            // sits at the target end. A reciprocal stored pair points both ways.
            let isRootEdge = edge.connects(neighborhood.root)
            let color = isRootEdge
                ? KnowledgeMapTheme.rootEdge
                : KnowledgeMapTheme.edge
            let width: CGFloat = isRootEdge ? 2 : 1.5

            var path = Path()
            path.move(to: start)
            path.addLine(to: end)
            context.stroke(path, with: .color(color.opacity(isRootEdge ? 0.75 : 0.45)), lineWidth: width)

            let arrowSize = min(max(5 * scale, 4), 9)
            drawArrow(
                into: &context,
                tip: end,
                ux: ux,
                uy: uy,
                size: arrowSize,
                color: color.opacity(isRootEdge ? 0.85 : 0.6)
            )
            if edge.isReciprocal {
                drawArrow(
                    into: &context,
                    tip: start,
                    ux: -ux,
                    uy: -uy,
                    size: arrowSize,
                    color: color.opacity(isRootEdge ? 0.85 : 0.6)
                )
            }
        }
    }

    private static func drawArrow(
        into context: inout GraphicsContext,
        tip: CGPoint,
        ux: CGFloat,
        uy: CGFloat,
        size: CGFloat,
        color: Color
    ) {
        let back = CGPoint(x: tip.x - ux * size, y: tip.y - uy * size)
        let half = size * 0.55
        var path = Path()
        path.move(to: tip)
        path.addLine(to: CGPoint(x: back.x - uy * half, y: back.y + ux * half))
        path.addLine(to: CGPoint(x: back.x + uy * half, y: back.y - ux * half))
        path.closeSubpath()
        context.fill(path, with: .color(color))
    }
}

// MARK: - Node button

private struct KnowledgeNodeButton: View {
    let node: KnowledgeNode
    let depth: Int
    let isRoot: Bool
    let action: () -> Void
    let focusAction: () -> Void

    private var diameter: CGFloat {
        KnowledgeMapLayout.nodeRadius(depth: depth) * 2
    }

    private var fill: Color {
        node.id.kind == .note ? KnowledgeMapTheme.noteFill : KnowledgeMapTheme.meetingFill
    }

    private var iconColor: Color {
        node.id.kind == .note ? KnowledgeMapTheme.noteIcon : KnowledgeMapTheme.meetingIcon
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                ZStack {
                    if isRoot {
                        Circle()
                            .stroke(KnowledgeMapTheme.rootRing, lineWidth: 2.5)
                            .frame(width: diameter + 9, height: diameter + 9)
                    }
                    Circle()
                        .fill(fill)
                        .frame(width: diameter, height: diameter)
                    if node.id.kind == .meeting {
                        // Paper circles keep a quiet stroke so they read
                        // against the page.
                        Circle()
                            .strokeBorder(KnowledgeMapTheme.nodeStroke, lineWidth: 1)
                            .frame(width: diameter, height: diameter)
                    }
                    Image(systemName: node.id.systemImage)
                        .font(.system(size: max(diameter * 0.38, 9), weight: .semibold))
                        .foregroundStyle(iconColor)
                        .accessibilityHidden(true)
                }
                Text(node.title)
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(width: 92)
                    .foregroundStyle(PopiStyle.ink)
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                focusAction()
            } label: {
                Label("Focus Map Here", systemImage: "scope")
            }
        }
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint("Opens the record.")
    }

    private var accessibilitySummary: String {
        var parts: [String] = ["\(node.id.kindName): \(node.title)"]
        parts.append(
            "\(node.outgoingCount) link\(node.outgoingCount == 1 ? "" : "s"), "
                + "\(node.backlinkCount) backlink\(node.backlinkCount == 1 ? "" : "s")"
        )
        if isRoot {
            parts.append("current focus")
        } else if depth == 1 {
            parts.append("direct connection")
        } else {
            parts.append("\(depth) links away")
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Record list

/// The guaranteed-accessible catalog: the current bounded neighborhood,
/// then every other stored record — isolated ones included, never removed
/// from the list. Rows open records through the parent callbacks; the
/// trailing scope button re-centers the graph.
private struct KnowledgeMapListView: View {
    let graph: KnowledgeGraph
    let neighborhood: KnowledgeNeighborhood?
    let suggestions: [KnowledgeRelationshipSuggestion]
    let downstreamNodes: [DownstreamGraphNode]
    let downstreamEdges: [DownstreamGraphEdge]
    let onOpen: (KnowledgeNodeID) -> Void
    let onFocus: (KnowledgeNodeID) -> Void
    let onConfirmSuggestion: (KnowledgeRelationshipSuggestion) -> Void
    let onDismissSuggestion: (KnowledgeRelationshipSuggestion) -> Void

    private var outsideNodes: [KnowledgeNode] {
        let visible = Set(neighborhood?.visibleNodeIDs ?? [])
        return graph.nodes.filter { !visible.contains($0.id) }
    }

    var body: some View {
        List {
            knowledgeDownstreamSections(nodes: downstreamNodes, edges: downstreamEdges)

            if !suggestions.isEmpty {
                Section {
                    ForEach(suggestions) { suggestion in
                        KnowledgeSuggestionRow(
                            suggestion: suggestion,
                            onConfirm: { onConfirmSuggestion(suggestion) },
                            onDismiss: { onDismissSuggestion(suggestion) }
                        )
                        .listRowBackground(PopiStyle.canvas)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                    }
                } header: {
                    sectionTitle("Suggested Links (\(suggestions.count))")
                } footer: {
                    Text(
                        "Derived on-device from shared distinctive terms in stored "
                            + "text; common words are ignored. Nothing is linked "
                            + "until you confirm. Dismiss keeps this pair hidden on "
                            + "later recomputes."
                    )
                }
            }

            if let neighborhood {
                Section {
                    ForEach(neighborhood.nodes) { node in
                        KnowledgeRecordRow(
                            node: node,
                            depth: neighborhood.depthByNode[node.id] ?? 0,
                            isRoot: node.id == neighborhood.root,
                            onOpen: { onOpen(node.id) },
                            onFocus: { onFocus(node.id) }
                        )
                        .listRowBackground(PopiStyle.canvas)
                    }
                } header: {
                    sectionTitle("Around \(neighborhood.rootTitle)")
                } footer: {
                    Text(
                        "Records within two stored links of the focus, nearest "
                            + "first. The graph view draws exactly these records."
                    )
                }
            }
            Section {
                ForEach(outsideNodes) { node in
                    KnowledgeRecordRow(
                        node: node,
                        depth: nil,
                        isRoot: false,
                        onOpen: { onOpen(node.id) },
                        onFocus: { onFocus(node.id) }
                    )
                    .listRowBackground(PopiStyle.canvas)
                }
            } header: {
                sectionTitle("Other Records (\(outsideNodes.count))")
            } footer: {
                Text(
                    "Every stored note and meeting stays in this list, even "
                        + "with no links. Records with no links never create "
                        + "graph edges."
                )
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(PopiStyle.canvas)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(PopiStyle.secondaryInk)
            .textCase(nil)
    }
}

private extension KnowledgeNeighborhood {
    var rootTitle: String {
        nodes.first { $0.id == root }?.title ?? "Focus"
    }
}

/// One suggested relationship in the accessible catalog: both record titles
/// and kinds, the shared terms, one snippet per record, and explicit Confirm
/// and Dismiss actions. This row never writes anything by itself.
private struct KnowledgeSuggestionRow: View {
    let suggestion: KnowledgeRelationshipSuggestion
    let onConfirm: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Suggested link", systemImage: "sparkles")
                .font(.caption.weight(.semibold))
                .foregroundStyle(PopiStyle.secondaryInk)

            recordLine(suggestion.first)
            snippetLine(suggestion.first.snippet)
            recordLine(suggestion.second)
            snippetLine(suggestion.second.snippet)

            Text("Shared terms: \(suggestion.sharedTerms.joined(separator: ", "))")
                .font(.caption)
                .foregroundStyle(PopiStyle.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                Button("Confirm", systemImage: "link") {
                    onConfirm()
                }
                .buttonStyle(.borderedProminent)
                .tint(PopiStyle.jade)

                Button("Dismiss", role: .destructive) {
                    onDismiss()
                }
                .buttonStyle(.bordered)
            }
            .font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .hootzPanel()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            "Suggested link between \(suggestion.first.id.kindName) "
                + "\(suggestion.first.title) and \(suggestion.second.id.kindName) "
                + "\(suggestion.second.title). Shared terms: "
                + suggestion.sharedTerms.joined(separator: ", ") + "."
        )
    }

    private func recordLine(_ record: KnowledgeSuggestionRecord) -> some View {
        HStack(spacing: 7) {
            Image(systemName: record.id.systemImage)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(
                    record.id.kind == .note
                        ? KnowledgeMapTheme.noteIcon
                        : KnowledgeMapTheme.meetingIcon
                )
                .frame(width: 24)
                .accessibilityHidden(true)
            Text("\(record.id.kindName): \(record.title)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(PopiStyle.ink)
                .lineLimit(2)
        }
        .accessibilityElement(children: .combine)
    }

    private func snippetLine(_ snippet: String) -> some View {
        Text("“\(snippet)”")
            .font(.caption2)
            .italic()
            .foregroundStyle(PopiStyle.secondaryInk)
            .lineLimit(2)
            .padding(.leading, 31)
    }
}

private struct KnowledgeRecordRow: View {
    let node: KnowledgeNode
    /// Distance from the focus, or nil for records outside the view.
    let depth: Int?
    let isRoot: Bool
    let onOpen: () -> Void
    let onFocus: () -> Void

    private var iconColor: Color {
        node.id.kind == .note ? KnowledgeMapTheme.noteIcon : KnowledgeMapTheme.meetingIcon
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    Image(systemName: node.id.systemImage)
                        .font(.body.weight(.medium))
                        .foregroundStyle(iconColor)
                        .frame(width: 26)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(node.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                            .foregroundStyle(PopiStyle.ink)
                            .multilineTextAlignment(.leading)
                        Text(metaLine)
                            .font(.caption)
                            .foregroundStyle(PopiStyle.secondaryInk)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilitySummary)
            .accessibilityHint("Opens the record.")

            Spacer(minLength: 4)

            if !isRoot {
                Button(action: onFocus) {
                    Image(systemName: "scope")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Focus the map on \(node.title)")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var metaLine: String {
        var parts = [node.id.kindName]
        if node.isIsolated {
            parts.append("no links yet")
        } else {
            parts.append("\(node.outgoingCount) link\(node.outgoingCount == 1 ? "" : "s")")
            parts.append(
                "\(node.backlinkCount) backlink\(node.backlinkCount == 1 ? "" : "s")"
            )
        }
        if let depth {
            if isRoot {
                parts.append("focus")
            } else if depth == 1 {
                parts.append("direct")
            } else {
                parts.append("\(depth) links away")
            }
        } else {
            parts.append("outside current view")
        }
        return parts.joined(separator: " · ")
    }

    private var accessibilitySummary: String {
        "\(node.id.kindName): \(node.title). \(metaLine)"
    }
}

// MARK: - Downstream layer (Decisions & Tasks)

private struct KnowledgeDownstreamGroup: Identifiable {
    let state: DownstreamOccurrenceState
    let nodes: [DownstreamGraphNode]

    var id: String { state.rawValue }
}

private let knowledgeDownstreamStateOrder: [DownstreamOccurrenceState] = [
    .decided, .pending, .open, .blocked, .done, .cancelled
]

private func knowledgeDownstreamGroups(
    _ nodes: [DownstreamGraphNode]
) -> [KnowledgeDownstreamGroup] {
    knowledgeDownstreamStateOrder.compactMap { state in
        let members = nodes
            .filter { $0.state == state }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        return members.isEmpty ? nil : KnowledgeDownstreamGroup(state: state, nodes: members)
    }
}

private func knowledgeDownstreamSections(
    nodes: [DownstreamGraphNode],
    edges: [DownstreamGraphEdge]
) -> some View {
    let nodesByID = Dictionary(
        nodes.map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first }
    )
    // The builder already drops dangling edges; filtering again keeps the
    // view honest if a caller ever passes hand-built arrays.
    let resolvedEdges = edges
        .filter { nodesByID[$0.from] != nil && nodesByID[$0.to] != nil }
        .sorted { $0.id < $1.id }
    return Group {
        if !nodes.isEmpty {
            ForEach(knowledgeDownstreamGroups(nodes)) { group in
                Section {
                    ForEach(group.nodes) { node in
                        KnowledgeDownstreamNodeRow(node: node)
                            .listRowBackground(PopiStyle.canvas)
                    }
                } header: {
                    knowledgeDownstreamSectionTitle(
                        "Decisions & Tasks · \(group.state.rawValue.capitalized) (\(group.nodes.count))"
                    )
                }
            }
            Section {
                if resolvedEdges.isEmpty {
                    Text("No supported relations yet.")
                        .font(.caption)
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .listRowBackground(PopiStyle.canvas)
                } else {
                    ForEach(resolvedEdges) { edge in
                        KnowledgeDownstreamEdgeRow(edge: edge, nodesByID: nodesByID)
                            .listRowBackground(PopiStyle.canvas)
                    }
                }
            } header: {
                knowledgeDownstreamSectionTitle("Relations (\(resolvedEdges.count))")
            } footer: {
                Text(
                    "Reconciled from your recordings and grouped by state. "
                        + "Subjects are shown verbatim; each relation names its "
                        + "endpoints and says whether it is confirmed and how "
                        + "many citations support it."
                )
            }
        }
    }
}

private func knowledgeDownstreamSectionTitle(_ title: String) -> some View {
    Text(title)
        .font(.footnote.weight(.semibold))
        .foregroundStyle(PopiStyle.secondaryInk)
        .textCase(nil)
}

private struct KnowledgeDownstreamNodeRow: View {
    let node: DownstreamGraphNode

    private var symbol: String {
        switch node.state {
        case .pending: return "circle.dotted"
        case .open: return "circle"
        case .blocked: return "hand.raised"
        case .done: return "checkmark.circle"
        case .cancelled: return "xmark.circle"
        case .decided: return "checkmark.seal"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(PopiStyle.jade)
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(node.label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PopiStyle.ink)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                Text(node.state.rawValue)
                    .font(.caption)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(node.label), \(node.state.rawValue)")
    }
}

private struct KnowledgeDownstreamEdgeRow: View {
    let edge: DownstreamGraphEdge
    let nodesByID: [UUID: DownstreamGraphNode]

    private var fromLabel: String {
        nodesByID[edge.from]?.label ?? edge.from.uuidString
    }

    private var toLabel: String {
        nodesByID[edge.to]?.label ?? edge.to.uuidString
    }

    private var citationSummary: String {
        let citations: String
        switch edge.supportCount {
        case 0: citations = "no stored citations"
        case 1: citations = "1 citation"
        default: citations = "\(edge.supportCount) citations"
        }
        return citations + " · " + (edge.confirmed ? "confirmed" : "unconfirmed")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(edge.kind.rawValue) — \(fromLabel) → \(toLabel)")
                .font(.subheadline)
                .foregroundStyle(PopiStyle.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(citationSummary)
                .font(.caption)
                .foregroundStyle(PopiStyle.secondaryInk)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(edge.kind.rawValue) from \(fromLabel) to \(toLabel). \(citationSummary)"
        )
    }
}

// MARK: - Theme

/// The map's tones, drawn from the shared indigo field-notebook palette:
/// notes sit on the accent wash with the indigo icon, meetings on paper with
/// ink icons, and the focus node carries the accent ring. Using the shared
/// tokens keeps the map from inventing its own colors.
private enum KnowledgeMapTheme {
    /// Accent-wash fill for note nodes.
    static let noteFill = PopiStyle.accentWash
    /// Paper fill for meeting nodes.
    static let meetingFill = PopiStyle.surface
    /// Indigo accent icon for note nodes.
    static let noteIcon = PopiStyle.jade
    /// Ink icon for meeting nodes.
    static let meetingIcon = PopiStyle.ink
    /// Quiet stroke that defines paper circles on the page.
    static let nodeStroke = PopiStyle.rule
    /// Quiet stroke for ordinary edges.
    static let edge = PopiStyle.secondaryInk
    /// Tinted stroke for edges touching the focus node.
    static let rootEdge = PopiStyle.jade
    /// Focus-node emphasis ring.
    static let rootRing = PopiStyle.jade
}

// MARK: - Self-checks

#if DEBUG
extension KnowledgeGraph {
    /// Deterministic self-checks for the Knowledge Map projection and
    /// layout, in the MemorySearch.runSelfChecks() style. Returns one line
    /// per check, prefixed "PASS" or "FAIL". Fixtures are built only through
    /// the shared contracts: MeetingRecord, NoteRecord, MemoryLink.
    ///
    /// Fixture shape (all UUIDs/dates fixed):
    /// - meetings A "Kickoff", B "Battery review"; note R titled like B.
    /// - note N "Follow-up" links: A twice (duplicate), P, a missing
    ///   meeting (dangling), and itself (self).
    /// - note O "Decision log" links N and P; note P "Roadmap" links O
    ///   (so O↔P is a reciprocal pair).
    /// - note Q "Isolated" has no links.
    static func runSelfChecks() -> [String] {
        let meetingAID = UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000000A1")!
        let meetingBID = UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000000B2")!
        let missingMeetingID = UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000000C3")!
        let noteNID = UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000000D4")!
        let noteOID = UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000000E5")!
        let notePID = UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000000F6")!
        let noteQID = UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000000A7")!
        let noteRID = UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000000B8")!

        func meeting(_ id: UUID, _ title: String, _ t: Double) -> MeetingRecord {
            MeetingRecord(
                id: id,
                title: title,
                createdAt: Date(timeIntervalSince1970: t),
                passes: [
                    MeetingTranscriptPass(
                        locale: "en-US", seconds: 10, text: "[0.0s] \(title)"
                    )
                ]
            )
        }
        func note(_ id: UUID, _ title: String, _ t: Double, _ links: [MemoryLink]) -> NoteRecord {
            NoteRecord(
                id: id,
                title: title,
                body: "Body of \(title).",
                modifiedAt: Date(timeIntervalSince1970: t),
                links: links
            )
        }

        let A = meeting(meetingAID, "Kickoff", 1_000)
        let B = meeting(meetingBID, "Battery review", 2_000)
        let N = note(
            noteNID, "Follow-up", 5_000,
            [
                MemoryLink(kind: .meeting, id: meetingAID),
                MemoryLink(kind: .meeting, id: meetingAID),   // duplicate
                MemoryLink(kind: .note, id: notePID),
                MemoryLink(kind: .meeting, id: missingMeetingID),  // dangling
                MemoryLink(kind: .note, id: noteNID),          // self
            ]
        )
        let O = note(
            noteOID, "Decision log", 4_000,
            [
                MemoryLink(kind: .note, id: noteNID),
                MemoryLink(kind: .note, id: notePID),
            ]
        )
        let P = note(notePID, "Roadmap", 3_000, [MemoryLink(kind: .note, id: noteOID)])
        let Q = note(noteQID, "Isolated", 1_500, [])
        let R = note(noteRID, "Battery review notes", 2_500, [])

        let graph = KnowledgeGraph(meetings: [A, B], notes: [N, O, P, Q, R])
        let nodeA = KnowledgeNodeID(kind: .meeting, recordID: meetingAID)
        let nodeB = KnowledgeNodeID(kind: .meeting, recordID: meetingBID)
        let nodeN = KnowledgeNodeID(kind: .note, recordID: noteNID)
        let nodeO = KnowledgeNodeID(kind: .note, recordID: noteOID)
        let nodeP = KnowledgeNodeID(kind: .note, recordID: notePID)
        let nodeQ = KnowledgeNodeID(kind: .note, recordID: noteQID)
        let nodeR = KnowledgeNodeID(kind: .note, recordID: noteRID)

        var results: [String] = []
        func check(_ name: String, _ condition: Bool) {
            results.append((condition ? "PASS" : "FAIL") + " — " + name)
        }

        // Projection completeness and stable order
        let expectedIDs = Set([nodeA, nodeB, nodeN, nodeO, nodeP, nodeQ, nodeR])
        check(
            "every stored record becomes exactly one node",
            graph.nodes.count == 7 && Set(graph.nodes.map(\.id)) == expectedIDs
        )
        check(
            "nodes are sorted by stable id",
            graph.nodes.map(\.id) == graph.nodes.map(\.id).sorted()
        )

        // Link hygiene: dangling, self, and duplicates are dropped
        let edgeKeys = Set(graph.edges.map(\.id))
        check(
            "dangling, self, and duplicate links produce four edges",
            graph.edges.count == 4
                && edgeKeys == Set(
                    [
                        KnowledgeEdge(source: nodeN, target: nodeA, isReciprocal: false).id,
                        KnowledgeEdge(source: nodeN, target: nodeP, isReciprocal: false).id,
                        KnowledgeEdge(source: nodeO, target: nodeN, isReciprocal: false).id,
                        KnowledgeEdge(source: nodeO, target: nodeP, isReciprocal: false).id,
                    ]
                )
        )
        let nodeIDs = Set(graph.nodes.map(\.id))
        check(
            "no edge endpoint is missing or the node itself",
            graph.edges.allSatisfy { nodeIDs.contains($0.source) && nodeIDs.contains($0.target) && $0.source != $0.target }
        )
        check(
            "every stored edge originates at a note or meeting",
            graph.edges.allSatisfy { $0.source.kind == .note || $0.source.kind == .meeting }
        )
        let reciprocalOP = graph.edges.first { $0.connects(nodeO) && $0.connects(nodeP) }
        check(
            "reciprocal note links collapse into one two-way edge",
            graph.edges.filter { $0.connects(nodeO) && $0.connects(nodeP) }.count == 1
                && reciprocalOP?.isReciprocal == true
        )

        // Counts describe resolved stored links, not raw link entries
        check(
            "link and backlink counts count resolved links only",
            graph.node(nodeN)?.outgoingCount == 2 && graph.node(nodeN)?.backlinkCount == 1
                && graph.node(nodeO)?.outgoingCount == 2 && graph.node(nodeO)?.backlinkCount == 1
                && graph.node(nodeP)?.outgoingCount == 1 && graph.node(nodeP)?.backlinkCount == 2
                && graph.node(nodeA)?.outgoingCount == 0 && graph.node(nodeA)?.backlinkCount == 1
        )

        // Nothing inferred
        check(
            "records without stored links stay isolated",
            graph.node(nodeB)?.isIsolated == true
                && graph.node(nodeQ)?.isIsolated == true
                && graph.node(nodeR)?.isIsolated == true
                && graph.edges.allSatisfy { !$0.connects(nodeB) && !$0.connects(nodeQ) && !$0.connects(nodeR) }
        )
        check(
            "similar titles alone never create edges",
            graph.node(nodeR)?.degree == 0
        )

        // Determinism across input order
        let reordered = KnowledgeGraph(meetings: [B, A], notes: [R, Q, P, O, N])
        check(
            "identical data in a different array order yields an identical graph",
            reordered == graph
        )

        // Default focus: most connected, deterministic tie-breaks
        check(
            "default root is the most connected record",
            graph.defaultRoot == nodeN
        )
        let tieM1 = meeting(UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000001A1")!, "Tie left", 10_000)
        let tieM2 = meeting(UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000001B2")!, "Tie right", 10_000)
        let tieN1 = note(
            UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000001C3")!, "Tie note 1", 10_000,
            [MemoryLink(kind: .meeting, id: tieM1.id), MemoryLink(kind: .note, id: UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000001D4")!)]
        )
        let tieN2ID = UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000001D4")!
        let tieN2 = note(
            tieN2ID, "Tie note 2", 10_000,
            [MemoryLink(kind: .meeting, id: tieM2.id)]
        )
        let tieGraph = KnowledgeGraph(meetings: [tieM1, tieM2], notes: [tieN1, tieN2])
        check(
            "equal degree breaks toward the more referenced record",
            tieGraph.defaultRoot == KnowledgeNodeID(kind: .note, recordID: tieN2ID)
        )
        let recencyGraph = KnowledgeGraph(meetings: [B], notes: [Q])
        check(
            "isolated-only graphs default to the most recent record",
            recencyGraph.defaultRoot == nodeB
        )
        let identicalTwinA = meeting(UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000002A1")!, "Twin A", 20_000)
        let identicalTwinB = meeting(UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000002B2")!, "Twin B", 20_000)
        check(
            "full ties break by stable id",
            KnowledgeGraph(meetings: [identicalTwinB, identicalTwinA], notes: []).defaultRoot
                == KnowledgeNodeID(kind: .meeting, recordID: identicalTwinA.id)
        )

        // Bounded neighborhood
        let hoodN = graph.neighborhood(of: nodeN)
        check(
            "two-link neighborhood of the hub is complete and ordered",
            hoodN != nil && hoodN?.truncatedCount == 0
                && hoodN?.visibleNodeIDs == [nodeN, nodeA, nodeO, nodeP]
                && hoodN?.depthByNode[nodeA] == 1
        )
        let hoodA = graph.neighborhood(of: nodeA, depth: 1)
        check(
            "depth-bounded neighborhood keeps only edges between visible nodes",
            hoodA?.visibleNodeIDs == [nodeA, nodeN]
                && hoodA?.edges.count == 1
                && hoodA?.edges.first?.connects(nodeA) == true
        )
        let capped = graph.neighborhood(of: nodeN, depth: 2, nodeLimit: 3)
        check(
            "the node cap truncates in arrival order and reports the count",
            capped?.visibleNodeIDs == [nodeN, nodeA, nodeO]
                && capped?.truncatedCount == 1
                && capped?.edges.count == 2
        )
        check(
            "a root outside the graph yields no neighborhood",
            graph.neighborhood(of: KnowledgeNodeID(kind: .note, recordID: missingMeetingID)) == nil
                && KnowledgeGraph().neighborhood(of: nodeN) == nil
        )
        let hoodQ = graph.neighborhood(of: nodeQ)
        check(
            "an isolated root browses as its own neighborhood",
            hoodQ?.visibleNodeIDs == [nodeQ] && hoodQ?.edges.isEmpty == true
        )

        // Kind-distinct identity
        let twinID = UUID(uuidString: "6E6B4F1C-11A1-4C6E-9A01-0000000003A1")!
        let twinGraph = KnowledgeGraph(
            meetings: [meeting(twinID, "Twin meeting", 30_000)],
            notes: [note(twinID, "Twin note", 30_000, [MemoryLink(kind: .meeting, id: twinID)])]
        )
        check(
            "the same UUID under two kinds is two nodes, not a self link",
            twinGraph.nodes.count == 2
                && twinGraph.edges.count == 1
                && twinGraph.edges.first?.source != twinGraph.edges.first?.target
                && twinGraph.edges.first?.source.kind == .note
        )

        // Empty input
        let empty = KnowledgeGraph(meetings: [], notes: [])
        check(
            "empty input gives an empty graph with no root",
            empty.isEmpty && empty.defaultRoot == nil
        )

        // Layout
        let hoodO = graph.neighborhood(of: nodeO)
        let layoutO = KnowledgeMapLayout.layout(
            root: nodeO,
            nodes: hoodO?.visibleNodeIDs ?? [],
            depthByNode: hoodO?.depthByNode ?? [:],
            parentByNode: hoodO?.parentByNode ?? [:]
        )
        let radius = Double(KnowledgeMapLayout.ringRadius)
        func distance(_ id: KnowledgeNodeID) -> Double? {
            layoutO.positions[id].map { hypot($0.x, $0.y) }
        }
        check(
            "layout centers the focus with ring radii by depth",
            layoutO.positions[nodeO] == .zero
                && abs((distance(nodeN) ?? -1) - radius) < 0.0001
                && abs((distance(nodeP) ?? -1) - radius) < 0.0001
                && abs((distance(nodeA) ?? -1) - 2 * radius) < 0.0001
        )
        check(
            "layout positions are distinct",
            Set(layoutO.positions.values).count == layoutO.positions.count
        )
        check(
            "layout bounds contain every node extent",
            layoutO.positions.allSatisfy { id, position in
                layoutO.contentBounds.contains(
                    KnowledgeMapLayout.nodeRect(
                        position: position,
                        radius: KnowledgeMapLayout.nodeRadius(
                            depth: hoodO?.depthByNode[id] ?? 0
                        )
                    )
                )
            }
        )
        let layoutAgain = KnowledgeMapLayout.layout(
            root: nodeO,
            nodes: hoodO?.visibleNodeIDs ?? [],
            depthByNode: hoodO?.depthByNode ?? [:],
            parentByNode: hoodO?.parentByNode ?? [:]
        )
        check("identical layout input produces identical output", layoutAgain == layoutO)

        let layoutQ = KnowledgeMapLayout.layout(
            root: nodeQ,
            nodes: hoodQ?.visibleNodeIDs ?? [],
            depthByNode: hoodQ?.depthByNode ?? [:],
            parentByNode: hoodQ?.parentByNode ?? [:]
        )
        check(
            "an isolated focus lays out alone at the center",
            layoutQ.positions == [nodeQ: .zero]
                && layoutQ.contentBounds.contains(
                    KnowledgeMapLayout.nodeRect(position: .zero, radius: KnowledgeMapLayout.nodeRadius(depth: 0))
                )
        )

        return results
    }
}
#endif
