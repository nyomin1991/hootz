import Foundation
import os
import SwiftUI

#if canImport(FoundationModels)
import FoundationModels
#endif

/// Bilingual search over corrected transcripts and notes, with optional
/// on-device, citation-backed answers.
///
/// Host this view inside an existing NavigationStack; it pushes
/// `BetaMeetingView` / `BetaNoteDetail` itself. Ordinary results update on
/// typing. The explicit Ask action builds bounded, numbered transcript
/// evidence, creates one fresh on-device model session for
/// that question only, validates every material claim against its cited
/// quote, and presents the answer with its citations and any conflict or later
/// change in a section clearly distinct from ordinary results. Each answered
/// turn is persisted in the library's chat history (Gate 4, R6); changing the
/// question hides the answer card, while the saved chat remains reopenable
/// from the chat-history browser. Tapping anywhere except the query field — or
/// scrolling — dismisses the keyboard without stealing taps from Ask, result,
/// and citation rows.
///
/// Search rows cover corrected transcripts, notes and reviewable memory facts;
/// the three are visibly distinct and facts carry their provenance. The
/// interpreted filter surface exposes date, source and people controls,
/// including a chat scope selector (meeting/topic) and a history browser that
/// reopens older sessions through the existing ChatHistory APIs.
///
/// Build 19 keeps the same machine but makes the words lead: the field is
/// labeled "Search meetings and notes", each ordinary row starts with the
/// matching passage, and Ask is a distinct labeled action beside the field.
/// Keyboard submit, stale-evidence handling, and result navigation are
/// unchanged.
///
/// Build 33 (A3) removes every library search from `body`. The interpreted
/// keyword query, the active date/source filters and a cheap fingerprint of
/// the library inputs form one `SearchRequest` that keys a debounced (~200 ms)
/// task. Retrieval runs on a detached worker over an immutable `SearchSnapshot`;
/// obsolete work is cancelled and results that no longer match the current
/// request or library are discarded before publishing. Ask reuses the settled
/// rows only when they were produced from exactly the request Ask means now;
/// otherwise it retrieves once off the main actor, and every citation is still
/// revalidated against the live library before an answer is shown or saved.
///
/// Build 37 adds Apple Intelligence for Ask. While
/// `SpeechEngineSettings.shared.prefersAppleIntelligence` is true (the
/// default) the answer comes from `SystemLanguageModel.default` explicitly —
/// never Private Cloud Compute and never an automatic heavier fallback —
/// through the same grounded prompt, claim parser, citation validation,
/// conflict surfacing and chat-history recording the Qwen3 path uses. The
/// preflight is synchronous, so Ask never waits on model assets: when the
/// chosen model is unavailable, its reply comes back empty, or the strict
/// answer parser rejects it, the same evidence is presented as cited
/// grounded excerpts instead of a dead end, while genuine no-evidence and
/// unsupported-claim abstentions stay notices.
///
/// Build 40 restyles the screen for the indigo field notebook with no
/// behavioral change: a shared page header, a paper composer panel with a
/// prominent indigo Ask action, chips on the accent wash, the answer,
/// evidence and saved chat turns as paper cards, and the shared
/// success/warning palette for review and attention states. Retrieval,
/// scopes, chat history, guardrails, launch arguments and keyboard dismissal
/// are untouched. The new optional `startsInSearch` initializer flag is
/// presentation-only: a library/Archive entry point can open this screen as
/// a keyword-search destination — the header, field placeholder and title
/// read as search, the composer takes focus, and the Ask starter prompts
/// stay hidden — while every data path stays exactly the same.
struct BetaSearchView: View {
    let probe: SpeechProbe
    /// Presentation-only entry mode (Build 40): true opens this screen as
    /// the library's keyword-search destination instead of the Assistant's
    /// ask-first page. It never changes retrieval, filters, scopes, chat
    /// history or guardrails — only the opening header, placeholder, title
    /// and initial focus.
    let startsInSearch: Bool
    /// Set by the authenticated Siri route (or any deep link): a non-empty
    /// question is consumed, written into the composer and submitted once the
    /// scene is active. The binding is cleared after the view takes it.
    @Binding private var pendingQuestion: String?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase

    @State private var query = ""
    /// Query-field focus, so taps elsewhere can resign the keyboard without
    /// touching the field's own first-responder handling.
    @FocusState private var isQueryFieldFocused: Bool
    /// Live global frame of the query field, kept current by `onGeometryChange`
    /// through scrolling and keyboard avoidance. Tap dismissal consults it to
    /// exempt the field itself.
    @State private var queryFieldFrame = CGRect.zero
    @State private var askPhase = AskPhase.idle
    @State private var askToken = 0
    @State private var askTask: Task<Void, Never>?
    @State private var handledLaunchArguments = false
    @State private var selfCheckLines: [String]?
    /// Gate 4, R1: the interpreted source-type filter and any user correction
    /// of the resolved date range. A correction sticks until the query changes.
    @State private var sourceFilter = SearchSourceFilter.all
    @State private var manualDateRange: SearchDateRange?
    @State private var dateFilterCleared = false
    /// Gate 4, R1 people filter exposed through the interpreted chips. The
    /// engine already applies `SearchFilters.people`; the chip only edits it.
    @State private var peopleFilter: [String] = []
    @State private var showingCustomPersonEntry = false
    @State private var customPersonDraft = ""
    /// Gate 4, R6: the chat session this screen is continuing. Persisted turns
    /// live in the library envelope; this only remembers which one to show.
    @State private var sessionID: UUID?
    /// An explicit chat scope (meeting, topic, library or a reopened session's
    /// scope). Nil follows the search filters' automatic scope. Never a new
    /// store field: every value is an existing `ChatScope`.
    @State private var scopeOverride: ChatScope?
    @State private var activeSheet: ActiveSheet?
    @State private var chatNotice: String?
    /// Build 33: the latest settled retrieval, tagged with the exact request,
    /// library snapshot and rows it was computed from (or returned from). Rows
    /// show only while its request still matches the screen; Ask reuses it
    /// only under the same certification.
    @State private var publishedSearch: PublishedSearch?
    /// Siri/deep-link handoff: a question waiting for the scene to become
    /// active, and a programmatic submit waiting for the query change to settle
    /// (so `.onChange(of: query)` resets corrections before Ask starts).
    @State private var queuedPendingQuestion: String?
    @State private var pendingSubmitQuestion: String?
    @State private var pendingSubmitID = 0
    /// Filters, scope and chat history are secondary on the calm Ask screen:
    /// collapsed by default, still reachable and fully labelled.
    @State private var showingSecondaryControls = false
    /// What the latest Ask understood and which local meaning route ran.
    @State private var askInterpretation: AskInterpretation?
    /// Prepared immutable Ask index keyed by the store's library revision, so
    /// follow-up questions, scope/date/filter changes and model changes reuse
    /// the token/concept structure; any transcript, note, fact or task change
    /// bumps the revision and invalidates it.
    @State private var askIndexCache: AskIndexCache?

    private static let suggestedQuestions = [
        "What did we decide last week?",
        "What are my open tasks?",
        "What do my notes say about the launch?"
    ]

    init(
        probe: SpeechProbe,
        pendingQuestion: Binding<String?> = .constant(nil),
        startsInSearch: Bool = false
    ) {
        self.probe = probe
        self._pendingQuestion = pendingQuestion
        self.startsInSearch = startsInSearch
    }

    private static let launchQueryArgument = "--hootz-query="
    private static let selfCheckArgument = "--hootz-search-self-check"
    /// Quiet period after the last query, filter or library change before the
    /// off-main retrieval starts, so typing never spawns work per keystroke.
    private static let searchDebounce: Duration = .milliseconds(200)

    private enum Route: Hashable {
        case meeting(UUID, String?)
        case note(UUID)
    }

    private struct AskIndexCache {
        let revision: UInt64
        let index: PreparedAskIndex
    }

    private struct PresentedAnswer {
        let query: String
        let text: String
        let evidence: [AskEvidence]
        let citations: [Int]
        let claims: [AnswerClaim]
        let conflicts: [AnswerConflict]
        let generatorLabel: String
        let isDirectReply: Bool
        let interpretation: AskInterpretation?
        var isExcerptFallback = false
    }

    private enum ActiveSheet: String, Identifiable {
        case chatHistory
        case scopePicker
        var id: String { rawValue }
    }

    /// One settled retrieval and the immutable inputs it was produced from.
    /// Storing the snapshot with the rows lets Ask reuse them only after the
    /// request (query + filters + library fingerprint) compares equal, and
    /// then build evidence from the very values the rows came from.
    private struct PublishedSearch: Sendable {
        let request: SearchRequest
        let snapshot: SearchSnapshot
        let outcome: SearchOutcome
    }

    private enum AskPhase {
        case idle
        /// Gathering matching evidence off the main actor before the model is
        /// asked. Counts as thinking so Ask cannot be started twice.
        case preparing
        /// The answering engine's own status line (Apple Intelligence or
        /// Qwen3), so the progress row is honest about which model runs.
        case thinking(String)
        case answered(PresentedAnswer)
        case notice(NoticeStyle, String)
    }

    private enum NoticeStyle {
        case insufficientEvidence
        case modelUnavailable
        case ungrounded

        var systemImage: String {
            switch self {
            case .insufficientEvidence: return "info.circle"
            case .modelUnavailable: return "exclamationmark.triangle"
            case .ungrounded: return "xmark.circle"
            }
        }

        var tint: Color {
            switch self {
            case .insufficientEvidence: return PopiStyle.secondaryInk
            case .modelUnavailable: return PopiStyle.warning
            case .ungrounded: return PopiStyle.warning
            }
        }
    }

    /// Which on-device model answers this Ask (Build 37). Every
    /// user-visible string that names the engine comes from here, so an
    /// answer is never attributed to a model that did not produce it.
    /// Apple Intelligence is the default; Settings can select Qwen3.
    private enum AskEngine {
        case appleIntelligence
        case qwen3

        /// The progress row while the model works.
        var thinkingStatus: String {
            switch self {
            case .appleIntelligence: "Answering on-device with Apple Intelligence…"
            case .qwen3: "Answering with the local model…"
            }
        }

        /// The answer card's provenance label for a model-generated answer.
        var answerLabel: String {
            switch self {
            case .appleIntelligence: "Apple Intelligence · on-device"
            case .qwen3: "Local model · saved in chat history"
            }
        }

        /// The label when the model is unavailable or throws during generation.
        var excerptFallbackLabel: String {
            switch self {
            case .appleIntelligence: "Grounded excerpts · Apple Intelligence unavailable"
            case .qwen3: "Grounded excerpts · local model unavailable"
            }
        }

        /// The honest notice when the model itself declined to answer.
        var declinedMessage: String {
            switch self {
            case .appleIntelligence:
                "Apple Intelligence found insufficient evidence in the matching records to answer this question."
            case .qwen3:
                "The local model found insufficient evidence in the matching records to answer this question."
            }
        }

    }

    var body: some View {
        // No library walk in body: the store publishes a revision on commit.
        let request = searchRequest
        // Rows shown only when the published retrieval was produced for
        // exactly this request; otherwise the section shows a lightweight
        // searching row while the debounced task runs.
        let settled = settledOutcome(for: request)
        let trimmed = trimmedQuery
        let initial = showsInitialState(trimmed: trimmed)
        List {
            Section {
                if initial {
                    askWelcome
                        .listRowBackground(PopiStyle.canvas)
                        .listRowSeparator(.hidden)
                }
                searchControls
                    .listRowBackground(PopiStyle.canvas)
                    .listRowSeparator(.hidden)
                statusRow
                if let chatNotice {
                    Text(chatNotice)
                        .font(.caption2)
                        .foregroundStyle(PopiStyle.warning)
                }
                processingRow
                secondaryControls
            } footer: {
                if initial {
                    Text("Answers cite your own transcripts, notes, memories and tasks. Everything stays on this device.")
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.secondaryInk)
                }
            }

            if let answer = presentedAnswer {
                if answer.isDirectReply {
                    answerSection(answer)
                } else if answer.evidence.filter({ answer.citations.contains($0.number) }).allSatisfy(isCurrent) {
                    answerSection(answer)
                } else {
                    Label("A cited source changed. Ask again for an updated answer.", systemImage: "arrow.clockwise")
                        .foregroundStyle(PopiStyle.secondaryInk)
                }
            }

            chatHistorySection

            if !trimmed.isEmpty || !activeFilters.isEmpty {
                Section {
                    if let settled {
                        if settled.hits.isEmpty {
                            if trimmed.isEmpty {
                                Text("Nothing in this filter yet.")
                                    .font(.footnote)
                                    .foregroundStyle(PopiStyle.secondaryInk)
                            } else {
                                ContentUnavailableView.search(text: searchQuery)
                            }
                        } else {
                            ForEach(settled.hits) { hit in
                                ResultRow(hit: hit)
                                    .simultaneousGesture(keyboardDismissTap)
                                    .listRowBackground(PopiStyle.canvas)
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Searching…")
                                .font(.footnote)
                                .foregroundStyle(PopiStyle.secondaryInk)
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    sectionHeader(trimmed.isEmpty ? "In this filter" : "Results")
                }
            } else if initial, !startsInSearch {
                quickPromptsSection
            }

            // The in-filter fallback keeps its old conditions: only after the
            // keyword search settled with nothing, for a non-empty query, an
            // active filter and at least one record inside it.
            if let settled, !trimmed.isEmpty, settled.hits.isEmpty,
               !activeFilters.isEmpty, !settled.browseHits.isEmpty {
                Section {
                    ForEach(settled.browseHits) { hit in
                        ResultRow(hit: hit)
                            .simultaneousGesture(keyboardDismissTap)
                            .listRowBackground(PopiStyle.canvas)
                    }
                } header: {
                    sectionHeader("In this filter")
                } footer: {
                    Text("No conversation or memory matched your words inside this filter. These are the records that happened in it.")
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.secondaryInk)
                }
            }

            if let lines = selfCheckLines {
                Section {
                    ForEach(lines, id: \.self) { line in
                        Text(line)
                            .font(.caption.monospaced())
                            .foregroundStyle(line.hasPrefix("PASS") ? PopiStyle.ink : Color.red)
                    }
                } header: {
                    sectionHeader("Memory search self-check")
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(PopiStyle.canvas)
        .navigationTitle(navigationTitleKey)
        .navigationDestination(for: Route.self) { route in
            destination(for: route)
        }
        .task {
            handleLaunchArgumentsIfNeeded()
            consumePendingQuestionIfPossible()
            focusComposerForSearchEntry()
        }
        .task(id: scenePhase) {
            consumePendingQuestionIfPossible()
            if scenePhase == .active, let pending = pendingSubmitQuestion,
               pending == query.trimmingCharacters(in: .whitespacesAndNewlines) {
                pendingSubmitID += 1
            }
        }
        .task(id: pendingSubmitID) {
            guard pendingSubmitID > 0, scenePhase == .active,
                  let pending = pendingSubmitQuestion,
                  pending == query.trimmingCharacters(in: .whitespacesAndNewlines)
            else { return }
            pendingSubmitQuestion = nil
            ask()
        }
        .onChange(of: pendingQuestion) { _, _ in
            consumePendingQuestionIfPossible()
        }
        // Debounced, cancellable off-main retrieval keyed by query, date and
        // source filters, vocabulary and the library fingerprint. A superseded
        // keystroke or filter change cancels the previous task automatically.
        .task(id: request) {
            await runSearch(for: request)
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .chatHistory:
                ChatHistoryBrowserSheet(
                    probe: probe,
                    activeSessionID: sessionID,
                    onOpen: { openChatSession($0) },
                    onDeleted: { session in
                        if sessionID == session.id { sessionID = nil }
                    }
                )
            case .scopePicker:
                ChatScopePickerSheet(
                    probe: probe,
                    automaticScope: currentScope,
                    scopeOverride: scopeOverride,
                    onSelect: { selectScope($0) }
                )
            }
        }
        .alert("Filter by person", isPresented: $showingCustomPersonEntry) {
            TextField("Name", text: $customPersonDraft)
            Button("Add") { addCustomPerson() }
            Button("Cancel", role: .cancel) { customPersonDraft = "" }
        } message: {
            Text("Matches that name in transcripts, notes and memories. Personal vocabulary aliases are applied.")
        }
        .onDisappear {
            if isThinking { invalidateDerivedAnswer() }
        }
        .onChange(of: query) { _, _ in
            // A new query is a new interpretation: drop the previous
            // correction so the date words in the new text are read afresh.
            manualDateRange = nil
            dateFilterCleared = false
            invalidateDerivedAnswer()
            if let pending = pendingSubmitQuestion {
                if pending == query.trimmingCharacters(in: .whitespacesAndNewlines) {
                    pendingSubmitID += 1
                } else {
                    pendingSubmitQuestion = nil
                }
            }
        }
        .onChange(of: probe.searchLibraryRevision) { _, _ in
            askIndexCache = nil
        }
        .scrollDismissesKeyboard(.interactively)
        // Tapping any non-interactive part of the list resigns the query
        // field; scrolling dismisses it too. The guard in
        // dismissKeyboardForTap(at:) keeps the field's own tap-to-focus intact,
        // and interactive rows keep their own actions through
        // simultaneousGesture(keyboardDismissTap).
        .contentShape(Rectangle())
        .onTapGesture(coordinateSpace: .global) { location in
            dismissKeyboardForTap(at: location)
        }
    }

    // MARK: - Calm initial state

    /// The page heading follows the entry point: the Assistant tab opens on
    /// asking; a search entry (Archive) opens on keyword search. Everything
    /// below the heading is identical in both modes.
    private var askWelcome: some View {
        Group {
            if startsInSearch {
                HootzPageHeader(
                    kicker: "Assistant",
                    title: "Search meetings and notes",
                    subtitle: "Type a few words. Matching passages from your transcripts, notes, memories and tasks appear as you type.",
                    symbol: "magnifyingglass"
                )
            } else {
                HootzPageHeader(
                    kicker: "Assistant",
                    title: "Ask your memory",
                    subtitle: "Questions in English or Mandarin. Answers cite the exact moment.",
                    symbol: "sparkles"
                )
            }
        }
    }

    /// A search entry opens with the composer focused so typing can start
    /// immediately. It never steals focus from a Siri/deep-link question or
    /// a launch-argument query already in the field.
    private func focusComposerForSearchEntry() {
        guard startsInSearch,
              query.isEmpty,
              pendingQuestion == nil,
              queuedPendingQuestion == nil
        else { return }
        isQueryFieldFocused = true
    }

    private func showsInitialState(trimmed: String) -> Bool {
        guard trimmed.isEmpty, activeFilters.isEmpty, presentedAnswer == nil else { return false }
        if let session = activeSession, !session.turns.isEmpty { return false }
        if isThinking { return false }
        if case .notice = askPhase { return false }
        return true
    }

    private var quickPromptsSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Try asking")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(PopiStyle.secondaryInk)
                ForEach(Self.suggestedQuestions, id: \.self) { prompt in
                    Button {
                        submitPendingQuestion(prompt)
                    } label: {
                        HStack(spacing: 10) {
                            Text(prompt)
                                .font(.subheadline)
                                .foregroundStyle(PopiStyle.ink)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 8)
                            Image(systemName: "arrow.up.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(PopiStyle.jade)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .simultaneousGesture(keyboardDismissTap)
                    .accessibilityLabel("Ask: \(prompt)")
                }
            }
            .hootzPanel()
            .listRowBackground(PopiStyle.canvas)
            .listRowSeparator(.hidden)
        }
    }

    /// Filters, scope and chat history stay available but secondary: one
    /// disclosure whose label summarizes what is active. Every existing
    /// control inside is unchanged and still reachable.
    private var secondaryControls: some View {
        DisclosureGroup(isExpanded: $showingSecondaryControls) {
            interpretedFilters
                .padding(.top, 4)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.subheadline)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .accessibilityHidden(true)
                Text(secondaryControlsLabel)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .tint(PopiStyle.secondaryInk)
        .listRowBackground(PopiStyle.canvas)
        .listRowSeparator(.hidden)
        .accessibilityLabel("Filters, scope and chats. \(secondaryControlsLabel)")
        .simultaneousGesture(keyboardDismissTap)
    }

    private var secondaryControlsLabel: String {
        var parts = activeFilters.chipLabels
        if scopeOverride != nil { parts.append("Ask in: \(scopeChipTitle)") }
        if !probe.chatSessions.isEmpty { parts.append("Chats (\(probe.chatSessions.count))") }
        if parts.isEmpty { return "Scope, filters & chats" }
        return "Scope, filters & chats · " + parts.joined(separator: " · ")
    }

    // MARK: - Siri / deep-link pending question

    /// Consumes a non-empty pending question exactly once. While the scene is
    /// not active the question is held locally; it is submitted when the app
    /// is foreground and active (root gates authentication before setting the
    /// binding).
    private func consumePendingQuestionIfPossible() {
        guard let raw = pendingQuestion ?? queuedPendingQuestion else { return }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingQuestion = nil
        queuedPendingQuestion = nil
        guard !text.isEmpty else { return }
        guard scenePhase == .active else {
            queuedPendingQuestion = text
            return
        }
        submitPendingQuestion(text)
    }

    /// Writes `text` into the composer and submits it once the query change
    /// has settled (so filter corrections reset and the in-flight Ask sees the
    /// new question). If the composer already holds the same text, Ask starts
    /// immediately.
    private func submitPendingQuestion(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
            invalidateDerivedAnswer()
            ask()
            return
        }
        pendingSubmitQuestion = trimmed
        query = trimmed
    }

    // MARK: - Field and Ask

    /// The field and the explicit Ask action sit together: the question
    /// types on a paper panel, and Ask is the indigo primary action beside
    /// it. At accessibility sizes they stack so neither label is squeezed.
    @ViewBuilder
    private var searchControls: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 10) {
                searchField
                askButton
            }
        } else {
            HStack(spacing: 10) {
                searchField
                askButton
            }
        }
    }

    /// Placeholder follows the entry point: ask-first on the Assistant tab,
    /// keyword search for a search entry.
    private var fieldPlaceholder: LocalizedStringKey {
        if startsInSearch {
            return "Search meetings and notes"
        }
        return "Ask about meetings, notes and tasks"
    }

    /// The bar title matches the entry point: the Assistant tab opens on
    /// asking, a search entry (Archive) opens on keyword search.
    private var navigationTitleKey: LocalizedStringKey {
        if startsInSearch {
            return "Search"
        }
        return "Ask"
    }

    private var fieldAccessibilityLabel: String {
        if startsInSearch {
            return "Search meetings and notes"
        }
        return "Ask about meetings, notes and tasks"
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(PopiStyle.jade)
                .accessibilityHidden(true)
            TextField(fieldPlaceholder, text: $query)
                .textFieldStyle(.plain)
                .foregroundStyle(PopiStyle.ink)
                .submitLabel(startsInSearch ? .search : .send)
                .focused($isQueryFieldFocused)
                .onSubmit {
                    if startsInSearch {
                        isQueryFieldFocused = false
                    } else {
                        ask()
                    }
                }
                .accessibilityLabel(fieldAccessibilityLabel)
                .accessibilityHint("Type a question or keywords, then press Ask or return.")
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .frame(minWidth: 30, minHeight: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Clear search")
            }
        }
        .hootzPanel()
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { _, frame in
            queryFieldFrame = frame
        }
    }

    /// The primary action: an indigo capsule, at least 44 points tall,
    /// dimmed — never hidden — while it cannot run.
    private var askButton: some View {
        Button(action: ask) {
            Label(isThinking ? "Asking…" : "Ask", systemImage: "sparkles")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(PopiStyle.onAccent)
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .background(PopiStyle.jade, in: Capsule(style: .continuous))
                .opacity(trimmedQuery.isEmpty || isThinking ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .disabled(trimmedQuery.isEmpty || isThinking)
        .accessibilityLabel(isThinking ? "Asking" : "Ask")
        .accessibilityHint("Answers from your saved records and cites each claim")
        .simultaneousGesture(keyboardDismissTap)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(PopiStyle.secondaryInk)
            .textCase(nil)
    }

    // MARK: - Interpreted filters (Gate 4, R1)

    /// The relative-date phrase this query contains, resolved in the user's
    /// calendar. Recomputed on every body pass so "today" is today.
    private var resolution: SearchDateResolver.Resolution {
        SearchDateResolver.resolve(query: query, now: Date(), calendar: .current)
    }

    /// The date window search actually uses: the user's correction when there
    /// is one, otherwise the parsed expression, unless the user cleared it.
    private var activeDateRange: SearchDateRange? {
        if dateFilterCleared { return nil }
        return manualDateRange ?? resolution.range
    }

    private var activeFilters: SearchFilters {
        SearchFilters(dateRange: activeDateRange, sources: sourceFilter, people: peopleFilter)
    }

    /// The date words never reach the ranking: "last week" is a filter, not a
    /// keyword that makes "week" a search term.
    private var searchQuery: String { resolution.remainingQuery }

    // MARK: - Debounced off-main retrieval (Build 33, A3)

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The one value the search task is keyed on: the interpreted keyword
    /// query (date words stripped), the active date/source filters and a
    /// revision published by the store after a successful commit.
    private var searchRequest: SearchRequest {
        SearchRequest(query: searchQuery, filters: activeFilters, libraryRevision: probe.searchLibraryRevision)
    }

    /// Rows may be shown (and reused for Ask) only when they were produced
    /// from exactly the request the screen is asking for right now.
    private func settledOutcome(for request: SearchRequest) -> SearchOutcome? {
        guard let published = publishedSearch, published.request == request else { return nil }
        return published.outcome
    }

    @MainActor
    private func runSearch(for request: SearchRequest) async {
        // An empty field with active filters is a browse request. Skip work
        // only when there are neither search terms nor filters.
        guard !request.query.isEmpty || !request.filters.isEmpty else {
            publishedSearch = nil
            return
        }

        // Debounce typing and filter taps. A newer request cancels this task
        // during the sleep and restarts it with a new id.
        do {
            try await Task.sleep(for: Self.searchDebounce)
        } catch {
            return
        }
        guard !Task.isCancelled else { return }

        guard searchRequest == request else { return }
        let snapshot = SearchSnapshot(
            meetings: probe.meetings,
            notes: probe.notes,
            vocabulary: probe.personalVocabulary,
            facts: probe.facts
        )
        guard let outcome = await Self.retrieveOffMain(
            snapshot: snapshot,
            request: request,
            signpostName: "search.retrieval"
        ) else { return }

        // A cancelled task never publishes. A result from a task whose state
        // changed without cancellation yet is tagged with the request it was
        // actually computed for, so `settledOutcome(for:)` still refuses to
        // show it and Ask still refuses to reuse it until the next task
        // publishes rows for the current request.
        guard !Task.isCancelled, searchRequest == request else { return }
        publishedSearch = PublishedSearch(request: request, snapshot: snapshot, outcome: outcome)
    }

    /// Runs one pure retrieval on a detached worker over an immutable
    /// snapshot. `Task.detached` does not inherit cancellation, so the parent
    /// task's cancellation is forwarded explicitly; returns nil when the work
    /// was cancelled and its outcome must be discarded.
    nonisolated private static func retrieveOffMain(
        snapshot: SearchSnapshot,
        request: SearchRequest,
        signpostName: StaticString
    ) async -> SearchOutcome? {
        let signposter = SearchSignposts.signposter
        let signpostID = signposter.makeSignpostID()
        let interval = signposter.beginInterval(signpostName, id: signpostID)
        let worker = Task.detached(priority: .userInitiated) {
            snapshot.outcome(query: request.query, filters: request.filters)
        }
        let outcome = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        signposter.endInterval(signpostName, interval)
        guard !Task.isCancelled, !worker.isCancelled else { return nil }
        return outcome
    }

    /// The scope a new turn is written under when the user has not picked an
    /// explicit scope. A one-day window is a day-scoped chat; anything wider
    /// (or no window) is a whole-library chat, which is exactly what can be
    /// continued without inventing context.
    private var currentScope: ChatScope {
        if let range = activeDateRange, range.isSingleDay(calendar: .current) {
            return .day(range.startDayKey(calendar: .current))
        }
        return .library
    }

    /// The scope a new turn is actually written under: the opened/stored
    /// session's own scope wins (so a continued chat never drifts when the
    /// query's date words change), then an explicit scope choice, then the
    /// filter-derived automatic scope.
    private var activeScope: ChatScope {
        if let session = activeSession { return session.scope }
        return scopeOverride ?? currentScope
    }

    private var activeSession: ChatSession? {
        guard let sessionID else { return nil }
        return probe.chatSession(sessionID)
    }

    /// The readable name of the scope new questions search and save under —
    /// "Whole library", a day, a meeting title, or a topic.
    private var scopeChipTitle: String {
        friendlyChatScopeTitle(activeScope, meetings: probe.meetings)
    }

    /// Names the library already knows how to filter by: stored person
    /// references and confirmed speaker names, deduplicated case-insensitively.
    private var peopleSuggestions: [String] {
        var seen = Set<String>()
        var names: [String] = []
        for meeting in probe.meetings {
            for reference in meeting.personReferences ?? [] {
                let name = reference.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
                names.append(name)
            }
            for raw in (meeting.speakerNames ?? [:]).values {
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
                names.append(name)
            }
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func isPersonSelected(_ name: String) -> Bool {
        peopleFilter.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    private func togglePerson(_ name: String) {
        if let index = peopleFilter.firstIndex(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            peopleFilter.remove(at: index)
        } else {
            peopleFilter.append(name)
        }
    }

    private func addCustomPerson() {
        let trimmed = customPersonDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        customPersonDraft = ""
        guard !trimmed.isEmpty, !isPersonSelected(trimmed) else { return }
        peopleFilter.append(trimmed)
    }

    /// Switches the chat scope and focuses the newest existing session for
    /// that scope, if one exists (existing ChatHistory read API, no new store
    /// field). Nil restores the filter-derived automatic scope.
    private func selectScope(_ scope: ChatScope?) {
        scopeOverride = scope
        let resolved = scope ?? currentScope
        sessionID = ChatHistory.currentSession(for: resolved, in: probe.chatSessions)?.id
        chatNotice = nil
        askInterpretation = nil
        invalidateDerivedAnswer()
    }

    /// Reopens one older session in the history browser and keeps follow-ups
    /// in the same stored scope. Any in-flight answer for another thread is
    /// cancelled so its output can never land in this one.
    private func openChatSession(_ session: ChatSession) {
        sessionID = session.id
        scopeOverride = session.scope
        chatNotice = nil
        askInterpretation = nil
        invalidateDerivedAnswer()
    }

    /// The interpreted filter surface: the sentence that says what the app
    /// understood, plus chips the user can correct. Both are always visible
    /// when a filter is active, so a wrong parse is fixable rather than hidden.
    @ViewBuilder
    private var interpretedFilters: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let range = activeDateRange {
                HStack(spacing: 6) {
                    Image(systemName: "calendar")
                        .font(.caption)
                        .foregroundStyle(PopiStyle.jade)
                        .accessibilityHidden(true)
                    Text(range.looksAtLabel)
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.secondaryInk)
                }
                .accessibilityElement(children: .combine)
            }
            HStack(spacing: 8) {
                Menu {
                    Section("Date range") {
                        ForEach(SearchDateResolver.presets(now: Date(), calendar: .current)) { preset in
                            Button(preset.title) {
                                manualDateRange = preset.range
                                dateFilterCleared = false
                            }
                        }
                        if activeDateRange != nil {
                            Button("All dates") {
                                manualDateRange = nil
                                dateFilterCleared = true
                            }
                        }
                    }
                } label: {
                    filterChip(
                        activeDateRange.map(\.chipLabel) ?? "All dates",
                        systemImage: "calendar"
                    )
                }
                .accessibilityLabel("Date filter: \(activeDateRange?.chipLabel ?? "all dates")")

                Menu {
                    ForEach(SearchSourceFilter.allCases) { filter in
                        Button(filter.displayName) { sourceFilter = filter }
                    }
                } label: {
                    filterChip(
                        sourceFilter == .all ? "All sources" : sourceFilter.displayName,
                        systemImage: "square.stack"
                    )
                }
                .accessibilityLabel("Source filter: \(sourceFilter.displayName)")

                Menu {
                    Section("People") {
                        if peopleSuggestions.isEmpty {
                            Text("No named people yet")
                        } else {
                            ForEach(peopleSuggestions, id: \.self) { name in
                                Button {
                                    togglePerson(name)
                                } label: {
                                    if isPersonSelected(name) {
                                        Label(name, systemImage: "checkmark")
                                    } else {
                                        Text(name)
                                    }
                                }
                            }
                        }
                    }
                    Section {
                        Button("Other name…") {
                            customPersonDraft = ""
                            showingCustomPersonEntry = true
                        }
                        if !peopleFilter.isEmpty {
                            Button("All people") { peopleFilter = [] }
                        }
                    }
                } label: {
                    filterChip(
                        peopleFilter.isEmpty ? "All people" : peopleFilter.joined(separator: ", "),
                        systemImage: "person.2"
                    )
                }
                .accessibilityLabel("People filter: \(peopleFilter.isEmpty ? "all people" : peopleFilter.joined(separator: ", "))")

                if !activeFilters.isEmpty {
                    Button("Clear") { clearFilters() }
                        .font(.footnote)
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Clear date, source and people filters")
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Button {
                    activeSheet = .scopePicker
                } label: {
                    filterChip("Ask in: \(scopeChipTitle)", systemImage: "bubble.left.and.bubble.right")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Ask scope: \(scopeChipTitle). Change ask scope")
                .accessibilityHint("Choose the whole library, a meeting or a topic for new questions")

                Button {
                    activeSheet = .chatHistory
                } label: {
                    filterChip(
                        probe.chatSessions.isEmpty ? "Chat history" : "Chat history (\(probe.chatSessions.count))",
                        systemImage: "clock.arrow.circlepath"
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Chat history. Reopen an older saved chat")
                Spacer(minLength: 0)
            }
            if manualDateRange != nil || dateFilterCleared {
                Text(
                    dateFilterCleared
                        ? "Date words recognized but not applied. Pick a date range to reapply."
                        : "Using your corrected date filter. Changing the query starts a fresh interpretation."
                )
                .font(.caption2)
                .foregroundStyle(PopiStyle.secondaryInk)
            } else if let expression = resolution.expression, activeDateRange == nil {
                Text("Recognized “\(expression.matchedText)”, but no range was applied.")
                    .font(.caption2)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
        }
        .padding(.top, 2)
    }

    private func filterChip(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.caption2)
                .accessibilityHidden(true)
            Text(title)
                .font(.caption.weight(.medium))
        }
        .foregroundStyle(PopiStyle.jade)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(PopiStyle.accentWash, in: Capsule())
    }

    private func clearFilters() {
        manualDateRange = nil
        dateFilterCleared = true
        sourceFilter = .all
        peopleFilter = []
    }

    /// Whether new audio is still being transcribed. Search stays fully usable
    /// while it is: results are computed from the transcripts already stored,
    /// and this row says more are on the way.
    private var isProcessing: Bool {
        if probe.busy || probe.hasPendingRecording { return true }
        return probe.transcriptionJobs.contains { job in
            switch job.state {
            case .queued, .claimed, .awaitingRetry: return true
            case .failed, .completed, .cancelled: return false
            }
        }
    }

    @ViewBuilder
    private var processingRow: some View {
        if isProcessing {
            Label(
                "New audio is still processing. Results update as transcripts arrive.",
                systemImage: "waveform"
            )
            .font(.footnote)
            .foregroundStyle(PopiStyle.secondaryInk)
        }
    }

    // MARK: - Chat history (Gate 4, R6)

    /// The stored turns of the chat this screen is continuing. Persisted, so a
    /// follow-up after relaunch still carries the same context; a turn whose
    /// cited source was deleted or corrected is visibly marked instead of
    /// being hidden.
    @ViewBuilder
    private var chatHistorySection: some View {
        if let session = activeSession, !session.turns.isEmpty {
            Section {
                ForEach(session.turns) { turn in
                    chatTurnRow(turn)
                        .listRowBackground(PopiStyle.canvas)
                        .listRowSeparator(.hidden)
                }
                Button(role: .destructive) {
                    deleteCurrentChat()
                } label: {
                    Label("Delete this chat", systemImage: "trash")
                        .font(.footnote)
                }
                .buttonStyle(.borderless)
            } header: {
                HStack {
                    sectionHeader("This chat · \(friendlyChatScopeTitle(session.scope, meetings: probe.meetings))")
                    Spacer()
                    if probe.chatSessions.count > 1 {
                        Button("All chats") { activeSheet = .chatHistory }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderless)
                    }
                }
            } footer: {
                Text("Saved on this device. Locked-screen previews never show questions or answers.")
                    .font(.caption2)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
        }
    }

    /// One saved turn on a paper card: the question in quiet ink, the answer
    /// as the readable text, and citations/staleness as the trailing facts.
    private func chatTurnRow(_ turn: ChatTurn) -> some View {
        let stale = turn.isStale(in: probe.meetings, notes: probe.notes, facts: probe.facts)
        return VStack(alignment: .leading, spacing: 5) {
            Text(turn.question)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(PopiStyle.secondaryInk)
            if !turn.answer.isEmpty {
                Text(turn.answer)
                    .font(.subheadline)
                    .foregroundStyle(PopiStyle.ink)
                    .textSelection(.enabled)
            }
            HStack(spacing: 8) {
                if turn.abstained {
                    Text("Insufficient evidence")
                        .font(.caption2)
                        .foregroundStyle(PopiStyle.secondaryInk)
                } else if !turn.citations.isEmpty {
                    Text("\(turn.citations.count) citation\(turn.citations.count == 1 ? "" : "s")")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(PopiStyle.jade)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(PopiStyle.accentWash, in: Capsule())
                }
                if stale {
                    Label(
                        turn.staleReason == .sourceDeleted ? "Source deleted" : "Source changed",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption2)
                    .foregroundStyle(PopiStyle.warning)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .hootzPanel()
    }

    private func deleteCurrentChat() {
        guard let sessionID else { return }
        do {
            try probe.deleteChatSession(sessionID)
            self.sessionID = nil
            chatNotice = nil
            askInterpretation = nil
            invalidateDerivedAnswer()
        } catch {
            chatNotice = "This chat could not be deleted: \(error.localizedDescription)"
        }
    }

    // MARK: - Derived state

    private var isThinking: Bool {
        switch askPhase {
        case .preparing, .thinking: return true
        case .idle, .answered, .notice: return false
        }
    }

    private var presentedAnswer: PresentedAnswer? {
        guard case .answered(let answer) = askPhase else { return nil }
        return answer
    }

    @ViewBuilder
    private var statusRow: some View {
        switch askPhase {
        case .preparing:
            HStack(spacing: 8) {
                ProgressView()
                Text("Finding matching records…")
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
        case .thinking(let statusText):
            HStack(spacing: 8) {
                ProgressView()
                Text(statusText)
                    .foregroundStyle(PopiStyle.secondaryInk)
            }
        case .notice(let style, let message):
            Label {
                Text(message)
            } icon: {
                Image(systemName: style.systemImage)
            }
            .foregroundStyle(style.tint)
        case .idle, .answered:
            EmptyView()
        }
    }

    // MARK: - Keyboard dismissal

    /// Simultaneous tap attached to interactive rows (Ask, results, cited
    /// evidence): the row's own action still runs, and the same tap also
    /// dismisses the keyboard.
    private var keyboardDismissTap: some Gesture {
        TapGesture().onEnded {
            isQueryFieldFocused = false
        }
    }

    /// The query field's current frame plus slop, in the global coordinate
    /// space that the list-level tap gesture reports.
    private var queryFieldTapExclusionFrame: CGRect {
        queryFieldFrame.insetBy(dx: -12, dy: -12)
    }

    /// Resigns the query field for a tap on any non-interactive part of the
    /// list — headers, footers, static rows, the answer card, blank space.
    /// SwiftUI may deliver this ancestor tap for the very touch that focuses
    /// the query field, so a tap inside the field's live frame is ignored
    /// rather than immediately undoing that focus grant.
    private func dismissKeyboardForTap(at location: CGPoint) {
        guard !queryFieldTapExclusionFrame.contains(location) else { return }
        isQueryFieldFocused = false
    }

    // MARK: - Answer presentation

    private func answerSection(_ answer: PresentedAnswer) -> some View {
        let cited = answer.evidence.filter { answer.citations.contains($0.number) }
        let headline = answer.isDirectReply ? "Hootz" : (answer.isExcerptFallback ? "Related excerpts" : "Answer")
        return Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(headline)
                        .font(.headline)
                        .foregroundStyle(PopiStyle.ink)
                    Spacer()
                    Text(answer.generatorLabel)
                        .font(.caption2)
                        .foregroundStyle(PopiStyle.secondaryInk)
                }
                Text(answer.text)
                    .font(.body)
                    .foregroundStyle(PopiStyle.ink)
                    .textSelection(.enabled)
                if !answer.citations.isEmpty {
                    HStack(spacing: 6) {
                        Text("Sources")
                            .font(.footnote)
                            .foregroundStyle(PopiStyle.secondaryInk)
                        ForEach(answer.citations, id: \.self) { number in
                            Text("\(number)")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(PopiStyle.jade)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(PopiStyle.accentWash, in: Capsule())
                        }
                    }
                }
                if !answer.conflicts.isEmpty {
                    Divider()
                        .overlay { PopiStyle.rule }
                    Label("Changed or conflicting evidence", systemImage: "exclamationmark.triangle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PopiStyle.warning)
                    ForEach(answer.conflicts, id: \.self) { conflict in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(conflict.notice)
                                .font(.footnote)
                                .foregroundStyle(PopiStyle.ink)
                            Text("\(conflict.reason) \(conflict.earlierTitle) → \(conflict.laterTitle)")
                                .font(.caption2)
                                .foregroundStyle(PopiStyle.secondaryInk)
                        }
                    }
                }
                if !cited.isEmpty {
                    Divider()
                        .overlay { PopiStyle.rule }
                    Text("Evidence")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PopiStyle.secondaryInk)
                    ForEach(cited) { item in
                        EvidenceRow(item: item, isCurrent: isCurrent(item: item))
                            .simultaneousGesture(keyboardDismissTap)
                    }
                }
                if !answer.isDirectReply {
                    if let interpretation = answer.interpretation {
                        interpretationFooter(interpretation)
                    }
                    Text(answer.isExcerptFallback
                         ? "These passages may help, but Hootz couldn’t verify an answer to the question."
                         : "Each claim is checked against its cited text. Saved to this chat on this device.")
                        .font(.caption2)
                        .foregroundStyle(PopiStyle.secondaryInk)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .hootzPanel()
            .listRowBackground(PopiStyle.canvas)
            .listRowSeparator(.hidden)
        } header: {
            sectionHeader(answer.isDirectReply ? "Ask" : "\(headline) for “\(answer.query)”")
        }
    }

    /// Compact provenance for what Ask understood: follow-up, date, people,
    /// aliases, scope, and the actual coverage of the on-device meaning route.
    @ViewBuilder
    private func interpretationFooter(_ interpretation: AskInterpretation) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if interpretation.followUpUsed {
                Text("Follow-up: read with this chat's earlier context.")
            }
            if let range = interpretation.dateRange, let phrase = interpretation.datePhrase {
                Text("Date: “\(phrase)” → \(range.label)")
            }
            if !interpretation.people.isEmpty {
                Text("People: \(interpretation.people.joined(separator: ", "))")
            }
            if !interpretation.projectAliases.isEmpty {
                Text("Aliases: \(interpretation.projectAliases.joined(separator: "; "))")
            }
            if let scope = interpretation.scopeLabel {
                Text("Scope: \(scope)")
            }
            if !interpretation.exactPhrases.isEmpty {
                Text("Exact: \(interpretation.exactPhrases.map { "“\($0)”" }.joined(separator: ", "))")
            }
            Text("Meaning: \(interpretation.meaning.summary)")
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption2)
        .foregroundStyle(PopiStyle.secondaryInk)
    }

    private func isCurrent(item: AskEvidence) -> Bool {
        MemorySearch.validate([item], meetings: probe.meetings, notes: probe.notes, facts: probe.facts).first == true
    }

    // MARK: - Navigation

    @ViewBuilder
    private func destination(for route: Route) -> some View {
        switch route {
        case .meeting(let meetingID, let focusSegmentID):
            BetaMeetingView(meetingID: meetingID, focusSegmentID: focusSegmentID, probe: probe)
        case .note(let noteID):
            BetaNoteDetail(noteID: noteID, probe: probe)
        }
    }

    // MARK: - Ask

    private func ask() {
        let question = trimmedQuery
        guard !question.isEmpty, !isThinking else { return }
        pendingSubmitQuestion = nil

        askToken += 1
        let token = askToken
        askTask?.cancel()

        // Ask captures interpreted filters, scope, the opened session and the
        // library snapshot at launch. Retrieval runs off the main actor over
        // that immutable snapshot; any question, scope, session or library
        // change rejects the late reply.
        let filters = activeFilters
        let scope = activeScope
        let intendedSession = activeSession
        let intendedSessionID = intendedSession?.id
        let priorContext = ChatHistory.followUpContext(for: intendedSession)
        let activeDateLabel = activeDateRange?.looksAtLabel
        let interpretDate = !dateFilterCleared
        let revision = probe.searchLibraryRevision
        let cachedIndex = askIndexCache.flatMap { $0.revision == revision ? $0.index : nil }
        let snapshot = SearchSnapshot(
            meetings: probe.meetings,
            notes: probe.notes,
            vocabulary: probe.personalVocabulary,
            facts: probe.facts
        )
        askPhase = .preparing
        askInterpretation = nil
        askTask = Task { @MainActor in
            guard let result = await Self.askOffMain(
                snapshot: snapshot,
                question: question,
                filters: filters,
                scope: scope,
                priorContext: priorContext,
                interpretDateInQuestion: interpretDate,
                preparedIndex: cachedIndex
            ) else { return }
            if probe.searchLibraryRevision == revision {
                askIndexCache = AskIndexCache(revision: revision, index: result.index)
            }
            let outcome = result.outcome
            guard isCurrentAsk(question: question, token: token, scope: scope, intendedSessionID: intendedSessionID) else { return }
            askInterpretation = outcome.interpretation
            if let reply = outcome.directReply {
                askPhase = .answered(PresentedAnswer(
                    query: question,
                    text: reply,
                    evidence: [],
                    citations: [],
                    claims: [],
                    conflicts: [],
                    generatorLabel: "On-device",
                    isDirectReply: true,
                    interpretation: outcome.interpretation
                ))
                return
            }
            let downstreamOccurrences = await DownstreamService.shared.occurrences()
            let downstreamRelations = await DownstreamService.shared.relations()
            let downstream = MemorySearch.appendDownstreamEvidence(
                to: outcome.evidence,
                occurrences: downstreamOccurrences,
                relations: downstreamRelations,
                question: question
            )
            beginAnswering(
                question: question,
                token: token,
                evidence: downstream.evidence,
                scope: scope,
                intendedSessionID: intendedSessionID,
                priorContext: priorContext,
                activeDateLabel: activeDateLabel,
                interpretation: outcome.interpretation
            )
        }
    }

    /// Runs the pure natural-language retrieval on a detached worker over an
    /// immutable snapshot; cancellation is forwarded and a cancelled worker
    /// returns nil so nothing stale is published.
    nonisolated private static func askOffMain(
        snapshot: SearchSnapshot,
        question: String,
        filters: SearchFilters,
        scope: ChatScope,
        priorContext: String?,
        interpretDateInQuestion: Bool,
        preparedIndex: PreparedAskIndex?
    ) async -> (outcome: AskRetrievalOutcome, index: PreparedAskIndex)? {
        let now = Date()
        let calendar = Calendar.current
        let worker = Task.detached(priority: .userInitiated) {
            let index = preparedIndex ?? MemorySearch.prepareAskIndex(
                meetings: snapshot.meetings,
                notes: snapshot.notes,
                vocabulary: snapshot.vocabulary,
                facts: snapshot.facts
            )
            let outcome = snapshot.askOutcome(
                question: question,
                filters: filters,
                scope: scope,
                priorContext: priorContext,
                interpretDateInQuestion: interpretDateInQuestion,
                preparedIndex: index,
                now: now,
                calendar: calendar
            )
            return (outcome: outcome, index: index)
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled, !worker.isCancelled else { return nil }
        return result
    }

    private func isCurrentAsk(
        question: String,
        token: Int,
        scope: ChatScope,
        intendedSessionID: UUID?
    ) -> Bool {
        token == askToken
            && !Task.isCancelled
            && question == query.trimmingCharacters(in: .whitespacesAndNewlines)
            && activeScope.identity == scope.identity
            && sessionID == intendedSessionID
    }

    /// Shared tail of Ask: accept the natural-language evidence bundle, refuse
    /// honestly when nothing supports an answer, then dispatch to the engine
    /// the user chose — Apple Intelligence by default (Build 37), Qwen3 when
    /// `SpeechEngineSettings.shared.prefersAppleIntelligence` is false — and
    /// otherwise compose a verbatim, citation-checked extractive answer.
    @MainActor
    private func beginAnswering(
        question: String,
        token: Int,
        evidence: [AskEvidence],
        scope: ChatScope,
        intendedSessionID: UUID?,
        priorContext: String?,
        activeDateLabel: String?,
        interpretation: AskInterpretation?
    ) {
        guard token == askToken else { return }
        guard !evidence.isEmpty else {
            let dateScope = activeDateLabel.map { " \($0)." } ?? ""
            let message: String
            switch interpretation?.intent {
            case .tasks:
                message = "No saved action items match this question.\(dateScope)"
            case .notes:
                message = "No notes match this question.\(dateScope)"
            case .memories:
                message = "No reviewable memories match this question.\(dateScope)"
            default:
                message = "Nothing in your saved records supports an answer to this question.\(dateScope)"
            }
            askPhase = .notice(.insufficientEvidence, message)
            return
        }

        let settings = SpeechEngineSettings.shared
        let engine: AskEngine = settings.prefersAppleIntelligence ? .appleIntelligence : .qwen3
        let weights = settings.qwenSelection
        let available = switch engine {
        case .appleIntelligence: isAppleIntelligenceAvailable
        case .qwen3: QwenAskSupport.includedInBuild && weights.isInstalled()
        }
        guard available else {
            applyExtractiveAnswer(
                question: question,
                token: token,
                evidence: evidence,
                scope: scope,
                intendedSessionID: intendedSessionID,
                interpretation: interpretation,
                generatorLabel: engine.excerptFallbackLabel
            )
            return
        }

        askPhase = .thinking(engine.thinkingStatus)
        let prompt = MemorySearch.askPrompt(
            question: question,
            evidence: evidence,
            priorContext: priorContext
        )
        askTask = Task { @MainActor in
            do {
                let output: String
                switch engine {
                case .appleIntelligence:
                    output = try await appleIntelligenceAnswer(prompt: prompt)
                case .qwen3:
                    output = try await qwenAnswer(prompt: prompt, weights: weights)
                }
                guard isCurrentAsk(question: question, token: token, scope: scope, intendedSessionID: intendedSessionID) else { return }
                applyAnswer(
                    output,
                    question: question,
                    token: token,
                    evidence: evidence,
                    scope: scope,
                    intendedSessionID: intendedSessionID,
                    interpretation: interpretation,
                    engine: engine
                )
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                guard isCurrentAsk(question: question, token: token, scope: scope, intendedSessionID: intendedSessionID) else { return }
                // Model unavailable or failed: fall back to a verbatim,
                // citation-checked extractive answer for the same evidence.
                applyExtractiveAnswer(
                    question: question,
                    token: token,
                    evidence: evidence,
                    scope: scope,
                    intendedSessionID: intendedSessionID,
                    interpretation: interpretation,
                    generatorLabel: engine.excerptFallbackLabel
                )
            }
        }
    }

    /// One Ask through the memory arbiter: the Ask lease is taken, the
    /// transcription weights are evicted, Qwen3 is loaded, the answer is
    /// generated, and both the weights and the lease are released even if the
    /// task is cancelled. Falls back to an honest error when this build has no
    /// Qwen path.
    private func qwenAnswer(prompt: String, weights: QwenAskWeights) async throws -> String {
        #if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(MLXFoundationModels) && canImport(HuggingFace) && canImport(Tokenizers)
        let model = QwenAskModel(weights: weights)
        return try await ModelMemoryArbiter.shared.withQwenAsk(model) {
            try await model.answer(prompt: prompt)
        }
        #else
        throw QwenAskError.unsupportedBuild
        #endif
    }

    // MARK: - Apple Intelligence (Build 37)

    /// Session instructions for the Apple Intelligence path: the same posture
    /// as the Qwen3 session — evidence-only, no outside knowledge, no
    /// preamble — with the strict ANSWER:/CITATIONS: contract that
    /// `MemorySearch.askPrompt` states and `MemorySearch.parseAnswer`
    /// enforces, so both engines are validated identically.
    private static let appleIntelligenceSessionInstructions = """
        Answer using only the numbered evidence. Use the full supporting \
        sentence verbatim when it contains a correction or negation; do not \
        shorten it to one side of the correction. Start the first line with \
        ANSWER: exactly, and put bracketed evidence numbers after each claim. \
        End on a separate CITATIONS: line. If the evidence doesn't answer the \
        question, write only ANSWER: Insufficient evidence.
        """

    /// Kept only so the `#else` branch of `appleIntelligenceAnswer(prompt:)`
    /// compiles; unreachable in practice because
    /// `isAppleIntelligenceAvailable` is false without FoundationModels and
    /// the cited-excerpt fallback answers instead.
    private enum AppleIntelligenceAskError: LocalizedError {
        case unsupportedBuild

        var errorDescription: String? {
            switch self {
            case .unsupportedBuild: "This build does not include Apple Intelligence."
            }
        }
    }

    /// Whether the system language model is ready right now. Synchronous by
    /// design: when Apple Intelligence is unavailable (device not eligible,
    /// not enabled, or assets still downloading) Ask never waits on the
    /// model — the same evidence is answered with the cited grounded
    /// excerpts instead.
    private var isAppleIntelligenceAvailable: Bool {
        #if canImport(FoundationModels)
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
        #else
        return false
        #endif
    }

    /// One Ask through Apple Intelligence: a `LanguageModelSession` over
    /// `SystemLanguageModel.default` with the same grounded prompt the Qwen3
    /// path sends. No `withFallbackTo` and no cloud model are ever attached,
    /// so the reply can only come from the on-device system model.
    private func appleIntelligenceAnswer(prompt: String) async throws -> String {
        #if canImport(FoundationModels)
        let session = LanguageModelSession(
            model: SystemLanguageModel.default,
            tools: [],
            instructions: Self.appleIntelligenceSessionInstructions
        )
        let response = try await session.respond(
            to: prompt,
            options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 280)
        )
        try Task.checkCancellation()
        return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        #else
        throw AppleIntelligenceAskError.unsupportedBuild
        #endif
    }

    /// Deterministic fallback used when the answering engine (Apple
    /// Intelligence, or Qwen3 when the Settings toggle is false) is
    /// unavailable, fails, or returns
    /// nothing the strict parser accepts: verbatim sentences from the selected
    /// evidence, still run through the same claim parser, citation
    /// validation, conflict detection and history recording as a model reply.
    @MainActor
    private func applyExtractiveAnswer(
        question: String,
        token: Int,
        evidence: [AskEvidence],
        scope: ChatScope,
        intendedSessionID: UUID?,
        interpretation: AskInterpretation?,
        generatorLabel: String
    ) {
        guard isCurrentAsk(question: question, token: token, scope: scope, intendedSessionID: intendedSessionID) else { return }
        let parsed = MemorySearch.extractiveAnswer(question: question, evidence: evidence)
        guard !parsed.abstained else {
            askPhase = .notice(.insufficientEvidence, "Nothing in the matching records directly supports an answer to this question.")
            return
        }
        let cited = evidence.filter { parsed.citations.contains($0.number) }
        guard MemorySearch.validate(cited, meetings: probe.meetings, notes: probe.notes, facts: probe.facts).allSatisfy({ $0 }) else {
            askPhase = .notice(.ungrounded, "A cited source changed. Ask again for an updated answer.")
            return
        }
        askPhase = .answered(PresentedAnswer(
            query: question,
            text: parsed.text,
            evidence: evidence,
            citations: parsed.citations,
            claims: parsed.claims,
            conflicts: parsed.conflicts,
            generatorLabel: generatorLabel,
            isDirectReply: false,
            interpretation: interpretation,
            isExcerptFallback: true
        ))
        recordTurn(
            question: question,
            answer: "Related excerpts: \(parsed.text)",
            abstained: true,
            citations: cited.map { citation(for: $0) },
            scope: scope,
            intendedSessionID: intendedSessionID
        )
    }

    /// The shared tail of a model-backed Ask: parse the strict ANSWER/CITATIONS
    /// reply, validate every material claim against its cited quote, abstain
    /// when evidence is missing or unsupported, reject stale citations, surface
    /// conflicts/later changes, and record the turn in chat history in the
    /// exact session the Ask was launched from. The same parsing, validation,
    /// and fallback rules apply to both engines.
    private func applyAnswer(
        _ output: String,
        question: String,
        token: Int,
        evidence: [AskEvidence],
        scope: ChatScope,
        intendedSessionID: UUID?,
        interpretation: AskInterpretation?,
        engine: AskEngine
    ) {
        guard isCurrentAsk(question: question, token: token, scope: scope, intendedSessionID: intendedSessionID) else { return }
        guard let parsed = MemorySearch.parseAnswer(output, evidence: evidence),
              parsed.abstentionReason != .missingClaimCitation,
              parsed.abstentionReason != .unsupportedClaim else {
            applyExtractiveAnswer(
                question: question,
                token: token,
                evidence: evidence,
                scope: scope,
                intendedSessionID: intendedSessionID,
                interpretation: interpretation,
                generatorLabel: "Grounded excerpts · no usable model answer"
            )
            return
        }
        if parsed.abstained {
            let message = parsed.abstentionReason == .modelDeclined
                ? engine.declinedMessage
                : "There is not enough recorded evidence to answer this question."
            askPhase = .notice(.insufficientEvidence, message)
            recordTurn(
                question: question,
                answer: "Insufficient evidence",
                abstained: true,
                citations: [],
                scope: scope,
                intendedSessionID: intendedSessionID
            )
            return
        }
        let cited = evidence.filter { parsed.citations.contains($0.number) }
        guard MemorySearch.validate(cited, meetings: probe.meetings, notes: probe.notes, facts: probe.facts).allSatisfy({ $0 }) else {
            askPhase = .notice(.ungrounded, "A cited source changed. Ask again for an updated answer.")
            return
        }
        askPhase = .answered(PresentedAnswer(
            query: question,
            text: parsed.text,
            evidence: evidence,
            citations: parsed.citations,
            claims: parsed.claims,
            conflicts: parsed.conflicts,
            generatorLabel: engine.answerLabel,
            isDirectReply: false,
            interpretation: interpretation
        ))
        recordTurn(
            question: question,
            answer: parsed.text,
            abstained: false,
            citations: cited.map { citation(for: $0) },
            scope: scope,
            intendedSessionID: intendedSessionID
        )
    }

    /// Builds the persisted citation for one evidence item. Transcripts and
    /// action items cite the exact meeting segment; notes cite the note; a
    /// reviewable memory cites its provenance record (or its own id when it is
    /// a manual memory) and carries `factID` for fact-aware staleness checks.
    private func citation(for item: AskEvidence) -> ChatCitation {
        let hit = item.hit
        switch hit.kind {
        case .transcript, .task:
            return ChatCitation(
                kind: hit.source.kind,
                sourceID: hit.source.id,
                segmentID: hit.segmentID,
                title: hit.title,
                quotedText: item.sourceText
            )
        case .note:
            return ChatCitation(
                kind: .note,
                sourceID: hit.source.id,
                segmentID: nil,
                title: hit.title,
                quotedText: item.sourceText
            )
        case .fact:
            let factID = hit.fact?.id
            if let provenance = hit.fact?.provenance {
                return ChatCitation(
                    kind: provenance.kind,
                    sourceID: provenance.recordID,
                    segmentID: provenance.kind == .meeting ? provenance.segmentID : nil,
                    title: hit.title,
                    quotedText: item.sourceText,
                    factID: factID
                )
            }
            return ChatCitation(
                kind: .note,
                sourceID: hit.source.id,
                segmentID: nil,
                title: hit.title,
                quotedText: item.sourceText,
                factID: factID
            )
        }
    }

    /// Stores one answered Ask in the exact session it was launched from (or
    /// the scope's current session when none was open). A failed write never
    /// hides the answer already on screen; it is reported instead.
    private func recordTurn(
        question: String,
        answer: String,
        abstained: Bool,
        citations: [ChatCitation],
        scope: ChatScope,
        intendedSessionID: UUID?
    ) {
        let turn = ChatHistory.turn(
            question: question,
            answer: answer,
            abstained: abstained,
            citations: citations
        )
        do {
            sessionID = try probe.appendChatTurn(turn, scope: scope, sessionID: intendedSessionID)
            chatNotice = nil
        } catch {
            chatNotice = "This answer could not be added to chat history: \(error.localizedDescription)"
        }
    }

    private func invalidateDerivedAnswer() {
        // The question changed, so any derived answer or in-flight ask is stale.
        askToken += 1
        askTask?.cancel()
        askTask = nil
        askInterpretation = nil
        if case .idle = askPhase { return }
        askPhase = .idle
    }

    // MARK: - Simulator launch arguments

    private func handleLaunchArgumentsIfNeeded() {
        guard !handledLaunchArguments else { return }
        handledLaunchArguments = true
        #if targetEnvironment(simulator)
        let arguments = ProcessInfo.processInfo.arguments
        if let raw = arguments.first(where: { $0.hasPrefix(Self.launchQueryArgument) }) {
            query = String(raw.dropFirst(Self.launchQueryArgument.count))
        }
        if arguments.contains(Self.selfCheckArgument) {
            #if DEBUG
            selfCheckLines = MemorySearch.runSelfChecks()
            #else
            selfCheckLines = ["Self-check requires a debug build."]
            #endif
        }
        #endif
    }

    // MARK: - Rows

    /// One numbered evidence row inside the answer card. Rows whose source
    /// was edited or deleted lose their link and are visibly marked.
    private struct EvidenceRow: View {
        let item: AskEvidence
        let isCurrent: Bool

        private var route: Route? {
            let hit = item.hit
            switch hit.kind {
            case .transcript, .task:
                return .meeting(hit.source.id, hit.segmentID)
            case .note:
                return .note(hit.source.id)
            case .fact:
                guard let info = hit.fact,
                      let provenance = info.provenance,
                      info.provenanceIsCurrent
                else { return nil }
                switch provenance.kind {
                case .meeting:
                    return .meeting(provenance.recordID, provenance.segmentID)
                case .note:
                    return .note(provenance.recordID)
                }
            }
        }

        private var kindLabel: String {
            switch item.hit.kind {
            case .transcript: return "Transcript"
            case .note: return "Note"
            case .fact: return "Memory"
            case .task: return "Action item"
            }
        }

        var body: some View {
            if isCurrent, let route {
                NavigationLink(value: route) {
                    label
                }
            } else {
                label
                    .opacity(isCurrent ? 1 : 0.6)
            }
        }

        private var label: some View {
            HStack(alignment: .top, spacing: 10) {
                Text("\(item.number)")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(PopiStyle.jade)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(PopiStyle.accentWash))
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.hit.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PopiStyle.ink)
                    Text(item.hit.text)
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.ink)
                        .lineLimit(3)
                    HStack(spacing: 8) {
                        Text(kindLabel)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(PopiStyle.secondaryInk)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(PopiStyle.secondaryInk.opacity(0.10), in: Capsule())
                        if let locale = item.hit.locale {
                            Text(locale)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(PopiStyle.jade)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(PopiStyle.accentWash, in: Capsule())
                        }
                        if let timestamp = item.hit.timestamp {
                            Text(timestamp)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(PopiStyle.secondaryInk)
                        }
                        if !isCurrent {
                            Text("source changed")
                                .font(.caption2)
                                .foregroundStyle(PopiStyle.warning)
                        }
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    /// One ordinary search result. Transcripts (recorded speech), notes,
    /// reviewable memory facts and action items are visibly distinct; a
    /// derived row shows its review state and provenance and opens its linked
    /// source only while that provenance is current.
    private struct ResultRow: View {
        let hit: SearchHit

        private var isTranscript: Bool { hit.kind == .transcript }
        private var isNote: Bool { hit.kind == .note }
        private var isFact: Bool { hit.kind == .fact }
        private var isTask: Bool { hit.kind == .task }

        private var badgeTitle: String {
            switch hit.kind {
            case .transcript: return "Transcript"
            case .note: return "Note"
            case .fact: return "Memory"
            case .task: return "Action item"
            }
        }

        private var iconName: String {
            switch hit.kind {
            case .transcript: return "waveform"
            case .note: return "note.text"
            case .fact: return "lightbulb"
            case .task: return "checklist"
            }
        }

        private var route: Route? {
            switch hit.kind {
            case .transcript:
                return .meeting(hit.source.id, hit.segmentID)
            case .note:
                return .note(hit.source.id)
            case .task:
                return .meeting(hit.source.id, hit.segmentID)
            case .fact:
                guard let info = hit.fact,
                      let provenance = info.provenance,
                      info.provenanceIsCurrent
                else { return nil }
                switch provenance.kind {
                case .meeting:
                    return .meeting(provenance.recordID, provenance.segmentID)
                case .note:
                    return .note(provenance.recordID)
                }
            }
        }

        private func stateLabel(_ state: MemoryFactReviewState) -> String {
            switch state {
            case .confirmed: return "Confirmed"
            case .suggested: return "Suggested"
            case .rejected: return "Rejected"
            }
        }

        /// Review states read as status, not accent: confirmed is a success,
        /// suggested needs attention, rejected stays quiet.
        private func factStateTint(_ state: MemoryFactReviewState) -> Color {
            switch state {
            case .confirmed: return PopiStyle.success
            case .suggested: return PopiStyle.warning
            case .rejected: return PopiStyle.secondaryInk
            }
        }

        private func originLabel(_ source: MemoryFactSource?) -> String {
            guard let source else { return "No linked source" }
            switch source.kind {
            case .meeting: return "From recording"
            case .note: return "From note"
            }
        }

        var body: some View {
            if let route {
                NavigationLink(value: route) {
                    content
                }
            } else {
                content
            }
        }

        private var content: some View {
            VStack(alignment: .leading, spacing: 6) {
                if !hit.text.isEmpty {
                    Text(hit.text)
                        .font(.body)
                        .foregroundStyle(PopiStyle.ink)
                        .lineLimit(4)
                }
                HStack(spacing: 6) {
                    Image(systemName: iconName)
                        .font(.caption)
                        .foregroundStyle(isTranscript ? PopiStyle.jade : PopiStyle.secondaryInk)
                        .accessibilityHidden(true)
                    Text(hit.title)
                        .font(hit.text.isEmpty ? Font.body : Font.footnote.weight(.medium))
                        .foregroundStyle(hit.text.isEmpty
                            ? PopiStyle.ink
                            : (isTranscript ? PopiStyle.jade : PopiStyle.secondaryInk))
                        .lineLimit(2)
                }
                HStack(spacing: 8) {
                    Text(badgeTitle)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(PopiStyle.secondaryInk.opacity(0.10), in: Capsule())
                    if isFact, let info = hit.fact {
                        Text(stateLabel(info.state))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(factStateTint(info.state))
                        Text(originLabel(info.provenance))
                            .font(.caption2)
                            .foregroundStyle(PopiStyle.secondaryInk)
                        if !info.provenanceIsCurrent {
                            Text("Source changed")
                                .font(.caption2)
                                .foregroundStyle(PopiStyle.warning)
                        }
                    }
                    if isTask, let task = hit.task {
                        Text(task.confirmed ? "Confirmed" : "Suggested")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(task.confirmed ? PopiStyle.success : PopiStyle.warning)
                        if let owner = task.owner {
                            Text("Owner: \(owner)")
                                .font(.caption2)
                                .foregroundStyle(PopiStyle.secondaryInk)
                        }
                        if let due = task.due {
                            Text("Due: \(due)")
                                .font(.caption2)
                                .foregroundStyle(PopiStyle.secondaryInk)
                        }
                        if task.completed {
                            Text("Done")
                                .font(.caption2)
                                .foregroundStyle(PopiStyle.success)
                        }
                        if !task.provenanceIsCurrent {
                            Text("Source changed")
                                .font(.caption2)
                                .foregroundStyle(PopiStyle.warning)
                        }
                    }
                    if let locale = hit.locale {
                        Text(locale)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(PopiStyle.secondaryInk)
                    }
                    if let timestamp = hit.timestamp {
                        Text(timestampLabel(timestamp))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(PopiStyle.secondaryInk)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.vertical, 4)
        }

        private func timestampLabel(_ timestamp: String) -> String {
            if isTranscript || isTask { return timestamp }
            if isNote { return "Edited \(timestamp)" }
            return "Memory updated \(timestamp)"
        }
    }
}

/// What the chat history browser and scope picker show for a scope. Meeting
/// titles and topic text are content-bearing and appear only on the unlocked
/// in-app surfaces; lock-screen previews still use `ChatHistory.preview`.
private func chatScopeDisplayTitle(_ scope: ChatScope, meetings: [MeetingRecord]) -> String {
    switch scope.kind {
    case .day:
        return scope.displayName
    case .meeting:
        if let id = scope.meetingID, let meeting = meetings.first(where: { $0.id == id }) {
            return meeting.title
        }
        return scope.displayName
    case .topic:
        return scope.displayName
    case .library:
        return scope.displayName
    }
}

/// The same scope in visible copy: the retrieval layer's own honest label
/// ("Whole library", "Day …", "Meeting: …", "Topic: …") when available, with
/// the display-title fallback for anything it does not name.
private func friendlyChatScopeTitle(_ scope: ChatScope, meetings: [MeetingRecord]) -> String {
    MemorySearch.askScopeLabel(scope, meetings: meetings)
        ?? chatScopeDisplayTitle(scope, meetings: meetings)
}

/// Lists persisted chat sessions newest first and reopens one. It reads
/// `probe.chatSessions` and deletes through `probe.deleteChatSession`; no new
/// store fields are introduced.
private struct ChatHistoryBrowserSheet: View {
    let probe: SpeechProbe
    let activeSessionID: UUID?
    let onOpen: (ChatSession) -> Void
    let onDeleted: (ChatSession) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var notice: String?

    var body: some View {
        NavigationStack {
            List {
                if let notice {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(PopiStyle.warning)
                }
                if probe.chatSessions.isEmpty {
                    ContentUnavailableView(
                        "No chats yet",
                        systemImage: "bubble.left.and.bubble.right",
                        description: Text("Answers you ask are saved here on this device and included in the library.")
                    )
                } else {
                    ForEach(probe.chatSessions) { session in
                        Button {
                            onOpen(session)
                            dismiss()
                        } label: {
                            row(session)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                delete(session)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Chat history")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func row(_ session: ChatSession) -> some View {
        let preview = ChatHistory.preview(for: session)
        let stale = session.hasStaleTurns(in: probe.meetings, notes: probe.notes, facts: probe.facts)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(friendlyChatScopeTitle(session.scope, meetings: probe.meetings))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PopiStyle.ink)
                Spacer()
                if activeSessionID == session.id {
                    Text("Open")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(PopiStyle.jade)
                }
            }
            HStack(spacing: 8) {
                Text(preview.lockScreenText)
                    .font(.caption)
                    .foregroundStyle(PopiStyle.secondaryInk)
                Text(session.updatedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(PopiStyle.secondaryInk)
                if stale {
                    Label("Source changed", systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(PopiStyle.warning)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func delete(_ session: ChatSession) {
        do {
            try probe.deleteChatSession(session.id)
            onDeleted(session)
            notice = nil
        } catch {
            notice = "This chat could not be deleted: \(error.localizedDescription)"
        }
    }
}

/// Selects the scope new questions are saved under: automatic (follow search
/// filters), the whole library, a meeting, or a topic. Every choice is an
/// existing `ChatScope`.
private struct ChatScopePickerSheet: View {
    let probe: SpeechProbe
    let automaticScope: ChatScope
    let scopeOverride: ChatScope?
    let onSelect: (ChatScope?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var topicDraft = ""

    private var existingTopics: [String] {
        var seen = Set<String>()
        var topics: [String] = []
        for session in probe.chatSessions where session.scope.kind == .topic {
            let name = (session.scope.topic ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            topics.append(name)
        }
        return topics
    }

    private func isSelected(_ scope: ChatScope) -> Bool {
        guard let scopeOverride else { return false }
        return scopeOverride == scope
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Follow search filters") {
                    choiceButton(
                        title: "Automatic",
                        detail: friendlyChatScopeTitle(automaticScope, meetings: probe.meetings),
                        selected: scopeOverride == nil
                    ) {
                        onSelect(nil)
                        dismiss()
                    }
                }
                Section("Whole library") {
                    choiceButton(
                        title: ChatScope.library.displayName,
                        detail: "Questions search the whole library",
                        selected: isSelected(.library)
                    ) {
                        onSelect(.library)
                        dismiss()
                    }
                }
                Section("Topic") {
                    HStack(spacing: 8) {
                        TextField("Topic name", text: $topicDraft)
                            .textFieldStyle(.roundedBorder)
                        Button("Use") {
                            let trimmed = topicDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            onSelect(.topic(trimmed))
                            dismiss()
                        }
                        .buttonStyle(.bordered)
                        .disabled(topicDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    ForEach(existingTopics, id: \.self) { topic in
                        choiceButton(
                            title: topic,
                            detail: "Topic chat",
                            selected: isSelected(.topic(topic))
                        ) {
                            onSelect(.topic(topic))
                            dismiss()
                        }
                    }
                }
                Section("Meetings") {
                    if probe.meetings.isEmpty {
                        Text("No meetings yet")
                            .font(.footnote)
                            .foregroundStyle(PopiStyle.secondaryInk)
                    } else {
                        ForEach(probe.meetings) { meeting in
                            choiceButton(
                                title: meeting.title.isEmpty ? "Untitled meeting" : meeting.title,
                                detail: meeting.createdAt.formatted(date: .abbreviated, time: .shortened),
                                selected: isSelected(.meeting(meeting.id))
                            ) {
                                onSelect(.meeting(meeting.id))
                                dismiss()
                            }
                        }
                    }
                }
            }
            .navigationTitle("Chat scope")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func choiceButton(
        title: String,
        detail: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(PopiStyle.ink)
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(PopiStyle.secondaryInk)
                }
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(PopiStyle.jade)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

/// Content-free signposts around retrieval work (Build 33). Only the fixed
/// interval names are recorded; query text, titles, and transcript passages
/// are never attached to a signpost.
private enum SearchSignposts {
    static let signposter = OSSignposter(subsystem: "com.hootz.gate0probe", category: "search")
}
