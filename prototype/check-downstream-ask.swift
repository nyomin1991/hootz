import Foundation

// Standalone, Foundation-only regression harness for downstream Ask evidence
// in MemorySearch.swift (Build 45 Ask integration).
//
// Covers:
//   - "what do I owe" returns only pending/open/blocked occurrences;
//   - "what was decided" returns only decided occurrences;
//   - "what changed since …" returns done occurrences plus subjects carrying
//     a change marker, and nothing unrelated;
//   - "what did <person> say" keeps any state and narrows by subject/owner;
//   - evidence reuses AskEvidence/SearchHit's existing .task citation shape:
//     sourceText and hit.title are the subject verbatim, hit.text and
//     TaskHitInfo.downstreamState carry the closed state token, and the
//     SearchHit id is stable (`task:<occurrence id>`);
//   - relation support attaches an exact transcript segment id only inside
//     the same meeting source;
//   - the deterministic bullet scaffold uses subjects verbatim, is capped at
//     three lines, and is identical across repeated calls;
//   - no-invention: no code path trims, re-cases or rewrites a subject;
//   - prompt, grounding/parseAnswer, extractive fallback, validation and the
//     renumbering merge helper all accept downstream evidence.
//
// Foundation only. Compile on a Mac with Xcode 27 (same MemorySearch closure
// as check-gate4a.swift plus DownstreamModels.swift):
//   xcrun swiftc -parse-as-library prototype/MeetingHistoryView.swift \
//     prototype/MemoryModels.swift prototype/MeetingMemories.swift \
//     prototype/MemorySearch.swift prototype/SearchDate.swift \
//     prototype/ChatHistory.swift prototype/ExtractiveSummarizer.swift \
//     prototype/DownstreamModels.swift \
//     prototype/check-downstream-ask.swift -o /tmp/hootz-check-downstream-ask
//   /tmp/hootz-check-downstream-ask

@main
struct CheckDownstreamAsk {
    static func main() {
        var checks = 0
        var failures: [String] = []

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        let meetingID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let otherMeetingID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let project = "meeting.\(meetingID.uuidString)"
        let otherProject = "meeting.\(otherMeetingID.uuidString)"

        let openID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let blockedID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let pendingID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let decidedID = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        let doneID = UUID(uuidString: "00000000-0000-0000-0000-000000000005")!
        let cancelledID = UUID(uuidString: "00000000-0000-0000-0000-000000000006")!
        let changedOpenID = UUID(uuidString: "00000000-0000-0000-0000-000000000007")!
        let otherID = UUID(uuidString: "00000000-0000-0000-0000-000000000008")!

        let openSubject = "Send the revised budget to Maya"
        // Deliberately odd spacing, casing and punctuation: no path may trim,
        // re-case or rewrite it.
        let blockedSubject = "Maya:  ship  BETA — no draft"
        let pendingSubject = "Book the venue"
        let decidedSubject = "Maya decided to use amber packaging"
        let doneSubject = "Ship the onboarding flow"
        let cancelledSubject = "Rename the pricing page"
        let changedOpenSubject = "The vendor contract changed to annual billing"
        let otherSubject = "Bob sends the invoice"

        let occurrences = [
            DownstreamOccurrence(
                id: openID,
                project: project,
                subject: openSubject,
                state: .open,
                confirmedOwner: "Maya"
            ),
            DownstreamOccurrence(
                id: blockedID,
                project: project,
                subject: blockedSubject,
                state: .blocked,
                confirmedOwner: "Maya"
            ),
            DownstreamOccurrence(
                id: pendingID,
                project: project,
                subject: pendingSubject,
                state: .pending,
                confirmedOwner: nil
            ),
            DownstreamOccurrence(
                id: decidedID,
                project: project,
                subject: decidedSubject,
                state: .decided,
                confirmedOwner: "Maya"
            ),
            DownstreamOccurrence(
                id: doneID,
                project: otherProject,
                subject: doneSubject,
                state: .done,
                confirmedOwner: "Maya"
            ),
            DownstreamOccurrence(
                id: cancelledID,
                project: project,
                subject: cancelledSubject,
                state: .cancelled,
                confirmedOwner: nil
            ),
            DownstreamOccurrence(
                id: changedOpenID,
                project: project,
                subject: changedOpenSubject,
                state: .open,
                confirmedOwner: nil
            ),
            DownstreamOccurrence(
                id: otherID,
                project: otherProject,
                subject: otherSubject,
                state: .open,
                confirmedOwner: "Bob"
            )
        ]

        func support(_ segmentID: String, index: Int) -> DownstreamSupport {
            DownstreamSupport(
                observationField: "state",
                segment: DownstreamSegmentRef(
                    segmentID: segmentID,
                    index: index,
                    revision: 1,
                    speakerOrdinal: 1,
                    startSeconds: Double(index * 4),
                    endSeconds: Double(index * 4 + 3)
                ),
                spanStart: nil,
                spanEnd: nil
            )
        }

        let relations = [
            DownstreamRelation(
                from: openID,
                to: blockedID,
                kind: .blocks,
                support: [support("en-US:3", index: 3)],
                confirmed: true
            ),
            DownstreamRelation(
                from: openID,
                to: otherID,
                kind: .unrelated,
                support: [support("en-US:99", index: 99)],
                confirmed: false
            )
        ]

        // MARK: "owe" selects pending/open/blocked only

        let oweEvidence = MemorySearch.downstreamEvidence(
            occurrences,
            question: "What do I owe?"
        )
        let oweIDs = Set(oweEvidence.compactMap { $0.hit.task?.id })
        expect(
            oweIDs == Set([openID, blockedID, pendingID, changedOpenID, otherID]),
            "an owe question returns exactly the pending/open/blocked occurrences"
        )
        expect(!oweIDs.contains(decidedID), "owe excludes decided")
        expect(!oweIDs.contains(doneID), "owe excludes done")
        expect(!oweIDs.contains(cancelledID), "owe excludes cancelled")
        expect(oweIDs.contains(otherID), "owe without a subject filter keeps every open occurrence")

        for state in [DownstreamOccurrenceState.open, .blocked, .pending] {
            expect(
                oweIDs.contains(where: { id in
                    occurrences.first(where: { $0.id == id })?.state == state
                }),
                "owe returns a \(state.rawValue) occurrence"
            )
        }

        // MARK: "decided" selects decided only

        let decidedEvidence = MemorySearch.downstreamEvidence(
            occurrences,
            question: "What was decided?"
        )
        let decidedIDs = Set(decidedEvidence.compactMap { $0.hit.task?.id })
        expect(decidedIDs == Set([decidedID]), "a decided question returns exactly the decided occurrence")
        expect(
            decidedEvidence.allSatisfy { $0.hit.task?.downstreamState == "decided" },
            "decided evidence carries the decided state token"
        )
        let namedDecided = MemorySearch.downstreamEvidence(
            occurrences,
            question: "What did Maya decide?"
        )
        expect(
            Set(namedDecided.compactMap { $0.hit.task?.id }) == Set([decidedID]),
            "a named decided question still returns the decided occurrence"
        )

        // MARK: "changed" selects done plus subject-changed occurrences

        let changedEvidence = MemorySearch.downstreamEvidence(
            occurrences,
            question: "What changed since Monday?"
        )
        let changedIDs = Set(changedEvidence.compactMap { $0.hit.task?.id })
        expect(
            changedIDs == Set([doneID, changedOpenID]),
            "a changed question returns done plus subject-changed occurrences"
        )
        expect(!changedIDs.contains(decidedID), "changed excludes an unrelated decided occurrence")
        expect(!changedIDs.contains(openID), "changed excludes an unchanged open occurrence")

        // MARK: "said" keeps any state and narrows by subject/owner

        let saidEvidence = MemorySearch.downstreamEvidence(
            occurrences,
            question: "What did Maya say?"
        )
        let saidIDs = Set(saidEvidence.compactMap { $0.hit.task?.id })
        expect(
            saidIDs.contains(openID) && saidIDs.contains(blockedID)
                && saidIDs.contains(decidedID) && saidIDs.contains(doneID),
            "said returns any state whose subject or owner names Maya"
        )
        expect(!saidIDs.contains(otherID), "said excludes a non-matching subject/owner")
        expect(!saidIDs.contains(pendingID), "said excludes a subject/owner with no Maya match")

        // MARK: Evidence reuses AskEvidence and preserves subjects verbatim

        let evidence = MemorySearch.downstreamEvidence(
            occurrences,
            question: "What do I owe?",
            relations: relations
        )
        for item in evidence {
            guard let task = item.hit.task else {
                expect(false, "downstream evidence uses the .task hit shape")
                continue
            }
            let occurrence = occurrences.first(where: { $0.id == task.id })
            expect(occurrence != nil, "downstream evidence comes from a real occurrence")
            expect(item.hit.kind == .task, "downstream evidence keeps the existing .task kind")
            expect(item.sourceText == occurrence?.subject, "sourceText is the subject verbatim")
            expect(item.hit.title == occurrence?.subject, "hit title is the subject verbatim")
            expect(item.hit.text == occurrence?.state.rawValue, "hit text is the state token")
            expect(task.downstreamState == occurrence?.state.rawValue, "task carries the state token")
            expect(task.sourceText == occurrence?.subject, "task sourceText is the subject verbatim")
            expect(task.evidence == occurrence?.subject, "task evidence is the subject verbatim")
            expect(item.hit.id == "task:\(task.id.uuidString)", "hit id is stable from the occurrence id")
            expect(task.downstreamOccurrenceID == task.id, "occurrence id is carried explicitly")
        }
        let blockedItem = evidence.first(where: { $0.hit.task?.id == blockedID })
        expect(
            blockedItem?.sourceText == blockedSubject
                && blockedItem?.hit.title == blockedSubject,
            "odd spacing, casing and punctuation survive untouched"
        )

        // Project "meeting.<uuid>" becomes the meeting link; relation support
        // supplies the exact segment id only within the same meeting.
        let openItem = evidence.first(where: { $0.hit.task?.id == openID })
        expect(openItem?.hit.source.kind == .meeting, "downstream occurrence links to its meeting source")
        expect(openItem?.hit.source.id == meetingID, "meeting.<uuid> project parses to the meeting id")
        expect(openItem?.hit.segmentID == "en-US:3", "same-project relation support attaches the exact segment id")
        let blockedSegment = evidence.first(where: { $0.hit.task?.id == blockedID })?.hit.segmentID
        expect(blockedSegment == "en-US:3", "same-project relation endpoint receives the support segment id")
        let otherChanged = MemorySearch.downstreamEvidence(
            occurrences,
            question: "What changed since Monday?",
            relations: relations
        )
        let doneSegment = otherChanged.first(where: { $0.hit.task?.id == doneID })?.hit.segmentID
        expect(doneSegment == nil, "an unrelated cross-meeting relation never supplies a segment id")
        let changedOpenSegment = otherChanged.first(where: { $0.hit.task?.id == changedOpenID })?.hit.segmentID
        expect(changedOpenSegment == nil, "a relation not touching the occurrence never supplies a segment id")

        // MARK: Deterministic scaffold

        let result = MemorySearch.askWithDownstream(
            question: "What do I owe?",
            occurrences: occurrences,
            relations: relations
        )
        let repeatResult = MemorySearch.askWithDownstream(
            question: "What do I owe?",
            occurrences: occurrences,
            relations: relations
        )
        expect(result.scaffold == repeatResult.scaffold, "the scaffold is deterministic across calls")
        expect(result.evidence == repeatResult.evidence, "downstream evidence is deterministic across calls")
        expect(!result.scaffold.isEmpty, "owe has a fallback scaffold")
        let scaffoldLines = result.scaffold.split(separator: "\n").map(String.init)
        expect(scaffoldLines.count == 3, "the scaffold is capped at three bullets")
        expect(
            scaffoldLines.allSatisfy { $0.hasPrefix("• I owe: ") },
            "every owe bullet uses the deterministic I owe label"
        )
        let scaffoldSubjects = [openSubject, blockedSubject, pendingSubject]
        let scaffoldStates = ["open", "blocked", "pending"]
        for (index, line) in scaffoldLines.enumerated() where index < scaffoldSubjects.count {
            expect(line.contains(scaffoldSubjects[index]),
                   "the scaffold quotes the subject verbatim: \(scaffoldSubjects[index])")
            expect(line.hasSuffix(" — \(scaffoldStates[index])"),
                   "each scaffold bullet ends with its closed state token")
        }
        expect(
            result.scaffold.contains(blockedSubject),
            "the scaffold never trims or rewrites odd subject spacing"
        )

        let changedScaffold = MemorySearch.askWithDownstream(
            question: "What changed since Monday?",
            occurrences: occurrences,
            relations: relations
        ).scaffold
        expect(
            changedScaffold.contains(doneSubject) && changedScaffold.contains(changedOpenSubject),
            "changed scaffold quotes done and subject-changed occurrences verbatim"
        )
        expect(
            changedScaffold.contains("• Changed: \(doneSubject) — done"),
            "changed scaffold labels the done occurrence with its state"
        )
        let decidedScaffold = MemorySearch.askWithDownstream(
            question: "What was decided?",
            occurrences: occurrences,
            relations: relations
        ).scaffold
        expect(
            decidedScaffold == "• Decided: \(decidedSubject) — decided",
            "decided scaffold uses the subject verbatim and the decided state"
        )
        let emptyResult = MemorySearch.askWithDownstream(
            question: "What do I owe?",
            occurrences: [],
            relations: []
        )
        expect(emptyResult.evidence.isEmpty && emptyResult.scaffold.isEmpty,
               "no occurrences produce no evidence and no invented scaffold")

        // MARK: Prompt, grounding, extractive fallback and validation

        let prompt = MemorySearch.askPrompt(question: "What do I owe?", evidence: evidence)
        expect(prompt.contains(openSubject), "the Ask prompt includes the subject verbatim")
        expect(prompt.contains("state: open"), "the Ask prompt includes the reconciled state")
        expect(prompt.contains("not recorded speech"), "downstream evidence is labeled derived, not recorded speech")
        expect(prompt.contains("task:\(openID.uuidString)") == false, "stable ids stay internal to the hit")

        let extractive = MemorySearch.extractiveAnswer(question: "What do I owe?", evidence: evidence)
        expect(!extractive.abstained, "extractive fallback accepts grounded downstream evidence")
        expect(extractive.text.contains(openSubject), "extractive fallback quotes the subject verbatim")
        expect(extractive.text.contains("open"), "extractive fallback keeps the reconciled state")
        expect(extractive.citations.contains(1), "extractive fallback cites the first downstream item")

        expect(
            MemorySearch.validate(evidence, meetings: [], downstream: occurrences).allSatisfy { $0 },
            "downstream evidence validates against the same occurrences"
        )
        let noList = MemorySearch.downstreamEvidence(occurrences, question: "What do I owe?")
        expect(
            MemorySearch.validate(noList, meetings: []).allSatisfy { $0 },
            "validate without an occurrence list keeps downstream rows current for the existing UI"
        )
        let staleOccurrences = occurrences.map { occurrence -> DownstreamOccurrence in
            guard occurrence.id == openID else { return occurrence }
            var copy = occurrence
            copy.state = .done
            return copy
        }
        expect(
            MemorySearch.validate([openItem].compactMap { $0 }, meetings: [], downstream: staleOccurrences) == [false],
            "a changed downstream state is detected as stale when occurrences are supplied"
        )

        // MARK: Renumbering merge helper

        let base = MemorySearch.downstreamEvidence(occurrences, question: "What was decided?")
        let merged = MemorySearch.appendDownstreamEvidence(
            to: base,
            occurrences: occurrences,
            relations: relations,
            question: "What do I owe?"
        )
        expect(merged.evidence.count == base.count + 5, "merge appends owe evidence after existing evidence")
        expect(
            merged.evidence.map(\.number) == Array(1...merged.evidence.count),
            "merge renumbers citations uniquely and consecutively"
        )
        expect(merged.scaffold == result.scaffold, "merge returns the same deterministic scaffold")

        for failure in failures { print("FAIL: \(failure)") }
        print("Downstream Ask checks: \(checks - failures.count)/\(checks) passed.")
        if failures.isEmpty {
            print("Owe/decided/changed/said selection, verbatim subjects, deterministic scaffold, grounding, and validation are intact.")
            exit(0)
        }
        exit(1)
    }
}
