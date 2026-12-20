import Foundation

// Standalone regression harness for DownstreamWriteback.swift — the pure bridge
// from stored downstream observations to reconciled occurrences. No model, no
// SQLite, no app types.
//
// Compile on a Mac (Foundation only):
//   xcrun swiftc -parse-as-library prototype/DownstreamModels.swift \
//     prototype/DownstreamWriteback.swift prototype/check-downstream-writeback.swift \
//     -o /tmp/chk-downstream-writeback
//   /tmp/chk-downstream-writeback

@main
struct CheckDownstreamWriteback {
    static func main() {
        var checks = 0
        var failures: [String] = []
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        func obs(_ key: String, _ kind: DownstreamChangeKind, _ text: String, index: Int = 0, segmentID: String = "seg0", ordinal: Int? = nil) -> DownstreamStoredObservation {
            DownstreamStoredObservation(
                trackKey: key, kind: kind, index: index,
                segmentID: segmentID, speakerOrdinal: ordinal, text: text
            )
        }

        // 1. Empty input.
        let empty = DownstreamWriteback.occurrences([])
        expect(empty.isEmpty, "empty input yields no occurrences")
        expect(DownstreamWriteback.summaryLines(empty).isEmpty, "empty recap is empty")

        // 2. A lone request stays pending with the request's own text.
        let pending = DownstreamWriteback.occurrences([
            obs("k", .request, "Could you send the Atlas deck?", segmentID: "a", ordinal: 1)
        ])
        expect(pending.count == 1 && pending[0].state == .pending, "a lone request is pending")
        expect(pending[0].subject == "Could you send the Atlas deck?", "subject is the verbatim request")
        expect(pending[0].segmentID == "a" && pending[0].speakerOrdinal == 1, "provenance rides along")

        // 3. Request + commitment (same key, prior-linked) → open.
        let open = DownstreamWriteback.occurrences([
            obs("k", .request, "Could you send the Atlas deck?", segmentID: "a"),
            obs("k", .commitment, "Leave that with me.", index: 1, segmentID: "b")
        ])
        expect(open.count == 1 && open[0].state == .open, "request + commitment opens the occurrence")
        expect(open[0].subject == "Could you send the Atlas deck?", "subject is the earlier request line")

        // 4. Commitment + hold → blocked.
        let blocked = DownstreamWriteback.occurrences([
            obs("k", .commitment, "I will send it.", segmentID: "a"),
            obs("k", .hold, "Hold it until Legal signs off.", index: 1, segmentID: "b")
        ])
        expect(blocked.count == 1 && blocked[0].state == .blocked, "a hold blocks the occurrence")

        // 5. Commitment + complete → done.
        let done = DownstreamWriteback.occurrences([
            obs("k", .commitment, "I will send it.", segmentID: "a"),
            obs("k", .complete, "I sent the deck.", index: 1, segmentID: "b")
        ])
        expect(done.count == 1 && done[0].state == .done, "a completion closes the occurrence")

        // 6. A lone decision → decided.
        let decided = DownstreamWriteback.occurrences([
            obs("d", .decision, "We will launch in April.", segmentID: "a")
        ])
        expect(decided.count == 1 && decided[0].state == .decided, "a decision is decided")

        // 7. A lone proposal/correction is not work and is omitted.
        let proposal = DownstreamWriteback.occurrences([
            obs("p", .proposal, "Maybe April.", segmentID: "a"),
            obs("c", .correction, "Actually May.", index: 1, segmentID: "b")
        ])
        expect(proposal.isEmpty, "proposals and corrections are not occurrences")

        // 8. First-seen order is preserved across distinct keys.
        let order = DownstreamWriteback.occurrences([
            obs("x", .commitment, "deck", segmentID: "a"),
            obs("y", .decision, "launch", index: 1, segmentID: "b"),
            obs("x", .complete, "deck done", index: 2, segmentID: "c")
        ])
        expect(order.map(\.trackKey) == ["x", "y"], "occurrences keep first-seen key order")
        expect(order[0].state == .done && order[1].state == .decided, "per-key states are independent")

        // 9. Determinism.
        let a = DownstreamWriteback.occurrences([
            obs("k", .request, "deck", segmentID: "a"),
            obs("k", .commitment, "mine", index: 1, segmentID: "b")
        ])
        let b = DownstreamWriteback.occurrences([
            obs("k", .request, "deck", segmentID: "a"),
            obs("k", .commitment, "mine", index: 1, segmentID: "b")
        ])
        expect(a == b, "writeback is deterministic")

        // 10. Recap lines carry verbatim subject + state label.
        let recap = DownstreamWriteback.summaryLines(open)
        expect(recap.contains("Could you send the Atlas deck?"), "recap quotes the exact subject")
        expect(recap.contains("open"), "recap carries the state label")

        for failure in failures { print("FAIL: \(failure)") }
        print("Downstream writeback checks: \(checks - failures.count)/\(checks) passed.")
        if failures.isEmpty {
            print("Occurrence reconciliation and verbatim recap fallback are intact.")
            exit(0)
        }
        exit(1)
    }
}