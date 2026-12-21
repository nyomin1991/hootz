import SwiftUI
import UIKit

// Build 19 meeting reader: a meeting is a document, not a dashboard.
//
// Hootz 2.0 presents that document as an indigo field notebook: an editorial
// header (kicker, serif title, date, real metadata, and quick Summary /
// Transcript jumps), the two reading modes in priority order — the Summary
// card, then the extracted Tasks, Events, and Memories — and the ruled
// Transcript page, so readers can move from takeaways and follow-ups to
// evidence in one motion, with the supplementary sections last. One stable
// order for every route: header and its in-meeting search bar, Summary,
// Tasks, Events, Memories, Transcript, People, Linked notes, Recording
// history. The Sections menu jumps within the one
// scroll. A citation — from Search, Daily Recap, a task, a person, or the
// direct `focusSegmentID` route — scrolls to the exact segment and leaves the
// persimmon margin mark on that line for VoiceOver and for the eye, without
// rearranging the document. Search never calls a model: it matches stored
// transcript text only, and keeps its own jump mark so a source citation's
// exact scroll and highlight are preserved.
//
// Every controller reference is unchanged: corrections, undo, unclear marks,
// speaker naming / "This is me" / reset, action-item confirm/dismiss, person
// suggestions, rename, export, delete, and linked-note creation all still go
// through the same SpeechProbe API and the same stable segment IDs.
//
// Hootz 2.0 is presentation-only: state flags, citation ids, controller
// calls, and the manual-summarize paths are untouched; the surface is
// restyled with the shared notebook tokens (`PopiStyle.surface`,
// `accentWash`, `success`, `warning`, `onAccent`, and the `.hootzPanel()`
// card treatment). The standalone Key-points section, its automatic refresh,
// and the extractive Transcript-excerpt fallback are gone from this screen —
// the unified analysis owns generating the summary plus tasks, events,
// memories, and people for both backends, and without a generated summary the
// page says so honestly and points to the transcript. Tasks, memories, events,
// and Find people are standalone explicit actions over that same semantic
// analysis; the old regex event spotter no longer runs when a meeting opens,
// so weak pattern matches can never fill the Events section on their own.
// Stored key-point data, the model's legacy read paths, and every explicit
// review control are kept: nothing is deleted here, and no generation runs on
// open/reopen.
//
// Build 37 wires the manual summarize action for durable phone debugging:
// while the run is active it shows the worker's real chunk counts (X of Y),
// a real completed/total fraction labeled as chunk completion, the current
// stage, ticking elapsed time, and a clean cancellation path; beneath the
// action the summary card carries a timestamped, compact, copyable
// diagnostic that is mirrored to a UserDefaults checkpoint so the last
// run's stage and trace survive a crash. The checkpoint holds only
// worker-controlled progress messages and a sanitized terminal status —
// never transcript text, identifiers, titles, names, URLs, or raw error
// strings.

struct BetaMeetingView: View {
    let meetingID: UUID
    var focusSegmentID: String? = nil
    let probe: SpeechProbe

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var editing: TranscriptSegment?
    @State private var draft = ""
    @State private var newNote: NoteRecord?
    @State private var rename = false
    @State private var confirmDelete = false
    @State private var errorMessage: String?
    // The model never runs on navigation, only on the explicit action below
    // or after a transcript commit; until then the Summary section shows an
    // honest empty state pointing to the transcript.
    @State private var summarizing = false
    @State private var summaryNotice: String?
    // Build 37: the manual summarize run's live worker report (stage message
    // plus real chunk counts), its cancellable task, and the timestamped
    // trace that drives the live status component and the local
    // diagnostic checkpoint. Only this screen's own runs write these; a
    // checkpoint loaded from storage is shown read-only.
    @State private var summaryProgress: MeetingSummaryProgress?
    @State private var summaryRunTask: Task<Void, Never>?
    @State private var summaryCancelRequested = false
    @State private var summaryCommitted = false
    @State private var summaryTrace: SummaryRunTrace?
    // Same contract for cited action-item suggestions: explicit action only,
    // per-call notice instead of the shared status line.
    @State private var proposingItems = false
    @State private var itemNotice: String?
    /// Build 23: memory-fact extraction from this meeting. Its outcome is a
    /// per-call notice (the store's shared status line is never touched).
    @State private var extractingFacts = false
    @State private var factsNotice: String?
    /// Semantic dated-event extraction from this meeting: the explicit action
    /// over the same unified analysis as Summarize. Its outcome is a per-call
    /// notice and it has its own running state (the store's shared status line
    /// is never touched).
    @State private var findingEvents = false
    @State private var eventsNotice: String?
    // Speaker naming and person suggestions are explicit actions only; both
    // report through their own notice instead of the shared status line.
    @State private var namingSpeaker: Int?
    @State private var speakerNameDraft = ""
    @State private var findingPeople = false
    @State private var peopleNotice: String?
    // The cited line currently carrying the margin mark. Seeded from the
    // direct citation route and moved by in-page source taps; it stays on the
    // selected line until focus changes.
    @State private var highlightedSegmentID: String?
    // In-meeting transcript search. This is deliberately separate from the
    // citation mark above: moving through search results never clears or
    // relocates a citation the reader arrived with.
    @State private var searchQuery = ""
    @State private var searchMatchIndex = -1
    @State private var searchHighlightedSegmentID: String?
    @FocusState private var searchFieldFocused: Bool
    // Re-transcription of a completed job is now an explicit meeting action
    // (it used to sit on the queue's Ready row). Its outcome is reported here,
    // where the reader can see the meeting it will never replace.
    @State private var retranscribeNotice: String?
    @State private var retranscribeFailed = false
    // One lazily built, correctly invalidated projection of this meeting's
    // transcript. Rows, citation lookups and stale checks read this instead of
    // rebuilding `MeetingRecord.segments` / `timelineRows` per row or tap.
    @State private var lookupCache = MeetingReadLookupCache()
    // Playback status mirrored from `TranscriptPlayback.isPlaying` so the
    // transcript header can show a small "Playing…" indicator and Stop action
    // that also clears when the audio finishes on its own.
    @State private var playbackIsActive = false
    // Reconciled downstream occurrences cited to this meeting, shown as a
    // compact "Decisions & changes" readout in the Summary area when present.
    @State private var downstreamOccurrences: [DownstreamOccurrence] = []

    /// Slightly smaller than the title used to be, but still a title style so
    /// Dynamic Type keeps scaling it.
    @ScaledMetric(relativeTo: .caption2) private var transcriptStampInset: CGFloat = 52

    /// Editorial-header symbol tile; scales with body text like every other
    /// glyph on the page.
    @ScaledMetric(relativeTo: .body) private var headerSymbolSize: CGFloat = 34

    /// Anchors for the Sections menu. Each is attached to a section header.
    private enum Anchor: String {
        case search = "meeting.section.search"
        case passage = "meeting.section.passage"
        case transcript = "meeting.section.transcript"
        case actions = "meeting.section.actions"
        case events = "meeting.section.events"
        case memories = "meeting.section.memories"
        case people = "meeting.section.people"
        case notes = "meeting.section.notes"
        case history = "meeting.section.history"
    }

    var body: some View {
        if let meeting = probe.meetings.first(where: { $0.id == meetingID }) {
            let evidence = MeetingReadLookupCache.Key(meeting)
            let lookup = lookupCache.resolved(for: meeting, key: evidence)
            ScrollViewReader { scroll in
                List {
                    documentHeader(for: meeting, scroll: scroll)
                    meetingSearchSection(for: meeting, lookup: lookup, scroll: scroll)
                    passageSection(for: meeting, scroll: scroll)
                    // The extracted sections sit directly below Summary and
                    // above the Transcript, so the document reads as one
                    // coherent page: takeaways, follow-ups, then evidence.
                    actionItemsSection(for: meeting, lookup: lookup, scroll: scroll)
                    eventsSection(for: meeting, lookup: lookup, scroll: scroll)
                    memoriesSection(for: meeting, lookup: lookup)
                    if !meeting.passes.isEmpty {
                        transcriptSection(for: meeting, lookup: lookup)
                    }
                    peopleSection(for: meeting, lookup: lookup, scroll: scroll)
                    linkedNotesSection(for: meeting)
                    if let events = meeting.captureGaps, !events.isEmpty {
                        captureHistory(events)
                    }
                }
                .listStyle(.plain)
                .listSectionSpacing(16)
                .scrollContentBackground(.hidden)
                .background(PopiStyle.canvas)
                // Opening a meeting never generates anything: the old
                // automatic regex event pass is gone, so weak pattern matches
                // cannot fill Events on their own. Events (like Tasks,
                // Memories, and Find people) are extracted only by the
                // explicit semantic actions below, over the same unified
                // analysis Summarize uses.
                //
                // Build 37: load the durable last-run summarize diagnostic.
                // The UserDefaults checkpoint survives crashes and
                // relaunches; a run on this screen (live or finished)
                // always outranks whatever was stored, so loading never
                // clobbers it.
                .task {
                    loadPersistedSummaryDiagnostic()
                }
                // Keep the transcript header's playback indicator in step
                // with the shared playback controller, including when audio
                // finishes naturally.
                .task {
                    await observePlaybackState()
                }
                // Load this meeting's downstream occurrences for the Summary
                // readout; reload when the transcript revision or summarize
                // run changes so fresh output appears without leaving the page.
                .task(id: downstreamLoadKey(for: meeting)) {
                    await refreshDownstreamOccurrences(for: meetingID)
                }
                // The inline search bar lives above the sections, but once a
                // result jumps to the transcript it scrolls away. This compact
                // pinned row keeps count, previous/next and clear reachable
                // while a query is active, without moving or clearing a source
                // citation's exact scroll and mark.
                .safeAreaInset(edge: .top, spacing: 0) {
                    meetingSearchInset(for: meeting, lookup: lookup, scroll: scroll)
                }
                .scrollDismissesKeyboard(.interactively)
                // The page heading is the meeting's title; leave the bar for
                // native Back and the two menus instead of repeating it.
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        sectionsMenu(for: meeting, scroll: scroll)
                    }
                    ToolbarItem(placement: .primaryAction) {
                        meetingActionsMenu(for: meeting)
                    }
                }
                .task(id: focusSegmentID) {
                    guard let focusSegmentID else { return }
                    highlightedSegmentID = focusSegmentID
                    scroll.scrollTo(focusSegmentID, anchor: .center)
                }
            }
            .onDisappear { TranscriptPlayback.stop() }
            .sheet(item: $newNote) { BetaNoteEditor(probe: probe, note: $0) }
            .sheet(item: $editing) { segment in
                NavigationStack {
                    Form {
                        Section("Transcript text") {
                            TextEditor(text: $draft).frame(minHeight: 140)
                        }
                    }
                    .navigationTitle("Correct transcript")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editing = nil } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") {
                                perform {
                                    try probe.correctSegment(meetingID: meetingID, segmentID: segment.id, text: draft)
                                    editing = nil
                                }
                            }
                            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .alert("Could not save correction", isPresented: showingError) {
                        Button("OK", role: .cancel) { errorMessage = nil }
                    } message: { Text(errorMessage ?? "") }
                }
            }
            .alert("Rename meeting", isPresented: $rename) {
                TextField("Title", text: $draft)
                Button("Save") { perform { try probe.renameMeeting(meetingID, title: draft) } }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Name this speaker", isPresented: Binding(
                get: { namingSpeaker != nil },
                set: { if !$0 { namingSpeaker = nil } }
            )) {
                TextField("Name", text: $speakerNameDraft)
                Button("Save") {
                    guard let ordinal = namingSpeaker else { return }
                    let name = speakerNameDraft
                    namingSpeaker = nil
                    perform { try probe.setSpeakerName(meetingID: meetingID, ordinal: ordinal, name: name) }
                }
                Button("Cancel", role: .cancel) { namingSpeaker = nil }
            } message: {
                Text("This only labels the speaker. The transcript text is unchanged, and a blank name resets the label.")
            }
            .alert("Delete this meeting?", isPresented: $confirmDelete) {
                Button("Delete", role: .destructive) {
                    perform { try probe.deleteMeeting(meetingID); dismiss() }
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text("This removes the local transcript and its links from Hootz.") }
            .alert("Could not update meeting", isPresented: Binding(
                get: { editing == nil && errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        } else {
            ContentUnavailableView("Meeting unavailable", systemImage: "doc")
        }
    }

    // MARK: - Header

    /// The document's editorial header: a type kicker, the meeting's own
    /// title in the editorial serif, the captured date, and the real
    /// metadata stored with the record (recorded duration, recognition
    /// languages, stored speaker count). Nothing here is derived beyond
    /// what the record already carries; absent facts are omitted rather
    /// than guessed. The title is rendered verbatim (`Text(String)`), so a
    /// user-authored name is never run through the string catalog.
    private func documentHeader(for meeting: MeetingRecord, scroll: ScrollViewProxy) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "waveform")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(PopiStyle.jade)
                        .frame(width: headerSymbolSize, height: headerSymbolSize)
                        .background(
                            PopiStyle.accentWash,
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                        )
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 5) {
                        Text("Conversation")
                            .font(.footnote.weight(.semibold))
                            .textCase(.uppercase)
                            .foregroundStyle(PopiStyle.jade)
                        Text(meeting.title)
                            .font(.system(.title2, design: .serif).weight(.semibold))
                            .foregroundStyle(PopiStyle.ink)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(Self.documentDate(meeting.createdAt))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(PopiStyle.secondaryInk)
                        if let facts = Self.documentFactsText(for: meeting) {
                            facts
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(PopiStyle.secondaryInk)
                        }
                    }
                }
                .accessibilityElement(children: .combine)

                quickJumps(for: meeting, scroll: scroll)

                if let events = meeting.captureGaps, !events.isEmpty {
                    Button {
                        jump(to: .history, with: scroll)
                    } label: {
                        Label("Recording has gaps · View history", systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .frame(minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(PopiStyle.warning)
                    .buttonStyle(.borderless)
                }
                if let retranscribeNotice {
                    Label(
                        retranscribeNotice,
                        systemImage: retranscribeFailed
                            ? "exclamationmark.triangle"
                            : "checkmark.circle"
                    )
                    .font(.footnote)
                    .foregroundStyle(retranscribeFailed ? PopiStyle.warning : PopiStyle.success)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 4)
            .meetingRow()
        }
    }

    private static func documentDate(_ date: Date) -> String {
        let day = date.formatted(.dateTime.weekday(.wide).day().month(.wide))
        let time = date.formatted(date: .omitted, time: .shortened)
        return "\(day) · \(time)"
    }

    /// Clear quick jumps near the title. Both scroll to existing section
    /// anchors in the one List, so neither hides nor recreates content and
    /// ScrollViewReader's citation/segment anchors stay stable.
    private func quickJumps(for meeting: MeetingRecord, scroll: ScrollViewProxy) -> some View {
        HStack(spacing: 8) {
            Button {
                jump(to: .passage, with: scroll)
            } label: {
                Label("Summary", systemImage: "text.quote")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(PopiStyle.jade)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(PopiStyle.accentWash, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Jump to Summary")
            .accessibilityHint("Scrolls to the summary")
            if !meeting.passes.isEmpty {
                Button {
                    jump(to: .transcript, with: scroll)
                } label: {
                    Label("Transcript", systemImage: "text.alignleft")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(PopiStyle.jade)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(PopiStyle.accentWash, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Jump to Transcript")
                .accessibilityHint("Scrolls to the transcript")
            }
        }
    }

    /// The document's real metadata as one wrapping line. Each part comes
    /// from the stored record: the longest recorded pass duration (parallel
    /// passes share one capture), the distinct recognition languages, and
    /// the stored anonymous speaker count. Concatenated `Text` runs keep
    /// every fact wrappable under Dynamic Type.
    private static func documentFactsText(for meeting: MeetingRecord) -> Text? {
        var parts: [Text] = []
        if let duration = meeting.passes.map(\.seconds).max(),
           duration > 0,
           let clock = TranscriptTiming.clockString(duration) {
            parts.append(Text("Recorded \(clock)"))
        }
        let languages = documentLanguages(for: meeting)
        if !languages.isEmpty {
            parts.append(Text(languages))
        }
        let speakers = Set((meeting.speakerTurns ?? []).map(\.ordinal)).count
        if speakers > 0 {
            if speakers == 1 {
                parts.append(Text("1 speaker"))
            } else {
                parts.append(Text("\(speakers) speakers"))
            }
        }
        guard let first = parts.first else { return nil }
        return parts.dropFirst().reduce(first) { $0 + Text(verbatim: " · ") + $1 }
    }

    /// Distinct recognition languages in pass order, e.g. "EN + 中文".
    private static func documentLanguages(for meeting: MeetingRecord) -> String {
        var seen = Set<String>()
        let names = meeting.passes.compactMap { pass -> String? in
            let code = pass.locale
                .split(separator: "-", maxSplits: 1)
                .first
                .map(String.init)
                ?? pass.locale
            let name: String
            switch code.lowercased() {
            case "en": name = "EN"
            case "zh", "cmn", "yue": name = "中文"
            default: name = code.uppercased()
            }
            return seen.insert(name).inserted ? name : nil
        }
        return names.joined(separator: " + ")
    }

    // MARK: - Sections menu

    private func sectionsMenu(for meeting: MeetingRecord, scroll: ScrollViewProxy) -> some View {
        Menu {
            Button("Search", systemImage: "magnifyingglass") { jump(to: .search, with: scroll) }
            Button("Summary", systemImage: "text.quote") {
                jump(to: .passage, with: scroll)
            }
            if !meeting.passes.isEmpty {
                Button("Transcript", systemImage: "text.alignleft") { jump(to: .transcript, with: scroll) }
            }
            Button("Tasks", systemImage: "checklist") { jump(to: .actions, with: scroll) }
            Button("Events", systemImage: "calendar.badge.plus") { jump(to: .events, with: scroll) }
            Button("Memories", systemImage: "sparkles") { jump(to: .memories, with: scroll) }
            Button("People", systemImage: "person.2") { jump(to: .people, with: scroll) }
            Button("Linked notes", systemImage: "link") { jump(to: .notes, with: scroll) }
            if let events = meeting.captureGaps, !events.isEmpty {
                Button("Recording history", systemImage: "clock.arrow.circlepath") {
                    jump(to: .history, with: scroll)
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text("Sections")
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .font(.subheadline)
        }
        .accessibilityLabel("Sections")
        .accessibilityHint("Jump to part of this meeting")
    }

    // MARK: - Meeting actions

    /// The meeting-level menu. Re-transcription of this meeting's completed
    /// job lives here now (the queue's Ready row no longer carries it), gated
    /// exactly as before by `hasAudioForRetranscription`. The action queues a
    /// separate job over the same audio: it never edits or replaces this
    /// meeting's transcript, and an idempotent replay is reported honestly.
    private func meetingActionsMenu(for meeting: MeetingRecord) -> some View {
        Menu {
            Button("Rename", systemImage: "pencil") {
                draft = meeting.title
                rename = true
            }
            ShareLink(item: MeetingMarkdown(meeting: meeting), preview: SharePreview(meeting.title)) {
                Label("Export Markdown", systemImage: "square.and.arrow.up")
            }
            retranscriptionMenu(for: meeting)
            Button("Delete meeting", systemImage: "trash", role: .destructive) {
                confirmDelete = true
            }
        } label: {
            Label("Meeting actions", systemImage: "ellipsis.circle")
        }
    }

    /// The one audio-gated re-transcription control, reused by Meeting actions
    /// and by the People section when this recording stored no speaker turns.
    /// It appears only while the completed job's audio is still retained; a
    /// replay is reported honestly and this meeting's transcript is unchanged.
    @ViewBuilder
    private func retranscriptionMenu(for meeting: MeetingRecord) -> some View {
        if let job = completedJob(for: meeting),
           probe.hasAudioForRetranscription(job.id) {
            Menu {
                ForEach(SpeechEngineKind.allCases) { engine in
                    Button {
                        retranscribe(job, with: engine)
                    } label: {
                        Text(
                            engine == job.engine
                                ? "\(engine.displayName) (current)"
                                : engine.displayName
                        )
                    }
                }
            } label: {
                Label("Re-transcribe with…", systemImage: "arrow.triangle.2.circlepath.circle")
            }
        }
    }

    /// The newest completed job whose result is this exact meeting. Older
    /// meetings (or meetings with no durable job) simply do not show the
    /// re-transcribe action.
    private func completedJob(for meeting: MeetingRecord) -> TranscriptionJob? {
        probe.transcriptionJobs
            .filter { $0.state == .completed && $0.resultMeetingID == meeting.id }
            .max { $0.updatedAt < $1.updatedAt }
    }

    /// Same UI-only contract as the queue row: queue a NEW transcription of
    /// the same audio with `engine`, leave this transcript untouched, and
    /// report the outcome in the header. A thrown error is the service's own
    /// explicit message.
    private func retranscribe(_ job: TranscriptionJob, with engine: SpeechEngineKind) {
        let engineName = engine.displayName
        do {
            guard let newJob = try probe.retranscribeJob(job.id, engine: engine) else {
                retranscribeNotice = nil
                return
            }
            switch newJob.state {
            case .completed:
                retranscribeNotice = "This audio was already re-transcribed with \(engineName) — nothing new was queued."
            case .failed:
                retranscribeNotice = "A \(engineName) re-transcription of this audio already exists but needs attention; retry or delete it in the queue."
            case .cancelled:
                // Cancelled jobs are not listed in the queue, so nothing here
                // tells the reader to go retry one there.
                retranscribeNotice = "An earlier \(engineName) re-transcription of this audio was cancelled; nothing new was queued."
            case .queued, .claimed, .awaitingRetry:
                retranscribeNotice = "A \(engineName) re-transcription of this same audio is already "
                    + (newJob.state == .claimed ? "running. " : "queued. ")
                    + "When it finishes it appears as a separate meeting; this transcript is unchanged."
            }
            retranscribeFailed = false
        } catch {
            retranscribeNotice = error.localizedDescription
            retranscribeFailed = true
        }
    }

    private func jump(to anchor: Anchor, with scroll: ScrollViewProxy) {
        if reduceMotion {
            scroll.scrollTo(anchor.rawValue, anchor: .top)
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                scroll.scrollTo(anchor.rawValue, anchor: .top)
            }
        }
    }

    /// Reveals an in-page citation: jump, move the margin mark, keep the row
    /// id as the stable anchor. No nearest-timestamp substitution.
    private func reveal(_ segmentID: String, with scroll: ScrollViewProxy) {
        highlightedSegmentID = segmentID
        if reduceMotion {
            scroll.scrollTo(segmentID, anchor: .center)
        } else {
            withAnimation { scroll.scrollTo(segmentID, anchor: .center) }
        }
    }

    /// The source anchor shared by the extracted sections: a small indigo
    /// pill that jumps to the exact cited transcript line and carries its
    /// own visual hierarchy, so evidence links read as links. The 44-point
    /// target extends beyond the visible capsule.
    private func citedLineAnchor(
        for segment: TranscriptSegment,
        id: String,
        scroll: ScrollViewProxy
    ) -> some View {
        Button {
            reveal(id, with: scroll)
        } label: {
            Label(
                segment.displayStamp.map { "Cited line \($0)" } ?? "Cited line",
                systemImage: "arrow.down.circle"
            )
            .font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(PopiStyle.jade)
            .padding(.horizontal, 10)
            .padding(.vertical, 2)
            .background(PopiStyle.accentWash, in: Capsule())
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityHint("Scrolls to this line in the transcript")
    }

    // MARK: - In-meeting search

    /// Literal, case-insensitive search over stored transcript text only. It
    /// understands mixed English/Mandarin input because it never tokenizes or
    /// translates: it looks for the typed substring in each line. Width and
    /// diacritic folding additionally let full-width and accented spellings
    /// match. No model, index, network, or rewrite is involved.
    private func searchMatches(
        for meeting: MeetingRecord,
        lookup: MeetingReadLookup
    ) -> [TranscriptTimelineRow] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return lookup.timelineRows.filter { row in
            row.segment.text.range(
                of: query,
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
            ) != nil
        }
    }

    private func meetingSearchSection(
        for meeting: MeetingRecord,
        lookup: MeetingReadLookup,
        scroll: ScrollViewProxy
    ) -> some View {
        let matches = searchMatches(for: meeting, lookup: lookup)
        let queryIsEmpty = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .accessibilityHidden(true)
                    TextField("Search transcript", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .focused($searchFieldFocused)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit {
                            advanceSearchMatch(by: 1, matches: matches, scroll: scroll)
                        }
                        .accessibilityLabel("Search this meeting's transcript")
                    if !queryIsEmpty {
                        Button {
                            clearSearch()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.footnote)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, queryIsEmpty ? 12 : 0)
                .frame(minHeight: 44)
                .background(PopiStyle.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(PopiStyle.rule, lineWidth: 1)
                )

                HStack(spacing: 4) {
                    Text(searchStatusText(matchCount: matches.count, queryIsEmpty: queryIsEmpty))
                        .font(.caption)
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button {
                        advanceSearchMatch(by: -1, matches: matches, scroll: scroll)
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.footnote.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(matches.isEmpty ? PopiStyle.secondaryInk.opacity(0.4) : PopiStyle.jade)
                    .disabled(matches.isEmpty)
                    .accessibilityLabel("Previous transcript match")
                    Button {
                        advanceSearchMatch(by: 1, matches: matches, scroll: scroll)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.footnote.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(matches.isEmpty ? PopiStyle.secondaryInk.opacity(0.4) : PopiStyle.jade)
                    .disabled(matches.isEmpty)
                    .accessibilityLabel("Next transcript match")
                }
            }
            .meetingRow()
            .onChange(of: searchQuery) { _, _ in
                // A new query starts a new result set; the highlight is cleared
                // without touching the citation mark the route arrived with.
                searchMatchIndex = -1
                searchHighlightedSegmentID = nil
            }
        } header: {
            sectionHeader("Search transcript", anchor: .search)
        }
    }

    /// Pinned, compact search navigation shown only while a query is active.
    /// It repeats the count and previous/next/clear controls so the reader can
    /// keep moving through exact matching lines after the inline field has
    /// scrolled away. It never changes `highlightedSegmentID`, so the citation
    /// the route arrived with keeps its exact position and persimmon mark.
    @ViewBuilder
    private func meetingSearchInset(
        for meeting: MeetingRecord,
        lookup: MeetingReadLookup,
        scroll: ScrollViewProxy
    ) -> some View {
        let queryIsEmpty = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !queryIsEmpty {
            let matches = searchMatches(for: meeting, lookup: lookup)
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .accessibilityHidden(true)
                Text(searchStatusText(matchCount: matches.count, queryIsEmpty: false))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .accessibilityLabel(
                        "Search results: \(searchStatusText(matchCount: matches.count, queryIsEmpty: false))"
                    )
                Spacer(minLength: 8)
                Button {
                    advanceSearchMatch(by: -1, matches: matches, scroll: scroll)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.footnote.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(matches.isEmpty ? PopiStyle.secondaryInk.opacity(0.4) : PopiStyle.jade)
                .disabled(matches.isEmpty)
                .accessibilityLabel("Previous transcript match")
                Button {
                    advanceSearchMatch(by: 1, matches: matches, scroll: scroll)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(matches.isEmpty ? PopiStyle.secondaryInk.opacity(0.4) : PopiStyle.jade)
                .disabled(matches.isEmpty)
                .accessibilityLabel("Next transcript match")
                Button {
                    clearSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.footnote)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(PopiStyle.secondaryInk)
                .accessibilityLabel("Clear transcript search")
            }
            .padding(.leading, 20)
            .padding(.trailing, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(PopiStyle.surface)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(PopiStyle.rule)
                    .frame(height: 0.5)
                    .accessibilityHidden(true)
            }
        }
    }

    private func searchStatusText(matchCount: Int, queryIsEmpty: Bool) -> String {
        if queryIsEmpty { return "Search this meeting's lines." }
        if matchCount == 0 { return "No matches." }
        let noun = matchCount == 1 ? "match" : "matches"
        if searchMatchIndex >= 0, searchMatchIndex < matchCount {
            return "\(searchMatchIndex + 1) of \(matchCount) \(noun)."
        }
        return "\(matchCount) \(noun)."
    }

    /// Next/previous wrap through the exact matching rows in transcript order.
    /// Only `searchHighlightedSegmentID` moves; a citation's persimmon mark
    /// and `highlightedSegmentID` stay exactly where the source route put them.
    private func advanceSearchMatch(
        by delta: Int,
        matches: [TranscriptTimelineRow],
        scroll: ScrollViewProxy
    ) {
        // Next/previous/submit always put the keyboard away so the jumped-to
        // line and its exact citation are fully visible.
        searchFieldFocused = false
        guard !matches.isEmpty else { return }
        let next: Int
        if searchMatchIndex < 0 {
            next = delta >= 0 ? 0 : matches.count - 1
        } else {
            next = (searchMatchIndex + delta + matches.count) % matches.count
        }
        searchMatchIndex = next
        let segmentID = matches[next].id
        searchHighlightedSegmentID = segmentID
        if reduceMotion {
            scroll.scrollTo(segmentID, anchor: .center)
        } else {
            withAnimation { scroll.scrollTo(segmentID, anchor: .center) }
        }
    }

    private func clearSearch() {
        searchFieldFocused = false
        searchQuery = ""
        searchMatchIndex = -1
        searchHighlightedSegmentID = nil
    }

    // MARK: - Opening passage

    /// A generated summary is labeled Summary. Without one there is no
    /// extractive excerpt fallback: the section says so honestly and offers a
    /// jump to the transcript instead. The generate action and its per-call
    /// notice are unchanged, and opening the document never runs the model.
    /// Build 37: while the generate action runs, its live chunk status sits
    /// directly beneath it, and the durable summarize diagnostic card stays
    /// beneath that (easy to find, never moved).
    ///
    /// Hootz 2.0 gives the takeaways their own document mode: a generated
    /// summary sits on a paper panel with a leading accent rule, and the
    /// generate action is the page's one prominent indigo button. The copy
    /// makes clear that Summarize also finds tasks, events, memories, and
    /// people. A failed run leaves the honest empty panel exactly where it was.
    private func passageSection(for meeting: MeetingRecord, scroll: ScrollViewProxy) -> some View {
        Section {
            if let summary = meeting.displaySummary {
                summaryParagraph(for: meeting, summary: summary, scroll: scroll)
                    .hootzPanel()
                    .overlay(alignment: .leading) {
                        // The takeaways mode carries an accent rule in the
                        // margin; the evidence mode below is the ruled page.
                        Capsule()
                            .fill(PopiStyle.jade)
                            .frame(width: 4)
                            .padding(.vertical, 10)
                            .accessibilityHidden(true)
                    }
                    .meetingRow()
                Text("Verify against the transcript.")
                    .font(.footnote)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .meetingRow(top: 6, bottom: 0)
            } else if meeting.hasTranscriptText {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No summary yet.")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(PopiStyle.ink)
                    Text("Summarize this meeting to generate a summary and find tasks, events, memories, and people. The transcript is below.")
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .hootzPanel()
                .meetingRow()
                if !meeting.passes.isEmpty {
                    Button {
                        jump(to: .transcript, with: scroll)
                    } label: {
                        Label("Jump to transcript", systemImage: "text.alignleft")
                            .font(.subheadline.weight(.semibold))
                            .frame(minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(PopiStyle.jade)
                    .buttonStyle(.borderless)
                    .meetingRow(top: 2, bottom: 2)
                }
            } else {
                Text("No transcript text was saved, so there is nothing to summarize.")
                    .font(.body)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .meetingRow()
            }
            if DownstreamService.isEnabled, !downstreamOccurrences.isEmpty {
                downstreamReadout
                    .hootzPanel()
                    .meetingRow(top: 2, bottom: 2)
            }
            if meeting.hasTranscriptText {
                Button {
                    generateSummary()
                } label: {
                    Label(
                        summarizing
                            ? "Summarizing…"
                            : (meeting.displaySummary == nil ? "Summarize meeting" : "Regenerate summary"),
                        systemImage: "sparkles"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PopiStyle.onAccent)
                }
                .buttonStyle(.borderedProminent)
                .tint(PopiStyle.jade)
                .disabled(summarizing || standaloneAnalysisRunning || probe.recording)
                .meetingRow(top: 8, bottom: 2)
                Text("Summarize also finds tasks, events, memories, and people from the transcript.")
                    .font(.footnote)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .meetingRow(top: 0, bottom: 4)
            }
            if summarizing {
                summaryRunActiveStatus
                    .hootzPanel()
                    .meetingRow(top: 2, bottom: 2)
            }
            if let summaryNotice {
                Text(summaryNotice)
                    .font(.footnote)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .meetingRow(top: 2, bottom: 2)
            }
            if let summaryTrace {
                summaryDiagnosticCard(summaryTrace)
                    .hootzPanel()
                    .meetingRow(top: 2, bottom: 2)
            }
        } header: {
            sectionHeader("Summary", anchor: .passage)
        }
    }

    // MARK: - Summary evidence (downstream occurrences)

    /// Compact, terse evidence readout in the Summary area: each reconciled
    /// downstream occurrence cited to this meeting as "subject — state", with
    /// the subject kept verbatim. The caller shows it only while enabled and
    /// non-empty.
    private var downstreamReadout: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Decisions & changes", systemImage: "arrow.triangle.branch")
                .font(.caption.weight(.semibold))
                .foregroundStyle(PopiStyle.secondaryInk)
            ForEach(downstreamOccurrences, id: \.id) { occurrence in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("•")
                        .foregroundStyle(PopiStyle.jade)
                    Text(verbatim: "\(occurrence.subject) — \(occurrence.state.rawValue)")
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    /// Identity of the inputs that can change this meeting's occurrence list:
    /// the meeting, its transcript revision, and whether a summarize run is in
    /// flight (finishing one can reconcile new occurrences).
    private func downstreamLoadKey(for meeting: MeetingRecord) -> String {
        "\(meeting.id.uuidString)|\(meeting.transcriptRevision ?? 0)|\(summarizing)"
    }

    /// Reads the shared downstream ledger and keeps only occurrences whose
    /// project is this meeting. Always empties when the pipeline is disabled.
    private func refreshDownstreamOccurrences(for meetingID: UUID) async {
        guard DownstreamService.isEnabled else {
            if !downstreamOccurrences.isEmpty { downstreamOccurrences = [] }
            return
        }
        let all = await DownstreamService.shared.occurrences()
        guard !Task.isCancelled else { return }
        let project = "meeting.\(meetingID.uuidString)"
        downstreamOccurrences = all.filter { $0.project == project }
    }

    /// Build 37.1: a generated summary is a bullet list. When the stored
    /// citations line up with the bullets, each bullet is a tap that scrolls
    /// back to exactly the transcript line it came from; otherwise (an older
    /// summary, or a single-pass prose summary) the text is shown as-is.
    private func summaryParagraph(for meeting: MeetingRecord, summary: String, scroll: ScrollViewProxy) -> some View {
        let note = StoredMeetingSummary.isPartial(meeting.summary)
            ? partialSummaryPrefix(in: summary)
            : nil
        let body = StoredMeetingSummary.body(of: summary) ?? summary
        let lines = body
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        return VStack(alignment: .leading, spacing: 8) {
            if let note {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
            if !lines.isEmpty, let citations = meeting.summaryCitations,
               citations.count == lines.count {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    Button {
                        if let segmentID = citationSegmentID(meeting: meeting, lineNumber: citations[index]) {
                            reveal(segmentID, with: scroll)
                        }
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("•")
                                .foregroundStyle(PopiStyle.jade)
                            Text(line)
                                .font(.body)
                                .foregroundStyle(PopiStyle.ink)
                                .multilineTextAlignment(.leading)
                                .textSelection(.enabled)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Scrolls to this line in the transcript")
                }
            } else {
                Text(body)
                    .font(.body)
                    .foregroundStyle(PopiStyle.ink)
                    .textSelection(.enabled)
            }
        }
    }

    /// The leading sentence of a partial summary ("Partial summary. …") for a
    /// caption; nil when nothing is stored before the claim body.
    private func partialSummaryPrefix(in stored: String) -> String? {
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard StoredMeetingSummary.isPartial(trimmed),
              let separator = trimmed.range(of: StoredMeetingSummary.paragraphSeparator) else {
            return nil
        }
        let prefix = String(trimmed[..<separator.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.isEmpty ? nil : prefix
    }

    /// The transcript segment for a 1-based cited line number (the position in
    /// the meeting's time-ordered projection); nil when the number is stale.
    private func citationSegmentID(meeting: MeetingRecord, lineNumber: Int) -> String? {
        let ordered = MeetingSummarizer.timeOrderedSegments(for: meeting)
        guard lineNumber > 0, lineNumber <= ordered.count else { return nil }
        return ordered[lineNumber - 1].id
    }

    /// True while any standalone extraction (tasks, memories, events, or
    /// people) is running on this screen. They share the one on-device
    /// analysis path with Summarize, so the two never run over the same
    /// meeting at once from this screen.
    private var standaloneAnalysisRunning: Bool {
        proposingItems || extractingFacts || findingEvents || findingPeople
    }

    private func generateSummary() {
        // Safe re-entry: `summarizing` guards this screen, and the
        // process-wide gate guards every instance of it. A run keeps going
        // after its screen is popped (the model's work is never discarded),
        // so a fresh screen must not start a second concurrent pass over
        // the same store, and rapid taps can never queue two runs.
        guard !summarizing else { return }
        if standaloneAnalysisRunning {
            summaryNotice = "An extraction is already running for this meeting. Try again when it finishes."
            return
        }
        if ManualSummaryRunGate.isRunning {
            summaryNotice = "A summarize run from another screen is still in progress."
            return
        }
        summaryNotice = nil
        summaryProgress = nil
        summaryCancelRequested = false
        summaryCommitted = false
        let start = Date()
        summaryTrace = SummaryRunTrace(
            startedAt: start,
            updatedAt: start,
            status: .running,
            origin: .thisScreen,
            droppedLineCount: 0,
            lines: [
                Self.traceLine(at: start, message: "manual summarize started", completedChunks: nil, totalChunks: nil)
            ]
        )
        persistSummaryCheckpoint()
        ManualSummaryRunGate.isRunning = true
        summarizing = true
        summaryRunTask = Task { @MainActor in
            defer {
                summarizing = false
                summaryRunTask = nil
                summaryCancelRequested = false
                ManualSummaryRunGate.isRunning = false
            }
            // The progress callback reports a real storage commit separately
            // from the human-readable notice.
            let notice = await probe.summarizeMeeting(meetingID, onProgress: { progress in
                recordSummaryProgress(progress)
            })
            let wasCancelled = Task.isCancelled
            let end = Date()
            let status: SummaryRunTrace.Status
            if summaryCommitted {
                status = notice == nil ? .saved : .savedWithNotice
            } else if wasCancelled {
                status = .cancelled
            } else {
                status = .fallback
            }
            if var trace = summaryTrace, trace.status == .running {
                trace.updatedAt = end
                trace.status = status
                trace.lines.append(
                    Self.traceLine(
                        at: end,
                        message: "ended: \(Self.terminalTraceWord(status))",
                        completedChunks: nil,
                        totalChunks: nil
                    )
                )
                summaryTrace = trace
            }
            // The durable checkpoint receives only the sanitized terminal
            // status; the notice itself (which may carry raw error copy) is
            // shown on this card for this session and is never persisted.
            persistSummaryCheckpoint()
            if status == .cancelled, notice == nil {
                summaryNotice = "Summarize cancelled."
            } else {
                summaryNotice = notice
            }
        }
    }

    // MARK: - Summary run status & diagnostic (Build 37)

    /// One controlled worker progress report, delivered on the main actor by
    /// the worker's callback contract. Updates the live status and appends
    /// one timestamped, compact line to the run's trace, mirroring the trace
    /// to the durable checkpoint. The worker message is recorded after
    /// whitespace collapse and a length cap — nothing else is ever mixed in.
    private func recordSummaryProgress(_ progress: MeetingSummaryProgress) {
        if progress.didSave { summaryCommitted = true }
        summaryProgress = progress
        guard var trace = summaryTrace, trace.status == .running else { return }
        let now = Date()
        let line = Self.traceLine(
            at: now,
            message: progress.message,
            completedChunks: progress.completedChunks,
            totalChunks: progress.totalChunks
        )
        trace.updatedAt = now
        trace.lines.append(line)
        if trace.lines.count > Self.maxTraceLines {
            let dropped = trace.lines.count - Self.maxTraceLines
            trace.lines.removeFirst(dropped)
            trace.droppedLineCount += dropped
        }
        summaryTrace = trace
        persistSummaryCheckpoint()
    }

    /// Mirrors this screen's current run to an atomically replaced local file. A
    /// loaded checkpoint is never re-persisted. The payload is limited to
    /// timestamps, chunk counts, worker-controlled messages, and a
    /// sanitized terminal status — never transcript text, identifiers,
    /// titles, names, URLs, or raw error strings.
    private func persistSummaryCheckpoint() {
        guard let trace = summaryTrace, trace.origin == .thisScreen else { return }
        let checkpoint = SummaryDiagnosticCheckpoint(
            startedAt: trace.startedAt,
            updatedAt: trace.updatedAt,
            terminalStatus: Self.terminalStatusString(for: trace.status),
            droppedLineCount: trace.droppedLineCount,
            lines: trace.lines
        )
        guard let url = Self.summaryCheckpointURL,
              let data = try? JSONEncoder().encode(checkpoint) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Loads the last run's durable checkpoint. A run on this screen (live
    /// or finished) always outranks stored state, so loading never clobbers
    /// it. A checkpoint with no terminal status recorded means the run never
    /// finished writing an outcome: if a manual run is still in flight in
    /// this process it is simply running; otherwise the app quit or crashed
    /// during it, which the card reports as interrupted.
    private func loadPersistedSummaryDiagnostic() {
        guard !summarizing, summaryTrace?.origin != .thisScreen else { return }
        guard let url = Self.summaryCheckpointURL,
              let data = try? Data(contentsOf: url),
              let checkpoint = try? JSONDecoder().decode(SummaryDiagnosticCheckpoint.self, from: data)
        else { return }
        let status: SummaryRunTrace.Status
        switch checkpoint.terminalStatus ?? "" {
        case "saved":
            status = .saved
        case "saved-notice":
            status = .savedWithNotice
        case "fallback":
            status = .fallback
        case "cancelled":
            status = .cancelled
        case "":
            status = ManualSummaryRunGate.isRunning ? .running : .interrupted
        default:
            // A status word this build does not know is reported generically;
            // it is never echoed back raw.
            status = .ended
        }
        summaryTrace = SummaryRunTrace(
            startedAt: checkpoint.startedAt,
            updatedAt: checkpoint.updatedAt,
            status: status,
            origin: .deviceCheckpoint,
            droppedLineCount: checkpoint.droppedLineCount,
            lines: checkpoint.lines
        )
    }

    /// The live status of the manual summarize run: the worker's current
    /// stage, ticking elapsed time, actual chunk counts X of Y, and a real
    /// completed/total fraction explicitly labeled as chunk completion —
    /// during stages such as saving, every chunk can be complete while work
    /// continues, so the label never lets the fraction pose as overall
    /// progress. Cancellation is one clean request: the run stops at the
    /// worker's next checkpoint and nothing is saved from an unfinished pass.
    private var summaryRunActiveStatus: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(summaryStageText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PopiStyle.jade)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(Self.elapsedText(from: summaryTrace?.startedAt, now: context.date))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(PopiStyle.secondaryInk)
                    }
                }
                ProgressView(value: chunkCompletionFraction)
                    .tint(PopiStyle.jade)
                Text(chunkCompletionText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Summarizing this meeting")
            Button(role: .destructive) {
                summaryCancelRequested = true
                summaryRunTask?.cancel()
            } label: {
                Label(
                    summaryCancelRequested ? "Cancelling…" : "Cancel",
                    systemImage: "stop.circle"
                )
                .font(.subheadline)
            }
            .buttonStyle(.borderless)
            .disabled(summaryCancelRequested)
            .accessibilityLabel("Cancel summarizing")
            .accessibilityHint("Stops the run at the worker's next checkpoint. An unfinished run saves nothing.")
        }
    }

    /// The worker's current stage message, or "Summarizing…" until the first
    /// report arrives (or if a report carries no message).
    private var summaryStageText: String {
        let message = summaryProgress.map { Self.sanitizedWorkerMessage($0.message) } ?? ""
        return message.isEmpty ? "Summarizing…" : message
    }

    /// The real completed/total chunk fraction, clamped to 0…1. Zero until
    /// the worker reports a chunk plan — a pre-chunk stage is honestly
    /// empty, never guessed.
    private var chunkCompletionFraction: Double {
        guard let progress = summaryProgress, progress.totalChunks > 0 else { return 0 }
        let fraction = Double(progress.completedChunks) / Double(progress.totalChunks)
        return min(1, max(0, fraction))
    }

    /// The line under the progress bar: the actual counts and the percent,
    /// labeled as chunk completion so a full bar during a saving stage reads
    /// as "chunks done", never as "run done".
    private var chunkCompletionText: String {
        guard let progress = summaryProgress, progress.totalChunks > 0 else {
            return "Chunks not counted yet · chunk completion 0%"
        }
        let percent = Int((chunkCompletionFraction * 100).rounded(.down))
        return "\(progress.completedChunks) of \(progress.totalChunks) chunks · chunk completion \(percent)%"
    }

    /// The durable phone-debug card, sitting directly on the meeting summary
    /// card beneath the summarize action so it is always easy to find. It is
    /// live while a run is going and — through the local checkpoint —
    /// still present after a crash or relaunch, showing the last run's
    /// stage, timestamps, and sanitized terminal status, which distinguishes
    /// a saved run from a run that saved nothing. The copy
    /// control exports exactly what is shown; the trace itself is also
    /// long-press-selectable.
    private func summaryDiagnosticCard(_ trace: SummaryRunTrace) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                Label("Summarize diagnostic", systemImage: "stethoscope")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PopiStyle.secondaryInk)
                Spacer(minLength: 8)
                Button {
                    UIPasteboard.general.string = Self.diagnosticPlainText(trace)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.footnote)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(PopiStyle.jade)
                .accessibilityLabel("Copy summarize diagnostic")
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(Self.diagnosticStatusLine(trace))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Self.diagnosticStatusColor(trace.status))
                if trace.origin == .deviceCheckpoint {
                    Text(
                        "Last manual summarize run on this device. It deliberately stores no meeting identity, so it may be from another meeting."
                    )
                    .font(.caption2)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if trace.status == .interrupted {
                    Text("This run recorded no outcome — the app quit or crashed while it was running.")
                        .font(.caption2)
                        .foregroundStyle(PopiStyle.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                DisclosureGroup("Checkpoint details") {
                    if trace.droppedLineCount > 0 {
                        Text("\(trace.droppedLineCount) earlier entries trimmed")
                            .font(.caption2)
                            .foregroundStyle(PopiStyle.secondaryInk)
                    }
                    Text(trace.lines.joined(separator: "\n"))
                        .font(.caption2.monospaced())
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Summarize diagnostic, \(Self.statusText(trace.status))")
        }
    }

    // Trace and checkpoint formatting. Everything here is main-actor
    // confined: the action, the run task, the worker's callback, and the
    // loading task all inherit the main actor.

    /// "12-16 14:03:22": compact, chronologically sortable, and easy to
    /// align with device logs.
    private static let traceStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    private static let summaryCheckpointURL: URL? = {
        var directory = URL.applicationSupportDirectory.appending(path: "HootzDiagnostics", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
            return directory.appending(path: "summary-checkpoint.json", directoryHint: .notDirectory)
        } catch {
            return nil
        }
    }()

    /// Keeps the durable trace compact even if a run emits a burst of
    /// reports: the oldest lines are dropped and counted, never rewritten.
    private static let maxTraceLines = 40

    private static func statusText(_ status: SummaryRunTrace.Status) -> String {
        switch status {
        case .running: "Running"
        case .saved: "Saved"
        case .savedWithNotice: "Saved with a notice"
        case .fallback: "Not saved"
        case .cancelled: "Cancelled"
        case .interrupted: "Interrupted"
        case .ended: "Ended"
        }
    }

    private static func diagnosticStatusColor(_ status: SummaryRunTrace.Status) -> Color {
        // Saved terminals use the success tone; unfinished or attention
        // states use the warning tone. Red stays reserved for destructive
        // actions and live capture.
        switch status {
        case .running: PopiStyle.jade
        case .saved, .savedWithNotice: PopiStyle.success
        case .fallback: PopiStyle.warning
        case .cancelled: PopiStyle.secondaryInk
        case .interrupted: PopiStyle.warning
        case .ended: PopiStyle.secondaryInk
        }
    }

    /// One compact trace line: the timestamp, the chunk counts whenever the
    /// worker reported a plan, and the sanitized worker message.
    private static func traceLine(
        at date: Date,
        message: String,
        completedChunks: Int?,
        totalChunks: Int?
    ) -> String {
        var parts = [traceStamp.string(from: date)]
        if let completedChunks, let totalChunks, totalChunks > 0 {
            parts.append("\(completedChunks)/\(totalChunks)")
        }
        let cleaned = sanitizedWorkerMessage(message)
        if !cleaned.isEmpty {
            parts.append(cleaned)
        }
        return parts.joined(separator: " · ")
    }

    /// The only free text ever allowed into the trace: the worker's
    /// controlled stage message. Whitespace-collapsed so one line stays one
    /// line, and length-capped so a runaway message cannot bloat the
    /// checkpoint. No transcript, identifier, title, name, URL, or raw
    /// error copy is ever recorded.
    private static func sanitizedWorkerMessage(_ message: String) -> String {
        let collapsed = message
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > 120 else { return collapsed }
        return String(collapsed.prefix(117)) + "…"
    }

    private static func elapsedText(from start: Date?, now: Date) -> String {
        guard let start else { return "0:00" }
        let elapsed = max(0, now.timeIntervalSince(start))
        return TranscriptTiming.clockString(elapsed) ?? "0:00"
    }

    private static func diagnosticStatusLine(_ trace: SummaryRunTrace) -> String {
        let elapsed = max(0, trace.updatedAt.timeIntervalSince(trace.startedAt))
        let duration = TranscriptTiming.clockString(elapsed) ?? "—"
        return "\(traceStamp.string(from: trace.startedAt)) → \(traceStamp.string(from: trace.updatedAt))"
            + " · \(duration) · \(statusText(trace.status))"
    }

    /// What the copy control exports: the same compact, timestamped lines
    /// shown on the card, prefixed by the run's sanitized summary. Nothing
    /// beyond what the card already shows is added.
    private static func diagnosticPlainText(_ trace: SummaryRunTrace) -> String {
        var lines = [
            "Hootz summarize diagnostic",
            "status: \(statusText(trace.status))",
            diagnosticStatusLine(trace),
        ]
        if trace.droppedLineCount > 0 {
            lines.append(
                "… \(trace.droppedLineCount) earlier line\(trace.droppedLineCount == 1 ? "" : "s") trimmed"
            )
        }
        lines.append(contentsOf: trace.lines)
        return lines.joined(separator: "\n")
    }

    /// The sanitized terminal word persisted for a status. nil means the run
    /// was still in flight — after a relaunch, that reads as interrupted.
    private static func terminalStatusString(for status: SummaryRunTrace.Status) -> String? {
        switch status {
        case .running: nil
        case .saved: "saved"
        case .savedWithNotice: "saved-notice"
        case .fallback: "fallback"
        case .cancelled: "cancelled"
        case .interrupted, .ended: nil
        }
    }

    /// The terminal word written into the trace's last line.
    private static func terminalTraceWord(_ status: SummaryRunTrace.Status) -> String {
        switch status {
        case .running: "ended"
        case .saved: "saved"
        case .savedWithNotice: "saved with a notice"
        case .fallback: "not saved"
        case .cancelled: "cancelled"
        case .interrupted: "interrupted"
        case .ended: "ended"
        }
    }

    // MARK: - Section headers

    /// A quiet section label. The two document modes (Summary, Transcript)
    /// and the extracted sections (Tasks, Events, Memories) all use the
    /// same one so the page keeps a single rhythm.
    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(PopiStyle.secondaryInk)
            .textCase(nil)
    }

    private func sectionHeader(_ title: String, anchor: Anchor) -> some View {
        sectionHeader(title)
            .id(anchor.rawValue)
    }

    // MARK: - Recording history

    /// Supplementary ruled rows: the capture events this recording actually
    /// observed, with wall-clock stamps in monospaced digits.
    private func captureHistory(_ events: [CaptureGapEvent]) -> some View {
        Section {
            ForEach(events.indices, id: \.self) { index in
                let event = events[index]
                VStack(alignment: .leading, spacing: 4) {
                    Text(captureEventTitle(event.kind))
                        .font(.subheadline)
                        .foregroundStyle(PopiStyle.ink)
                    Text(event.at.formatted(date: .abbreviated, time: .shortened))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(PopiStyle.secondaryInk)
                }
                .ruledMeetingRow()
            }
        } header: {
            sectionHeader("Recording history", anchor: .history)
        } footer: {
            Text("Timestamps count captured audio. Pauses are shown separately.")
        }
    }

    private func captureEventTitle(_ kind: CaptureGapEvent.Kind) -> String {
        switch kind {
        case .privacyPause: "Paused for privacy"
        case .privacyResume: "Resumed recording"
        case .interruption: "Recording interrupted"
        case .interruptionResume: "Resumed after interruption"
        case .routeChange: "Audio route changed"
        case .timedStop: "Stopped at the timer limit"
        case .failure: "Recording stopped after an error"
        case .recoveredWithoutFinish: "Recovered without a verified finish"
        }
    }

    // MARK: - Tasks

    /// Cited, local action-item suggestions. Unconfirmed proposals whose
    /// cited line was corrected are already invalidated in storage; this
    /// list also drops any that slipped through with a stale citation, and
    /// keeps confirmed ones (flagged stale below, never silently deleted).
    private func currentActionItems(
        for meeting: MeetingRecord,
        lookup: MeetingReadLookup
    ) -> [ProposedActionItem] {
        (meeting.actionItems ?? []).filter { $0.confirmed || !lookup.isStaleActionItem($0) }
    }

    private func actionItemsSection(
        for meeting: MeetingRecord,
        lookup: MeetingReadLookup,
        scroll: ScrollViewProxy
    ) -> some View {
        let items = currentActionItems(for: meeting, lookup: lookup)
        return Section {
            if meeting.hasTranscriptText {
                Button {
                    proposeItems()
                } label: {
                    Label(
                        proposingItems
                            ? "Suggesting…"
                            : (items.isEmpty ? "Suggest tasks" : "Regenerate task suggestions"),
                        systemImage: "checklist"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .foregroundStyle(PopiStyle.jade)
                .buttonStyle(.borderless)
                .disabled(proposingItems || summarizing || probe.recording)
                .meetingRow()
            }
            if let itemNotice {
                Text(itemNotice)
                    .font(.footnote)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .meetingRow()
            }
            if items.isEmpty {
                Text("No tasks found yet.")
                    .font(.footnote)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .meetingRow()
            }
            ForEach(items) { item in
                actionItemRow(item, in: meeting, lookup: lookup, scroll: scroll)
            }
        } header: {
            sectionHeader("Tasks", anchor: .actions)
        } footer: {
            Text("Tap a suggestion to check its source. Confirm it to create a task.")
        }
    }

    /// One task as its own paper card: status and triage chips, the item
    /// text, the verbatim evidence quote, and the shared source anchor that
    /// jumps to the exact cited line. Confirmed and done states carry the
    /// success tone; a corrected citation keeps its explicit verify flag.
    private func actionItemRow(
        _ item: ProposedActionItem,
        in meeting: MeetingRecord,
        lookup: MeetingReadLookup,
        scroll: ScrollViewProxy
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(item.confirmed ? "Confirmed" : "Suggestion", systemImage: item.confirmed ? "checkmark.circle.fill" : "lightbulb")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(item.confirmed ? PopiStyle.success : PopiStyle.secondaryInk)
                Text(assignmentTitle(item.displayAssignment))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(PopiStyle.accentWash))
                    .foregroundStyle(PopiStyle.secondaryInk)
                if item.isCompleted {
                    Label("Done", systemImage: "checkmark.seal.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(PopiStyle.success)
                }
            }
            Text(item.text)
                .font(.subheadline)
                .foregroundStyle(PopiStyle.ink)
                .strikethrough(item.isCompleted, color: PopiStyle.secondaryInk)
                .textSelection(.enabled)
            if let owner = item.owner, !owner.isEmpty {
                Text("Owner: \(owner)")
                    .font(.caption)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
            if let due = item.due, !due.isEmpty {
                Text("Due: \(due)")
                    .font(.caption)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
            // The verified verbatim evidence, quoted so it reads as a quote.
            Text("“\(item.evidence)”")
                .font(.caption)
                .italic()
                .foregroundStyle(PopiStyle.secondaryInk)
                .textSelection(.enabled)
            if let review = item.review {
                reviewBanner(review)
            }
            if let segment = lookup.segment(for: item.sourceID) {
                citedLineAnchor(for: segment, id: item.sourceID, scroll: scroll)
            }
            if lookup.isStaleActionItem(item) {
                Label("The cited line was corrected — verify this item.", systemImage: "exclamationmark.triangle")
                    .font(.caption2)
                    .foregroundStyle(PopiStyle.warning)
            }
            HStack {
                if !item.confirmed {
                    Button("Confirm") {
                        perform { try probe.confirmActionItem(meetingID: meetingID, itemID: item.id) }
                    }
                    .buttonStyle(.borderless)
                } else {
                    // Reversible done state (M3): the item keeps its citation
                    // and identity, so reopening restores exactly what it was.
                    Button(item.isCompleted ? "Reopen" : "Mark done") {
                        perform {
                            try probe.setActionItemCompleted(
                                meetingID: meetingID,
                                itemID: item.id,
                                completed: !item.isCompleted
                            )
                        }
                    }
                    .buttonStyle(.borderless)
                }
                Button("Dismiss", role: .destructive) {
                    perform { try probe.dismissActionItem(meetingID: meetingID, itemID: item.id) }
                }
                .buttonStyle(.borderless)
            }
            .font(.caption)
        }
        .hootzPanel()
        .meetingRow()
    }

    /// A changed deadline or a cancellation is shown on the confirmed item it
    /// affects, never as a second item. The founder decides what is true.
    private func reviewBanner(_ review: ActionItemReview) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            switch review.flag {
            case .dueChanged:
                Label(
                    "Deadline changed: \(review.previousDue ?? "none") → \(review.proposedDue ?? "none")",
                    systemImage: "calendar.badge.exclamationmark"
                )
            case .cancelled:
                Label("This may have been cancelled", systemImage: "xmark.circle")
            }
            Text("“\(review.evidence)”")
                .italic()
        }
        .font(.caption2)
        .foregroundStyle(PopiStyle.warning)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func assignmentTitle(_ assignment: ActionItemAssignment) -> String {
        switch assignment {
        case .mine: "Mine"
        case .others: "Theirs"
        case .needsReview: "Needs review"
        }
    }

    private func proposeItems() {
        guard !proposingItems else { return }
        if summarizing || ManualSummaryRunGate.isRunning {
            itemNotice = "A summary run is in progress. Try again when it finishes."
            return
        }
        itemNotice = nil
        proposingItems = true
        Task { @MainActor in
            defer { proposingItems = false }
            // Standalone semantic extraction over the same unified analysis as
            // Summarize. The call reports through its return value, never the
            // shared status line: nil means verified items were saved, and
            // any other value is the per-call notice to show as-is.
            let notice = await probe.analyzeMeeting(meetingID, outputs: .actionItems)
            if let notice {
                itemNotice = notice
            } else {
                let count = (probe.meetings.first(where: { $0.id == meetingID })?.actionItems ?? []).count
                itemNotice = count == 0
                    ? "No task suggestions were saved."
                    : "\(count) task suggestion\(count == 1 ? "" : "s") from cited lines."
            }
        }
    }

    // MARK: - Calendar events (M7)

    /// Reviewable dated-event suggestions from the semantic unified analysis.
    /// Nothing scans for events when the meeting opens: the regex spotter no
    /// longer runs on its own, so only this explicit action (or Summarize)
    /// produces suggestions, with its own running state and per-call notice.
    /// Confirmation is a local decision only: no calendar write happens in
    /// this build.
    private func eventsSection(
        for meeting: MeetingRecord,
        lookup: MeetingReadLookup,
        scroll: ScrollViewProxy
    ) -> some View {
        let suggestions = meeting.visibleEventSuggestions
        return Section {
            if meeting.hasTranscriptText {
                Button {
                    findEvents()
                } label: {
                    Label(
                        findingEvents
                            ? "Finding…"
                            : (suggestions.isEmpty ? "Find events" : "Find events again"),
                        systemImage: "calendar.badge.plus"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .foregroundStyle(PopiStyle.jade)
                .buttonStyle(.borderless)
                .disabled(findingEvents || summarizing || probe.recording)
                .meetingRow()
            }
            if findingEvents {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Finding dated events in the transcript…")
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .meetingRow()
            }
            if let eventsNotice {
                Text(eventsNotice)
                    .font(.footnote)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .meetingRow()
            }
            if suggestions.isEmpty {
                Text("No dated events found yet.")
                    .font(.footnote)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .meetingRow()
            }
            ForEach(suggestions) { suggestion in
                eventRow(suggestion, in: meeting, lookup: lookup, scroll: scroll)
            }
        } header: {
            sectionHeader("Events", anchor: .events)
        } footer: {
            Text("Confirming saves the suggestion in Hootz. It doesn’t add a calendar event.")
        }
    }

    /// One dated event as its own paper card: status chip, the stored
    /// sentence, the resolved "When" line, the verbatim evidence quote, and
    /// the shared source anchor that jumps to the exact cited line.
    private func eventRow(
        _ suggestion: CalendarEventSuggestion,
        in meeting: MeetingRecord,
        lookup: MeetingReadLookup,
        scroll: ScrollViewProxy
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                suggestion.confirmed ? "Confirmed" : "Suggestion",
                systemImage: suggestion.confirmed ? "checkmark.circle.fill" : "calendar.badge.plus"
            )
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(suggestion.confirmed ? PopiStyle.success : PopiStyle.secondaryInk)

            Text(suggestion.title)
                .font(.subheadline)
                .foregroundStyle(PopiStyle.ink)
                .textSelection(.enabled)

            Text(eventWhenText(suggestion))
                .font(.caption.monospacedDigit())
                .foregroundStyle(PopiStyle.secondaryInk)

            Text("“\(suggestion.sourceText)”")
                .font(.caption)
                .italic()
                .foregroundStyle(PopiStyle.secondaryInk)
                .textSelection(.enabled)

            if lookup.isStaleEventSuggestion(suggestion) {
                Label(
                    "The cited line was corrected — verify this event.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption2)
                .foregroundStyle(PopiStyle.warning)
            }

            if let segment = lookup.segment(for: suggestion.sourceID) {
                citedLineAnchor(for: segment, id: suggestion.sourceID, scroll: scroll)
            }

            HStack {
                if !suggestion.confirmed {
                    Button("Confirm") {
                        perform {
                            try probe.confirmCalendarEventSuggestion(
                                meetingID: meetingID,
                                suggestionID: suggestion.id
                            )
                        }
                    }
                    .buttonStyle(.borderless)
                }
                Button("Dismiss", role: .destructive) {
                    perform {
                        try probe.dismissCalendarEventSuggestion(
                            meetingID: meetingID,
                            suggestionID: suggestion.id
                        )
                    }
                }
                .buttonStyle(.borderless)
            }
            .font(.caption)
        }
        .hootzPanel()
        .meetingRow()
    }

    /// One "When" line. A date with no stated time says so instead of showing
    /// a made-up hour; an unresolved date says that too.
    private func eventWhenText(_ suggestion: CalendarEventSuggestion) -> String {
        guard let date = suggestion.startDate else {
            return "When: \(suggestion.dateText) · date not resolved"
        }
        let day = date.formatted(
            .dateTime.weekday(.abbreviated).month(.abbreviated).day()
        )
        if suggestion.hasTime {
            let time = date.formatted(date: .omitted, time: .shortened)
            return "When: \(suggestion.dateText) · \(day) · \(time)"
        }
        return "When: \(suggestion.dateText) · \(day) · time not stated"
    }

    /// Explicit semantic event extraction: one unified-analysis pass asking
    /// only for dated events. `findingEvents` drives the running UI; the
    /// per-call notice reports the outcome (the store's shared status line is
    /// never touched). Confirmed and dismissed suggestions survive through
    /// the store's own merge when the result is saved.
    private func findEvents() {
        guard !findingEvents else { return }
        if summarizing || ManualSummaryRunGate.isRunning {
            eventsNotice = "A summary run is in progress. Try again when it finishes."
            return
        }
        eventsNotice = nil
        findingEvents = true
        Task { @MainActor in
            defer { findingEvents = false }
            let notice = await probe.analyzeMeeting(meetingID, outputs: .events)
            if let notice {
                eventsNotice = notice
            } else {
                let count = probe.meetings.first(where: { $0.id == meetingID })?
                    .visibleEventSuggestions.count ?? 0
                eventsNotice = count == 0
                    ? "No dated events were found in this meeting."
                    : "\(count) event suggestion\(count == 1 ? "" : "s") from cited lines. Confirm saves one in Hootz; nothing is added to Calendar."
            }
        }
    }

    // MARK: - Memories

    /// The memory facts this meeting evidences (Build 23). Extraction is an
    /// explicit action here; review (confirm/reject/edit) lives on the Memories
    /// screen so a fact's whole ledger is visible in one place. Suggested
    /// facts are shown neutrally and are never implied to be remembered until
    /// the founder confirms them.
    private func memoriesSection(
        for meeting: MeetingRecord,
        lookup: MeetingReadLookup
    ) -> some View {
        let link = MemoryLink(kind: .meeting, id: meeting.id)
        let facts = MemoryFactPlanner.ordered(probe.facts.filter { $0.source?.link == link })
        return Section {
            if meeting.hasTranscriptText {
                Button {
                    readMemories()
                } label: {
                    Label(
                        extractingFacts
                            ? "Reading…"
                            : (facts.isEmpty ? "Read memories from this meeting" : "Read memories again"),
                        systemImage: "sparkles"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .foregroundStyle(PopiStyle.jade)
                .buttonStyle(.borderless)
                .disabled(extractingFacts || summarizing || probe.recording)
                .meetingRow()
            }
            if let factsNotice {
                Text(factsNotice)
                    .font(.footnote)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .meetingRow()
            }
            ForEach(facts) { fact in
                memoryRow(fact, in: meeting, lookup: lookup)
            }
        } header: {
            sectionHeader("Memories", anchor: .memories)
        }
    }

    /// One memory fact as its own paper card: category and review state in
    /// the margin, the fact text, and the explicit verify flag when its
    /// cited line was corrected. Confirmed facts carry the success tone.
    private func memoryRow(
        _ fact: MemoryFact,
        in meeting: MeetingRecord,
        lookup: MeetingReadLookup
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(memoryCategoryTitle(fact.category))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PopiStyle.secondaryInk)
                Spacer(minLength: 8)
                Text(memoryStateTitle(fact.state))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(fact.state == .confirmed ? PopiStyle.success : PopiStyle.secondaryInk)
            }
            Text(fact.text)
                .font(.subheadline)
                .foregroundStyle(PopiStyle.ink)
                .textSelection(.enabled)
            if lookup.isStaleMemoryFact(fact, meetingID: meeting.id), fact.evidence != nil {
                Label("The cited line was corrected — verify this memory.", systemImage: "exclamationmark.triangle")
                    .font(.caption2)
                    .foregroundStyle(PopiStyle.warning)
            }
        }
        .hootzPanel()
        .meetingRow()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(memoryCategoryTitle(fact.category)) memory, \(memoryStateTitle(fact.state)): \(fact.text)")
    }

    private func memoryCategoryTitle(_ category: MemoryFactCategory) -> String {
        switch category {
        case .interesting: return "Interesting"
        case .system: return "System"
        case .manual: return "Yours"
        }
    }

    private func memoryStateTitle(_ state: MemoryFactReviewState) -> String {
        switch state {
        case .suggested: return "Suggested"
        case .confirmed: return "Confirmed"
        case .rejected: return "Rejected"
        }
    }

    private func readMemories() {
        guard !extractingFacts else { return }
        if summarizing || ManualSummaryRunGate.isRunning {
            factsNotice = "A summary run is in progress. Try again when it finishes."
            return
        }
        factsNotice = nil
        let link = MemoryLink(kind: .meeting, id: meetingID)
        let before = Set(probe.facts.filter { $0.source?.link == link }.map(\.id))
        extractingFacts = true
        Task { @MainActor in
            defer { extractingFacts = false }
            // Standalone semantic extraction over the same unified analysis
            // as Summarize. The call reports through its return value, never
            // the shared status line: nil means new memories were saved, and
            // any other value is the per-call notice to show as-is.
            let notice = await probe.analyzeMeeting(meetingID, outputs: .facts)
            if let notice {
                factsNotice = notice
            } else {
                let added = probe.facts.filter {
                    $0.source?.link == link && !before.contains($0.id)
                }.count
                factsNotice = added == 0
                    ? "No new memories were added."
                    : "Added \(added) \(added == 1 ? "memory" : "memories") to review."
            }
        }
    }

    // MARK: - People

    /// The stored anonymous speakers first (one row per ordinal, with a
    /// visible Rename control that uses the existing `setSpeakerName` API),
    /// then the reviewable person suggestions. Stored references whose cited
    /// lines all disappeared are treated as stale and hidden (never shown
    /// unsourced); the store itself is rebuilt by corrections and by Find
    /// people.
    private func peopleSection(
        for meeting: MeetingRecord,
        lookup: MeetingReadLookup,
        scroll: ScrollViewProxy
    ) -> some View {
        let references = (meeting.personReferences ?? [])
            .filter { !lookup.isStalePersonReference($0) }
        let ordinals = speakerOrdinals(in: meeting)
        return Section {
            ForEach(ordinals, id: \.self) { ordinal in
                speakerRow(ordinal: ordinal, in: meeting)
            }
            if ordinals.isEmpty, meeting.hasTranscriptText {
                // Report the durable diarization outcome when this build saved
                // one. Older sessions have no evidence record, so say only
                // that no labels were saved and never guess a speaker.
                if let note = meeting.speakerDiarizationNote {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                        .meetingRow()
                } else {
                    Text("No speaker labels saved.")
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                        .meetingRow()
                }
                // Only renders while the completed job's audio is retained.
                retranscriptionMenu(for: meeting)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PopiStyle.jade)
                    .meetingRow()
            }
            if meeting.hasTranscriptText {
                Button {
                    findPeople()
                } label: {
                    Label(
                        findingPeople
                            ? "Finding…"
                            : (references.isEmpty ? "Find people" : "Find people again"),
                        systemImage: "person.2"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .foregroundStyle(PopiStyle.jade)
                .buttonStyle(.borderless)
                .disabled(findingPeople || summarizing || probe.recording)
                .meetingRow()
            }
            if let peopleNotice {
                Text(peopleNotice)
                    .font(.footnote)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .meetingRow()
            }
            ForEach(references) { reference in
                personRow(reference, in: meeting, lookup: lookup, scroll: scroll)
            }
        } header: {
            sectionHeader("People", anchor: .people)
        } footer: {
            Text("A name mentioned in conversation doesn’t identify who was there or who spoke.")
        }
    }

    /// Distinct speaker ordinals in first-appearance order. Ordinals are
    /// assigned by first appearance by `AnonymousSpeakerTurns`, so this is the
    /// stable order of the stored turns; no line is used to invent a speaker.
    private func speakerOrdinals(in meeting: MeetingRecord) -> [Int] {
        var seen = Set<Int>()
        return (meeting.speakerTurns ?? []).compactMap { turn in
            seen.insert(turn.ordinal).inserted ? turn.ordinal : nil
        }
    }

    /// One anonymous speaker as a paper card with the visible rename control.
    /// The button opens the same naming alert as the transcript chip, so both
    /// write through `probe.setSpeakerName(meetingID:ordinal:name:)`; the
    /// transcript text is never rewritten.
    private func speakerRow(ordinal: Int, in meeting: MeetingRecord) -> some View {
        let label = meeting.speakerLabel(ordinal: ordinal)
        let lineCount = (meeting.speakerTurns ?? [])
            .filter { $0.ordinal == ordinal }
            .reduce(0) { $0 + $1.segmentIDs.count }
        let hasName = meeting.speakerName(ordinal: ordinal) != nil
        let detail = hasName
            ? "Named label · \(lineCount) attributed line\(lineCount == 1 ? "" : "s")"
            : "Anonymous · \(lineCount) attributed line\(lineCount == 1 ? "" : "s")"
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PopiStyle.ink)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
            Spacer(minLength: 8)
            Button("Rename") {
                speakerNameDraft = meeting.speakerName(ordinal: ordinal) ?? ""
                namingSpeaker = ordinal
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(PopiStyle.jade)
            .buttonStyle(.borderless)
            .frame(minHeight: 44)
            .accessibilityLabel("Rename \(label)")
            .accessibilityHint("Give this anonymous speaker a name. The transcript text is unchanged.")
        }
        .hootzPanel()
        .meetingRow()
    }

    /// One person reference as a paper card: the stored display name and
    /// relation (or, for a semantic suggestion tied to an anonymous speaker
    /// turn, "Possibly Speaker N"), named-turn count, and up to three source
    /// anchors to the exact cited lines (with a count when more exist).
    /// Showing the possible speaker never renames anything: the transcript
    /// keeps its anonymous label until the founder names it.
    private func personRow(
        _ reference: PersonReference,
        in meeting: MeetingRecord,
        lookup: MeetingReadLookup,
        scroll: ScrollViewProxy
    ) -> some View {
        let citations = lookup.personReferenceCitations(reference)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(reference.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PopiStyle.ink)
                Spacer(minLength: 8)
                Text(personRelationTitle(reference))
                    .font(.caption)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
            if let turns = reference.speakerTurnIDs, !turns.isEmpty {
                Text("Owns \(turns.count) speaker turn\(turns.count == 1 ? "" : "s") you named")
                    .font(.caption)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
            ForEach(citations.prefix(3)) { segment in
                citedLineAnchor(for: segment, id: segment.id, scroll: scroll)
            }
            if citations.count > 3 {
                Text("+\(citations.count - 3) more cited line\(citations.count - 3 == 1 ? "" : "s")")
                    .font(.caption2)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
        }
        .hootzPanel()
        .meetingRow()
    }

    /// A semantic suggestion tied to an anonymous speaker turn says
    /// "Possibly Speaker N" (the ordinal is the stored anonymous speaker
    /// label, never a rename). Everything else keeps the legacy relation
    /// wording.
    private func personRelationTitle(_ reference: PersonReference) -> String {
        if let ordinal = reference.suggestedSpeakerOrdinal {
            return "Possibly Speaker \(ordinal)"
        }
        return relationTitle(reference.relation)
    }

    private func relationTitle(_ relation: PersonRelation) -> String {
        switch relation {
        case .mentioned: return "Mentioned in speech"
        case .present: return "Present"
        case .saidBy: return "Their speaking turns"
        }
    }

    /// Explicit semantic people extraction over the same unified analysis as
    /// Summarize. Reports through `peopleNotice`; nothing is linked or
    /// renamed automatically — the founder reviews each suggestion.
    private func findPeople() {
        guard !findingPeople else { return }
        if summarizing || ManualSummaryRunGate.isRunning {
            peopleNotice = "A summary run is in progress. Try again when it finishes."
            return
        }
        peopleNotice = nil
        findingPeople = true
        Task { @MainActor in
            defer { findingPeople = false }
            let notice = await probe.analyzeMeeting(meetingID, outputs: .people)
            if let notice {
                peopleNotice = notice
            } else {
                let count = (probe.meetings.first(where: { $0.id == meetingID })?
                    .personReferences ?? []).count
                peopleNotice = count == 0
                    ? "No people were found in this transcript."
                    : "\(count) suggestion\(count == 1 ? "" : "s") from cited lines. Review only — nothing is linked yet."
            }
        }
    }

    // MARK: - Linked notes

    /// Supplementary rows in the notebook's reading style: a ruled list of
    /// the notes linked to this document, plus the create-linked-note
    /// control (same sheet and same link target as before).
    private func linkedNotesSection(for meeting: MeetingRecord) -> some View {
        let notes = probe.notes.filter { $0.links.contains(MemoryLink(kind: .meeting, id: meetingID)) }
        return Section {
            ForEach(notes) { note in
                NavigationLink {
                    BetaNoteDetail(noteID: note.id, probe: probe)
                } label: {
                    Label(note.title, systemImage: "doc.text")
                        .font(.subheadline)
                        .foregroundStyle(PopiStyle.ink)
                }
                .ruledMeetingRow()
            }
            if notes.isEmpty {
                Text("No linked notes yet.")
                    .font(.subheadline)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .ruledMeetingRow()
            }
            Button {
                newNote = NoteRecord(
                    id: UUID(), title: "", body: "", modifiedAt: .now,
                    links: [MemoryLink(kind: .meeting, id: meetingID)]
                )
            } label: {
                Label("Create linked note", systemImage: "link.badge.plus")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .foregroundStyle(PopiStyle.jade)
            .buttonStyle(.borderless)
            .meetingRow()
        } header: {
            sectionHeader("Linked notes", anchor: .notes)
        }
    }

    // MARK: - Transcript

    /// Every recognition pass in one chronological timeline
    /// (`MeetingRecord.timelineRows`), grouped into contiguous speaker
    /// paragraphs by speaker identity (`speakerOrdinal`, with consecutive
    /// unattributed rows forming their own paragraph). Every row in a paragraph
    /// joins into one body text under one speaker header; each underlying
    /// segment still keeps its stable citation id as a scroll anchor, its own
    /// metadata and unclear/edit controls, and its share of the paragraph
    /// highlight. Rows keep stored order and are never reassigned to a
    /// neighbour; a paragraph breaks where the speaker identity changes.
    /// Parallel language rows stay in the same paragraph only when they carry
    /// the same speaker identity; otherwise they remain separate paragraphs.
    /// No segment is dropped or re-ranked.
    ///
    /// This is the document's separate evidence mode: a ruled reading page,
    /// never merged into the Summary card above it.
    private func transcriptSection(
        for meeting: MeetingRecord,
        lookup: MeetingReadLookup
    ) -> some View {
        let rows = lookup.timelineRows
        let groups = turnGroups(from: rows)
        let hasRetainedAudio = TranscriptPlayback.audioURL(for: meeting) != nil
        return Section {
            if let correction = meeting.undoableCorrection {
                let stamp = lookup.segment(for: correction.segmentID)?.displayStamp
                Button {
                    perform { try probe.undoLastCorrection(meetingID: meetingID) }
                } label: {
                    Label(
                        stamp.map { "Undo last correction (\($0))" } ?? "Undo last correction",
                        systemImage: "arrow.uturn.backward"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .foregroundStyle(PopiStyle.jade)
                .buttonStyle(.borderless)
                .meetingRow()
            }
            if rows.isEmpty {
                Text("No final speech recognized.")
                    .font(.subheadline)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .meetingRow()
            } else if !meeting.hasSpeakerTurns {
                // Old sessions have no durable turn evidence. Say so instead
                // of implying one speaker, and keep every line unattributed.
                Label(
                    "No speaker turns were stored for this session. These lines are shown in recorded order without speaker attribution.",
                    systemImage: "person.crop.circle.badge.questionmark"
                )
                .font(.footnote)
                .foregroundStyle(PopiStyle.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
                .meetingRow()
            }
            if !hasRetainedAudio, !rows.isEmpty {
                // Transcript-only cue: no play affordance is shown anywhere on
                // the page when the audio was removed or never retained.
                Label(
                    "Transcript only — audio for this recording isn't retained.",
                    systemImage: "speaker.slash"
                )
                .font(.footnote)
                .foregroundStyle(PopiStyle.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
                .meetingRow()
                .accessibilityElement(children: .combine)
            }
            ForEach(groups) { group in
                turnHeaderRow(group, in: meeting, hasRetainedAudio: hasRetainedAudio)
                transcriptParagraph(group, in: meeting)
            }
        } header: {
            transcriptSectionHeader
        } footer: {
            Text(hasRetainedAudio
                ? "Tap a speaker paragraph's header to play its audio. Tap a speaker label to name it. Overlapping language passes belong to the same conversation."
                : "Tap a speaker label to name it. Overlapping language passes belong to the same conversation.")
        }
    }

    // MARK: - Playback status

    /// The Transcript header with a compact "Playing…" capsule and Stop action
    /// while retained audio is playing; otherwise just the quiet section label.
    private var transcriptSectionHeader: some View {
        HStack(spacing: 8) {
            sectionHeader("Transcript", anchor: .transcript)
            if playbackIsActive {
                Spacer(minLength: 8)
                playbackStatusControl
            }
        }
    }

    /// Small indigo capsule in the Transcript header: a waveform glyph,
    /// "Playing…", and a Stop button that calls the shared controller.
    private var playbackStatusControl: some View {
        HStack(spacing: 2) {
            Image(systemName: "waveform")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(PopiStyle.jade)
                .accessibilityHidden(true)
            Text("Playing…")
                .font(.caption.weight(.semibold))
                .foregroundStyle(PopiStyle.jade)
                .lineLimit(1)
            Button {
                stopPlayback()
            } label: {
                Label("Stop", systemImage: "stop.circle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PopiStyle.jade)
                    .padding(.leading, 6)
                    .padding(.trailing, 4)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Stop playback")
            .accessibilityHint("Stops the audio playing from this meeting")
        }
        .padding(.leading, 10)
        .background(PopiStyle.accentWash, in: Capsule())
        .accessibilityElement(children: .contain)
    }

    /// Mirrors `TranscriptPlayback.isPlaying` into view state so the header
    /// indicator appears while audio plays and clears when playback ends or is
    /// stopped. Polls gently; the controller has no observation hook.
    private func observePlaybackState() async {
        while !Task.isCancelled {
            let playing = TranscriptPlayback.isPlaying
            if playing != playbackIsActive {
                playbackIsActive = playing
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    private func stopPlayback() {
        TranscriptPlayback.stop()
        playbackIsActive = false
    }

    /// Partitions the existing timeline into contiguous speaker paragraphs.
    /// Each row appears in exactly one group, in timeline order, so parallel
    /// language rows are never dropped or duplicated. Adjacent rows merge when
    /// their `speakerOrdinal` is equal — including a run of `nil` (unattributed)
    /// rows — and a change of speaker identity starts a new paragraph, so a
    /// speaker whose stored turns were split by a diarization gap still reads as
    /// one paragraph. A group's time range is shown only from real recorded
    /// ends: if any timed row in the group lacks an end, only the start is
    /// shown (never an end borrowed from the next line).
    private func turnGroups(from rows: [TranscriptTimelineRow]) -> [TranscriptTurnGroup] {
        guard !rows.isEmpty else { return [] }
        var chunks: [[TranscriptTimelineRow]] = []
        for row in rows {
            if let last = chunks.last,
               last.first?.segment.speakerOrdinal == row.segment.speakerOrdinal {
                chunks[chunks.count - 1].append(row)
            } else {
                chunks.append([row])
            }
        }
        return chunks.enumerated().map { index, chunk in
            let first = chunk[0]
            let timings = chunk.compactMap(\.segment.timing)
            return TranscriptTurnGroup(
                id: "turn:\(index):\(first.id)",
                speakerTurnID: first.segment.speakerTurnID,
                speakerOrdinal: first.segment.speakerOrdinal,
                rows: chunk,
                start: timings.map(\.start).min(),
                end: timings.compactMap(\.end).max(),
                everyTimedRowHasEnd: !timings.isEmpty && timings.allSatisfy { $0.end != nil }
            )
        }
    }

    /// One turn header. Attributed turns lead with the confirmed name, else the
    /// anonymous ordinal, plus "0:00–0:25" only when a real end exists for
    /// every timed row. An unattributed run is labelled only as unattributed —
    /// no speaker is invented for it. Hootz 2.0 gives the turn band its own
    /// visual hierarchy on the ruled page: a hairline rule above, the speaker
    /// name at reading weight, and the turn's real time range trailing in
    /// monospaced digits.
    private func turnHeaderRow(
        _ group: TranscriptTurnGroup,
        in meeting: MeetingRecord,
        hasRetainedAudio: Bool
    ) -> some View {
        // Tap-to-play rides on the existing header only when retained audio is
        // still on disk and this paragraph has a real recorded start; with no
        // audio (or no timestamp) the header renders exactly as before.
        let playStart = hasRetainedAudio ? group.start : nil
        return VStack(alignment: .leading, spacing: 2) {
            Rectangle()
                .fill(PopiStyle.rule)
                .frame(height: 0.5)
                .accessibilityHidden(true)
            if let playStart {
                Button {
                    Task { @MainActor in
                        _ = await TranscriptPlayback.play(meeting: meeting, at: playStart)
                    }
                } label: {
                    turnHeaderContent(group, in: meeting, showsPlayback: true)
                        .frame(minHeight: 36, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    "Play \(turnSpeakerLabel(group, in: meeting)) from "
                        + (TranscriptTiming.clockString(playStart) ?? "the start")
                )
                .accessibilityHint("Plays this speaker's paragraph from its first timestamp")
            } else {
                turnHeaderContent(group, in: meeting, showsPlayback: false)
                    .accessibilityElement(children: .combine)
            }
        }
        .padding(.top, 10)
        .meetingRow(top: 10, bottom: 0)
    }

    /// The turn header's label, optional real time range, and (only when the
    /// audio is retained) a small play glyph marking the header as playable.
    @ViewBuilder
    private func turnHeaderContent(
        _ group: TranscriptTurnGroup,
        in meeting: MeetingRecord,
        showsPlayback: Bool
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(turnSpeakerLabel(group, in: meeting))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(
                    group.speakerTurnID == nil ? PopiStyle.secondaryInk : PopiStyle.jade
                )
            Spacer(minLength: 8)
            if let range = turnRangeText(group) {
                Text(range)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
            if showsPlayback {
                Image(systemName: "play.circle")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(PopiStyle.jade)
                    .accessibilityHidden(true)
            }
        }
    }

    /// The turn's attribution label: the confirmed name for its ordinal, the
    /// turn's own stored label, or — for a run with no speaker evidence at
    /// all — "Unattributed".
    private func turnSpeakerLabel(_ group: TranscriptTurnGroup, in meeting: MeetingRecord) -> String {
        if let ordinal = group.speakerOrdinal {
            return meeting.speakerLabel(ordinal: ordinal)
        }
        if group.speakerTurnID != nil {
            return group.rows.first?.segment.speakerLabel ?? "Speaker"
        }
        return "Unattributed"
    }

    /// The turn's real time range: a start–end pair only when every timed row
    /// carried a real end, else the start alone. Unattributed lines already
    /// carry their own stamps on each row, so their header stays purely about
    /// attribution and returns nil.
    private func turnRangeText(_ group: TranscriptTurnGroup) -> String? {
        guard group.speakerTurnID != nil else { return nil }
        guard let start = group.start,
              let startText = TranscriptTiming.clockString(start) else { return nil }
        if group.everyTimedRowHasEnd,
           let end = group.end,
           end > start,
           let endText = TranscriptTiming.clockString(end) {
            return "\(startText)–\(endText)"
        }
        return startText
    }

    /// One speaker paragraph. Every consecutive row attributed to the same
    /// speaker identity renders as one joined body text under the group header,
    /// so a speaker whose stored turns were split by a diarization gap still
    /// reads continuously. Highlighting any segment tints the whole paragraph
    /// row and shows the citation margin mark. Each underlying segment keeps its
    /// own zero-size scroll anchor and slim metadata/action row below the words
    /// (no repeated body text), so citation jumps, search jumps, unclear
    /// toggles and correction editing stay keyed by the stable segment id.
    private func transcriptParagraph(_ group: TranscriptTurnGroup, in meeting: MeetingRecord) -> some View {
        let isCited = group.rows.contains { $0.segment.id == highlightedSegmentID }
        let isSearchMatch = group.rows.contains { $0.segment.id == searchHighlightedSegmentID }
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(group.rows) { row in
                if row.startsGroup, row.isOverlapping {
                    overlapCaption(for: row)
                }
            }
            HStack(alignment: .top, spacing: 10) {
                if isCited {
                    citationMarginMark
                        .padding(.top, 4)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.paragraphText)
                        .font(.callout)
                        .foregroundStyle(PopiStyle.ink)
                        .textSelection(.enabled)
                    ForEach(group.rows) { row in
                        segmentControlRow(row, in: meeting)
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        .listRowSeparator(.hidden)
        .listRowBackground(
            isCited
                ? PopiStyle.persimmon.opacity(0.12)
                : (isSearchMatch ? PopiStyle.jade.opacity(0.12) : Color.clear)
        )
        .accessibilityElement(children: .contain)
        .accessibilityValue(accessibilityValue(isCited: isCited, isSearchMatch: isSearchMatch))
    }

    private func overlapCaption(for row: TranscriptTimelineRow) -> some View {
        let locales = row.groupLocales.map(Self.shortLocale)
        return Label(
            "\(locales.joined(separator: " + ")) · same moment, \(locales.count) passes",
            systemImage: "rectangle.stack"
        )
        .font(.caption2.weight(.semibold))
        .foregroundStyle(PopiStyle.secondaryInk)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Recognized in \(locales.joined(separator: " and ")) for the same moment. One conversation, not two speakers."
        )
    }

    /// A segment's compact row under its paragraph: the zero-size anchor that
    /// keeps the segment id scrollable, then its metadata and unclear/edit
    /// controls. The body words are rendered once by the paragraph above; a
    /// segment without a stamp shows no time instead of borrowing one.
    private func segmentControlRow(_ row: TranscriptTimelineRow, in meeting: MeetingRecord) -> some View {
        let segment = row.segment
        let isUnclear = meeting.isSegmentUnclear(segment.id)
        return VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(height: 0)
                .id(segment.id)
                .accessibilityHidden(true)
            metadataRow(for: row, in: meeting, isUnclear: isUnclear)
            if usesStackedTranscriptMetadata {
                actionRow(for: segment, in: meeting)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func accessibilityValue(isCited: Bool, isSearchMatch: Bool) -> String {
        var values: [String] = []
        if isCited { values.append("Cited line") }
        if isSearchMatch { values.append("Current search match") }
        return values.joined(separator: ", ")
    }

    /// The warm tab with a dark ink edge: the same little orange tab the
    /// reader knows from the recorder, reused as the citation margin mark.
    private var citationMarginMark: some View {
        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
            .fill(PopiStyle.persimmon)
            .overlay(
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .strokeBorder(PopiStyle.ink.opacity(0.55), lineWidth: 1)
            )
            .frame(width: 5, height: 26)
            .accessibilityHidden(true)
    }

    /// Stamp, language, badges and attribution in one adaptive line, with
    /// the per-line actions at its trailing edge at standard sizes. At
    /// accessibility sizes the actions drop below the words so the reading
    /// column stays full width. Attribution is never derived from a language.
    @ViewBuilder
    private func metadataRow(
        for row: TranscriptTimelineRow,
        in meeting: MeetingRecord,
        isUnclear: Bool
    ) -> some View {
        let segment = row.segment
        HStack(alignment: .center, spacing: 8) {
            if let stamp = segment.displayStamp {
                Text(stamp)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .frame(minWidth: usesStackedTranscriptMetadata ? 0 : transcriptStampInset, alignment: .trailing)
            }
            Text(Self.shortLocale(segment.locale))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(PopiStyle.secondaryInk)
            if row.isBilingual {
                Text("bilingual")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(PopiStyle.jade)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(PopiStyle.jade.opacity(0.12), in: Capsule())
                    .accessibilityLabel("The same words were also recognized in another language pass")
            }
            if isUnclear {
                Text("unclear")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(PopiStyle.warning)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(PopiStyle.warning.opacity(0.14), in: Capsule())
                    .accessibilityLabel("You marked this line unclear. Its words were not guessed or rewritten.")
            }
            if let ordinal = segment.speakerOrdinal {
                speakerChip(ordinal: ordinal, in: meeting)
            } else if let speaker = segment.speakerLabel {
                Text(speaker)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(PopiStyle.jade)
            }
            Spacer(minLength: 4)
            if !usesStackedTranscriptMetadata {
                actionButtons(for: segment, in: meeting)
            }
        }
    }

    private func actionRow(for segment: TranscriptSegment, in meeting: MeetingRecord) -> some View {
        HStack(spacing: 4) {
            Spacer(minLength: 0)
            actionButtons(for: segment, in: meeting)
        }
    }

    /// The existing per-line controls, unchanged in behavior: mark or clear
    /// unclear, and open the correction sheet. Each keeps a 44 pt target.
    private func actionButtons(for segment: TranscriptSegment, in meeting: MeetingRecord) -> some View {
        let isUnclear = meeting.isSegmentUnclear(segment.id)
        return HStack(spacing: 0) {
            Button {
                perform {
                    try probe.setSegmentUnclear(
                        meetingID: meetingID,
                        segmentID: segment.id,
                        isUnclear: !meeting.isSegmentUnclear(segment.id)
                    )
                }
            } label: {
                Image(systemName: isUnclear ? "questionmark.circle.fill" : "questionmark.circle")
                    .font(.footnote)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(isUnclear ? PopiStyle.warning : PopiStyle.secondaryInk)
            .accessibilityLabel(isUnclear
                ? "Remove the unclear mark from this line"
                : "Flag this line as unclear")
            Button {
                draft = segment.text
                editing = segment
            } label: {
                Image(systemName: "pencil")
                    .font(.footnote)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(PopiStyle.jade)
            .accessibilityLabel("Correct transcript line")
        }
    }

    private var usesStackedTranscriptMetadata: Bool {
        dynamicTypeSize >= .accessibility1
    }

    /// The speaker chip is the naming affordance: it shows the confirmed
    /// name, "Me", or the anonymous label, and opens rename / mark-me / reset.
    /// Renaming is keyed by ordinal, so it survives text corrections.
    private func speakerChip(ordinal: Int, in meeting: MeetingRecord) -> some View {
        let label = meeting.speakerLabel(ordinal: ordinal)
        let named = meeting.speakerName(ordinal: ordinal) != nil
        let isSelf = meeting.isSelfSpeaker(ordinal: ordinal)
        return Menu {
            Button("Name this speaker…", systemImage: "person.crop.circle.badge.plus") {
                speakerNameDraft = meeting.speakerName(ordinal: ordinal) ?? ""
                namingSpeaker = ordinal
            }
            if isSelf {
                Button("Unmark me", systemImage: "person.crop.circle.badge.minus") {
                    perform { try probe.setSpeakerSelf(meetingID: meetingID, ordinal: ordinal, isSelf: false) }
                }
            } else {
                Button("This is me", systemImage: "person.crop.circle") {
                    perform { try probe.setSpeakerSelf(meetingID: meetingID, ordinal: ordinal, isSelf: true) }
                }
            }
            if named || isSelf {
                Button("Reset label", systemImage: "arrow.uturn.backward", role: .destructive) {
                    perform {
                        try probe.setSpeakerName(meetingID: meetingID, ordinal: ordinal, name: nil)
                        try probe.setSpeakerSelf(meetingID: meetingID, ordinal: ordinal, isSelf: false)
                    }
                }
            }
        } label: {
            HStack(spacing: 2) {
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(PopiStyle.jade)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(PopiStyle.jade)
            }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Speaker options for \(label)")
    }

    private static func shortLocale(_ locale: String) -> String {
        let code = locale.split(separator: "-", maxSplits: 1).first.map(String.init) ?? locale
        return code.uppercased()
    }

    private var showingError: Binding<Bool> {
        Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { errorMessage = error.localizedDescription }
    }
}

/// Row treatments for the meeting document. The page keeps one set of outer
/// margins (20 pt, the Library's generous rhythm); panels and reading rows
/// manage their own inner padding, so these helpers only place a row on the
/// canvas and choose whether its separator is hidden (a panel separates
/// itself) or a hairline rule (reading rows).
private extension View {
    /// A canvas-backed row for panel and reading content: hidden separator,
    /// the document's outer margins. Vertical spacing comes from the row's
    /// own padding plus the default 4-point breathing room.
    func meetingRow(top: CGFloat = 4, bottom: CGFloat = 4) -> some View {
        listRowInsets(EdgeInsets(top: top, leading: 20, bottom: bottom, trailing: 20))
            .listRowSeparator(.hidden)
            .listRowBackground(PopiStyle.canvas)
    }

    /// A canvas-backed reading row separated from its neighbours by a
    /// hairline rule: used by the supplementary list-like sections (linked
    /// notes, recording history) where rows flow without cards.
    func ruledMeetingRow() -> some View {
        listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 8, trailing: 20))
            .listRowSeparatorTint(PopiStyle.rule)
            .listRowBackground(PopiStyle.canvas)
    }
}

/// A contiguous run of timeline rows spoken by the same speaker identity: the
/// same non-nil `speakerOrdinal`, or one uninterrupted run of `nil`
/// (unattributed) rows. Consecutive stored turns by the same speaker merge into
/// this one group so they render as a single paragraph. Built only by
/// partitioning `MeetingRecord.timelineRows` in order, so every row stays
/// present exactly once and each keeps its stable citation id.
private struct TranscriptTurnGroup: Identifiable {
    let id: String
    /// `SpeakerTurn.id` of the group's first row when it has durable speaker
    /// evidence; nil means unattributed. Never derived from language or text.
    let speakerTurnID: String?
    /// The speaker identity this whole group shares; nil is its own key for an
    /// unattributed run. Never derived from language or text.
    let speakerOrdinal: Int?
    let rows: [TranscriptTimelineRow]
    /// Earliest recorded start and latest recorded end in this run; both come
    /// from real line stamps and are never inferred from a neighbour.
    let start: Double?
    let end: Double?
    /// True only when every timed row in the run carried a real end, so the
    /// header may show a start–end range instead of a start alone.
    let everyTimedRowHasEnd: Bool

    /// The group's body words as one paragraph: the underlying segment texts
    /// joined by a single space, in stored timeline order.
    var paragraphText: String {
        rows.map(\.segment.text).joined(separator: " ")
    }
}

/// One derived read-side projection of a single meeting: the timeline rows and
/// an id lookup over the same current segments. Built once per meeting version
/// by `MeetingReadLookupCache` and passed to the rows and citation taps, so no
/// row rebuilds `MeetingRecord.segments` or re-merges the timeline.
private struct MeetingReadLookup {
    let timelineRows: [TranscriptTimelineRow]
    let chronologicalSegments: [TranscriptSegment]
    let segmentsByID: [String: TranscriptSegment]

    init(meeting: MeetingRecord) {
        let segments = meeting.segments
        let rows = meeting.timelineRows(from: segments)
        timelineRows = rows
        // `timelineRows` is built from `chronologicalSegments` in the same
        // order and with each segment present exactly once.
        chronologicalSegments = rows.map(\.segment)
        var byID: [String: TranscriptSegment] = [:]
        byID.reserveCapacity(rows.count)
        // Keep the first match, exactly like `segments.first(where:)`.
        for segment in segments where byID[segment.id] == nil {
            byID[segment.id] = segment
        }
        segmentsByID = byID
    }

    func segment(for id: String) -> TranscriptSegment? {
        segmentsByID[id]
    }

    /// Mirrors `MeetingRecord.isStaleActionItem` against the cached segments.
    func isStaleActionItem(_ item: ProposedActionItem) -> Bool {
        guard let segment = segment(for: item.sourceID) else { return true }
        return segment.text != item.sourceText
    }

    /// Mirrors `MeetingRecord.isStaleEventSuggestion` against the cached segments.
    func isStaleEventSuggestion(_ suggestion: CalendarEventSuggestion) -> Bool {
        guard let segment = segment(for: suggestion.sourceID) else { return true }
        return segment.text != suggestion.sourceText
    }

    /// Mirrors `MeetingRecord.isStaleMemoryFact` against the cached segments.
    func isStaleMemoryFact(_ fact: MemoryFact, meetingID: UUID) -> Bool {
        guard let source = fact.source else { return false }
        guard source.kind == .meeting, source.recordID == meetingID else { return true }
        guard let segmentID = source.segmentID else { return false }
        guard let segment = segment(for: segmentID) else { return true }
        guard let evidence = fact.evidence, !evidence.isEmpty else { return false }
        return !MeetingSummarizer.clamped(segment.text).contains(evidence)
    }

    /// Mirrors `MeetingRecord.personReferenceCitations` in timeline order.
    func personReferenceCitations(_ reference: PersonReference) -> [TranscriptSegment] {
        let cited = Set(reference.evidenceSegmentIDs)
        return chronologicalSegments.filter { cited.contains($0.id) }
    }

    /// Mirrors `MeetingRecord.isStalePersonReference`.
    func isStalePersonReference(_ reference: PersonReference) -> Bool {
        personReferenceCitations(reference).isEmpty
    }
}

/// Invalidates the one current-meeting lookup when its transcript inputs
/// change. Only the meeting on screen is ever resolved, so opening one meeting
/// never parses the rest of the library.
private final class MeetingReadLookupCache {
    struct Key: Equatable {
        let meetingID: UUID
        let passes: [MeetingTranscriptPass]
        let speakerTurns: [SpeakerTurn]?
        let speakerNames: [Int: String]?
        let selfSpeakerOrdinal: Int?

        init(_ meeting: MeetingRecord) {
            meetingID = meeting.id
            passes = meeting.passes
            speakerTurns = meeting.speakerTurns
            speakerNames = meeting.speakerNames
            selfSpeakerOrdinal = meeting.selfSpeakerOrdinal
        }
    }

    private var key: Key?
    private var lookup: MeetingReadLookup?

    func resolved(for meeting: MeetingRecord, key current: Key) -> MeetingReadLookup {
        if current == key, let cached = lookup { return cached }
        let fresh = MeetingReadLookup(meeting: meeting)
        key = current
        lookup = fresh
        return fresh
    }
}

/// One manual summarize run's trace (Build 37): the live run on this screen,
/// or the last persisted run loaded from the durable checkpoint. Carries
/// only timestamps, chunk counts, worker-controlled messages, and a
/// sanitized terminal status.
private struct SummaryRunTrace: Equatable {
    enum Status: Equatable {
        case running
        case saved
        case savedWithNotice
        case fallback
        case cancelled
        case interrupted
        case ended
    }

    /// Where the trace came from: the run on this screen, or the durable
    /// last-run checkpoint loaded from storage.
    enum Origin: Equatable {
        case thisScreen
        case deviceCheckpoint
    }

    var startedAt: Date
    var updatedAt: Date
    var status: Status
    var origin: Origin
    /// Trace lines trimmed from the front to keep the record compact.
    var droppedLineCount: Int
    var lines: [String]
}

/// The local checkpoint payload (Build 37). Persisted so the last
/// summarize run's stage and trace survive a crash; written only from a
/// live run on the meeting screen. Deliberately excludes everything
/// private: no transcript text, no meeting or person identifiers, no
/// titles, names, URLs, or raw error strings — only timestamps, chunk
/// counts, worker-controlled progress messages, and one sanitized
/// terminal status word ("saved", "saved-notice", "fallback",
/// "cancelled"; absent while the run is in flight, which after a relaunch
/// reads as an interruption).
private struct SummaryDiagnosticCheckpoint: Codable {
    var startedAt: Date
    var updatedAt: Date
    var terminalStatus: String?
    var droppedLineCount: Int
    var lines: [String]
}

/// Process-wide in-flight guard for the manual summarize run (Build 37). A
/// run started on one screen keeps going after that screen is popped — the
/// model's work is never discarded — so a fresh screen must not be able to
/// start a second concurrent pass over the same store. It also lets the
/// diagnostic distinguish "still running" from "interrupted by a crash"
/// when a checkpoint without a terminal status is loaded. Main-actor
/// confined: the action, the run task, and the worker's progress callback
/// all run there.
@MainActor
private final class ManualSummaryRunGate {
    static var isRunning = false
}

