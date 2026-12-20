import Foundation

// Standalone regression harness for DownstreamActionMapping.swift — the pure
// bridge from reconciled downstream occurrences to cited ProposedActionItems.
// No model, no SQLite, no network.
//
// Compile on a Mac (Foundation only; mirrors check-spotter's closure):
//   xcrun swiftc -parse-as-library prototype/DownstreamModels.swift \
//     prototype/DownstreamWriteback.swift prototype/MemoryModels.swift \
//     prototype/MeetingHistoryView.swift prototype/ExtractiveSummarizer.swift \
//     prototype/CommitmentSpotter.swift prototype/DownstreamActionMapping.swift \
//     prototype/check-downstream-action-mapping.swift \
//     -o /tmp/chk-downstream-action-mapping
//   /tmp/chk-downstream-action-mapping

@main
struct CheckDownstreamActionMapping {
    static func main() {
        var checks = 0
        var failures: [String] = []
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        // Tuesday 15 December 2026, 09:00 UTC.
        let reference = calendar.date(
            from: DateComponents(year: 2026, month: 12, day: 15, hour: 9)
        )!

        func occurrence(
            _ state: DownstreamOccurrenceState,
            _ subject: String,
            key: String = "k",
            segmentID: String = "en-US:3",
            ordinal: Int? = nil
        ) -> DownstreamWriteback.Occurrence {
            DownstreamWriteback.Occurrence(
                trackKey: key,
                state: state,
                subject: subject,
                segmentID: segmentID,
                speakerOrdinal: ordinal
            )
        }

        func map(_ occurrences: [DownstreamWriteback.Occurrence]) -> [DownstreamActionMapping.MappedItem] {
            DownstreamActionMapping.map(
                occurrences,
                referenceDate: reference,
                calendar: calendar
            )
        }

        // 1. Completion reflects the reconciled state.
        let states = map([
            occurrence(.done, "I'll send the Atlas deck by Friday.", key: "done", segmentID: "seg-done"),
            occurrence(.open, "I'll send the Atlas deck by Friday.", key: "open", segmentID: "seg-open"),
            occurrence(.blocked, "I'll send the Atlas deck by Friday.", key: "blocked", segmentID: "seg-blocked"),
            occurrence(.pending, "I'll send the Atlas deck by Friday.", key: "pending", segmentID: "seg-pending")
        ])
        expect(states.count == 4, "every non-cancelled state yields one item")
        expect(states[0].completed, "a .done occurrence maps completed == true")
        expect(!states[1].completed, "an .open occurrence maps completed == false")
        expect(!states[2].completed && !states[3].completed,
               ".blocked and .pending are not completed")

        // 2. Decisions: explicit state and explicit spotted wording.
        let decisions = map([
            occurrence(.decided, "We decided to launch in April.", key: "d1", segmentID: "seg-d1"),
            occurrence(.open, "We decided to keep the Friday slot.", key: "d2", segmentID: "seg-d2"),
            occurrence(.open, "I'll send the Atlas deck by Friday.", key: "a1", segmentID: "seg-a1")
        ])
        expect(decisions.count == 3, "decided and open occurrences both map")
        expect(decisions[0].isDecision, "a .decided occurrence maps isDecision == true")
        expect(decisions[1].isDecision, "explicit decision wording maps isDecision == true")
        expect(!decisions[2].isDecision, "an action is not marked as a decision")
        expect(decisions[0].owner == nil, "a decision never invents an owner")
        expect(decisions[0].completed == false, "a decision is not completed")

        // 3. Due date comes from the spotter over the verbatim subject.
        let dated = map([
            occurrence(.open, "I'll send the Atlas deck by Friday.", key: "due", segmentID: "seg-due")
        ])
        expect(dated.count == 1, "dated subject maps")
        expect(dated[0].due?.contains("Friday") == true,
               "\"I'll send the Atlas deck by Friday.\" yields a due containing Friday")
        expect(dated[0].owner == nil,
               "a first-person subject with no speaker attribution keeps owner nil")
        expect(dated[0].sourceID == "seg-due", "sourceID is the occurrence segment id")
        expect(dated[0].text == "I'll send the Atlas deck by Friday.",
               "text is the verbatim subject")
        expect(dated[0].evidence == "I'll send the Atlas deck by Friday."
                && dated[0].sourceText == "I'll send the Atlas deck by Friday.",
               "evidence and sourceText cite the verbatim subject")

        // 3b. A grounded named delegation carries its owner label.
        let delegated = map([
            occurrence(.open, "Maya, can you send the deck by Friday?", key: "del", segmentID: "seg-del")
        ])
        expect(delegated.count == 1, "delegation maps")
        expect(delegated[0].owner == "Maya", "a named addressee is carried as the owner")
        expect(delegated[0].due?.contains("Friday") == true, "delegation due is grounded")

        // 4. No cue: no owner, no due, no decision is invented.
        let plain = map([
            occurrence(.open, "We talked about the weather.", key: "plain", segmentID: "seg-plain")
        ])
        expect(plain.count == 1, "a cue-less subject still maps")
        expect(plain[0].owner == nil, "cue-less subject keeps owner nil")
        expect(plain[0].due == nil, "cue-less subject keeps due nil")
        expect(!plain[0].isDecision, "cue-less subject is not a decision")

        // 5. Cancelled and empty subjects are skipped.
        let skipped = map([
            occurrence(.cancelled, "I'll cancel the Atlas deck.", key: "c", segmentID: "seg-c"),
            occurrence(.open, "", key: "e1", segmentID: "seg-e1"),
            occurrence(.done, "   \n  ", key: "e2", segmentID: "seg-e2"),
            occurrence(.open, "  I'll send the notes.  ", key: "t", segmentID: "seg-t")
        ])
        expect(skipped.count == 1, "cancelled and empty subjects are skipped")
        expect(skipped[0].sourceID == "seg-t", "the surviving item keeps its source id")
        expect(skipped[0].text == "I'll send the notes.", "text is trimmed")
        expect(skipped[0].evidence == "  I'll send the notes.  "
                && skipped[0].sourceText == "  I'll send the notes.  ",
               "evidence and sourceText keep the occurrence subject verbatim")

        // 6. Determinism: equal input yields equal output.
        let input = [
            occurrence(.open, "I'll send the Atlas deck by Friday.", key: "x", segmentID: "seg-x"),
            occurrence(.done, "We decided to launch in April.", key: "y", segmentID: "seg-y"),
            occurrence(.blocked, "We talked about the weather.", key: "z", segmentID: "seg-z")
        ]
        let first = map(input)
        let second = map(input)
        expect(first == second, "mapping is deterministic")

        // 7. proposedItems builds unconfirmed, untriaged items with verbatim
        //    text, source id, and the derived owner/due.
        let proposed = DownstreamActionMapping.proposedItems(dated)
        expect(proposed.count == 1, "proposedItems is one-to-one with mapped items")
        expect(proposed[0].text == "I'll send the Atlas deck by Friday.",
               "proposed item text is verbatim")
        expect(proposed[0].evidence == dated[0].evidence
                && proposed[0].sourceText == dated[0].sourceText,
               "proposed item keeps verbatim evidence")
        expect(proposed[0].sourceID == "seg-due", "proposed item carries the source id")
        expect(proposed[0].owner == dated[0].owner && proposed[0].due == dated[0].due,
               "proposed item carries the derived owner and due")
        expect(proposed[0].confirmed == false, "proposed item starts unconfirmed")
        expect(proposed[0].assignment == nil && proposed[0].review == nil,
               "assignment and review are left to later layers")
        expect(proposed[0].completed == nil,
               "completed is left for the writeback layer to decide")
        expect(proposed[0].owedTo == nil, "owedTo is not invented")

        // 8. MappedItem flags remain available to the caller.
        let doneMapped = map([
            occurrence(.done, "I'll send the Atlas deck by Friday.", key: "dm", segmentID: "seg-dm")
        ])
        expect(doneMapped[0].completed, "caller can read completed on MappedItem")
        let proposedDone = DownstreamActionMapping.proposedItems(doneMapped)
        expect(proposedDone.count == 1 && proposedDone[0].completed == nil,
               "proposed item still leaves completed nil for the writeback layer")

        for failure in failures { print("FAIL: \(failure)") }
        print("Downstream action mapping checks: \(checks - failures.count)/\(checks) passed.")
        if failures.isEmpty {
            print("State flags, spotter owner/due grounding, no-invention, determinism, and cited proposals are intact.")
            exit(0)
        }
        exit(1)
    }
}
