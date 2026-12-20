import Foundation

// Downstream knowledge map projection (Build 42 follow-up).
//
// Pure, read-only, Foundation-only bridge from reconciled downstream
// occurrences and relations to a small node/edge graph. It defines its own
// record types (`DownstreamGraphNode` / `DownstreamGraphEdge`) so the
// projection never depends on SwiftUI, SQLite, or the meeting/note map view;
// it only uses the shared vocabulary from DownstreamModels.swift.
//
// Projection rules mirror KnowledgeGraph's link hygiene:
//  * one node per occurrence id: `label` is the verbatim subject and `state`
//    is the reconciled DownstreamOccurrenceState;
//  * a relation whose `from` or `to` is not an existing node is dropped
//    (never a dangling edge); self relations are dropped;
//  * duplicate relations (same from/to/kind) collapse into one edge, choosing
//    the confirmed record first, then the one with more support citations;
//  * output order is deterministic and independent of input array order:
//    nodes by UUID string, edges by (from, to, kind).
//
// The projection never invents relations, never edits subjects, and never
// writes back to the ledger.

struct DownstreamGraphNode: Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let label: String
    let state: DownstreamOccurrenceState

    init(id: UUID, label: String, state: DownstreamOccurrenceState) {
        self.id = id
        self.label = label
        self.state = state
    }
}

struct DownstreamGraphEdge: Identifiable, Equatable, Hashable, Sendable {
    let from: UUID
    let to: UUID
    let kind: DownstreamRelationKind
    /// Number of stored `DownstreamSupport` citations backing the relation.
    let supportCount: Int
    /// Whether a reviewer confirmed the relation; unconfirmed edges are still
    /// projected, but the map labels them as unconfirmed.
    let confirmed: Bool

    init(
        from: UUID,
        to: UUID,
        kind: DownstreamRelationKind,
        supportCount: Int = 0,
        confirmed: Bool = false
    ) {
        self.from = from
        self.to = to
        self.kind = kind
        self.supportCount = supportCount
        self.confirmed = confirmed
    }

    /// Stable identity: directed endpoints plus relation kind.
    var id: String { "\(from.uuidString)|\(to.uuidString)|\(kind.rawValue)" }
}

enum DownstreamKnowledgeGraph {
    /// One node per distinct occurrence id, sorted by stable id. Labels and
    /// states are copied verbatim from the reconciled occurrence.
    static func nodes(from occurrences: [DownstreamOccurrence]) -> [DownstreamGraphNode] {
        let sorted = occurrences.sorted { lhs, rhs in
            let left = lhs.id.uuidString
            let right = rhs.id.uuidString
            if left != right { return left < right }
            if lhs.subject != rhs.subject { return lhs.subject < rhs.subject }
            return lhs.state.rawValue < rhs.state.rawValue
        }
        var seen = Set<UUID>()
        var result: [DownstreamGraphNode] = []
        result.reserveCapacity(sorted.count)
        for occurrence in sorted {
            guard seen.insert(occurrence.id).inserted else { continue }
            result.append(
                DownstreamGraphNode(
                    id: occurrence.id,
                    label: occurrence.subject,
                    state: occurrence.state
                )
            )
        }
        return result
    }

    /// One edge per distinct (from, to, kind) relation whose endpoints both
    /// exist as nodes. Dangling and self relations are dropped. Duplicate
    /// relations prefer the confirmed record, then more support citations.
    static func edges(
        from relations: [DownstreamRelation],
        occurrences: [DownstreamOccurrence]
    ) -> [DownstreamGraphEdge] {
        let knownIDs = Set(nodes(from: occurrences).map(\.id))
        let eligible = relations.filter { relation in
            relation.from != relation.to
                && knownIDs.contains(relation.from)
                && knownIDs.contains(relation.to)
        }
        let sorted = eligible.sorted { lhs, rhs in
            let leftFrom = lhs.from.uuidString
            let rightFrom = rhs.from.uuidString
            if leftFrom != rightFrom { return leftFrom < rightFrom }
            let leftTo = lhs.to.uuidString
            let rightTo = rhs.to.uuidString
            if leftTo != rightTo { return leftTo < rightTo }
            if lhs.kind.rawValue != rhs.kind.rawValue {
                return lhs.kind.rawValue < rhs.kind.rawValue
            }
            if lhs.confirmed != rhs.confirmed { return lhs.confirmed && !rhs.confirmed }
            if lhs.support.count != rhs.support.count {
                return lhs.support.count > rhs.support.count
            }
            return false
        }
        var seen = Set<String>()
        var result: [DownstreamGraphEdge] = []
        result.reserveCapacity(sorted.count)
        for relation in sorted {
            let edge = DownstreamGraphEdge(
                from: relation.from,
                to: relation.to,
                kind: relation.kind,
                supportCount: relation.support.count,
                confirmed: relation.confirmed
            )
            guard seen.insert(edge.id).inserted else { continue }
            result.append(edge)
        }
        return result
    }

    /// Both layers in one deterministic call.
    static func build(
        occurrences: [DownstreamOccurrence],
        relations: [DownstreamRelation]
    ) -> (nodes: [DownstreamGraphNode], edges: [DownstreamGraphEdge]) {
        (
            nodes: nodes(from: occurrences),
            edges: edges(from: relations, occurrences: occurrences)
        )
    }
}
