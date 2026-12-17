import Foundation

@main
struct CheckHistory {
    static func main() throws {
        let first = MeetingRecord(
            id: UUID(),
            title: "Prototype planning",
            createdAt: Date(timeIntervalSince1970: 0),
            passes: [
                MeetingTranscriptPass(locale: "en-US", seconds: 1, text: "[0s] Keep the API."),
                MeetingTranscriptPass(locale: "zh-CN", seconds: 1, text: "[1s] 第一批先做五台，不是五十台。")
            ]
        )
        let second = MeetingRecord(
            id: UUID(),
            title: "Battery review",
            createdAt: Date(timeIntervalSince1970: 1),
            passes: []
        )
        let meetings = [first, second]
        precondition(MeetingHistoryView.results(in: meetings, matching: " ").map(\.id) == [second.id, first.id])
        precondition(MeetingHistoryView.results(in: meetings, matching: " api ").map(\.id) == [first.id])
        let mandarin = MeetingHistoryView.results(in: meetings, matching: "先做五台")
        precondition(mandarin.map(\.id) == [first.id])
        precondition(mandarin.first?.preview?.contains("不是五十台") == true)
        precondition(MeetingHistoryView.results(in: meetings, matching: "battery").map(\.id) == [second.id])
        precondition(MeetingHistoryView.results(in: meetings, matching: "Supplier").isEmpty)
        let restored = try JSONDecoder().decode([MeetingRecord].self, from: JSONEncoder().encode(meetings))
        precondition(restored.map(\.id) == meetings.map(\.id))
        let markdown = MeetingMarkdown(meeting: restored[0]).markdown
        precondition(markdown.contains("# Prototype planning") && markdown.contains("## zh\\-CN"))
        precondition(markdown.contains("第一批先做五台，不是五十台。"))

        // Speaker groundwork: anonymous turns only where a diarizer produced a
        // cluster, stable ids/labels, unattributed lines never reassigned, and
        // old stores (no `speakerTurns` key) still decode.
        let assignments = [
            SpeakerClusterAssignment(segmentID: "en-US:0", cluster: "a", start: 0, end: 2),
            SpeakerClusterAssignment(segmentID: "en-US:1", cluster: "a", start: 2, end: 4),
            SpeakerClusterAssignment(segmentID: "en-US:2", cluster: nil, start: 4, end: 5),
            SpeakerClusterAssignment(segmentID: "en-US:3", cluster: "b", start: 5, end: 7),
            SpeakerClusterAssignment(segmentID: "en-US:4", cluster: "a", start: 7, end: 9)
        ]
        let turns = AnonymousSpeakerTurns.build(assignments)
        precondition(turns.count == 3)
        precondition(turns.map(\.displayLabel) == ["Speaker 1", "Speaker 2", "Speaker 1"])
        precondition(turns.map(\.ordinal) == [1, 2, 1])
        precondition(turns[0].segmentIDs == ["en-US:0", "en-US:1"])
        precondition(turns[0].start == 0 && turns[0].end == 4)
        precondition(turns[1].start == 5 && turns[1].end == 7)
        precondition(turns[2].start == 7 && turns[2].end == 9)
        precondition(turns[0].id == SpeakerTurn.stableID(ordinal: 1, firstSegmentID: "en-US:0"))
        precondition(Set(turns.map(\.id)).count == 3)
        precondition(AnonymousSpeakerTurns.build([]).isEmpty)
        precondition(AnonymousSpeakerTurns.build([
            SpeakerClusterAssignment(segmentID: "en-US:0", cluster: nil, start: 0, end: 1),
            SpeakerClusterAssignment(segmentID: "en-US:1", cluster: "  ", start: 1, end: 2)
        ]).isEmpty)

        var spoken = first
        spoken.speakerTurns = turns
        let spokenRows = spoken.transcriptRows(passIndex: 0)
        precondition(spokenRows.count == 1)
        precondition(spokenRows.first?.speaker == "Speaker 1")
        precondition(spoken.hasSpeakerTurns)
        precondition(MeetingMarkdown(meeting: spoken).markdown.contains("Speaker 1: "))

        var labelled = first
        labelled.passes = [MeetingTranscriptPass(locale: "en-US", seconds: 1, text: "[0s] Keep the API.\n[1s] And the export button.")]
        labelled.speakerTurns = AnonymousSpeakerTurns.build([
            SpeakerClusterAssignment(segmentID: "en-US:0", cluster: "a", start: 0, end: 1),
            SpeakerClusterAssignment(segmentID: "en-US:1", cluster: "b", start: 1, end: 2)
        ])
        let labelledRows = labelled.transcriptRows(passIndex: 0)
        precondition(labelledRows.map(\.speaker) == ["Speaker 1", "Speaker 2"])
        precondition(labelledRows.map(\.text) == ["Keep the API.", "And the export button."])
        precondition(MeetingMarkdown(meeting: labelled).markdown.contains("Speaker 2: [1s] And the export button."))

        // A store written before this slice has no `speakerTurns` key.
        let legacyJSON = """
        [{"id":"00000000-0000-0000-0000-000000000001","title":"Legacy","createdAt":0,"passes":[{"locale":"en-US","seconds":1,"text":"[0s] Old line."}]}]
        """
        let legacy = try JSONDecoder().decode([MeetingRecord].self, from: Data(legacyJSON.utf8))
        precondition(legacy.first?.speakerTurns == nil)
        precondition(legacy.first?.speakerDiarization == nil)
        precondition(!(legacy.first?.hasSpeakerTurns ?? true))
        // U4 fields are optional too: an older row has no undo, no marks, and
        // reads as revision 0.
        precondition(legacy.first?.correctionHistory == nil)
        precondition(legacy.first?.unclearFlags == nil)
        precondition(legacy.first?.transcriptRevision == nil)
        precondition(legacy.first?.undoableCorrection == nil)
        let legacyRows = legacy.first?.transcriptRows(passIndex: 0) ?? []
        precondition(legacyRows.count == 1 && legacyRows[0].speaker == nil)

        // U4 undo history is bounded (one level today, most recent last) and
        // bumps the transcript revision without touching speaker evidence.
        var corrected = first
        let firstCorrection = TranscriptCorrection(
            segmentID: "en-US:0",
            previousText: "Keep the API.",
            correctedText: "Keep the API and the export button.",
            at: Date(timeIntervalSince1970: 2)
        )
        corrected.recordCorrection(firstCorrection)
        precondition(corrected.undoableCorrection == firstCorrection)
        precondition(corrected.transcriptRevision == 1)
        corrected.recordCorrection(TranscriptCorrection(
            segmentID: "en-US:0",
            previousText: firstCorrection.correctedText,
            correctedText: "Keep the API.",
            at: Date(timeIntervalSince1970: 3)
        ))
        precondition(corrected.correctionHistory?.count == MeetingRecord.correctionUndoLimit)
        precondition(corrected.undoableCorrection?.correctedText == "Keep the API.")
        precondition(corrected.transcriptRevision == 2)
        let correctedRoundTrip = try JSONDecoder().decode(
            MeetingRecord.self, from: JSONEncoder().encode(corrected)
        )
        precondition(correctedRoundTrip.undoableCorrection?.previousText == firstCorrection.correctedText)

        // Unclear marks are per segment, manual, and clear back to nil.
        var marked = first
        precondition(!marked.isSegmentUnclear("en-US:0"))
        marked.setSegmentUnclear("en-US:0", isUnclear: true)
        precondition(marked.isSegmentUnclear("en-US:0"))
        precondition(!marked.isSegmentUnclear("en-US:1"))
        precondition(marked.unclearFlags?.first?.origin == .manual)
        marked.setSegmentUnclear("en-US:0", isUnclear: false)
        precondition(marked.unclearFlags == nil)

        // U3 alignment: diarizer spans → line clusters. Only genuine overlap
        // attributes a line, the next line's start bounds an open range, and a
        // cluster smaller than a second never earns an ordinal.
        let speakerLines = [
            SpeakerLine(id: "en-US:0", locale: "en-US", start: 0, end: 4),
            SpeakerLine(id: "en-US:1", locale: "en-US", start: 4, end: nil),
            SpeakerLine(id: "en-US:2", locale: "en-US", start: 8, end: 12),
            SpeakerLine(id: "en-US:3", locale: "en-US", start: 20, end: 22),
            SpeakerLine(id: "en-US:4", locale: "en-US", start: 30, end: 30)
        ]
        let speakerSpans = [
            SpeakerSpan(key: "cluster-a", start: 0, end: 5),
            SpeakerSpan(key: "cluster-b", start: 8, end: 12),
            SpeakerSpan(key: "cluster-c", start: 21.9, end: 22)
        ]
        let aligned = SpeakerTurnAlignment.assignments(spans: speakerSpans, lines: speakerLines)
        // Every considered line stays in the list, in timeline order. Lines
        // this pass could not attribute are nil-cluster boundaries; they are
        // deliberately retained so a later line of the same voice cannot merge
        // into an earlier turn across the gap.
        precondition(aligned.map(\.segmentID) == ["en-US:0", "en-US:1", "en-US:2", "en-US:3", "en-US:4"])
        precondition(aligned.map(\.cluster) == ["cluster-a", "cluster-a", "cluster-b", nil, nil])
        // The attributed projection still matches the pre-sentinel contract.
        precondition(aligned.filter { $0.cluster != nil }.map(\.segmentID) == ["en-US:0", "en-US:1", "en-US:2"])
        // Stored ranges are the measured overlap, not an inferred line end:
        // line 1 has no own end, so its span overlap stops at the acoustic
        // span end (5), even though the next line starts at 8.
        precondition(aligned[0].start == 0 && aligned[0].end == 4)
        precondition(aligned[1].start == 4 && aligned[1].end == 5)
        let alignedTurns = AnonymousSpeakerTurns.build(aligned)
        precondition(alignedTurns.map(\.displayLabel) == ["Speaker 1", "Speaker 2"])
        precondition(alignedTurns.map(\.segmentIDs) == [["en-US:0", "en-US:1"], ["en-US:2"]])
        precondition(alignedTurns[0].start == 0 && alignedTurns[0].end == 5)
        precondition(alignedTurns[1].start == 8 && alignedTurns[1].end == 12)
        // A span that runs past the next line's start is bounded by that
        // transcript evidence for the open-ended line: the stored end is 3,
        // not the span's 10.
        let boundedEnd = SpeakerTurnAlignment.assignments(
            spans: [SpeakerSpan(key: "cluster-a", start: 0, end: 10)],
            lines: [
                SpeakerLine(id: "bound-0", locale: "en-US", start: 0, end: nil),
                SpeakerLine(id: "bound-1", locale: "en-US", start: 3, end: 4)
            ]
        )
        precondition(boundedEnd.first?.cluster == "cluster-a")
        precondition(boundedEnd.first?.start == 0 && boundedEnd.first?.end == 3)
        precondition(SpeakerTurnAlignment.assignments(spans: [], lines: speakerLines).isEmpty)
        precondition(SpeakerTurnAlignment.assignments(spans: speakerSpans, lines: []).isEmpty)
        // The same voice split by an unattributed gap must form two turns, not
        // merge across it — the nil boundary flushes the running turn.
        let gapSplit = SpeakerTurnAlignment.assignments(
            spans: [
                SpeakerSpan(key: "cluster-a", start: 0, end: 5),
                SpeakerSpan(key: "cluster-a", start: 20, end: 25)
            ],
            lines: [
                SpeakerLine(id: "en-US:0", locale: "en-US", start: 0, end: 5),
                SpeakerLine(id: "en-US:1", locale: "en-US", start: 6, end: 7),
                SpeakerLine(id: "en-US:2", locale: "en-US", start: 20, end: 25)
            ]
        )
        let gapTurns = AnonymousSpeakerTurns.build(gapSplit)
        precondition(gapTurns.count == 2)
        precondition(gapTurns.map(\.displayLabel) == ["Speaker 1", "Speaker 1"])
        precondition(gapTurns.map(\.segmentIDs) == [["en-US:0"], ["en-US:2"]])

        // An unattributed line between two lines of the same cluster breaks the
        // turn: same voice, same ordinal, but two distinct turns with distinct
        // stable ids. Measured ranges stay on the genuine overlap.
        let gapLines = [
            SpeakerLine(id: "gap-0", locale: "en-US", start: 0, end: 0.5),
            SpeakerLine(id: "gap-1", locale: "en-US", start: 1.5, end: 2.5),
            SpeakerLine(id: "gap-2", locale: "en-US", start: 3, end: 3.5)
        ]
        let gapSpans = [
            SpeakerSpan(key: "cluster-a", start: 0, end: 1),
            SpeakerSpan(key: "cluster-a", start: 3, end: 4)
        ]
        let gapAssignments = SpeakerTurnAlignment.assignments(spans: gapSpans, lines: gapLines)
        precondition(gapAssignments.map(\.cluster) == ["cluster-a", nil, "cluster-a"])
        precondition(gapAssignments.map(\.segmentID) == ["gap-0", "gap-1", "gap-2"])
        let measuredGapTurns = AnonymousSpeakerTurns.build(gapAssignments)
        precondition(measuredGapTurns.count == 2)
        precondition(measuredGapTurns.map(\.displayLabel) == ["Speaker 1", "Speaker 1"])
        precondition(measuredGapTurns.map(\.segmentIDs) == [["gap-0"], ["gap-2"]])
        precondition(Set(measuredGapTurns.map(\.id)).count == 2)
        precondition(measuredGapTurns[0].start == 0 && measuredGapTurns[0].end == 0.5)
        precondition(measuredGapTurns[1].start == 3 && measuredGapTurns[1].end == 3.5)

        // FluidAudio zero-pads its final chunk. Clamping keeps a returned span
        // inside the frames that actually exist and never extends one.
        precondition(SpeakerSpanSanitizer.clamped(
            SpeakerSpan(key: "a", start: 8, end: 14), start: 10, end: 12
        ) == SpeakerSpan(key: "a", start: 10, end: 12))
        precondition(SpeakerSpanSanitizer.clamped(
            SpeakerSpan(key: "a", start: 0, end: 9.5), start: 10, end: 12
        ) == nil)
        precondition(SpeakerSpanSanitizer.clamped(
            SpeakerSpan(key: "a", start: 10.2, end: 11.8), start: 10, end: 12
        )?.end == 11.8)
        precondition(SpeakerSpanSanitizer.clamped(
            SpeakerSpan(key: "a", start: 10, end: .nan), start: 10, end: 12
        ) == nil)

        // Durable diarization evidence explains an absent pass, is optional,
        // and never reports a note when turns were stored.
        var evidenced = first
        evidenced.speakerDiarization = SpeakerDiarizationEvidence(
            status: .modelUnavailable,
            turnCount: 0,
            note: "Transcript saved without speaker turns: the on-device diarization model is not available."
        )
        precondition(evidenced.speakerDiarizationNote?.contains("diarization model") == true)
        precondition(evidenced.speakerTurns == nil)
        let evidenceRoundTrip = try JSONDecoder().decode(
            MeetingRecord.self, from: JSONEncoder().encode(evidenced)
        )
        precondition(evidenceRoundTrip.speakerDiarization == evidenced.speakerDiarization)
        precondition(evidenceRoundTrip.speakerDiarizationNote == evidenced.speakerDiarizationNote)
        var silentEvidence = first
        silentEvidence.speakerTurns = turns
        silentEvidence.speakerDiarization = SpeakerDiarizationEvidence(
            status: .turnsFound, turnCount: turns.count, note: "ignored when turns exist"
        )
        precondition(silentEvidence.speakerDiarizationNote == nil)
        // Two passes over the same audio: one cluster key, one ordinal.
        let crossPass = SpeakerTurnAlignment.assignments(
            spans: [SpeakerSpan(key: "cluster-a", start: 0, end: 40)],
            lines: [
                SpeakerLine(id: "en-US:0", locale: "en-US", start: 1, end: 2),
                SpeakerLine(id: "zh-CN:0", locale: "zh-CN", start: 1.5, end: 2.5)
            ]
        )
        precondition(AnonymousSpeakerTurns.build(crossPass).count == 1)
        precondition(AnonymousSpeakerTurns.build(crossPass).first?.segmentIDs == ["en-US:0", "zh-CN:0"])
        precondition(Set(crossPass.compactMap(\.cluster)) == ["cluster-a"])

        print("History checks passed: ordering, English/Mandarin search, excerpts, empty results, serialization, Markdown text, anonymous speaker turns, gap-split alignment with measured ranges, span clamping, durable diarization evidence, bounded correction undo, unclear marks.")
    }
}
