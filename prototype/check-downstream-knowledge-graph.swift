import Foundation

// Standalone regression harness for DownstreamKnowledgeGraph.swift — the pure
// bridge from reconciled downstream occurrences/relations to the map layer.
// No model, no SQLite, no app types.
//
// Compile on a Mac (Foundation only):
//   xcrun swiftc -parse-as-library prototype/DownstreamModels.swift \
//     prototype/DownstreamKnowledgeGraph.swift \
//     prototype/check-downstream-knowledge-graph.swift \
//     -o /tmp/chk-downstream-knowledge-graph
//   /tmp/chk-downstream-knowledge-graph

@main
struct CheckDownstreamKnowledgeGraph {
    static func main() {
        var checks = 0
        var failures: [String] = []
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        let decidedID = UUID(uuidString: "7D5A0001-0000-4000-8000-000000000001")!
        let openID = UUID(uuidString: "7D5A0001-0000-4000-8000-000000000002")!
        let blockedID = UUID(uuidString: "7D5A0001-0000-4000-8000-000000000003")!
        let doneID = UUID(uuidString: "7D5A0001-0000-4000-8000-000000000004")!
        let missingID = UUID(uuidString: "7D5A0001-0000-4000-8000-0000000000FF")!

        func occurrence(
            _ id: UUID,
            _ subject: String,
            _ state: DownstreamOccurrenceState,
            project: String? = nil,
            owner: String? = nil
        ) -> DownstreamOccurrence {
            DownstreamOccurrence(
                id: id,
                project: project,
                subject: subject,
                state: state,
                confirmedOwner: owner
            )
        }

        func support(_ field: String, _ segmentID: String) -> DownstreamSupport {
            DownstreamSupport(
                observationField: field,
                segment: DownstreamSegmentRef(
                    segmentID: segmentID,
                    index: 0,
                    revision: 1,
                    speakerOrdinal: 0,
                    startSeconds: 0,
                    endSeconds: 1
                ),
                spanStart: nil,
                spanEnd: nil
            )
        }

        func relation(
            _ from: UUID,
            _ to: UUID,
            _ kind: DownstreamRelationKind,
            supportCount: Int = 1,
            confirmed: Bool = false
        ) -> DownstreamRelation {
            DownstreamRelation(
                from: from,
                to: to,
                kind: kind,
                support: (0..<supportCount).map { support("state", "seg-\($0)") },
                confirmed: confirmed
            )
        }

        // 1. Empty input.
        let empty = DownstreamKnowledgeGraph.build(occurrences: [], relations: [])
        expect(
            empty.nodes.isEmpty && empty.edges.isEmpty,
            "empty input yields no nodes and no edges"
        )

        // 2. Fixture: decisions -> commitments -> blocks/completions.
        let decided = occurrence(
            decidedID, "We will launch in April.", .decided,
            project: "Atlas", owner: "Maya"
        )
        let open = occurrence(openID, "Send the Q3 recap", .open)
        let blocked = occurrence(blockedID, "Legal signs off before publishing", .blocked)
        let done = occurrence(doneID, "  Keep   whitespace verbatim  ", .done)
        let occurrences = [decided, open, blocked, done]

        let relations = [
            relation(decidedID, openID, .accepts, supportCount: 2, confirmed: true),
            // Duplicate of the same edge: unconfirmed and uncited, so it must
            // lose to the confirmed, better-supported record regardless of order.
            relation(decidedID, openID, .accepts, supportCount: 0, confirmed: false),
            relation(openID, blockedID, .blocks, supportCount: 1, confirmed: false),
            relation(openID, doneID, .completes, supportCount: 2, confirmed: true),
            // Self relation: dropped.
            relation(openID, openID, .repeats, supportCount: 1, confirmed: true),
            // Missing endpoints: dropped, never a dangling edge.
            relation(openID, missingID, .blocks, supportCount: 1, confirmed: true),
            relation(missingID, openID, .accepts, supportCount: 1, confirmed: true),
            relation(missingID, missingID, .unrelated, supportCount: 1, confirmed: false),
        ]

        // 3. Nodes carry verbatim subjects + state.
        let built = DownstreamKnowledgeGraph.build(
            occurrences: occurrences,
            relations: relations
        )
        let nodesByID = Dictionary(
            built.nodes.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        expect(built.nodes.count == 4, "one node per reconciled occurrence")
        expect(
            Set(built.nodes.map(\.id)) == Set([decidedID, openID, blockedID, doneID]),
            "every occurrence id becomes a node id"
        )
        for occurrence in occurrences {
            let node = nodesByID[occurrence.id]
            expect(
                node?.label == occurrence.subject,
                "node label is the verbatim subject for \(occurrence.id.uuidString)"
            )
            expect(
                node?.state == occurrence.state,
                "node state matches the reconciled state for \(occurrence.id.uuidString)"
            )
        }
        expect(
            nodesByID[decidedID]?.state == .decided
                && nodesByID[openID]?.state == .open
                && nodesByID[blockedID]?.state == .blocked
                && nodesByID[doneID]?.state == .done,
            "decided/open/blocked/done states survive the projection"
        )
        expect(
            nodesByID[doneID]?.label == "  Keep   whitespace verbatim  ",
            "labels are not trimmed, collapsed, or rewritten"
        )
        expect(
            built.nodes.map(\.id) == built.nodes.map(\.id).sorted { $0.uuidString < $1.uuidString },
            "nodes are sorted by stable UUID string"
        )

        // 4. Edges reference existing node ids, preserve kind/direction/citation.
        let nodeIDs = Set(built.nodes.map(\.id))
        expect(
            built.edges.allSatisfy { nodeIDs.contains($0.from) && nodeIDs.contains($0.to) },
            "every edge endpoint references an existing node id"
        )
        expect(
            built.edges.allSatisfy { $0.from != $0.to },
            "no edge is a self relation"
        )
        let edgeIDs = Set(built.edges.map(\.id))
        expect(
            built.edges.count == 3 && edgeIDs.count == 3,
            "duplicates collapse and dangling/self relations are dropped (3 edges)"
        )
        expect(
            built.edges.allSatisfy { $0.from != missingID && $0.to != missingID },
            "a relation with a missing endpoint is dropped, never dangling"
        )
        expect(
            built.edges.map(\.id) == built.edges.map(\.id).sorted(),
            "edges are sorted deterministically by (from, to, kind)"
        )

        let accepts = built.edges.first { $0.id == DownstreamGraphEdge(
            from: decidedID, to: openID, kind: .accepts
        ).id }
        expect(
            accepts?.kind == .accepts && accepts?.from == decidedID && accepts?.to == openID,
            "decision -> commitment accepts edge keeps its stored direction and kind"
        )
        expect(
            accepts?.confirmed == true && accepts?.supportCount == 2,
            "duplicate relations prefer the confirmed, better-cited record"
        )
        let blocks = built.edges.first { $0.id == DownstreamGraphEdge(
            from: openID, to: blockedID, kind: .blocks
        ).id }
        expect(
            blocks?.kind == .blocks && blocks?.confirmed == false && blocks?.supportCount == 1,
            "unconfirmed blocks edge stays visible and reports its citation count"
        )
        let completes = built.edges.first { $0.id == DownstreamGraphEdge(
            from: openID, to: doneID, kind: .completes
        ).id }
        expect(
            completes?.kind == .completes && completes?.confirmed == true
                && completes?.supportCount == 2,
            "completes edge keeps its kind, confirmation, and citations"
        )

        // 5. Determinism across input array order.
        let reversedOccurrences = Array(occurrences.reversed())
        let reversedRelations = Array(relations.reversed())
        let reordered = DownstreamKnowledgeGraph.build(
            occurrences: reversedOccurrences,
            relations: reversedRelations
        )
        expect(reordered.nodes == built.nodes, "nodes are deterministic across occurrence order")
        expect(reordered.edges == built.edges, "edges are deterministic across relation order")
        expect(
            DownstreamKnowledgeGraph.nodes(from: occurrences)
                == DownstreamKnowledgeGraph.nodes(from: reversedOccurrences),
            "nodes(from:) is order-independent"
        )
        expect(
            DownstreamKnowledgeGraph.edges(from: relations, occurrences: occurrences)
                == DownstreamKnowledgeGraph.edges(
                    from: reversedRelations,
                    occurrences: reversedOccurrences
                ),
            "edges(from:occurrences:) is order-independent"
        )
        expect(
            built.nodes == DownstreamKnowledgeGraph.nodes(from: occurrences)
                && built.edges == DownstreamKnowledgeGraph.edges(
                    from: relations,
                    occurrences: occurrences
                ),
            "build composes nodes(from:) and edges(from:occurrences:)"
        )
        let rebuilt = DownstreamKnowledgeGraph.build(
            occurrences: occurrences,
            relations: relations
        )
        expect(
            rebuilt.nodes == built.nodes && rebuilt.edges == built.edges,
            "identical input produces identical output"
        )

        // 6. Duplicate occurrence ids collapse to one deterministic node.
        let twin = occurrence(openID, "A different duplicate subject", .done)
        let duplicateNodes = DownstreamKnowledgeGraph.nodes(from: [open, twin])
        let duplicateNodesReversed = DownstreamKnowledgeGraph.nodes(from: [twin, open])
        expect(duplicateNodes.count == 1, "duplicate occurrence ids yield one node")
        expect(
            duplicateNodes == duplicateNodesReversed,
            "duplicate occurrence ids pick the same survivor regardless of order"
        )

        // 7. Edge cases: occurrences without relations, relations without nodes.
        let nodesOnly = DownstreamKnowledgeGraph.build(occurrences: occurrences, relations: [])
        expect(
            nodesOnly.nodes == built.nodes && nodesOnly.edges.isEmpty,
            "occurrences without relations still become nodes with no edges"
        )
        let relationsOnly = DownstreamKnowledgeGraph.build(
            occurrences: [],
            relations: relations
        )
        expect(
            relationsOnly.nodes.isEmpty && relationsOnly.edges.isEmpty,
            "relations with no known endpoints are all dropped"
        )

        for failure in failures { print("FAIL: \(failure)") }
        print("Downstream knowledge graph checks: \(checks - failures.count)/\(checks) passed.")
        if failures.isEmpty {
            print("Downstream occurrence/relation projection is intact.")
            exit(0)
        }
        exit(1)
    }
}
