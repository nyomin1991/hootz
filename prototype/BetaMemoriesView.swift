import SwiftUI

// The Memories screen (Build 23).
//
// A memory is a short, durable fact about the founder that outlives the
// meeting it was read from — "Prefers async standups over daily calls",
// "The team ships on Thursdays". Facts are a derived layer: they never rewrite
// a transcript, a note, or a title, and every derived fact keeps a provenance
// link to the meeting and the exact transcript line it was read from.
//
// This screen is the review surface. It shows facts through the same pure
// planner the data layer uses (`MemoryFactPlanner.ordered`/`visible`), so
// confirmed facts lead, suggestions wait for a decision, and rejected facts are
// kept — hidden until explicitly revealed — so the same claim is not suggested
// again and can be reopened deliberately.
//
// Every action here is local and explicit: confirm, reject (and reopen), edit
// text and category, delete, or add a memory the founder wrote. Only the
// meeting detail's "Read memories" action runs a model, and even then the reply
// must clear the exact-quote grounding gate in `MemoryFactExtractor` before it
// can reach this list as a suggestion.
//
// Nothing animates beyond the system's own list behavior and there is no
// custom motion, so Reduce Motion needs no special case. Rows expose their
// category, state, text, quoted evidence, and provenance as one readable
// element, and each action is also in the row's context menu so swipe gestures
// are not the only route (VoiceOver, Switch Control).
//
// Build 40 restyles the review surface for the indigo field notebook with no
// behavioral change: the shared page heading, paper-card fact rows, and the
// shared success/warning palette for review states. Confirm, reject, reopen,
// edit, delete, provenance links and staleness flags are untouched.

/// Destinations the Memories stack pushes. The meeting detail is the existing
/// `BetaMeetingView`, opened at the exact cited line.
enum MemoriesRoute: Hashable {
    case meeting(id: UUID, focusSegmentID: String?)
}

/// One editor presentation: a brand-new memory, or an existing fact being
/// edited. `Identifiable` gives `.sheet(item:)` a stable identity per opening.
private struct MemoryFactDraft: Identifiable {
    let id = UUID()
    /// Nil means "add a memory the founder writes".
    let existing: MemoryFact?
}

struct BetaMemoriesView: View {
    let probe: SpeechProbe

    @State private var path: [MemoriesRoute] = []
    @State private var showingRejected = false
    @State private var editor: MemoryFactDraft?
    @State private var errorMessage: String?

    private var suggested: [MemoryFact] {
        MemoryFactPlanner.visible(probe.facts).filter { $0.state == .suggested }
    }

    private var confirmed: [MemoryFact] {
        MemoryFactPlanner.ordered(probe.facts).filter { $0.state == .confirmed }
    }

    private var rejected: [MemoryFact] {
        MemoryFactPlanner.ordered(probe.facts).filter { $0.state == .rejected }
    }

    var body: some View {
        let hasAnyFacts = !(confirmed.isEmpty && suggested.isEmpty && rejected.isEmpty)
        List {
            if hasAnyFacts {
                Section {
                    pageHeader
                        .listRowBackground(PopiStyle.canvas)
                        .listRowSeparator(.hidden)
                }
            }

            if !confirmed.isEmpty {
                Section {
                    ForEach(confirmed) { fact in
                        factRow(fact)
                            .listRowBackground(PopiStyle.canvas)
                            .listRowSeparator(.hidden)
                    }
                } header: {
                    sectionTitle("Remembered")
                }
            }

            if !suggested.isEmpty {
                Section {
                    ForEach(suggested) { fact in
                        factRow(fact)
                            .listRowBackground(PopiStyle.canvas)
                            .listRowSeparator(.hidden)
                    }
                } header: {
                    sectionTitle("To review")
                }
            }

            if !rejected.isEmpty {
                Section {
                    if showingRejected {
                        ForEach(rejected) { fact in
                            factRow(fact)
                                .listRowBackground(PopiStyle.canvas)
                                .listRowSeparator(.hidden)
                        }
                    }
                    Toggle("Show \(rejected.count) rejected", isOn: $showingRejected)
                        .font(.subheadline)
                }
            }
        }
        .listStyle(.plain)
        .listSectionSpacing(24)
        .scrollContentBackground(.hidden)
        .background(PopiStyle.canvas)
        .navigationTitle("Memories")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: MemoriesRoute.self) { route in
            switch route {
            case .meeting(let id, let focusSegmentID):
                BetaMeetingView(meetingID: id, focusSegmentID: focusSegmentID, probe: probe)
            }
        }
        .overlay {
            if probe.facts.isEmpty {
                ContentUnavailableView {
                    Label("No Memories", systemImage: "sparkles")
                } description: {
                    Text("Add one here, or find suggestions in a conversation.")
                } actions: {
                    Button("Add a Memory") { editor = MemoryFactDraft(existing: nil) }
                        .foregroundStyle(PopiStyle.jade)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    editor = MemoryFactDraft(existing: nil)
                } label: {
                    Label("Add Memory", systemImage: "plus")
                }
                .accessibilityHint("Write a memory yourself. It is saved as confirmed.")
            }
        }
        .sheet(item: $editor) { draft in
            NavigationStack {
                MemoryFactEditorSheet(probe: probe, existing: draft.existing)
            }
        }
        .alert("Could not update memories", isPresented: showError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "The change could not be saved.")
        }
    }

    /// Shared page heading; the navigation bar keeps the short "Memories"
    /// title inline above it.
    private var pageHeader: some View {
        HootzPageHeader(
            kicker: "Library tools",
            title: "Memories",
            subtitle: "Durable facts, each kept with the line it came from.",
            symbol: "sparkles"
        )
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(PopiStyle.secondaryInk)
            .textCase(nil)
    }

    // MARK: Row

    /// One fact: category and review state lead, the claim follows, the exact
    /// quoted evidence sits under it as a quote, and the provenance is a
    /// button to the cited line. A confirmed fact whose cited line was
    /// corrected is flagged here instead of being silently rewritten.
    private func factRow(_ fact: MemoryFact) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(categoryTitle(fact.category))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(fact.category == .manual ? PopiStyle.jade : PopiStyle.secondaryInk)
                Spacer(minLength: 8)
                Label(stateTitle(fact.state), systemImage: stateSymbol(fact.state))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(stateTint(fact.state))
            }

            Text(fact.text)
                .font(.subheadline)
                .foregroundStyle(PopiStyle.ink)
                .textSelection(.enabled)

            if let evidence = fact.evidence, !evidence.isEmpty {
                Text("“\(evidence)”")
                    .font(.caption)
                    .italic()
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .textSelection(.enabled)
            }

            if let source = fact.source {
                provenanceRow(source)
            } else {
                Text("Written by you — no transcript citation.")
                    .font(.caption)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }

            if isStale(fact), fact.evidence != nil {
                Label("The cited line was corrected — verify this memory.", systemImage: "exclamationmark.triangle")
                    .font(.caption2)
                    .foregroundStyle(PopiStyle.warning)
            }

            actionButtons(fact)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .hootzPanel()
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                mutate { try probe.deleteFact(fact.id) }
            } label: {
                Label("Delete", systemImage: "trash")
            }
            if fact.state != .confirmed {
                Button {
                    mutate { try probe.confirmFact(fact.id) }
                } label: {
                    Label("Confirm", systemImage: "checkmark.circle")
                }
                .tint(PopiStyle.jade)
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button {
                editor = MemoryFactDraft(existing: fact)
            } label: {
                Label("Edit", systemImage: "pencil")
            }
            .tint(PopiStyle.jade)
            if fact.state == .rejected {
                Button {
                    mutate { try probe.reopenFact(fact.id) }
                } label: {
                    Label("Reopen", systemImage: "arrow.uturn.backward")
                }
                .tint(PopiStyle.warning)
            } else {
                Button {
                    mutate { try probe.rejectFact(fact.id) }
                } label: {
                    Label("Reject", systemImage: "xmark.circle")
                }
                .tint(PopiStyle.warning)
            }
        }
        .contextMenu {
            factMenu(fact)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            "\(categoryTitle(fact.category)) memory, \(stateTitle(fact.state)): \(fact.text)"
        )
    }

    /// Tap to open the meeting at the exact cited line. A note citation (only
    /// possible for a founder-authored fact) is named but has no transcript
    /// line to reveal, so it is not a button.
    @ViewBuilder
    private func provenanceRow(_ source: MemoryFactSource) -> some View {
        switch source.kind {
        case .meeting:
            if let meeting = probe.meetings.first(where: { $0.id == source.recordID }) {
                let stamp = source.segmentID.flatMap { segmentID in
                    meeting.segments.first(where: { $0.id == segmentID })?.displayStamp
                }
                Button {
                    path.append(.meeting(id: meeting.id, focusSegmentID: source.segmentID))
                } label: {
                    Label(
                        stamp.map { "From \(meeting.title) · cited line \($0)" } ?? "From \(meeting.title)",
                        systemImage: "arrow.up.forward.square"
                    )
                    .font(.caption)
                }
                .foregroundStyle(PopiStyle.jade)
                .buttonStyle(.borderless)
                .accessibilityLabel(stamp.map { "Open \(meeting.title), cited line \($0)" } ?? "Open \(meeting.title)")
            } else {
                Text("The cited meeting is no longer stored.")
                    .font(.caption)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
        case .note:
            Text("Written about a note.")
                .font(.caption)
                .foregroundStyle(PopiStyle.secondaryInk)
        }
    }

    /// The visible actions, kept beside the context menu so a swipe is never
    /// the only way to review a fact.
    private func actionButtons(_ fact: MemoryFact) -> some View {
        HStack(spacing: 14) {
            if fact.state != .confirmed {
                Button("Confirm") { mutate { try probe.confirmFact(fact.id) } }
                    .foregroundStyle(PopiStyle.jade)
            }
            if fact.state == .rejected {
                Button("Reopen") { mutate { try probe.reopenFact(fact.id) } }
                    .foregroundStyle(PopiStyle.secondaryInk)
            } else {
                Button("Reject") { mutate { try probe.rejectFact(fact.id) } }
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
            Button("Edit") { editor = MemoryFactDraft(existing: fact) }
                .foregroundStyle(PopiStyle.secondaryInk)
            Spacer(minLength: 0)
        }
        .font(.caption)
        .buttonStyle(.borderless)
        .frame(minHeight: 32)
    }

    @ViewBuilder
    private func factMenu(_ fact: MemoryFact) -> some View {
        if fact.state != .confirmed {
            Button { mutate { try probe.confirmFact(fact.id) } } label: {
                Label("Confirm", systemImage: "checkmark.circle")
            }
        }
        if fact.state == .rejected {
            Button { mutate { try probe.reopenFact(fact.id) } } label: {
                Label("Reopen", systemImage: "arrow.uturn.backward")
            }
        } else {
            Button { mutate { try probe.rejectFact(fact.id) } } label: {
                Label("Reject", systemImage: "xmark.circle")
            }
        }
        Button { editor = MemoryFactDraft(existing: fact) } label: {
            Label("Edit", systemImage: "pencil")
        }
        Button(role: .destructive) { mutate { try probe.deleteFact(fact.id) } } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    // MARK: Helpers

    private var showError: Binding<Bool> {
        Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
    }

    private func mutate(_ action: () throws -> Void) {
        do { try action() }
        catch { errorMessage = error.localizedDescription }
    }

    /// Staleness is answered by the meeting that holds the cited line; a fact
    /// whose meeting has gone is stale by definition (the storage layer
    /// removes those, so this is a defensive reading, not a normal state).
    private func isStale(_ fact: MemoryFact) -> Bool {
        guard let source = fact.source, source.kind == .meeting else { return false }
        guard let meeting = probe.meetings.first(where: { $0.id == source.recordID }) else { return true }
        return meeting.isStaleMemoryFact(fact)
    }

    private func categoryTitle(_ category: MemoryFactCategory) -> String {
        switch category {
        case .interesting: return "Interesting"
        case .system: return "System"
        case .manual: return "Yours"
        }
    }

    private func stateTitle(_ state: MemoryFactReviewState) -> String {
        switch state {
        case .suggested: return "Suggested"
        case .confirmed: return "Confirmed"
        case .rejected: return "Rejected"
        }
    }

    /// Review states read as status, not accent: confirmed is a success,
    /// suggested needs attention, rejected stays quiet.
    private func stateTint(_ state: MemoryFactReviewState) -> Color {
        switch state {
        case .confirmed: return PopiStyle.success
        case .suggested: return PopiStyle.warning
        case .rejected: return PopiStyle.secondaryInk
        }
    }

    private func stateSymbol(_ state: MemoryFactReviewState) -> String {
        switch state {
        case .suggested: return "lightbulb"
        case .confirmed: return "checkmark.circle.fill"
        case .rejected: return "xmark.circle"
        }
    }
}

// MARK: - Editor

/// Write or edit one memory. Editing a derived fact sends it back for review
/// (its words no longer match the line it cites); editing your own memory stays
/// confirmed. The citation is never edited here, so a manual edit cannot forge
/// or move provenance.
private struct MemoryFactEditorSheet: View {
    let probe: SpeechProbe
    let existing: MemoryFact?

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var category: MemoryFactCategory
    @State private var errorMessage: String?

    init(probe: SpeechProbe, existing: MemoryFact?) {
        self.probe = probe
        self.existing = existing
        _text = State(initialValue: existing?.text ?? "")
        // A new memory starts as "Yours": the founder is writing it, so it is
        // confirmed on save and needs no review.
        _category = State(initialValue: existing?.category ?? .manual)
    }

    private var trimmed: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Form {
            Section("Memory") {
                TextField("e.g. Prefers written follow-ups after calls", text: $text, axis: .vertical)
                    .lineLimit(2...6)
            }

            Section {
                Picker("Category", selection: $category) {
                    Text("Yours").tag(MemoryFactCategory.manual)
                    Text("Interesting").tag(MemoryFactCategory.interesting)
                    Text("System").tag(MemoryFactCategory.system)
                }
                .pickerStyle(.inline)
            } header: {
                Text("Category")
            } footer: {
                Text(category == .manual
                     ? "Your own memory: saved as confirmed, no review needed."
                     : "A derived bucket. Saving an edit sends it back to Suggested, because the wording no longer matches the line it quotes.")
            }

            if let existing, let source = existing.source {
                Section("Provenance") {
                    Text(source.kind == .meeting ? "Read from a meeting transcript line." : "Read from a note.")
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.secondaryInk)
                    if let evidence = existing.evidence, !evidence.isEmpty {
                        Text("“\(evidence)”")
                            .font(.footnote)
                            .italic()
                            .foregroundStyle(PopiStyle.secondaryInk)
                    }
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.persimmon)
                }
            }
        }
        .navigationTitle(existing == nil ? "New Memory" : "Edit Memory")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(trimmed.isEmpty)
            }
        }
    }

    private func save() {
        do {
            if let existing {
                try probe.editFact(existing.id, text: text, category: category)
            } else if try probe.addManualFact(text, category: category) == nil {
                errorMessage = "That memory is already stored."
                return
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
