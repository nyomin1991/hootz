//
//  HootzRootView.swift
//  Hootz
//
//  Today opens first. Archive, Assistant, and Settings keep their own
//  navigation stacks and share the same recorder and library controller.
//
//  Ownership and integration contract (frozen):
//  * This view owns the shared `SpeechProbe` controller, which the controller
//    worker builds on the Gate1Sections API and exposes as internal, plus
//    `notes`, `recordingStartedAt: Date?`, `saveNote`, `deleteNote`,
//    `correctSegment`, `loadBetaFixtures() throws`, and the Build 13
//    suggestion surface (`dismissedSuggestedRelationshipKeys`,
//    `confirmSuggestedRelationship`, `dismissSuggestedRelationship`).
//  * `BetaMeetingView(meetingID:focusSegmentID:probe:)` is the meeting detail;
//    `BetaSearchView(probe:)` and `BetaNotesView(probe:)` are tab roots that
//    own their own internal destinations.
//  * Build wiring: compile this file together with the controller, the meeting
//    model, and the beta views, and make the app entry show `HootzRootView()`.
//  * Build 6 background capture: backgrounding the scene does not stop the
//    recorder — capture continues until `recordingLimitMinutes` elapses or a
//    real audio-session interruption fires (see `didBecomeInactiveNotification`
//    below). Whenever the scene becomes active, the root calls
//    `probe.restore()` and `probe.resumeAutomaticTranscription()`.
//  * Build 6 Siri (App Intents): `HootzAppShortcuts` registers English and
//    Mandarin phrases for "Open Hootz Recorder" and "Start a Hootz recording".
//    The intents only post a route to `HootzSiriRouter`; the root fulfils it
//    on-screen through the same guarded flows the record dock uses
//    (permission prompt plus duplicate-state guards), never a hidden side
//    channel. Siri registration also needs `Metadata.appintents` in the app
//    bundle, which the direct swiftc build must emit via
//    `appintentsmetadataprocessor` (owned by the build worker).
//  * Build 16 C4: the Library offers a multi-file audio importer and
//    system "Open in Hootz" URLs route to the same preview sheet
//    (`AudioImportFlowView`). Staging/commit run on the `AudioImportStore`
//    actor and only mark manifests queued for a later C5 step; this root
//    never starts transcription for imports, and importing stays
//    available while a recording runs.
//
//  Simulator-only launch arguments (compiled out of device/release builds):
//  * `--hootz-seed-simulator` — seed the baseline synthetic meetings and the
//    larger beta fixture corpus.
//  * `--hootz-tab notes|search|settings|library` — select the initial tab.
//    `--hootz-tab today` opens My Day; `--hootz-tab map` opens More → Map
//    when the map is included.
//  * `--hootz-detail` — open the first known synthetic meeting in the Library
//    through the explicit navigation stack path.
//

import AppIntents
import AVFoundation
import Foundation
import Observation
import os
import Speech
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Root

struct HootzRootView: View {
    @Environment(\.scenePhase) private var scenePhase

    /// Single controller shared by every tab.
    @State private var probe = SpeechProbe()
    #if HOOTZ_PRIVACY
    @AppStorage("hootz.appLockEnabled") private var appLockEnabled = false
    @AppStorage("hootz.siriAskEnabled") private var siriAskEnabled = false
    @StateObject private var privacyGate = PrivacyGate()
    @State private var authenticating = false
    @State private var authNotice: String?
    @State private var pendingAskQuestion: String?
    #endif

    @State private var tab: HootzTab
    @State private var todayPath: [LibraryRoute] = []
    @State private var showingTodayQueue = false
    /// Explicit navigation path for the Library stack; launch arguments can
    /// push the meeting detail here.
    @State private var libraryPath: [LibraryRoute] = []
    @State private var morePath: [MoreRoute]
    /// Build 14 Library filters. `libraryFolderSelection` may point at a
    /// folder that no longer exists; rendering treats that as All Folders
    /// without mutating the selection, so a reappearing folder restores it.
    @State private var libraryFilter: LibraryFilter = .all
    @State private var libraryFolderSelection: String?
    /// Meeting awaiting a folder name from the "New Folder…" alert.
    @State private var newFolderMeetingID: UUID?
    @State private var showingNewFolderAlert = false
    @State private var folderDraft = ""
    /// Local persistence errors (pin/folder writes), shown without touching
    /// the recorder status line.
    @State private var libraryErrorMessage: String?
    @State private var showingLibraryError = false
    /// C4 audio import. `pendingOpenImportURLs` accumulates system
    /// Open-in deliveries until the Library tab is on screen (and no
    /// picker/preview is up) to present the preview sheet.
    @State private var showingFileImporter = false
    @State private var importPreviewRequest: AudioImportPreviewRequest?
    @State private var pendingOpenImportURLs: [URL] = []
    /// Post-queue confirmation shown in the Library ("queued", never a
    /// transcription-ready claim): C5 adopts these manifests later.
    @State private var queuedImportNotice: String?
    /// Presentation only: whether the existing transcription queue sheet is
    /// up. Queue state itself still lives entirely in SpeechProbe.
    @State private var showingQueueDetails = false
    #if HOOTZ_KNOWLEDGE_MAP
    @State private var mapError = ""
    @State private var showingMapError = false
    /// Reconciled downstream occurrences/relations, projected read-only into
    /// the Knowledge Map's "Decisions & Tasks" layer.
    @State private var mapDownstreamNodes: [DownstreamGraphNode] = []
    @State private var mapDownstreamEdges: [DownstreamGraphEdge] = []
    #endif

    /// Result of simulator launch-argument handling, surfaced in Settings.
    @State private var simulatorReport: String?
    @State private var handledLaunchArguments = false

    /// Stable ID of the first fixture created by `SpeechProbe.loadSyntheticMeetings()`
    /// ("Synthetic prototype planning"); `--hootz-detail` opens this meeting.
    private static let firstSyntheticMeetingID =
        UUID(uuidString: "47AE74E8-1E48-43C5-9904-B6062964D9A1")

    init() {
        let entry = Self.initialDestination()
        _tab = State(initialValue: entry.tab)
        _morePath = State(initialValue: entry.more.map { [$0] } ?? [])
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            Tab("Today", systemImage: "sun.max", value: HootzTab.today) {
                todayTab
            }
            Tab("Archive", systemImage: "books.vertical", value: HootzTab.library) {
                libraryTab
            }
            Tab("Assistant", systemImage: "sparkles", value: HootzTab.search) {
                NavigationStack {
                    #if HOOTZ_PRIVACY
                    BetaSearchView(probe: probe, pendingQuestion: $pendingAskQuestion)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) { recorderShortcut }
                        }
                    #else
                    BetaSearchView(probe: probe)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) { recorderShortcut }
                        }
                    #endif
                }
            }
            Tab("Settings", systemImage: "gearshape", value: HootzTab.more) {
                moreTab
            }
        }
        .tint(PopiStyle.jade)
    }

    var body: some View {
        ZStack {
            #if HOOTZ_PRIVACY
            if appLockEnabled && privacyGate.isLocked {
                lockScreen
            } else {
                tabs
                    .accessibilityHidden(scenePhase == .background)
                    .overlay {
                        if scenePhase == .background {
                            PopiStyle.canvas.ignoresSafeArea().accessibilityHidden(true)
                        }
                    }
            }
            #else
            tabs
            #endif
        }
        .onOpenURL { url in
            handleIncomingImportURL(url)
        }
        .task {
            let signposter = OSSignposter(subsystem: "com.hootz.gate0probe", category: "Library Performance")
            let launchInterval = signposter.beginInterval("Root launch to interactive", id: signposter.makeSignpostID())
            #if HOOTZ_LIVE_ACTIVITY
            // Live Activity Stop button (widget-extension intent): only a
            // "stop" for the genuinely running capture is honoured. The probe
            // is captured weakly because the dispatcher handler is a
            // process-persistent MainActor static that outlives this view.
            RecordingActivityActionDispatcher.handler = { [weak probe]
                recordingID, action in
                guard action == "stop" else {
                    throw RecordingActivityActionError.unavailable
                }
                guard let probe,
                      let current = probe.currentRecordingID,
                      UUID(uuidString: recordingID) == current
                else {
                    // Stale card (capture already ended) or no capture.
                    throw RecordingActivityActionError.unavailable
                }
                probe.stop()
            }
            #endif
            probe.restore()
            #if HOOTZ_LIVE_ACTIVITY
            // After restore: `currentRecordingID` reflects any capture the
            // controller still considers live (normally none after process
            // death, so all leftover cards are stale).
            RecordingActivityManager.shared.reconcileStale(
                activeRecordingID: probe.currentRecordingID
            )
            #endif
            handleSimulatorLaunchArguments()
            applyPendingSiriRoute()
            // The controller checks UIKit readiness even if SwiftUI hasn't
            // delivered its initial scene-phase change.
            probe.resumeAutomaticTranscription()
            await probe.checkAssets(install: false)
            await probe.refreshSpeechReadiness()
            signposter.endInterval("Root launch to interactive", launchInterval)
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: AVAudioSession.didBecomeInactiveNotification
            )
        ) { _ in
            // A real interruption: another app took over the audio session
            // (call, Siri, Voice Memos). Scene backgrounding alone does not
            // fire this, so background recording keeps running until the
            // recording limit or an event like this.
            probe.stop(interrupted: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            probe.pauseAutomaticTranscription()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            probe.resumeAutomaticTranscription()
            DownstreamService.noteForeground()
        }
        .onChange(of: HootzSiriRouter.shared.pending) { _, _ in
            applyPendingSiriRoute()
        }
        .onChange(of: tab) { _, newTab in
            if newTab == .library {
                processPendingOpenImports()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                probe.restore()
                probe.resumeAutomaticTranscription()
                applyPendingSiriRoute()
                processPendingOpenImports()
                Task { await probe.refreshSpeechReadiness() }
            case .background:
                #if HOOTZ_PRIVACY
                privacyGate.lock()
                pendingAskQuestion = nil
                #endif
                // Suspend inference only; the recorder still owns the audio session.
                probe.pauseAutomaticTranscription()
            default:
                probe.pauseAutomaticTranscription()
            }
        }
    }

    #if HOOTZ_PRIVACY
    private var lockScreen: some View {
        ContentUnavailableView {
            Label("Hootz is locked", systemImage: "lock")
        } description: {
            if let authNotice {
                Text(authNotice)
            } else if probe.recording && probe.paused {
                Text("Recording is paused.")
            } else if probe.recording {
                Text("Recording is still active.")
            }
        } actions: {
            Button("Unlock") {
                authenticateForAppLock()
            }
            .buttonStyle(.borderedProminent)
            .disabled(authenticating)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PopiStyle.canvas.ignoresSafeArea())
    }

    private func authenticateForAppLock(setting: Bool? = nil) {
        guard !authenticating else { return }
        authenticating = true
        authNotice = nil
        Task { @MainActor in
            if setting != nil, !privacyGate.isLocked {
                // Changing the lock setting requires a fresh device-owner check.
                // Revoke the existing open grant before requesting another one.
                privacyGate.lock()
            }
            let result = await privacyGate.unlock()
            authenticating = false
            guard case .granted = result else {
                authNotice = result == .unavailable ? "Device authentication isn’t available." : nil
                return
            }
            if let setting { appLockEnabled = setting }
            applyPendingSiriRoute()
        }
    }
    #endif

    private var recorderShortcut: some View {
        let live = probe.isCapturingAudio
        let title: LocalizedStringKey = live ? "Open active recording" : "Open recorder"
        let icon = live ? "record.circle.fill" : (probe.paused ? "pause.circle" : "mic")
        return Button {
            openRecorder()
        } label: {
            Label(title, systemImage: icon)
                .foregroundStyle(live ? PopiStyle.recording : PopiStyle.accent)
        }
    }

    private func openRecorder() {
        todayPath = []
        tab = .today
    }

    // MARK: Today

    private var todayTab: some View {
        NavigationStack(path: $todayPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 6) {
                        HootzPageHeader(kicker: "Hootz", title: "Today", symbol: "sun.max")
                        Text(Date.now, format: .dateTime.weekday(.wide).month(.wide).day())
                            .font(.subheadline)
                            .foregroundStyle(PopiStyle.secondaryInk)
                    }

                    HootzRecordDock(probe: probe)
                    todayQueue
                    HootzTodayScanSection(probe: probe)
                    if let readiness = probe.speechReadiness, !readiness.isSelectedReady {
                        Button {
                            morePath = []
                            tab = .more
                        } label: {
                            readinessRow(readiness)
                                .frame(minHeight: 44)
                                .hootzPanel()
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens Settings")
                    }

                    NavigationLink(value: LibraryRoute.recap) {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "calendar")
                                .foregroundStyle(PopiStyle.accent)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Daily review")
                                    .font(.headline)
                                    .foregroundStyle(PopiStyle.ink)
                                Text("Browse conversations, recaps, and tasks by date.")
                                    .font(.subheadline)
                                    .foregroundStyle(PopiStyle.secondaryInk)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(PopiStyle.secondaryInk)
                                .accessibilityHidden(true)
                        }
                        .hootzPanel()
                    }
                    .buttonStyle(.plain)

                    todayConversations
                }
                .padding(20)
            }
            .background(PopiStyle.canvas)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: LibraryRoute.self) { meetingDestination($0) }
            .sheet(isPresented: $showingTodayQueue) {
                NavigationStack { HootzTranscriptionQueueView(probe: probe) }
            }
        }
    }

    @ViewBuilder
    private var todayQueue: some View {
        if HootzQueueStatus.hasActivity(probe) {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                if let summary = HootzQueueStatus.summary(probe: probe, scenePhase: scenePhase, now: context.date) {
                    HootzQueueStatusRow(summary: summary) { showingTodayQueue = true }
                        .hootzPanel()
                }
            }
        }
    }

    private var todayConversations: some View {
        let recent = Array(probe.meetings.prefix(5))
        return VStack(alignment: .leading, spacing: 10) {
            Text("Recent conversations")
                .font(.system(.title2, design: .serif, weight: .semibold))
                .foregroundStyle(PopiStyle.ink)
                .accessibilityAddTraits(.isHeader)
            if recent.isEmpty {
                Text("Your recordings and imported conversations will appear here.")
                    .font(.subheadline)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .hootzPanel()
            }
            ForEach(recent) { meeting in
                NavigationLink(value: LibraryRoute.meeting(id: meeting.id)) {
                    HootzMeetingRow(meeting: meeting)
                        .hootzPanel()
                }
                .buttonStyle(.plain)
            }
            Button {
                tab = .library
            } label: {
                Label("Open Archive", systemImage: "books.vertical")
                    .frame(minHeight: 44)
            }
        }
    }

    // MARK: Archive

    private var libraryTab: some View {
        NavigationStack(path: $libraryPath) {
            libraryList
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { recorderShortcut }
                    libraryToolbar
                }
                .sheet(isPresented: $showingQueueDetails) {
                    NavigationStack {
                        HootzTranscriptionQueueView(probe: probe)
                    }
                }
                .alert("New Folder", isPresented: $showingNewFolderAlert) {
                    TextField("Folder name", text: $folderDraft)
                    Button("Cancel", role: .cancel) {
                        newFolderMeetingID = nil
                    }
                    Button("Save") {
                        commitNewFolder()
                    }
                    .disabled(folderDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } message: {
                    Text("Name a folder for this meeting.")
                }
                .navigationDestination(for: LibraryRoute.self) { route in
                    meetingDestination(route)
                }
        }
        .alert("Could not update the Library", isPresented: $showingLibraryError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(libraryErrorMessage ?? "The change could not be saved.")
        }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.mpeg4Audio, .mp3, .wav],
            allowsMultipleSelection: true
        ) { result in
            handleFileImporterResult(result)
        }
        .sheet(item: $importPreviewRequest, onDismiss: {
            // Deferred so the item binding has cleared before the next
            // queued Open-in batch (if any) is presented.
            DispatchQueue.main.async {
                processPendingOpenImports()
            }
        }) { request in
            AudioImportPreviewSheet(urls: request.urls) { queuedCount in
                queuedImportNotice =
                    "Queued \(queuedCount) \(queuedCount == 1 ? "import" : "imports") "
                    + "on this iPhone for transcription."
                // C5: adopt the just-committed manifests into the durable
                // transcription queue now; adoption is also re-checked on
                // every activation via probe.restore().
                Task { @MainActor in _ = await probe.adoptCommittedImports() }
            }
        }
    }

    @ViewBuilder
    private func meetingDestination(_ route: LibraryRoute) -> some View {
        switch route {
        case .meeting(let id, let focusSegmentID):
            BetaMeetingView(meetingID: id, focusSegmentID: focusSegmentID, probe: probe)
        case .recap:
            HootzDailyRecapView(probe: probe)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) { recorderShortcut }
                }
        case .search:
            BetaSearchView(probe: probe, startsInSearch: true)
        case .tool(let route):
            toolDestination(route) { libraryPath.append(.tool($0)) }
        }
    }

    private var libraryList: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    HootzPageHeader(
                        kicker: "Your library",
                        title: "Archive",
                        subtitle: "Find conversations and the details worth keeping.",
                        symbol: "books.vertical"
                    )
                    NavigationLink(value: LibraryRoute.search) {
                        Label("Search meetings and notes", systemImage: "magnifyingglass")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(PopiStyle.accent)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    Menu {
                        Button {
                            libraryPath.append(.recap)
                        } label: {
                            Label("Daily review", systemImage: "calendar")
                        }
                        Button {
                            libraryPath.append(.tool(.notes))
                        } label: {
                            Label("Notes", systemImage: "note.text")
                        }
                        Button {
                            libraryPath.append(.tool(.memories))
                        } label: {
                            Label("Memories", systemImage: "sparkles")
                        }
                        #if HOOTZ_KNOWLEDGE_MAP
                        Button {
                            libraryPath.append(.tool(.map))
                        } label: {
                            Label("Map", systemImage: "point.3.connected.trianglepath.dotted")
                        }
                        #endif
                    } label: {
                        Label("Browse library", systemImage: "square.grid.2x2")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(PopiStyle.accent)
                            .frame(minHeight: 44)
                    }
                }
                .listRowInsets(EdgeInsets(top: 14, leading: 20, bottom: 12, trailing: 20))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

                if HootzQueueStatus.hasActivity(probe) {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        if let summary = HootzQueueStatus.summary(
                            probe: probe,
                            scenePhase: scenePhase,
                            now: context.date
                        ) {
                            HootzQueueStatusRow(summary: summary) {
                                showingQueueDetails = true
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 2, leading: 20, bottom: 6, trailing: 20))
                    .listRowBackground(PopiStyle.canvas)
                    .listRowSeparator(.hidden)
                }

                // Readiness is its own fact: a missing speech model never
                // disables recording or search, and it never borrows the
                // capture or queue lines.
                if let readiness = probe.speechReadiness, !readiness.isSelectedReady {
                    readinessRow(readiness)
                        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 8, trailing: 20))
                        .listRowBackground(PopiStyle.canvas)
                        .listRowSeparator(.hidden)
                }

                if let notice = queuedImportNotice {
                    importNoticeRow(notice)
                        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 8, trailing: 20))
                        .listRowBackground(PopiStyle.canvas)
                        .listRowSeparator(.hidden)
                }

                if !probe.meetings.isEmpty {
                    libraryFilterRow
                        .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
                        .listRowBackground(PopiStyle.canvas)
                        .listRowSeparator(.hidden)
                }
            }

            Section {
                if probe.meetings.isEmpty {
                    HootzEmptyLibrary(report: simulatorReport) {
                        showingFileImporter = true
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    .listRowBackground(PopiStyle.canvas)
                    .listRowSeparator(.hidden)
                } else if filteredMeetings.isEmpty {
                    HootzFilteredEmptyLibrary(filterName: filterLabel) {
                        libraryFilter = .all
                        libraryFolderSelection = nil
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    .listRowBackground(PopiStyle.canvas)
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(filteredMeetings) { meeting in
                        NavigationLink(value: LibraryRoute.meeting(id: meeting.id)) {
                            HootzMeetingRow(meeting: meeting)
                                .hootzPanel()
                        }
                        .contextMenu {
                            meetingMenu(for: meeting)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                deleteLibraryMeeting(meeting.id)
                            } label: {
                                Label("Delete meeting", systemImage: "trash")
                            }
                            .tint(.red)
                        }
                        // The context menu's actions again, reachable without
                        // a long press.
                        .accessibilityActions {
                            meetingAccessibilityActions(for: meeting)
                        }
                        .listRowInsets(
                            EdgeInsets(top: 10, leading: 20, bottom: 10, trailing: 20)
                        )
                        .listRowBackground(PopiStyle.canvas)
                        .listRowSeparator(.hidden)
                    }
                }
            } header: {
                if !probe.meetings.isEmpty {
                    Text("Recent meetings")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .textCase(nil)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(PopiStyle.canvas)
        .onAppear {
            processPendingOpenImports()
            probe.scheduleStorageRefresh()
        }
        .onChange(of: libraryFilter) { _, filter in
            // Unfiled already means "no folder"; drop a stale folder
            // selection on this explicit user action so the menu label
            // never claims a filter that isn't applied.
            if filter == .unfiled {
                libraryFolderSelection = nil
            }
        }
    }

    /// Import stays available while recording because staging does not own
    /// the recorder.
    @ToolbarContentBuilder
    private var libraryToolbar: some ToolbarContent {
        if HootzQueueStatus.hasActivity(probe) {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingQueueDetails = true
                } label: {
                    Label("Transcription queue", systemImage: "waveform")
                }
                .accessibilityLabel("Transcription queue")
                .accessibilityHint("Opens active, waiting and failed transcription jobs")
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                showingFileImporter = true
            } label: {
                Label("Import Audio", systemImage: "square.and.arrow.down")
            }
            .accessibilityLabel("Import audio files")
        }
    }

    /// One compact filter control: All, Pinned, Unfiled and the existing
    /// folders, with the applied selection visible while closed.
    private var libraryFilterRow: some View {
        HStack(spacing: 12) {
            Menu {
                Button {
                    libraryFilter = .all
                } label: {
                    filterOptionLabel("All", selected: libraryFilter == .all)
                }
                Button {
                    libraryFilter = .pinned
                } label: {
                    filterOptionLabel("Pinned", selected: libraryFilter == .pinned)
                }
                Button {
                    libraryFilter = .unfiled
                } label: {
                    filterOptionLabel("Unfiled", selected: libraryFilter == .unfiled)
                }
                if !libraryFolders.isEmpty {
                    Divider()
                    Button {
                        libraryFolderSelection = nil
                    } label: {
                        filterOptionLabel("All folders", selected: resolvedFolder == nil)
                    }
                    .disabled(libraryFilter == .unfiled)
                    ForEach(libraryFolders, id: \.self) { folder in
                        Button {
                            libraryFolderSelection = folder
                        } label: {
                            filterOptionLabel(folder, selected: resolvedFolder == folder)
                        }
                        .disabled(libraryFilter == .unfiled)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(filterLabel)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.bold))
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(PopiStyle.jade)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .background(PopiStyle.accentWash, in: Capsule())
                .contentShape(Capsule())
            }
            .accessibilityLabel("Filter")
            .accessibilityValue(filterLabel)

            Spacer(minLength: 0)
        }
    }

    private func filterOptionLabel(_ title: String, selected: Bool) -> some View {
        Group {
            if selected {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    /// Closed-control text for the actual selection, e.g. "Pinned · Research".
    /// A folder that no longer exists reads as All folders without mutating
    /// the stored choice, so a reappearing folder restores it.
    private var filterLabel: String {
        var parts: [String] = []
        if libraryFilter != .all {
            parts.append(libraryFilter.title)
        }
        if libraryFilter != .unfiled, let folder = resolvedFolder {
            parts.append(folder)
        }
        return parts.isEmpty ? "All" : parts.joined(separator: " · ")
    }

    private func readinessRow(_ readiness: SpeechReadinessReport) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(HootzStateTone.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Transcription isn’t ready")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(PopiStyle.ink)
                Text(readiness.summaryText)
                    .font(.footnote)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Not ready to transcribe")
        .accessibilityValue(readiness.summaryText)
    }

    private func importNoticeRow(_ notice: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.footnote)
                .foregroundStyle(PopiStyle.jade)
                .accessibilityHidden(true)
            Text(notice)
                .font(.footnote)
                .foregroundStyle(PopiStyle.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button {
                queuedImportNotice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss queued import notice")
        }
    }

    /// The context menu's actions again as VoiceOver/Switch Control actions.
    @ViewBuilder
    private func meetingAccessibilityActions(for meeting: MeetingRecord) -> some View {
        Button(meeting.isPinnedForDisplay ? "Unpin" : "Pin") {
            setPinned(meeting, pinned: !meeting.isPinnedForDisplay)
        }
        ForEach(libraryFolders, id: \.self) { folder in
            if meeting.displayFolderName != folder {
                Button("Move to \(folder)") {
                    setFolder(meeting, folderName: folder)
                }
            }
        }
        Button("New folder") {
            beginNewFolder(for: meeting)
        }
        if meeting.displayFolderName != nil {
            Button("Remove folder") {
                setFolder(meeting, folderName: nil)
            }
        }
        Button("Delete meeting", role: .destructive) {
            deleteLibraryMeeting(meeting.id)
        }
    }

    // MARK: Library filters (Build 14)

    /// Distinct non-empty folder names across current meetings, sorted
    /// case-insensitively. Recomputed from `probe.meetings` on every render,
    /// so a folder disappears as soon as its last meeting leaves it.
    private var libraryFolders: [String] {
        var seen = Set<String>()
        return probe.meetings
            .compactMap { $0.displayFolderName }
            .filter { seen.insert($0).inserted }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// The selected folder, or nil when that folder no longer exists. The
    /// stored selection is deliberately left untouched during render.
    private var resolvedFolder: String? {
        guard let selection = libraryFolderSelection,
              libraryFolders.contains(selection)
        else { return nil }
        return selection
    }

    /// Newest-first order is preserved: this only drops rows.
    private var filteredMeetings: [MeetingRecord] {
        probe.meetings.filter { meeting in
            switch libraryFilter {
            case .all:
                break
            case .pinned:
                guard meeting.isPinnedForDisplay else { return false }
            case .unfiled:
                guard meeting.displayFolderName == nil else { return false }
            }
            // Folder selection stacks with All/Pinned; Unfiled already means
            // "no folder", so the folder menu is disabled in that mode.
            if libraryFilter != .unfiled, let folder = resolvedFolder {
                guard meeting.displayFolderName == folder else { return false }
            }
            return true
        }
    }

    @ViewBuilder
    private func meetingMenu(for meeting: MeetingRecord) -> some View {
        Button {
            setPinned(meeting, pinned: !meeting.isPinnedForDisplay)
        } label: {
            Label(
                meeting.isPinnedForDisplay ? "Unpin" : "Pin",
                systemImage: meeting.isPinnedForDisplay ? "pin.slash" : "pin"
            )
        }

        Menu {
            ForEach(libraryFolders, id: \.self) { folder in
                Button {
                    setFolder(meeting, folderName: folder)
                } label: {
                    if meeting.displayFolderName == folder {
                        Label(folder, systemImage: "checkmark")
                    } else {
                        Text(folder)
                    }
                }
            }
            if !libraryFolders.isEmpty {
                Divider()
            }
            Button {
                beginNewFolder(for: meeting)
            } label: {
                Label("New Folder…", systemImage: "folder.badge.plus")
            }
            if meeting.displayFolderName != nil {
                Button(role: .destructive) {
                    setFolder(meeting, folderName: nil)
                } label: {
                    Label("Remove Folder", systemImage: "folder.badge.minus")
                }
            }
        } label: {
            Label("Folder", systemImage: "folder")
        }
    }

    private func setPinned(_ meeting: MeetingRecord, pinned: Bool) {
        do {
            try probe.setMeetingPinned(meeting.id, pinned: pinned)
        } catch {
            reportLibraryError(error)
        }
    }

    private func setFolder(_ meeting: MeetingRecord, folderName: String?) {
        do {
            try probe.setMeetingFolder(meeting.id, folderName: folderName)
        } catch {
            reportLibraryError(error)
        }
    }

    private func beginNewFolder(for meeting: MeetingRecord) {
        folderDraft = ""
        newFolderMeetingID = meeting.id
        showingNewFolderAlert = true
    }

    private func commitNewFolder() {
        guard let id = newFolderMeetingID else { return }
        newFolderMeetingID = nil
        guard let meeting = probe.meetings.first(where: { $0.id == id }) else { return }
        let trimmed = folderDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        setFolder(meeting, folderName: trimmed)
    }

    private func reportLibraryError(_ error: Error) {
        libraryErrorMessage = error.localizedDescription
        showingLibraryError = true
    }

    private func deleteLibraryMeeting(_ id: UUID) {
        do {
            try probe.deleteMeeting(id)
        } catch {
            reportLibraryError(error)
        }
    }

    // MARK: Settings

    private var moreTab: some View {
        NavigationStack(path: $morePath) {
            settingsPage
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { recorderShortcut }
                }
                .navigationDestination(for: MoreRoute.self) { route in
                    toolDestination(route) { morePath.append($0) }
                }
        }
    }

    @ViewBuilder
    private func toolDestination(_ route: MoreRoute, push: @escaping (MoreRoute) -> Void) -> some View {
        switch route {
        case .notes:
            BetaNotesView(probe: probe)
        case .memories:
            BetaMemoriesView(probe: probe)
        #if HOOTZ_KNOWLEDGE_MAP
        case .map:
            knowledgeMap(push: push)
        case .mapMeeting(let id):
            BetaMeetingView(meetingID: id, focusSegmentID: nil, probe: probe)
        case .mapNote(let id):
            BetaNoteDetail(noteID: id, probe: probe)
        #endif
        }
    }

    private var settingsPage: some View {
        #if HOOTZ_PRIVACY
        HootzSettingsView(
            probe: probe,
            simulatorReport: simulatorReport,
            privacyGate: privacyGate,
            appLockEnabled: appLockEnabled,
            authenticating: authenticating,
            authNotice: authNotice,
            onSetAppLock: { authenticateForAppLock(setting: $0) },
            siriAskEnabled: $siriAskEnabled
        )
        #else
        HootzSettingsView(probe: probe, simulatorReport: simulatorReport)
        #endif
    }

    #if HOOTZ_KNOWLEDGE_MAP
    private func knowledgeMap(push: @escaping (MoreRoute) -> Void) -> some View {
        KnowledgeMapView(
            meetings: probe.meetings,
            notes: probe.notes,
            libraryRevision: probe.searchLibraryRevision,
            dismissedSuggestionKeys: probe.dismissedSuggestedRelationshipKeys,
            downstreamNodes: mapDownstreamNodes,
            downstreamEdges: mapDownstreamEdges,
            onOpenMeeting: { push(.mapMeeting($0)) },
            onOpenNote: { push(.mapNote($0)) },
            onConfirmSuggestion: { updateSuggestedRelationship($0, confirm: true) },
            onDismissSuggestion: { updateSuggestedRelationship($0, confirm: false) }
        )
        .navigationTitle("Map")
        .task { await loadMapDownstream() }
        .alert("Could not update the Map", isPresented: $showingMapError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(mapError)
        }
    }

    /// Read-only projection of the reconciled downstream layer for the map.
    /// Fetching and building never writes to the ledger; the map only renders
    /// the resulting nodes/edges.
    @MainActor
    private func loadMapDownstream() async {
        let occurrences = await DownstreamService.shared.occurrences()
        let relations = await DownstreamService.shared.relations()
        let built = DownstreamKnowledgeGraph.build(
            occurrences: occurrences,
            relations: relations
        )
        mapDownstreamNodes = built.nodes
        mapDownstreamEdges = built.edges
    }

    /// Only an explicit Confirm or Dismiss button reaches this method. A
    /// confirmation writes the canonical stored link through SpeechProbe; a
    /// dismissal persists only the unordered pair key.
    private func updateSuggestedRelationship(
        _ suggestion: KnowledgeRelationshipSuggestion,
        confirm: Bool
    ) {
        let source = MemoryLink(
            kind: suggestion.first.id.kind,
            id: suggestion.first.id.recordID
        )
        let target = MemoryLink(
            kind: suggestion.second.id.kind,
            id: suggestion.second.id.recordID
        )
        do {
            if confirm {
                try probe.confirmSuggestedRelationship(from: source, to: target)
            } else {
                try probe.dismissSuggestedRelationship(from: source, to: target)
            }
        } catch {
            mapError = error.localizedDescription
            showingMapError = true
        }
    }
    #endif

    // MARK: Launch arguments

    private static func initialDestination() -> (tab: HootzTab, more: MoreRoute?) {
        #if targetEnvironment(simulator)
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--hootz-detail") { return (.library, nil) }
        if let index = arguments.firstIndex(of: "--hootz-tab"), index + 1 < arguments.count {
            switch arguments[index + 1] {
            case "search", "ask", "assistant": return (.search, nil)
            case "today": return (.today, nil)
            case "library", "archive": return (.library, nil)
            case "notes": return (.more, .notes)
            case "memories": return (.more, .memories)
            case "settings", "more": return (.more, nil)
            #if HOOTZ_KNOWLEDGE_MAP
            case "map": return (.more, .map)
            #endif
            default: break
            }
        }
        #endif
        return (.today, nil)
    }

    private func handleSimulatorLaunchArguments() {
        #if targetEnvironment(simulator)
        guard !handledLaunchArguments else { return }
        handledLaunchArguments = true

        let arguments = ProcessInfo.processInfo.arguments
        let wantsSeed = arguments.contains("--hootz-seed-simulator")
        let wantsDetail = arguments.contains("--hootz-detail")
        let wantsPersistSmoke = arguments.contains("--hootz-persist-smoke")
        guard wantsSeed || wantsDetail || wantsPersistSmoke else { return }

        // Guard readiness before touching local storage, and report instead of crashing.
        guard probe.storageReady, !probe.busy, !probe.recording else {
            simulatorReport = "Launch arguments skipped: local storage was not ready."
            return
        }

        do {
            if wantsSeed {
                // Baseline fixtures for the smoke script, then the larger beta corpus.
                try probe.loadSyntheticMeetings()
                try probe.loadBetaFixtures()
                simulatorReport = "Seeded sample data — \(probe.meetings.count) meetings on device."
            }
            if wantsDetail {
                // Idempotent: guarantees the baseline synthetic fixture exists
                // before resolving the navigation target.
                try probe.loadSyntheticMeetings()
                if let meeting = detailTargetMeeting {
                    libraryPath = [.meeting(id: meeting.id)]
                } else if simulatorReport == nil {
                    simulatorReport = "--hootz-detail found no meeting to open."
                }
            }
            if wantsPersistSmoke {
                // Regression: a non-idempotent, envelope-changing persist
                // (meeting add) that the smoke script verifies by reading the
                // SQLite DB directly. Exercises the bounded delta path's
                // envelope write, which must not regress.
                try probe.debugPersistSmoke()
                simulatorReport = "PERSIST_SMOKE_OK meetings=\(probe.meetings.count)"
            }
        } catch {
            simulatorReport = "Simulator launch setup failed: \(error.localizedDescription)"
        }
        #endif
    }

    // MARK: Audio import (C4)

    /// System "Open in Hootz" delivery. Only recognised audio files enter
    /// the import flow (the Info.plist document types already restrict
    /// what the system offers Hootz); anything else is ignored. The URL
    /// is queued for the Library preview sheet and the user is taken to
    /// the Library tab — the file itself is never modified here, and any
    /// in-progress recording is left running untouched.
    private func handleIncomingImportURL(_ url: URL) {
        guard AudioImportFormat(url: url) != nil else { return }
        pendingOpenImportURLs.append(url)
        tab = .library
        processPendingOpenImports()
    }

    /// Presents the preview sheet for queued Open-in files once the
    /// Library is on screen and no picker/preview is already up. Called
    /// from every route that can make that true: Open-in delivery, tab
    /// switches, Library appearance, scene activation, and preview
    /// dismissal, so a batch arriving mid-preview is picked up next.
    private func processPendingOpenImports() {
        guard tab == .library,
              !pendingOpenImportURLs.isEmpty,
              importPreviewRequest == nil,
              !showingFileImporter
        else { return }
        let urls = pendingOpenImportURLs
        pendingOpenImportURLs = []
        importPreviewRequest = AudioImportPreviewRequest(urls: urls)
    }

    private func handleFileImporterResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            importPreviewRequest = AudioImportPreviewRequest(urls: urls)
        case .failure(let error):
            let nsError = error as NSError
            guard !(nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError)
            else { return }
            reportLibraryError(error)
        }
    }

    // MARK: Siri routing

    /// Fulfil a pending Siri route. Open-type intents simply reveal the
    /// Today recorder. The start intent deliberately runs the exact
    /// guarded flow of the dock's Record key — `probe.start()` checks
    /// storage, busy/recording/pending state and requests microphone
    /// permission — so a voice request can never bypass the visible flow or
    /// duplicate existing state, and it waits for the scene to be active
    /// before doing even that.
    private func applyPendingSiriRoute() {
        guard let route = HootzSiriRouter.shared.pending else { return }
        #if HOOTZ_PRIVACY
        if appLockEnabled && privacyGate.isLocked { return }
        #endif
        switch route {
        case .recorder:
            openRecorder()
            HootzSiriRouter.shared.consume(.recorder)
        case .startRecording:
            guard scenePhase == .active else { return }
            openRecorder()
            HootzSiriRouter.shared.consume(.startRecording)
            Task { await probe.start() }
        #if HOOTZ_PRIVACY
        case .ask:
            Task { await handleSiriAskIfReady() }
        #endif
        }
    }

    #if HOOTZ_PRIVACY
    @MainActor
    private func handleSiriAskIfReady() async {
        guard scenePhase == .active, !authenticating,
              let route = HootzSiriRouter.shared.pending,
              case .ask(let question) = route else { return }
        guard siriAskEnabled else {
            HootzSiriRouter.shared.consume(route)
            return
        }
        guard !appLockEnabled || !privacyGate.isLocked else { return }
        authenticating = true
        authNotice = nil
        let authorization = await privacyGate.authorize(.siriRoute)
        authenticating = false
        // A background transition revokes the grant; an obsolete request
        // cannot populate the Ask screen or reveal any private result.
        guard HootzSiriRouter.shared.pending == route else {
            applyPendingSiriRoute()
            return
        }
        HootzSiriRouter.shared.consume(route)
        guard case .granted(let grant) = authorization,
              privacyGate.isAuthorized(grant, for: .siriRoute),
              scenePhase != .background,
              siriAskEnabled,
              !appLockEnabled || !privacyGate.isLocked
        else { return }
        tab = .search
        pendingAskQuestion = question
    }
    #endif

    /// The "first known synthetic meeting" for `--hootz-detail`: the baseline
    /// fixture when present, otherwise the newest meeting.
    private var detailTargetMeeting: MeetingRecord? {
        probe.meetings.first { $0.id == Self.firstSyntheticMeetingID }
            ?? probe.meetings.first
    }
}

// MARK: - Tabs and routes

private enum HootzTab: Hashable {
    case search
    case today
    case library
    case more
}

private enum MoreRoute: Hashable {
    case notes
    case memories
    #if HOOTZ_KNOWLEDGE_MAP
    case map
    case mapMeeting(UUID)
    case mapNote(UUID)
    #endif
}

/// Meeting destinations shared by the Library and My Day stacks.
private enum LibraryRoute: Hashable {
    case meeting(id: UUID, focusSegmentID: String? = nil)
    case recap
    case search
    case tool(MoreRoute)
}

/// One import-preview presentation: the URLs selected in the file
/// importer or delivered by system Open-in, handed to
/// `AudioImportPreviewSheet` as a single batch.
private struct AudioImportPreviewRequest: Identifiable {
    let id = UUID()
    let urls: [URL]
}

/// Build 14 Library filter modes. Folder selection is a separate dimension
/// applied on top of All/Pinned; Unfiled ignores it.
private enum LibraryFilter: String, CaseIterable, Identifiable {
    case all
    case pinned
    case unfiled

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .pinned: return "Pinned"
        case .unfiled: return "Unfiled"
        }
    }
}

// MARK: - Siri App Intents

/// Routes Siri/App Intents requests into the visible app. The intents never
/// touch the recorder themselves; they post a route here, and the root view
/// performs it on the main actor while the app is active.
@MainActor
@Observable
final class HootzSiriRouter {
    static let shared = HootzSiriRouter()

    private(set) var pending: HootzSiriRoute?

    func request(_ route: HootzSiriRoute) {
        pending = route
    }

    func consume(_ route: HootzSiriRoute) {
        if pending == route {
            pending = nil
        }
    }
}

enum HootzSiriRoute: Equatable {
    /// Show the Library tab with the record dock.
    case recorder
    /// Show the record dock and run its guarded Start flow.
    case startRecording
    #if HOOTZ_PRIVACY
    case ask(String)
    #endif
}

/// Siri phrase "Open Hootz Recorder": opens the app visibly on the Library
/// recording screen. `openAppWhenRun` makes the system bring the app to the
/// foreground before `perform()` runs in-process.
struct OpenHootzRecorderIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Hootz Recorder"
    static let description = IntentDescription(
        "Opens the Hootz recording library."
    )
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        HootzSiriRouter.shared.request(.recorder)
        return .result()
    }
}

/// Siri phrase "Start a Hootz recording": opens the app visibly and runs the
/// same permission-guarded start flow as the on-screen Record key. It never
/// starts a hidden or duplicate recording.
struct StartHootzRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "Start a Hootz Recording"
    static let description = IntentDescription(
        "Opens Hootz and starts a recording through its on-screen flow."
    )
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        HootzSiriRouter.shared.request(.startRecording)
        return .result()
    }
}

#if HOOTZ_PRIVACY
struct AskHootzIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Hootz"
    static let description = IntentDescription("Opens a private question in Hootz after authentication.")
    static let openAppWhenRun = true

    @Parameter(title: "Question", requestValueDialog: "What would you like to ask?")
    var question: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard UserDefaults.standard.bool(forKey: "hootz.siriAskEnabled") else {
            return .result(dialog: "Enable Ask with Siri in Hootz Settings first.")
        }
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            HootzSiriRouter.shared.request(.ask(String(trimmed.prefix(1_000))))
        }
        return .result(dialog: "Open Hootz to continue.")
    }
}
#endif

/// English and Mandarin Siri phrases. Phrases are
/// registered as written literals (no string-catalog localization yet);
/// Mandarin matching depends on the device's Siri language setting. Siri
/// only recognizes these once the app bundle contains App Intents metadata
/// (`Metadata.appintents`, emitted by `appintentsmetadataprocessor`).
struct HootzAppShortcuts: AppShortcutsProvider {
    @AppShortcutsBuilder
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenHootzRecorderIntent(),
            phrases: [
                "Open \(.applicationName) Recorder",
                "打开 \(.applicationName) 录音机"
            ],
            shortTitle: "Open Recorder",
            systemImageName: "waveform"
        )
        AppShortcut(
            intent: StartHootzRecordingIntent(),
            phrases: [
                "Start a \(.applicationName) recording",
                "用 \(.applicationName) 开始录音"
            ],
            shortTitle: "Start Recording",
            systemImageName: "record.circle"
        )
        #if HOOTZ_PRIVACY
        AppShortcut(
            intent: AskHootzIntent(),
            phrases: ["Ask \(.applicationName)", "问 \(.applicationName)"],
            shortTitle: "Ask Hootz",
            systemImageName: "bubble.left"
        )
        #endif
    }
}

// MARK: - Library rows

private struct HootzMeetingRow: View {
    let meeting: MeetingRecord

    /// Unique language codes across passes, e.g. ["EN", "中文"].
    private var languageNames: [String] {
        var seen = Set<String>()
        return meeting.passes.compactMap { pass in
            let code = pass.locale
                .split(separator: "-", maxSplits: 1)
                .first
                .map { String($0).lowercased() }
                ?? pass.locale.lowercased()
            let name: String
            switch code {
            case "en": name = "EN"
            case "zh", "cmn", "yue": name = "中文"
            default: name = code.uppercased()
            }
            return seen.insert(name).inserted ? name : nil
        }
    }

    /// First line of the first non-empty pass, without its leading "[1.2s]" stamp.
    private var transcriptPreview: String? {
        for pass in meeting.passes {
            let text = pass.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let firstLine = text.split(separator: "\n", maxSplits: 1).first
                .map { String($0) } ?? text
            if firstLine.hasPrefix("["), let stampEnd = firstLine.range(of: "] ") {
                return String(firstLine[stampEnd.upperBound...])
            }
            return firstLine
        }
        return nil
    }

    private var metadata: String {
        var fields = [meeting.createdAt.formatted(date: .abbreviated, time: .shortened)]
        if !languageNames.isEmpty { fields.append(languageNames.joined(separator: " / ")) }
        if let folder = meeting.displayFolderName { fields.append(folder) }
        return fields.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(meeting.title)
                    .font(.headline)
                    .foregroundStyle(PopiStyle.ink)
                    .lineLimit(2)

                if meeting.isPinnedForDisplay {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(PopiStyle.jade)
                        .accessibilityLabel("Pinned")
                }
            }

            if let transcriptPreview {
                Text(transcriptPreview)
                    .font(.subheadline)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(metadata)
                .font(.caption.monospacedDigit())
                .foregroundStyle(PopiStyle.secondaryInk)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// Empty Library: one honest sentence and the existing import route. Storage
/// or launch-argument problems are reported in words, never drawn as an empty
/// library.
private struct HootzEmptyLibrary: View {
    var report: String?
    var onImport: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Your meetings will appear here.")
                .font(.headline)
                .foregroundStyle(PopiStyle.ink)

            Text(
                "Record a conversation, or import an existing audio file. "
                    + "Capture, transcription and search stay on this iPhone."
            )
            .font(.subheadline)
            .foregroundStyle(PopiStyle.secondaryInk)
            .fixedSize(horizontal: false, vertical: true)

            Button(action: onImport) {
                Label("Import audio", systemImage: "square.and.arrow.down")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PopiStyle.jade)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let report {
                Text(report)
                    .font(.footnote)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 20)
    }
}

/// A filter that hides every meeting names itself and offers a way back; it is
/// never the empty-library story.
private struct HootzFilteredEmptyLibrary: View {
    let filterName: String
    var onClear: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No meetings match \(filterName).")
                .font(.headline)
                .foregroundStyle(PopiStyle.ink)
            Text("Your meetings are still here; this filter hides them.")
                .font(.subheadline)
                .foregroundStyle(PopiStyle.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: onClear) {
                Text("Show all meetings")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PopiStyle.jade)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 20)
    }
}

// MARK: - Daily Recap (Build 12)

/// Browses a local day’s saved recap, action items, and linked conversations.
private struct HootzDailyRecapView: View {
    let probe: SpeechProbe

    @Environment(\.calendar) private var displayCalendar
    @Environment(\.timeZone) private var timeZone
    @State private var selectedDay: Date?
    @State private var loadedDay: DayRequest?
    @State private var loadedMeetings: [MeetingRecord] = []

    private struct DayRequest: Equatable, Sendable {
        let key: String
        let calendar: Calendar
        let revision: UInt64
    }

    // View-only day-summary state. Each entry is keyed by the local day and
    // the exact deterministic prompt input; `currentDaySummary` looks up only
    // the key that matches right now, so a changed day or corrected transcript
    // can never display an old response. Nothing here is persisted.
    @State private var daySummaries: [HootzDaySummaryKey: String] = [:]
    @State private var summaryNotice: String?
    @State private var summarizingDay = false
    @State private var summaryGeneration = 0
    @State private var summaryTask: Task<Void, Never>?

    // Opt-in day action batch. It runs sequentially and stops when the day
    // changes, the view disappears, or the task is cancelled.
    @State private var actionNotice: String?
    @State private var proposingDay = false
    @State private var actionGeneration = 0
    @State private var actionTask: Task<Void, Never>?

    private var calendar: Calendar {
        var calendar = displayCalendar
        calendar.timeZone = timeZone
        return calendar
    }

    private var day: Date {
        calendar.startOfDay(for: selectedDay ?? Date())
    }

    private var dayKey: String {
        DayRecapCalendar.dayKey(for: day, calendar: calendar)
    }

    /// The persisted recap for the selected day, if one exists. Written by
    /// `refreshDayRecapsIfNeeded` on launch/foreground and by the explicit
    /// refresh below; never edited by this view.
    private var storedRecap: DayRecap? {
        probe.dayRecap(forDayKey: dayKey)
    }

    private var dayRequest: DayRequest {
        DayRequest(key: dayKey, calendar: calendar, revision: probe.searchLibraryRevision)
    }

    private var dayMeetings: [MeetingRecord] {
        loadedDay == dayRequest ? loadedMeetings : []
    }

    @MainActor
    private func loadMeetings(for request: DayRequest) async {
        let snapshot = probe.meetings
        let worker = Task.detached(priority: .userInitiated) {
            DayRecapPlanner.meetings(snapshot, on: request.key, calendar: request.calendar)
        }
        let meetings = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled, dayRequest == request else { return }
        loadedMeetings = meetings
        loadedDay = request
    }

    /// The chosen summary language resolved against the day's own evidence.
    private func prepareDay(_ meetings: [MeetingRecord]) -> DailyRecapPlanner.Preparation {
        let fallback = MeetingSummarizer.promptLanguage(
            forText: meetings
                .map { DailyRecapPlanner.meetingText(for: $0, limit: 160) }
                .joined(separator: " ")
        )
        return DailyRecapPlanner.prepare(
            day: day,
            meetings: meetings,
            language: probe.summaryLanguage.resolved(fallback: fallback)
        )
    }

    private func currentDaySummary(_ preparation: DailyRecapPlanner.Preparation) -> String? {
        guard case .ready(let prepared) = preparation else { return nil }
        return daySummaries[
            HootzDaySummaryKey(day: prepared.day, inputKey: prepared.inputKey)
        ]
    }

    private func overview(for meetings: [MeetingRecord]) -> String {
        let count = meetings.count
        let actions = meetings.reduce(0) { $0 + ($1.actionItems ?? []).filter(\.confirmed).count }
        return "\(count) \(count == 1 ? "meeting" : "meetings") · \(actions) confirmed \(actions == 1 ? "action item" : "action items")"
    }

    var body: some View {
        let request = dayRequest
        let meetings = dayMeetings
        List {
            HootzPageHeader(kicker: "Today", title: "Daily review", symbol: "calendar")
                .listRowBackground(Color.clear)

            Section {
                DatePicker(
                    "Day",
                    selection: dayBinding,
                    displayedComponents: .date
                )
                .datePickerStyle(.compact)
            }

            if let recap = storedRecap {
                savedRecapSection(recap)
            }
            if meetings.isEmpty {
                Section {
                    if loadedDay != request {
                        ProgressView("Loading conversations…")
                    } else if (storedRecap?.coverage.pendingMeetingCount ?? 0) > 0 {
                        Label("Conversations are still processing", systemImage: "clock")
                    } else {
                        ContentUnavailableView(
                            "No conversations",
                            systemImage: "calendar"
                        )
                    }
                }
            } else {
                actionItemsSection(meetings: meetings)

                Section("Conversations") {
                    ForEach(meetings) { meeting in
                        NavigationLink(value: LibraryRoute.meeting(id: meeting.id)) {
                            HootzDailyRecapEntry(meeting: meeting)
                        }
                    }
                }
                overviewSection(meetings: meetings, preparation: prepareDay(meetings))
            }
        }
        .scrollContentBackground(.hidden)
        .background(PopiStyle.canvas)
        .navigationTitle("Daily review")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: request) {
            await loadMeetings(for: request)
        }
        .onChange(of: day) { _, _ in
            resetForDayChange()
        }
        .onDisappear {
            stopGeneration()
        }
    }

    // MARK: Day overview and generated summary

    private func savedRecapSection(_ recap: DayRecap) -> some View {
        Section {
            if !recap.text.isEmpty {
                Text(recap.text)
                    .textSelection(.enabled)
            }
            if let note = recap.coverage.note {
                Label(note, systemImage: "clock.badge.exclamationmark")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Text("Recap")
                Spacer()
                Button {
                    refreshStoredRecap()
                } label: {
                    Label("Refresh recap", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private func overviewSection(
        meetings: [MeetingRecord],
        preparation: DailyRecapPlanner.Preparation
    ) -> some View {
        let summary = currentDaySummary(preparation)
        let canSummarize = {
            if case .ready = preparation { return !summarizingDay && !probe.recording }
            return false
        }()
        return Section("Day summary") {
            if storedRecap == nil {
                Button("Build recap", systemImage: "calendar.badge.plus", action: refreshStoredRecap)
            }
            Text(overview(for: meetings))
                .font(.footnote)
                .foregroundStyle(.secondary)

            Button {
                summarizeDay(meetings)
            } label: {
                Label(summarizingDay ? "Summarizing…" : "Summarize day", systemImage: "sparkles")
            }
            .disabled(!canSummarize)

            if let summary {
                Text(summary)
                    .textSelection(.enabled)
            } else if daySummaries.keys.contains(where: { calendar.isDate($0.day, inSameDayAs: day) }) {
                Label("A source changed. Summarize again to update.", systemImage: "arrow.clockwise")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if let summaryNotice {
                Text(summaryNotice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if case .tooMany(let count, let limit) = preparation {
                Text("Summary limit: \(limit) of \(count) conversations. All are listed above.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
    }

    private func refreshStoredRecap() {
        _ = probe.refreshDayRecap(forDayKey: dayKey, calendar: calendar)
    }

    private func summarizeDay(_ meetings: [MeetingRecord]) {
        guard !summarizingDay else { return }
        let prepared: DailyRecapPlanner.Prepared
        switch prepareDay(meetings) {
        case .tooMany(let count, let limit):
            summaryNotice = "This day has \(count) meetings; one on-device summary covers at most \(limit). The full timeline below is unchanged."
            return
        case .noMeetings:
            summaryNotice = "There are no meetings on this day to summarize."
            return
        case .ready(let value):
            prepared = value
        }

        summaryNotice = nil
        summarizingDay = true
        summaryGeneration += 1
        let generation = summaryGeneration
        summaryTask?.cancel()
        summaryTask = Task { @MainActor in
            defer {
                if summaryGeneration == generation {
                    summarizingDay = false
                    summaryTask = nil
                }
            }
            let outcome = await probe.summarizeDay(prepared)
            // The day or the exact inputs may have changed while the model
            // ran; never attach that reply to the visible day.
            guard !Task.isCancelled,
                  summaryGeneration == generation,
                  day == prepared.day,
                  case .ready(let current) = prepareDay(dayMeetings),
                  current.inputKey == prepared.inputKey
            else { return }
            switch outcome {
            case .summary(let text):
                daySummaries[
                    HootzDaySummaryKey(
                        day: prepared.day,
                        inputKey: prepared.inputKey
                    )
                ] = text
            case .notice(let message):
                summaryNotice = message
            case .cancelled:
                break
            }
        }
    }

    // MARK: Day action items

    private func currentActionItems(for meeting: MeetingRecord) -> [ProposedActionItem] {
        (meeting.actionItems ?? []).filter { $0.confirmed || !meeting.isStaleActionItem($0) }
    }

    private func dayActionItems(for meetings: [MeetingRecord]) -> [HootzDayActionItem] {
        meetings.flatMap { meeting in
            currentActionItems(for: meeting).map {
                HootzDayActionItem(meeting: meeting, item: $0)
            }
        }
    }

    private func actionItemsSection(meetings: [MeetingRecord]) -> some View {
        let items = dayActionItems(for: meetings)
        return Section {
            Button {
                suggestActionItems(meetings)
            } label: {
                Label(
                    proposingDay
                        ? "Finding actions…"
                        : "Find actions",
                    systemImage: "checklist"
                )
            }
            .disabled(proposingDay || probe.recording)

            if items.isEmpty {
                Text("No actions yet")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(items) { item in
                    NavigationLink(
                        value: LibraryRoute.meeting(
                            id: item.meeting.id,
                            focusSegmentID: item.citedSegmentID
                        )
                    ) {
                        HootzDailyActionRow(action: item)
                    }
                }
            }

            if let actionNotice {
                Text(actionNotice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Actions")
        }
    }

    /// Conservative opt-in batch: one meeting at a time, only meetings with
    /// transcript text and no stored items. Earlier saved results stay put if
    /// a later call fails or the batch stops.
    private func suggestActionItems(_ meetings: [MeetingRecord]) {
        guard !proposingDay else { return }
        let eligible = meetings.filter {
            $0.hasTranscriptText && ($0.actionItems ?? []).isEmpty
        }
        let initiallySkipped = meetings.count - eligible.count
        guard !eligible.isEmpty else {
            actionNotice = "No suggestions were attempted; all \(meetings.count) "
                + (meetings.count == 1 ? "meeting already has" : "meetings already have")
                + " action items or no transcript. Existing items are unchanged."
            return
        }

        actionNotice = nil
        proposingDay = true
        actionGeneration += 1
        let generation = actionGeneration
        let batchDay = day
        actionTask?.cancel()
        actionTask = Task { @MainActor in
            var attempted = 0
            var saved = 0
            var skipped = initiallySkipped
            var notices: [String] = []
            defer {
                if actionGeneration == generation {
                    proposingDay = false
                    actionTask = nil
                }
            }

            for meeting in eligible {
                guard !Task.isCancelled,
                      actionGeneration == generation,
                      day == batchDay
                else { break }

                // Re-read the live record: it may have gained items or lost
                // its transcript since the batch started.
                guard let current = probe.meetings.first(where: { $0.id == meeting.id }),
                      calendar.isDate(current.createdAt, inSameDayAs: batchDay),
                      current.hasTranscriptText,
                      (current.actionItems ?? []).isEmpty
                else {
                    skipped += 1
                    continue
                }

                attempted += 1
                // Same semantic action-items pass the meeting screen uses:
                // the separate deterministic-first proposer no longer owns
                // the Today batch.
                let notice = await probe.analyzeMeeting(current.id, outputs: .actionItems)

                guard !Task.isCancelled,
                      actionGeneration == generation,
                      day == batchDay
                else { break }
                if let notice {
                    notices.append(notice)
                } else {
                    saved += 1
                }
            }

            guard !Task.isCancelled,
                  actionGeneration == generation,
                  day == batchDay
            else { return }
            actionNotice = actionBatchSummary(
                attempted: attempted,
                saved: saved,
                skipped: skipped,
                notices: notices
            )
        }
    }

    private func actionBatchSummary(
        attempted: Int,
        saved: Int,
        skipped: Int,
        notices: [String]
    ) -> String {
        var parts: [String] = []
        if attempted == 0 {
            parts.append("No meetings were attempted.")
        } else {
            parts.append(
                "Suggested action items for \(saved) of \(attempted) attempted "
                    + (attempted == 1 ? "meeting." : "meetings.")
            )
        }
        if skipped > 0 {
            parts.append(
                "Skipped \(skipped) "
                    + (skipped == 1 ? "meeting" : "meetings")
                    + " with existing items or no transcript."
            )
        }
        if let first = notices.first {
            parts.append(first)
        }
        if notices.count > 1 {
            parts.append("\(notices.count - 1) other meetings returned no saved items.")
        }
        parts.append("Previously saved items were left unchanged.")
        return parts.joined(separator: " ")
    }

    // MARK: Generation lifetime

    private func resetForDayChange() {
        summaryTask?.cancel()
        summaryTask = nil
        actionTask?.cancel()
        actionTask = nil
        summaryGeneration += 1
        actionGeneration += 1
        summarizingDay = false
        proposingDay = false
        summaryNotice = nil
        actionNotice = nil
    }

    /// Leaving the view stops generation but keeps any finished summary for
    /// the same day, so returning does not run the model again.
    private func stopGeneration() {
        summaryTask?.cancel()
        summaryTask = nil
        actionTask?.cancel()
        actionTask = nil
        summaryGeneration += 1
        actionGeneration += 1
        summarizingDay = false
        proposingDay = false
    }

    /// The DatePicker binds to a non-optional day: before the initial pick
    /// resolves it reads today.
    private var dayBinding: Binding<Date> {
        Binding(
            get: { day },
            set: { selectedDay = calendar.startOfDay(for: $0) }
        )
    }
}

/// Composite key for a generated day summary: the local day plus the exact
/// deterministic prompt input. Switching days or editing a transcript yields
/// a different key, so a prior response is never shown against new input.
private struct HootzDaySummaryKey: Hashable {
    let day: Date
    let inputKey: String
}

/// One current action item from a meeting on the selected day, with the
/// citation route used to open the original at its transcript line.
private struct HootzDayActionItem: Identifiable {
    let meeting: MeetingRecord
    let item: ProposedActionItem

    var id: String { "\(meeting.id.uuidString)#\(item.id.uuidString)" }

    /// Current citation only: the cited segment still exists and still has
    /// the text the item was proposed from. Confirmed stale items remain in
    /// the list but open the meeting without a focus anchor.
    var citedSegmentID: String? {
        guard !meeting.isStaleActionItem(item),
              meeting.segments.contains(where: { $0.id == item.sourceID })
        else { return nil }
        return item.sourceID
    }
}

/// One chronological recap entry: title, local start time, and the stored
/// on-device summary — or the verbatim `excerptLines` fallback when no
/// summary exists. Reuses `MeetingRecord`'s existing, deterministic
/// accessors; nothing new is inferred.
private struct HootzDailyRecapEntry: View {
    let meeting: MeetingRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(meeting.title)
                    .font(.headline)
                    .lineLimit(2)
                Spacer(minLength: 10)
                Text(
                    meeting.createdAt,
                    format: .dateTime.hour().minute()
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }

            if let summary = meeting.displaySummary {
                Text(summary)
                    .font(.subheadline)
                    .lineLimit(3)
            } else if meeting.excerptLines.isEmpty {
                Text("No transcript text was saved.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(meeting.excerptLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text("Verbatim transcript lines, not a generated summary.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

/// One current action item row for the day: confirmed/pending state, the
/// item and any grounded owner/due, the verbatim evidence, and whether the
/// cited line can still be focused in the meeting detail.
private struct HootzDailyActionRow: View {
    let action: HootzDayActionItem

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(
                    action.item.isCompleted
                        ? "Done"
                        : (action.item.confirmed ? "Confirmed" : "Suggestion"),
                    systemImage: action.item.isCompleted
                        ? "checkmark.seal.fill"
                        : (action.item.confirmed ? "checkmark.circle.fill" : "lightbulb")
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(action.item.confirmed ? PopiStyle.jade : PopiStyle.secondaryInk)

                Spacer(minLength: 8)

                Text(action.meeting.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Text(action.item.text)
                .font(.subheadline)
                .strikethrough(action.item.isCompleted, color: .secondary)

            if let owner = action.item.owner, !owner.isEmpty {
                Text("Owner: \(owner)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let due = action.item.due, !due.isEmpty {
                Text("Due: \(due)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text("“\(action.item.evidence)”")
                .font(.caption)
                .italic()
                .foregroundStyle(.secondary)
                .lineLimit(2)

            if action.citedSegmentID != nil {
                Text("Opens this meeting at the cited transcript line.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Label(
                    "The cited line is no longer current — verify this item.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption2)
                .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Transcription queue status (separate second fact)

/// The Library's queue status row and the derivation behind it. Capture state
/// lives in the dock and `HootzRecorderPhase`; this type only ever describes
/// durable queue work, so a live microphone can never be hidden by a queue
/// message.
@MainActor
private enum HootzQueueStatus {
    struct Summary {
        let title: String
        let detail: String
        /// Kept visible alongside an attention summary so a real, running job
        /// is never hidden by another job's failure.
        var secondaryDetail: String? = nil
        let icon: String
        let tint: Color
        /// True only while foreground work is genuinely claimed and running.
        let isActive: Bool
    }

    /// Only work that still needs processing or attention belongs in the queue UI.
    static func hasActivity(_ probe: SpeechProbe) -> Bool {
        probe.transcriptionJobs.contains { job in
            switch job.state {
            case .queued, .claimed, .awaitingRetry, .failed:
                return true
            case .completed, .cancelled:
                return false
            }
        }
    }

    /// The oldest genuinely claimed job, only while the scheduler is running
    /// and PoPi is in the foreground. Nil means no job is actually processing;
    /// queued or claimed-on-paper jobs never qualify.
    static func activeTranscriptionJob(
        _ probe: SpeechProbe,
        scenePhase: ScenePhase
    ) -> TranscriptionJob? {
        guard scenePhase == .active, probe.importSchedulerRunning else { return nil }
        return probe.transcriptionJobs
            .filter { $0.state == .claimed }
            .sorted { $0.createdAt < $1.createdAt }
            .first
    }

    /// Honest precedence: needs attention > actively transcribing > waiting
    /// for reopen (only while inactive) > queued. Numbers are the job's real cursor,
    /// total or wait; no ETA is invented anywhere.
    static func summary(probe: SpeechProbe, scenePhase: ScenePhase, now: Date) -> Summary? {
        let jobs = probe.transcriptionJobs
        let failed = jobs.filter { $0.state == .failed }
        let pending = jobs.filter {
            $0.state == .queued || $0.state == .claimed || $0.state == .awaitingRetry
        }
        let isAppActive = scenePhase == .active

        if let first = failed.sorted(by: { $0.createdAt < $1.createdAt }).first {
            // A failure takes summary precedence, but a second job that is
            // genuinely running keeps its own visible status beside it.
            let activeDetail = activeTranscriptionJob(probe, scenePhase: scenePhase).map { job in
                let state = job.prepared == nil && job.locator.kind == .importedAudio
                    ? "preparing audio"
                    : "transcribing"
                let progress = HootzJobStatusText.progressText(job).map { " · \($0)" } ?? ""
                return "\(HootzJobStatusText.jobTitle(job)) · \(state) · \(job.engine.displayName)\(progress)"
            }
            return Summary(
                title: "Needs attention",
                detail: first.failure?.message
                    ?? "A transcription failed. Open details to retry it.",
                secondaryDetail: activeDetail,
                icon: "exclamationmark.triangle.fill",
                tint: HootzStateTone.warning,
                isActive: false
            )
        }
        if let job = activeTranscriptionJob(probe, scenePhase: scenePhase) {
            // A claimed import without prepared audio is genuinely preparing,
            // not transcribing; the headline names the actual operation and
            // PoPi plays the matching pose.
            let preparing = job.prepared == nil && job.locator.kind == .importedAudio
            let detail = [
                HootzJobStatusText.jobTitle(job),
                HootzJobStatusText.progressText(job),
                job.engine.displayName
            ]
            .compactMap { $0 }
            .joined(separator: " · ")
            return Summary(
                title: preparing ? "Preparing audio" : "Transcribing",
                detail: detail,
                icon: "waveform",
                tint: PopiStyle.jade,
                isActive: true
            )
        }
        if !pending.isEmpty && !isAppActive {
            return Summary(
                title: "Waiting for Hootz",
                detail: pending.count == 1
                    ? "Open Hootz to resume."
                    : "\(pending.count) waiting. Open Hootz to resume.",
                icon: "clock",
                tint: PopiStyle.secondaryInk,
                isActive: false
            )
        }
        if !pending.isEmpty {
            let first = pending.sorted(by: { $0.createdAt < $1.createdAt }).first
            let detail: String
            if probe.catchUpPaused {
                // U5: say the user paused it; never imply a silent stall.
                detail = "Catch-up is paused. Open details to resume."
            } else if probe.recording {
                detail = "Runs after the recording finishes."
            } else if let first {
                detail = pending.count == 1
                    ? "\(HootzJobStatusText.jobTitle(first)) · \(HootzJobStatusText.waitingText(first, now: now))"
                    : "\(pending.count) waiting · \(HootzJobStatusText.waitingText(first, now: now))"
            } else {
                detail = "Queued for transcription."
            }
            return Summary(
                title: "Queued for transcription",
                detail: detail,
                icon: "tray.full",
                tint: PopiStyle.secondaryInk,
                isActive: false
            )
        }
        return nil
    }
}

/// One 44 pt row directly under the perch. It is the queue affordance in the
/// scroll flow; the toolbar keeps a compact entry once it scrolls away.
private struct HootzQueueStatusRow: View {
    let summary: HootzQueueStatus.Summary
    var onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: summary.icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(summary.tint)
                    .frame(width: 22, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(summary.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PopiStyle.ink)
                    Text(summary.detail)
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let secondary = summary.secondaryDetail {
                        Text(secondary)
                            .font(.footnote)
                            .foregroundStyle(PopiStyle.secondaryInk)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .leading) {
            // Restrained processing edge: only a genuine, foreground claim.
            if summary.isActive || summary.secondaryDetail != nil {
                Rectangle()
                    .fill(PopiStyle.jade)
                    .frame(width: 2)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            [summary.title, summary.detail, summary.secondaryDetail]
                .compactMap { $0 }
                .joined(separator: ". ")
        )
        .accessibilityHint("Opens transcription details")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Evidence-first scan status (Today)

/// Counts-only view model for the Today "Evidence-first scan" section. One
/// entry per today meeting whose downstream source has indexed segments; no
/// job ids and no transcript text ever cross this seam.
private enum HootzScanStatus {
    struct Entry: Identifiable, Equatable {
        let id: UUID
        let title: String
        let coverage: DownstreamCoverage

        /// e.g. "12/20 covered · 8 pending", or "20/20 covered".
        var progressText: String {
            HootzScanStatus.progressText(coverage)
        }

        var fraction: Double {
            guard coverage.total > 0 else { return 0 }
            let done = min(max(coverage.done, 0), coverage.total)
            return Double(done) / Double(coverage.total)
        }
    }

    static func sourceID(for meeting: MeetingRecord) -> String {
        "meeting.\(meeting.id.uuidString)"
    }

    /// Same breakdown as `DownstreamCoordinator.backlog(from:)`: pending is
    /// the uncovered weight; blocked/review are the ledger's per-state counts.
    static func progressText(_ coverage: DownstreamCoverage) -> String {
        let total = max(0, coverage.total)
        let done = min(max(coverage.done, 0), total)
        let pending = max(0, total - coverage.done)
        var parts = ["\(done)/\(total) covered"]
        if pending > 0 { parts.append("\(pending) pending") }
        if coverage.blocked > 0 { parts.append("\(coverage.blocked) blocked") }
        if coverage.review > 0 { parts.append("\(coverage.review) review") }
        return parts.joined(separator: " · ")
    }
}

/// Read-only per-meeting progress for today's downstream scans. Hidden when
/// the runtime gate is off or no today meeting has a source with total > 0.
///
/// Read-only on purpose: `DownstreamService` exposes no single-source
/// "drain now" call. `adopt(_:)` stops at the ledger's stale-generation guard
/// for an unchanged transcript, so re-adoption cannot nudge an existing
/// backlog; a `processNow(sourceID:)` façade method delegating to
/// `DownstreamCoordinator.runBacklogged(from:)` is the missing call needed
/// before this row can offer a Process now action.
@MainActor
private struct HootzTodayScanSection: View {
    let probe: SpeechProbe

    @Environment(\.calendar) private var displayCalendar
    @Environment(\.timeZone) private var timeZone
    @State private var entries: [HootzScanStatus.Entry] = []

    private struct RefreshKey: Equatable {
        struct Source: Equatable {
            let id: UUID
            let title: String
            let revision: Int
        }

        let sources: [Source]
    }

    private var calendar: Calendar {
        var calendar = displayCalendar
        calendar.timeZone = timeZone
        return calendar
    }

    private var refreshKey: RefreshKey {
        let calendar = self.calendar
        let now = Date()
        let sources = probe.meetings.compactMap { meeting -> RefreshKey.Source? in
            guard calendar.isDate(meeting.createdAt, inSameDayAs: now) else { return nil }
            return RefreshKey.Source(
                id: meeting.id,
                title: meeting.title,
                revision: meeting.transcriptRevision ?? 0
            )
        }
        return RefreshKey(sources: sources)
    }

    var body: some View {
        Group {
            if DownstreamService.isEnabled, !entries.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Evidence-first scan", systemImage: "doc.text.magnifyingglass")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(PopiStyle.accent)
                        .accessibilityAddTraits(.isHeader)
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(entries) { entry in
                            HootzScanProgressRow(entry: entry)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .hootzPanel()
                }
            }
        }
        .task(id: refreshKey) {
            await refresh()
            // The coordinator drains off the probe's observable state, so
            // coverage changes without a probe update; poll while visible.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                await refresh()
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
        ) { _ in
            Task { await refresh() }
        }
    }

    private func refresh() async {
        guard DownstreamService.isEnabled else {
            if !entries.isEmpty { entries = [] }
            return
        }
        let calendar = self.calendar
        let now = Date()
        var loaded: [HootzScanStatus.Entry] = []
        for meeting in probe.meetings
        where calendar.isDate(meeting.createdAt, inSameDayAs: now) {
            let sourceID = HootzScanStatus.sourceID(for: meeting)
            let coverage = await DownstreamService.shared.coverage(sourceID: sourceID)
            guard coverage.total > 0 else { continue }
            loaded.append(
                HootzScanStatus.Entry(id: meeting.id, title: meeting.title, coverage: coverage)
            )
        }
        guard !Task.isCancelled else { return }
        entries = loaded
    }
}

/// One terse progress row: meeting title, counts-only progress text, and a
/// thin jade progress bar. Never shows a job id or transcript text.
private struct HootzScanProgressRow: View {
    let entry: HootzScanStatus.Entry
    @State private var processing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PopiStyle.ink)
                        .lineLimit(1)
                    Text(entry.progressText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(PopiStyle.secondaryInk)
                }
                Spacer(minLength: 8)
                Button {
                    processing = true
                    Task {
                        await DownstreamService.shared.processNow(
                            sourceID: "meeting.\(entry.id.uuidString)"
                        )
                        processing = false
                    }
                } label: {
                    if processing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Process now", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.medium))
                    }
                }
                .buttonStyle(.borderless)
                .tint(PopiStyle.jade)
                .disabled(processing)
                .accessibilityLabel("Process now for \(entry.title)")
            }
            ProgressView(value: entry.fraction)
                .tint(PopiStyle.jade)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(entry.title). Evidence-first scan \(entry.progressText)")
    }
}

// MARK: - Record control (Library root safe-area inset)

/// The Today recorder renders the controller's actual capture phase. Nothing
/// in this view starts capture without an explicit user action.
private struct HootzRecordDock: View {
    let probe: SpeechProbe

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var phase: HootzRecorderPhase {
        HootzRecorderPhase(probe: probe)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("iPhone microphone", systemImage: "mic")
                .font(.caption.weight(.semibold))
                .foregroundStyle(PopiStyle.accent)
                .accessibilityAddTraits(.isHeader)
            panel
                .transition(.identity)
            if probe.storageEarlyWarningActive, let warning = probe.storageEarlyWarningText {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(HootzStateTone.warning)
            }
            if let statusText {
                Text(statusText)
                    .font(.footnote)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .hootzPanel()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: phase)
    }

    /// The controller's own event line, shown unless it only repeats the
    /// primary capture line this dock already renders. Unfamiliar failures
    /// always stay visible.
    private var statusText: String? {
        let status = probe.status.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !status.isEmpty else { return nil }
        if phase == .idle && status.hasPrefix("Ready") { return nil }
        if phase == .recording {
            if status == "Recording." || status == "Recording…" { return nil }
            if status.hasPrefix("Paused for privacy") { return nil }
        }
        if phase == .permissionDenied && status.hasPrefix("Microphone permission was denied") {
            return nil
        }
        return status
    }

    @ViewBuilder
    private var panel: some View {
        switch phase {
        case .idle:
            idlePanel
        case .recording:
            recordingPanel
        case .awaitingTranscription:
            noticePanel(
                icon: phase.icon,
                tint: PopiStyle.jade,
                title: phase.title,
                detail: phase.subtitle
            ) {
                actionRow {
                    dockButton(
                        "Transcribe on-device",
                        systemImage: "text.bubble",
                        emphasis: .primary
                    ) {
                        Task { await probe.transcribe() }
                    }
                    dockButton(
                        "Delete audio",
                        systemImage: "trash",
                        role: .destructive,
                        emphasis: .outlineDestructive
                    ) {
                        probe.deleteAudio()
                    }
                }
            }
        case .needsCleanup:
            noticePanel(
                icon: phase.icon,
                tint: HootzStateTone.warning,
                title: phase.title,
                detail: phase.subtitle
            ) {
                actionRow {
                    dockButton("Finish cleanup", systemImage: "trash", emphasis: .primary) {
                        probe.deleteAudio()
                    }
                }
            }
        case .storageUnavailable:
            noticePanel(
                icon: phase.icon,
                tint: HootzStateTone.warning,
                title: phase.title,
                detail: phase.subtitle
            ) {
                actionRow {
                    dockButton(
                        "Retry local storage",
                        systemImage: "arrow.triangle.2.circlepath",
                        emphasis: .primary
                    ) {
                        probe.restore()
                    }
                }
            }
        case .permissionDenied:
            noticePanel(
                icon: phase.icon,
                tint: HootzStateTone.warning,
                title: phase.title,
                detail: phase.subtitle
            ) {
                actionRow {
                    dockButton("Open Settings", systemImage: "gearshape", emphasis: .primary) {
                        openSystemSettings()
                    }
                    // The guarded Start stays available: permission can be
                    // granted without leaving PoPi.
                    dockButton(
                        "Try Again",
                        systemImage: "arrow.triangle.2.circlepath",
                        emphasis: .secondary
                    ) {
                        Task { await probe.start() }
                    }
                }
            }
        }
    }

    // MARK: Idle

    private var idlePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            recordButton
            consentCue
        }
    }

    /// The whole labelled key is one target. Its action is the unchanged
    /// guarded start: storage, duplicate state and microphone permission are
    /// still checked by the controller.
    private var recordButton: some View {
        Button {
            Task { await probe.start() }
        } label: {
            Label("Record", systemImage: "waveform")
        }
        .buttonStyle(HootzDockButtonStyle(emphasis: .primary))
        .disabled(probe.busy)
        .opacity(probe.busy ? 0.55 : 1)
        .accessibilityLabel("Record")
        .accessibilityHint("Starts recording. Get everyone's consent before recording.")
    }

    private var consentCue: some View {
        Text("Get consent before recording.")
            .font(.footnote)
            .foregroundStyle(PopiStyle.secondaryInk)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Recording / paused

    private var captureLabel: String {
        if probe.paused { return "Paused · No audio being captured" }
        return probe.isCapturingAudio ? "Recording" : "Recording interrupted · No audio being captured"
    }

    private var recordingPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            // C2 elapsed display: captured-audio seconds read straight from
            // the recorder (frozen while paused), refreshed by the system
            // timeline — never a wall-clock timer that keeps counting.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                HStack(spacing: 8) {
                    recordingIndicator
                    Text(captureLabel)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PopiStyle.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Text(elapsedText(probe.captureElapsedSeconds ?? 0))
                        .font(.system(.subheadline, design: .monospaced, weight: .semibold))
                        .foregroundStyle(probe.isCapturingAudio ? PopiStyle.ink : PopiStyle.secondaryInk)
                        .accessibilityLabel(
                            probe.isCapturingAudio ? "Elapsed recording time" : "Captured audio"
                        )
                        .accessibilityValue(elapsedText(probe.captureElapsedSeconds ?? 0))
                }
            }

            actionRow {
                if probe.paused {
                    dockButton("Resume", systemImage: "play.circle.fill", emphasis: .primary) {
                        probe.resume()
                    }
                } else if probe.isCapturingAudio {
                    dockButton(
                        "Pause for privacy",
                        systemImage: "pause.circle.fill",
                        emphasis: .secondary
                    ) {
                        probe.pauseForPrivacy()
                    }
                }
                dockButton("Finish", systemImage: "stop.circle.fill", emphasis: .stop) {
                    probe.stop()
                }
            }
        }
    }

    /// A paused capture has no live dot: the speaker is not being recorded.
    @ViewBuilder
    private var recordingIndicator: some View {
        if probe.paused {
            Image(systemName: "pause.circle.fill")
                .font(.subheadline)
                .foregroundStyle(HootzStateTone.warning)
                .accessibilityHidden(true)
        } else if !probe.isCapturingAudio {
            Image(systemName: "exclamationmark.circle")
                .font(.subheadline)
                .foregroundStyle(HootzStateTone.warning)
                .accessibilityHidden(true)
        } else {
            Circle()
                .fill(PopiStyle.recording)
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)
        }
    }

    // MARK: Shared pieces

    private func noticePanel<Actions: View>(
        icon: String,
        tint: Color,
        title: String,
        detail: String,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                    .frame(width: 22, alignment: .center)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PopiStyle.ink)
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(PopiStyle.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)

            actions()
        }
    }

    @ViewBuilder
    private func actionRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(spacing: 8) { content() }
        } else {
            HStack(spacing: 10) { content() }
        }
    }

    private func dockButton(
        _ title: LocalizedStringKey,
        systemImage: String,
        role: ButtonRole? = nil,
        emphasis: HootzDockButtonEmphasis,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            Label(title, systemImage: systemImage)
        }
        .buttonStyle(HootzDockButtonStyle(emphasis: emphasis))
        .disabled(probe.busy)
        .opacity(probe.busy ? 0.55 : 1)
    }

    /// C2: an actionable route for microphone denial — the system Settings
    /// page for this app, where the microphone toggle lives.
    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    /// Captured-audio elapsed as h:mm:ss / m:ss.
    private func elapsedText(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.up))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

// MARK: - Dock buttons

private enum HootzDockButtonEmphasis {
    case primary
    case secondary
    case stop
    case outlineDestructive
}

private struct HootzDockButtonStyle: ButtonStyle {
    var emphasis: HootzDockButtonEmphasis

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 14)
            .background(background, in: Capsule(style: .continuous))
            .overlay {
                if case .outlineDestructive = emphasis {
                    Capsule(style: .continuous)
                        .strokeBorder(HootzStateTone.danger.opacity(0.55), lineWidth: 1)
                }
            }
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }

    private var foreground: Color {
        switch emphasis {
        case .primary:
            return PopiStyle.onAccent
        case .secondary:
            return PopiStyle.ink
        case .stop:
            return HootzStateTone.onDanger
        case .outlineDestructive:
            return HootzStateTone.danger
        }
    }

    private var background: Color {
        switch emphasis {
        case .primary:
            return PopiStyle.jade
        case .secondary:
            return PopiStyle.accentWash
        case .stop:
            return HootzStateTone.danger
        case .outlineDestructive:
            return .clear
        }
    }
}

/// Pure text derivations for durable transcription jobs (C6/U5). Progress is
/// always the job's real cursor/total/wait. The only forward-looking number is
/// U5's catch-up estimate, which exists solely when a measured rate does — the
/// callers pass `nil` through as "estimating…", never as a made-up duration.
private enum HootzJobStatusText {

    static func jobTitle(_ job: TranscriptionJob) -> String {
        let date = job.occurrenceDate.formatted(date: .abbreviated, time: .shortened)
        return job.locator.kind == .captureParts ? "Recording \(date)" : "Import \(date)"
    }

    static func waitingText(_ job: TranscriptionJob, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(job.createdAt) / 60))
        if minutes < 1 { return "waiting less than a minute" }
        if minutes == 1 { return "waiting 1 minute" }
        return "waiting \(minutes) minutes"
    }

    static func clockText(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// Real progress only when a frame total is known; nil (rendered as
    /// indeterminate/preparing copy by callers) otherwise.
    static func progressText(_ job: TranscriptionJob) -> String? {
        guard let total = job.totalSampleCount ?? job.prepared?.totalFrames, total > 0 else {
            return nil
        }
        let cursor = min(max(job.sampleCursor, 0), total)
        let percent = cursor * 100 / total
        return "\(clockText(seconds: cursor / 16_000)) of \(clockText(seconds: total / 16_000)) · \(percent)%"
    }

    /// U5: a rounded duration for a *measured* catch-up estimate. Fed only by
    /// `TranscriptionCatchUpEstimator`; rounded coarsely so the number never
    /// pretends to a precision the measurement does not have.
    static func shortDurationText(seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "under a minute" }
        let whole = Int(seconds.rounded())
        if whole < 60 { return "under a minute" }
        let minutes = (whole + 30) / 60
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let remainder = minutes % 60
        return remainder == 0 ? "\(hours) h" : "\(hours) h \(remainder) min"
    }

    /// U5: whole minutes of audio for the "captured X of Y" pair. Sub-minute
    /// values read "<1 min" rather than a misleading zero.
    static func audioSpanText(seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0 min" }
        let minutes = Int((seconds / 60).rounded())
        return minutes < 1 ? "<1 min" : "\(minutes) min"
    }

    /// Queue deletion is for unfinished work. Completed recordings belong to
    /// Library; Settings still manages retained audio for completed jobs.
    static func isDeletable(_ job: TranscriptionJob) -> Bool {
        switch job.state {
        case .queued, .claimed, .awaitingRetry, .failed, .cancelled:
            return true
        case .completed:
            return false
        }
    }

    static func statusLine(
        _ job: TranscriptionJob,
        isAppActive: Bool,
        isSchedulerRunning: Bool,
        isRecording: Bool,
        isCatchUpPaused: Bool = false
    ) -> String {
        switch job.state {
        case .claimed:
            // U5: a user pause is named as such, never as "waiting".
            if isCatchUpPaused { return "Paused by you — progress saved" }
            if isAppActive && isSchedulerRunning {
                if job.prepared == nil && job.locator.kind == .importedAudio {
                    return "Preparing audio…"
                }
                return "Transcribing with \(job.engine.displayName)"
            }
            if !isAppActive { return "Waiting for Hootz" }
            if isRecording { return "Paused while recording" }
            return "Waiting to resume"
        case .queued:
            if isCatchUpPaused { return "Queued — catch-up paused" }
            return isRecording ? "Queued — runs after recording" : "Queued"
        case .awaitingRetry:
            if let next = job.nextRetryAt {
                return "Waiting to retry at \(next.formatted(date: .omitted, time: .shortened))"
            }
            return "Waiting to retry"
        case .failed:
            return "Needs attention"
        case .completed:
            return "Ready"
        case .cancelled:
            return "Cancelled"
        }
    }
}

/// C6 per-job details: queued/active/waiting/retryable states from
/// the durable queue, with manual retry for jobs that need attention.
/// Presentation only — all state lives in SpeechProbe's envelope store.
private struct HootzTranscriptionQueueView: View {
    let probe: SpeechProbe

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var retryErrorMessage: String?
    @State private var deleteErrorMessage: String?
    @State private var retranscribeNotice: HootzRetranscriptionNotice?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date
            List {
                if let deleteErrorMessage {
                    Section {
                        Label(deleteErrorMessage, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(HootzStateTone.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    } header: {
                        Text("Delete")
                    }
                }

                if let retryErrorMessage {
                    Section {
                        Label(retryErrorMessage, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(HootzStateTone.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    } header: {
                        Text("Retry")
                    }
                }

                if let retranscribeNotice {
                    Section {
                        Label(
                            retranscribeNotice.message,
                            systemImage: retranscribeNotice.isFailure
                                ? "exclamationmark.triangle"
                                : "checkmark.circle"
                        )
                        .font(.footnote)
                        .foregroundStyle(retranscribeNotice.isFailure ? Color.red : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    } header: {
                        Text("Re-transcribe")
                    }
                }

                // U5: one line of measured coverage plus the catch-up control.
                // Shown only when something is actually queued; every number in
                // it is a sum of stored job fields and abstains on its own.
                let coverage = probe.transcriptionCatchUpCoverage()
                if let coverage = coverage {
                    Section {
                        Text(coverageLine(coverage))
                            .font(.subheadline.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(catchUpStateText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            if probe.catchUpPaused {
                                probe.resumeCatchUpNow()
                            } else {
                                probe.pauseCatchUp()
                            }
                        } label: {
                            Label(
                                probe.catchUpPaused ? "Resume catch-up now" : "Pause catch-up",
                                systemImage: probe.catchUpPaused ? "play.fill" : "pause.fill"
                            )
                            .font(.subheadline.weight(.semibold))
                        }
                        .accessibilityHint(catchUpStateText)
                    } header: {
                        Text("Catch-up")
                    } footer: {
                        Text("Keep Hootz open to catch up. Recording takes priority.")
                    }
                }

                let attention = probe.transcriptionJobs
                    .filter { $0.state == .failed }
                    .sorted { $0.createdAt < $1.createdAt }
                if !attention.isEmpty {
                    Section("Needs attention") {
                        ForEach(attention) { job in
                            jobRow(job, now: now)
                        }
                    }
                }

                let pending = probe.transcriptionJobs
                    .filter {
                        $0.state == .queued || $0.state == .claimed || $0.state == .awaitingRetry
                    }
                    .sorted { $0.createdAt < $1.createdAt }
                if !pending.isEmpty {
                    Section("Transcription") {
                        ForEach(pending) { job in
                            jobRow(job, now: now)
                        }
                    }
                }

                if attention.isEmpty && pending.isEmpty {
                    ContentUnavailableView {
                        Label("No transcription work", systemImage: "waveform.slash")
                    } description: {
                        Text("When transcription finishes, find the meeting in Library.")
                    }
                }
            }
        }
        .navigationTitle("Transcription")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // U5: the backlog's audio bytes come from the cached C7 snapshot
            // (attribute-only scan), refreshed once when the queue opens.
            await probe.refreshStorageAccounting()
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }

    @ViewBuilder
    private func jobRow(_ job: TranscriptionJob, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(HootzJobStatusText.jobTitle(job))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text(HootzJobStatusText.statusLine(
                    job,
                    isAppActive: scenePhase == .active,
                    isSchedulerRunning: probe.importSchedulerRunning,
                    isRecording: probe.recording,
                    isCatchUpPaused: probe.catchUpPaused
                ))
                .font(.caption.weight(.semibold))
                .foregroundStyle(statusTint(job))
            }

            if let progress = HootzJobStatusText.progressText(job) {
                let total = job.totalSampleCount ?? job.prepared?.totalFrames ?? 0
                if total > 0 {
                    ProgressView(
                        value: Double(min(max(job.sampleCursor, 0), total)),
                        total: Double(total)
                    )
                    .accessibilityLabel("Transcription progress")
                    .accessibilityValue(progress)
                }
                Text(progress)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else if job.state == .claimed {
                HStack(spacing: 8) {
                    ProgressView()
                        .accessibilityHidden(true)
                    Text(
                        job.prepared == nil && job.locator.kind == .importedAudio
                            ? "Preparing audio…"
                            : "Progress unknown yet"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    job.prepared == nil && job.locator.kind == .importedAudio
                        ? "Preparing audio, progress unknown"
                        : "Transcribing with \(job.engine.displayName), progress unknown"
                )
            }

            Text("\(HootzJobStatusText.waitingText(job, now: now)) · \(job.engine.displayName) · \(job.occurrenceDate.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // U5: show estimated processing time only with a measured rate and total.
            if let remaining = probe.transcriptionCatchUpEstimate(for: job) {
                Text("Est. \(HootzJobStatusText.shortDurationText(seconds: remaining)) of processing left")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            if let failure = job.failure {
                Text(failure.message)
                    .font(.footnote)
                    .foregroundStyle(job.state == .failed ? HootzStateTone.danger : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if job.state == .failed || job.state == .awaitingRetry {
                Button {
                    retry(job)
                } label: {
                    Label("Retry transcription", systemImage: "arrow.triangle.2.circlepath")
                        .font(.subheadline.weight(.semibold))
                }
                .accessibilityLabel("Retry transcription for \(HootzJobStatusText.jobTitle(job))")
            }

            retranscriptionMenu(job)
        }
        .padding(.vertical, 2)
        // Swipe left → red Delete. `allowsFullSwipe` makes a full swipe
        // delete directly; tapping the revealed button does the same. Only
        // pending jobs are eligible — completed rows keep Settings cleanup.
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if HootzJobStatusText.isDeletable(job) {
                Button(role: .destructive) {
                    delete(job)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .accessibilityLabel(
                    "Delete transcription for \(HootzJobStatusText.jobTitle(job))"
                )
            }
        }
        // Same destructive action as an explicit menu, so VoiceOver and
        // Switch Control can delete without performing a swipe.
        .contextMenu {
            if HootzJobStatusText.isDeletable(job) {
                Button(role: .destructive) {
                    delete(job)
                } label: {
                    Label("Delete transcription", systemImage: "trash")
                }
            }
        }
    }

    /// Re-transcribe this job's audio with another engine. Only shown while
    /// the job still has audio (a cheap read-only check); the service refuses
    /// with an explicit message if the audio disappeared meanwhile. Every
    /// engine is listed — including the row's current one, marked "(current)"
    /// so the choice is explicit rather than silently filtered.
    @ViewBuilder
    private func retranscriptionMenu(_ job: TranscriptionJob) -> some View {
        if probe.hasAudioForRetranscription(job.id) {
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
                Label(
                    "Re-transcribe with…",
                    systemImage: "arrow.triangle.2.circlepath.circle"
                )
                .font(.subheadline.weight(.semibold))
            }
            .accessibilityLabel(
                "Re-transcribe \(HootzJobStatusText.jobTitle(job)) with a different engine"
            )
        }
    }

    /// U5: the one-line coverage summary, e.g. "2 queued · est. 14 min to
    /// catch up · captured 37 of 96 min". "estimating…" appears whenever any
    /// remaining job lacks a measured rate; the captured pair and the byte
    /// figure each appear only when their inputs are complete.
    private func coverageLine(_ coverage: TranscriptionCatchUpCoverage) -> String {
        var parts = ["\(coverage.activeJobCount) queued"]
        if let wait = coverage.remainingProcessingSeconds {
            if wait <= 1 {
                parts.append(coverage.remainingAudioSeconds <= 1 ? "caught up" : "est. under a minute to catch up")
            } else {
                parts.append("est. \(HootzJobStatusText.shortDurationText(seconds: wait)) to catch up")
            }
        } else {
            parts.append("estimating…")
        }
        if let captured = coverage.capturedAudioSeconds,
           let total = coverage.totalAudioSeconds, total > 0 {
            parts.append(
                "captured \(HootzJobStatusText.audioSpanText(seconds: captured))"
                    + " of \(HootzJobStatusText.audioSpanText(seconds: total))"
            )
        }
        if let bytes = coverage.pendingBytes, bytes > 0 {
            parts.append("\(bytes.formatted(.byteCount(style: .file))) of audio")
        }
        return parts.joined(separator: " · ")
    }

    /// U5: plain-language reason for the current catch-up state. Precedence
    /// matches the scheduler's own gates, so the text never contradicts the
    /// control or the rows below it.
    private var catchUpStateText: String {
        if probe.catchUpPaused {
            return "Catch-up is paused. Queued work, progress and audio are kept; recording is unaffected."
        }
        if probe.recording {
            return "Recording now — catch-up resumes automatically when it stops."
        }
        if probe.catchUpActive {
            return "Catching up while Hootz is open."
        }
        if scenePhase != .active {
            return "Open Hootz to continue catch-up."
        }
        return "Catch-up is waiting to start. Resume it to work through the queue."
    }

    private func statusTint(_ job: TranscriptionJob) -> Color {
        switch job.state {
        case .failed:
            return HootzStateTone.danger
        case .claimed:
            return PopiStyle.jade
        case .completed:
            return PopiStyle.jade
        case .queued, .awaitingRetry, .cancelled:
            return PopiStyle.secondaryInk
        }
    }

    private func retry(_ job: TranscriptionJob) {
        do {
            _ = try probe.retryTranscriptionJob(job.id)
            retryErrorMessage = nil
        } catch {
            retryErrorMessage = error.localizedDescription
        }
    }

    /// Queues a NEW transcription of the same audio with `engine` — a second
    /// meeting, not a replacement: the original transcript and its meeting
    /// are left exactly as they are. Outcomes are surfaced in the
    /// "Re-transcribe" banner right above the list.
    private func retranscribe(_ job: TranscriptionJob, with engine: SpeechEngineKind) {
        let engineName = engine.displayName
        do {
            guard let newJob = try probe.retranscribeJob(job.id, engine: engine) else {
                retranscribeNotice = nil
                return
            }
            let message: String
            switch newJob.state {
            case .completed:
                message = "This audio was already re-transcribed with \(engineName) — nothing new was queued."
            case .failed, .cancelled:
                message = "A \(engineName) re-transcription of this audio already exists but needs attention; retry or delete it in the queue."
            case .queued, .claimed, .awaitingRetry:
                message = "A \(engineName) re-transcription of this same audio is already \(newJob.state == .claimed ? "running" : "queued"). "
                    + "When it finishes it appears as a separate meeting; the original transcript is unchanged."
            }
            retranscribeNotice = HootzRetranscriptionNotice(message: message, isFailure: false)
        } catch {
            retranscribeNotice = HootzRetranscriptionNotice(
                message: error.localizedDescription, isFailure: true
            )
        }
    }

    /// Deletes one pending job and its owned audio. The row disappears from
    /// the queue because the store drops it in the same single persist that
    /// precedes the directory removal. A refused delete (job still running)
    /// shows the service's explicit message.
    private func delete(_ job: TranscriptionJob) {
        do {
            let result = try probe.deleteTranscriptionJob(job.id)
            if let failure = result?.audioRemovalFailures.first {
                deleteErrorMessage =
                    "The job was deleted, but some audio could not be removed: \(failure)"
            } else {
                deleteErrorMessage = nil
            }
        } catch {
            deleteErrorMessage = error.localizedDescription
        }
    }
}

/// One re-transcription outcome shown in the queue's "Re-transcribe"
/// banner: either the explicit refusal/failure message or a plain
/// confirmation that a separate job was queued.
private struct HootzRetranscriptionNotice: Equatable {
    let message: String
    let isFailure: Bool
}

/// The capture phase, read straight from the shared controller. This is the
/// first fact on the Library (is this phone capturing audio?); the
/// transcription queue is a separate derivation and never substitutes for it.
///
/// Precedence mirrors the controller exactly:
/// storage → recording → cleanup → pending → idle/permissionDenied.
private enum HootzRecorderPhase: Equatable {
    case idle
    case recording
    case awaitingTranscription
    case needsCleanup
    case storageUnavailable
    /// C2: the last Start was refused because microphone permission was
    /// denied; the dock offers the Settings route instead of a dead start.
    case permissionDenied

    @MainActor
    init(probe: SpeechProbe) {
        if !probe.storageReady {
            self = .storageUnavailable
        } else if probe.recording {
            self = .recording
        } else if probe.needsAudioCleanup {
            self = .needsCleanup
        } else if probe.hasPendingRecording {
            self = .awaitingTranscription
        } else if probe.microphonePermissionDenied {
            self = .permissionDenied
        } else {
            self = .idle
        }
    }

    var title: String {
        switch self {
        case .idle: return "Ready to record"
        case .recording: return "Recording"
        case .awaitingTranscription: return "Audio ready to transcribe"
        case .needsCleanup: return "Cleanup needed"
        case .storageUnavailable: return "Local storage is unavailable"
        case .permissionDenied: return "Microphone access needed"
        }
    }

    var subtitle: String {
        switch self {
        case .idle:
            return "Get consent before recording."
        case .recording:
            return "Audio is held temporarily, then deleted after transcription"
        case .awaitingTranscription:
            return "Transcribe on-device, or delete the temporary audio."
        case .needsCleanup:
            return "Remove the leftover temporary audio to finish."
        case .storageUnavailable:
            return "Meeting storage could not be opened."
        case .permissionDenied:
            return "Allow microphone access in Settings, then start again."
        }
    }

    var icon: String {
        switch self {
        case .idle: return "record.circle"
        case .recording: return "mic.fill"
        case .awaitingTranscription: return "waveform"
        case .needsCleanup: return "trash"
        case .storageUnavailable: return "exclamationmark.triangle.fill"
        case .permissionDenied: return "mic.slash.fill"
        }
    }
}

// MARK: - Settings

/// Diagnostics home: runtime capability, speech assets, the offline model
/// smoke check, the manual original synthetic loader, and the upgrade marker
/// (same `@AppStorage` key as the Gate 0 probe so it survives app updates).
private struct HootzSettingsView: View {
    let probe: SpeechProbe
    var simulatorReport: String?
    /// Build 37: Apple Intelligence availability is re-read when the scene
    /// becomes active — the user may have just enabled it in iOS Settings.
    @Environment(\.scenePhase) private var scenePhase
    #if HOOTZ_PRIVACY
    let privacyGate: PrivacyGate
    let appLockEnabled: Bool
    let authenticating: Bool
    let authNotice: String?
    var onSetAppLock: (Bool) -> Void
    @Binding var siriAskEnabled: Bool
    #endif

    @AppStorage("gate0.upgradeMarker") private var savedMarker = ""
    @State private var draftMarker = ""
    @State private var syntheticIssue: String?
    @State private var engineSettings = SpeechEngineSettings.shared
    /// C7: cached storage accounting snapshot, refreshed on appear and after
    /// any audio-removal action (attribute-only scan, never file reads).
    @State private var storageReport: StorageAccountingReport?
    /// U1: readiness snapshot for all three engines, refreshed on appear,
    /// after downloads/verify/remove and when the engine changes.
    @State private var readiness: SpeechReadinessReport?
    /// Plain-language result of the last explicit verify/install action.
    @State private var readinessNote: String?
    /// R2: plain-language result of the last local answer-model action.
    @State private var qwenNote: String?
    /// Preview list for the "remove audio" sheet, recomputed on refresh.
    @State private var deletableAudioItems: [DeletableAudioItem] = []
    @State private var showingStorageCleanup = false
    /// Gate 2, U2 personal-vocabulary drafts and the last add/remove error.
    @State private var vocabularyAlias = ""
    @State private var vocabularyCanonical = ""
    @State private var vocabularyNote: String?
    /// Build 37: set synchronously when an Apple asset check starts. The
    /// shared controller refuses a second check while one is running, and a
    /// refused check used to fall through to "Checked: <previous result>" —
    /// a double tap could re-report an old result as a fresh verification.
    @State private var appleAssetCheckInFlight = false
    /// Build 37: `SystemLanguageModel` availability on this iPhone, for the
    /// answer-engine row. Refreshed on appear and on every scene activation.
    @State private var appleIntelligenceStatus = "Checking…"

    private let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion")
        as? String ?? "unknown"
    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
        as? String ?? "unknown"

    /// Gate for the downstream (evidence-first) orchestrator, on by default;
    /// mirrors `DownstreamService.isEnabled` through UserDefaults.
    private var downstreamEnabledBinding: Binding<Bool> {
        Binding(
            get: { DownstreamService.isEnabled },
            set: { DownstreamService.isEnabled = $0 }
        )
    }

    private var downstreamSection: some View {
        Section {
            Toggle("Evidence-first processing", isOn: downstreamEnabledBinding)
            Text("Scans transcripts for cited decisions, tasks, and changes before writing the summary. On by default; disable to fall back to whole-chunk summarization.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: { Text("Downstream orchestrator") }
    }

    var body: some View {
        Form {
            HootzPageHeader(
                kicker: "Preferences",
                title: "Settings",
                subtitle: "Manage recording, processing, and the data on this iPhone.",
                symbol: "gearshape"
            )
            .listRowBackground(Color.clear)

            privacySection
            recordingSection
            speechEngineSection
            answersSection
            recapSection
            vocabularySection
            storageSection
            siriSection

            Section("Library tools") {
                NavigationLink(value: MoreRoute.notes) { Label("Notes", systemImage: "note.text") }
                NavigationLink(value: MoreRoute.memories) { Label("Memories", systemImage: "sparkles") }
                #if HOOTZ_KNOWLEDGE_MAP
                NavigationLink(value: MoreRoute.map) {
                    Label("Map", systemImage: "point.3.connected.trianglepath.dotted")
                }
                #endif
            }

            Section {
                LabeledContent("Version", value: "\(version) (\(build))")
                NavigationLink("Beta tools") {
                    Form {
                        downstreamSection
                        diagnosticsSection
                        assetsSection
                        sampleDataSection
                        markerSection
                    }
                    .navigationTitle("Beta tools")
                }
            } header: { Text("About Hootz") }
        }
        .scrollContentBackground(.hidden)
        .background(PopiStyle.canvas)
        .task { engineSettings.refreshPolyglotModelState() }
        .task { engineSettings.refreshParakeetUltraModelState() }
        .task { engineSettings.refreshQwenModelState() }
        .task { _ = engineSettings.removeLegacy4BitModelIfPresent() }
        .task { await refreshStorage() }
        .task {
            // Build 37: a checkpoint left mid-test by an earlier process is
            // read before any test can start, so it is reported as
            // interrupted rather than silently replaced.
            engineSettings.loadPersistedSelfTestCheckpoint()
            refreshAppleIntelligenceStatus()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshAppleIntelligenceStatus() }
        }
        .onChange(of: engineSettings.engine) { _, _ in
            Task { await refreshReadiness() }
        }
        .onChange(of: engineSettings.polyglotModelState) { _, newState in
            // Progress ticks during a download would rescan the library on
            // every file; the section already renders live progress from the
            // state. Only terminal states need a fresh readiness snapshot.
            if case .downloading = newState { return }
            Task { await refreshReadiness() }
        }
        .onChange(of: engineSettings.parakeetUltraModelState) { _, newState in
            if case .downloading = newState { return }
            Task { await refreshReadiness() }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Recompute the C7 accounting snapshot (off-main attribute scan) and
    /// the "remove audio" preview list. Called on appear and after any
    /// removal so the numbers stay honest instead of cached-stale. U1 reuses
    /// the same snapshot for free space and model size.
    private func refreshStorage() async {
        deletableAudioItems = probe.deletableAudioItems()
        await refreshReadiness()
    }

    /// U1: rebuild the per-engine readiness snapshot and keep the C7 storage
    /// numbers in sync (the snapshot carries them).
    private func refreshReadiness() async {
        let snapshot = await probe.refreshSpeechReadiness()
        readiness = snapshot
        storageReport = snapshot.storage
    }

    /// Speech engine selection plus U1 readiness: Apple (per-language) or
    /// Polyglot-Lion (multilingual, downloaded on demand). Bindings are built
    /// by hand because `SpeechEngineSettings.engine` is read-only; writes go
    /// through `setEngine` so the choice persists in UserDefaults. The picker
    /// stays the single selector; readiness is added underneath, not as a
    /// second control surface.
    private var speechEngineSection: some View {
        Section {
            Picker("Speech engine", selection: engineBinding) {
                ForEach(SpeechEngineKind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }

            if engineSettings.engine.isApple {
                Picker("Language", selection: appleBinding) {
                    Text("English").tag(SpeechEngineKind.appleEnglish)
                    Text("Mandarin").tag(SpeechEngineKind.appleMandarin)
                }
            }

            Picker("Speaker turns backend", selection: diarizerEngineBinding) {
                ForEach(SpeakerDiarizerEngine.allCases) { backend in
                    Text(backend.displayName).tag(backend)
                }
            }

            Text(SpeechReadiness.recommendationText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(SpeechEngineKind.allCases) { kind in
                readinessRow(for: kind)
            }

            if engineSettings.engine == .polyglotLion {
                polyglotControls
            } else if engineSettings.engine == .parakeetUltra {
                parakeetControls
            } else {
                appleControls
            }

            if let readinessNote {
                Text(readinessNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Speech Engine")
        } footer: {
            Text("Recording, storage and search never need a model. Transcription "
                + "needs the selected engine's files. If they're missing, Hootz keeps "
                + "your audio, says exactly what is missing, and never switches to "
                + "Apple on its own.")
        }
    }

    /// One engine's readiness in plain language: state, device compatibility
    /// and on-disk size where known. Never a checkmark without evidence.
    private func readinessRow(for kind: SpeechEngineKind) -> some View {
        let item = displayedReadiness(for: kind)
        let isSelected = engineSettings.engine == kind
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(kind.displayName)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                if kind == SpeechReadiness.recommendedEngine {
                    Text("Recommended")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
                Spacer(minLength: 6)
                Text(item?.isReady == true ? "Ready" : "Not ready")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(item?.isReady == true ? PopiStyle.jade : HootzStateTone.warning)
            }

            if let item {
                Text(item.stateText)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                Text(item.compatibilityText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let size = item.sizeText {
                    Text(size)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let note = item.note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Checking…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// The snapshot's Polyglot entry is refreshed on terminal state changes
    /// only; while a download runs, mirror the live progress without another
    /// full storage scan.
    private func displayedReadiness(for kind: SpeechEngineKind) -> SpeechEngineReadiness? {
        guard let item = readiness?.readiness(for: kind) else { return nil }
        if kind == .polyglotLion,
           case .downloading(let progress) = engineSettings.polyglotModelState {
            return SpeechEngineReadiness(
                engine: kind,
                state: .downloading(progress: progress),
                compatibility: item.compatibility,
                installedBytes: nil,
                note: item.note
            )
        }
        if kind == .parakeetUltra,
           case .downloading(let progress) = engineSettings.parakeetUltraModelState {
            return SpeechEngineReadiness(
                engine: kind,
                state: .downloading(progress: progress),
                compatibility: item.compatibility,
                installedBytes: nil,
                note: item.note
            )
        }
        return item
    }

    /// Controls follow disk truth unless a download is running or the last
    /// attempt failed (so the retry button and its message stay visible).
    /// This keeps the buttons from contradicting the readiness row above.
    private var polyglotControlState: SpeechEngineSettings.PolyglotModelState {
        if case .downloading = engineSettings.polyglotModelState {
            return engineSettings.polyglotModelState
        }
        if PolyglotModel.isInstalled() { return .installed }
        if case .failed(let message) = engineSettings.polyglotModelState {
            return .failed(message)
        }
        return .notDownloaded
    }

    /// Existing Polyglot download controls, now labelled as pause/retry/remove
    /// with an explicit verify step. Nothing claims "installed" from memory.
    @ViewBuilder
    private var polyglotControls: some View {
        switch polyglotControlState {
        case .notDownloaded:
            Button {
                downloadPolyglot()
            } label: {
                Label(
                    "Download model (\(PolyglotModel.approximateDownloadBytes.formatted(.byteCount(style: .file))))",
                    systemImage: "square.and.arrow.down"
                )
            }
            Text("One download, verified file by file before Hootz uses it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Button {
                downloadPolyglot()
            } label: {
                Label("Retry download", systemImage: "arrow.clockwise")
            }
            Text(message)
                .font(.caption)
                .foregroundStyle(HootzStateTone.danger)
                .fixedSize(horizontal: false, vertical: true)
        case .downloading(let progress):
            ProgressView(value: progress)
            Text(
                "\(Int((min(max(progress, 0), 1) * 100).rounded(.down)))% downloaded · "
                    + "about \(PolyglotModel.approximateDownloadBytes.formatted(.byteCount(style: .file))) in total"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            Button {
                PolyglotModelDownloader.shared.cancel()
            } label: {
                Label("Stop download", systemImage: "pause.circle")
            }
            Text("Stopping discards the partial file. Download again to retry; nothing "
                + "is used until every file verifies.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .installed:
            Button {
                verifyPolyglotInstall()
            } label: {
                Label("Verify install", systemImage: "checkmark.seal")
            }
            Button(role: .destructive) {
                removePolyglotInstall()
            } label: {
                Label("Remove model from this iPhone", systemImage: "trash")
            }
        }
    }

    /// Controls for the Parakeet Ultra (FluidAudio ASR) engine, mirroring the
    /// Polyglot-Lion surface. Nothing claims "installed" from memory.
    private var parakeetControlState: SpeechEngineSettings.ParakeetUltraModelState {
        if case .downloading = engineSettings.parakeetUltraModelState {
            return engineSettings.parakeetUltraModelState
        }
        if SpeechEngineSettings.isParakeetUltraModelInstalled() { return .installed }
        if case .failed(let message) = engineSettings.parakeetUltraModelState {
            return .failed(message)
        }
        return .notDownloaded
    }

    @ViewBuilder
    private var parakeetControls: some View {
        switch parakeetControlState {
        case .notDownloaded:
            Button {
                downloadParakeetUltra()
            } label: {
                Label("Download model", systemImage: "square.and.arrow.down")
            }
            Text("One download, verified by FluidAudio before Hootz uses it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Button {
                downloadParakeetUltra()
            } label: {
                Label("Retry download", systemImage: "arrow.clockwise")
            }
            Text(message)
                .font(.caption)
                .foregroundStyle(HootzStateTone.danger)
                .fixedSize(horizontal: false, vertical: true)
        case .downloading(let progress):
            ProgressView(value: progress)
            Text("\(Int((min(max(progress, 0), 1) * 100).rounded(.down)))% downloaded")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                engineSettings.cancelParakeetUltraDownload()
            } label: {
                Label("Stop download", systemImage: "pause.circle")
            }
            Text("Stopping discards the partial download. Download again to retry; "
                + "nothing is used until the model verifies.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .installed:
            Button {
                verifyParakeetUltraInstall()
            } label: {
                Label("Verify install", systemImage: "checkmark.seal")
            }
            Button(role: .destructive) {
                removeParakeetUltraInstall()
            } label: {
                Label("Remove model from this iPhone", systemImage: "trash")
            }
        }
    }

    /// Apple's assets are owned by iOS: download the selected language once
    /// online, then re-check the catalog. Size is not reported by iOS, so the
    /// row says "not reported" rather than inventing a number.
    ///
    /// Build 37: both buttons share one in-flight guard, and a result is
    /// reported only for a check that really ran on this tap. The controller
    /// refuses a second check while one is running; that refusal used to fall
    /// through to "Checked: <previous result>", so a double tap could present
    /// an old result as a fresh verification.
    @ViewBuilder
    private var appleControls: some View {
        Button {
            checkAppleAssets(install: true)
        } label: {
            Label("Download Apple speech files for this language", systemImage: "square.and.arrow.down")
        }
        .disabled(probe.busy || probe.recording || appleAssetCheckInFlight)

        Button {
            checkAppleAssets(install: false)
        } label: {
            Label(appleAssetCheckInFlight ? "Checking Apple speech files…" : "Verify assets",
                  systemImage: "checkmark.seal")
        }
        .disabled(probe.busy || probe.recording || appleAssetCheckInFlight)

        Text("Apple downloads these once while online. iOS manages that storage "
            + "itself, so Hootz can't report the asset size and doesn't remove them.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var engineBinding: Binding<SpeechEngineKind> {
        Binding(
            get: { engineSettings.engine },
            set: { engineSettings.setEngine($0) }
        )
    }

    private var diarizerEngineBinding: Binding<SpeakerDiarizerEngine> {
        Binding(
            get: { engineSettings.diarizerEngine },
            set: { engineSettings.diarizerEngine = $0 }
        )
    }

    /// Apple's recognizer is per-language, so the language picker edits the
    /// same underlying engine choice.
    private var appleBinding: Binding<SpeechEngineKind> {
        Binding(
            get: { engineSettings.engine },
            set: { engineSettings.setEngine($0) }
        )
    }

    private func downloadPolyglot() {
        readinessNote = nil
        Task {
            await PolyglotModelDownloader.shared.download()
            await refreshStorage()
        }
    }

    private func verifyPolyglotInstall() {
        let installed = engineSettings.verifyPolyglotModel()
        // Build 37: the note says exactly what was checked — the marker and
        // file sizes — and what was not: this check never re-hashes contents.
        readinessNote = installed
            ? "Checked: the revision marker and all \(PolyglotModel.manifest.count) file sizes match "
                + "the pinned release. Contents were checksum-verified when the model was "
                + "downloaded; this check does not re-hash them."
            : "Verify failed: model files are missing or the wrong size. Remove the model, then download again."
        Task { await refreshReadiness() }
    }

    private func removePolyglotInstall() {
        let removed = engineSettings.removePolyglotModel()
        readinessNote = removed
            ? "Model removed. Recording and search still work; Polyglot-Lion "
                + "transcription waits until it is downloaded again."
            : "No model files were found to remove."
        Task { await refreshReadiness() }
    }

    private func downloadParakeetUltra() {
        readinessNote = nil
        Task {
            await engineSettings.downloadParakeetUltraModel()
            await refreshStorage()
        }
    }

    private func verifyParakeetUltraInstall() {
        Task {
            let installed = await engineSettings.verifyParakeetUltraModel()
            readinessNote = installed
                ? "Checked: FluidAudio verified every Parakeet Ultra model component on this iPhone."
                : "Verify failed: model files are missing or the wrong size. Remove the model, then download again."
            await refreshReadiness()
        }
    }

    private func removeParakeetUltraInstall() {
        let removed = engineSettings.removeParakeetUltraModel()
        readinessNote = removed
            ? "Model removed. Recording and search still work; Parakeet Ultra "
                + "transcription waits until it is downloaded again."
            : "No model files were found to remove."
        Task { await refreshReadiness() }
    }

    /// One Apple asset action. `install` downloads whatever is missing before
    /// the catalog check; otherwise the catalog is only read.
    ///
    /// The controller's own refusal conditions (`busy`, `recording`) are
    /// tested immediately before the call, with no suspension in between, so
    /// "Checked" below can only ever describe a check that actually ran.
    private func checkAppleAssets(install: Bool) {
        guard !appleAssetCheckInFlight else { return }
        readinessNote = nil
        appleAssetCheckInFlight = true
        Task { @MainActor in
            defer { appleAssetCheckInFlight = false }
            guard !probe.busy, !probe.recording else {
                readinessNote = "Skipped: a recording or transcription is in progress. Try again when it finishes."
                return
            }
            await probe.checkAssets(install: install)
            await refreshReadiness()
            if let last = probe.assets.last {
                readinessNote = install ? last : "Checked: \(last)"
            } else {
                readinessNote = "Nothing to check: the selected speech engine has no Apple language."
            }
        }
    }

    private var privacySection: some View {
        Section {
            #if HOOTZ_PRIVACY
            Toggle("App lock", isOn: Binding(
                get: { appLockEnabled },
                set: onSetAppLock
            ))
            .disabled(authenticating)
            NavigationLink("Backup and restore") {
                LibraryTransferView(probe: probe, privacyGate: privacyGate)
            }
            if let authNotice {
                Text(authNotice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            #endif
            HootzPrivacyRow(
                icon: "lock.shield",
                title: "On-device by design",
                message: "Recording, transcription, search, and answers (Apple Intelligence or a local model) run on this iPhone. No account or in-app telemetry."
            )
            HootzPrivacyRow(
                icon: "trash",
                title: "Manage saved audio",
                message: "See what’s kept or remove unneeded audio in Storage."
            )
            HootzPrivacyRow(
                icon: "person.2",
                title: "Ask before recording",
                message: "Follow applicable consent and workplace rules."
            )
        } header: {
            Text("Privacy")
        }
    }

    /// Build 37 "On-device intelligence": which on-device engine answers
    /// (Apple Intelligence by default, a local model as the explicit
    /// alternative — never Private Cloud Compute on either side), Apple
    /// Intelligence's availability on this iPhone, every local model choice
    /// (Qwen3 1.7B/4B, Qwen3.5 2B, Gemma 4 E2B — named by the weights'
    /// `displayName`) with three distinct claims — Installed (exact file
    /// sizes), Verified (checksums matched this session) and a real self-test
    /// — and the "Test selected model" control.
    private var answersSection: some View {
        Section {
            answerEnginePicker

            LabeledContent("Apple Intelligence", value: appleIntelligenceStatus)
            if appleIntelligenceStatus.hasPrefix("Unavailable") {
                Text("Ask and summaries can use a local model instead: choose it above and download a model below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if QwenAskSupport.includedInBuild {
                Picker("Local model", selection: qwenSelectionBinding) {
                    ForEach(QwenAskWeights.allCases, id: \.self) { size in
                        // Plain String first: a ternary mixing an interpolated
                        // and a plain branch is needlessly hard for the type
                        // checker.
                        let optionTitle: String = size == .small
                            ? "\(size.displayName) (default)"
                            : size.displayName
                        Text(optionTitle).tag(size)
                    }
                }
                .disabled(engineSettings.qwenDownloadInProgress
                          || engineSettings.qwenVerificationInProgress
                          || engineSettings.qwenRemovalInProgress
                          || engineSettings.selfTestInProgress)

                // One measured line per model, so every size is visible
                // whichever one is selected. Byte totals come from the
                // off-main disk measurement; nothing here touches the
                // filesystem.
                ForEach(QwenAskWeights.allCases, id: \.self) { size in
                    LabeledContent(size.displayName, value: qwenSizeSummary(size))
                }

                qwenModelControls
            } else {
                Text("Local models aren't included in this build. Search and Key points still work.")
                    .foregroundStyle(.secondary)
            }

            selfTestControls

            if let qwenNote {
                Text(qwenNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("On-device intelligence")
        } footer: {
            Text("Ask and summaries run offline after the model downloads. Search works without it. "
                + "Both engines run on this iPhone; nothing is sent to Private Cloud Compute.")
        }
    }

    /// The answer-engine choice, persisted in
    /// `SpeechEngineSettings.prefersAppleIntelligence` (default: Apple
    /// Intelligence). Written through the hand-built binding because the
    /// setting, like the speech engine, persists in UserDefaults.
    @ViewBuilder
    private var answerEnginePicker: some View {
        if QwenAskSupport.includedInBuild {
            Picker("Answers and summaries use", selection: answerEngineBinding) {
                Text("Apple Intelligence (on device)").tag(true)
                Text("\(engineSettings.qwenSelection.displayName) (on device)").tag(false)
            }
        } else {
            LabeledContent(
                "Answers and summaries use",
                value: engineSettings.prefersAppleIntelligence
                    ? "Apple Intelligence (on device)"
                    : "Local model (not included in this build)"
            )
        }
    }

    private var answerEngineBinding: Binding<Bool> {
        Binding(
            get: { engineSettings.prefersAppleIntelligence },
            set: { engineSettings.setPrefersAppleIntelligence($0) }
        )
    }

    private var qwenSelectionBinding: Binding<QwenAskWeights> {
        Binding(
            get: { engineSettings.qwenSelection },
            set: {
                engineSettings.qwenSelection = $0
                qwenNote = nil
            }
        )
    }

    /// Build 37: `SystemLanguageModel` availability for the answer-engine row.
    /// `SystemLanguageModel.default` only — never Private Cloud Compute.
    private func refreshAppleIntelligenceStatus() {
        #if os(iOS) && canImport(FoundationModels)
        if let reason = AppleIntelligenceSelfTest.unavailableReason() {
            appleIntelligenceStatus = "Unavailable — \(reason)"
        } else {
            appleIntelligenceStatus = "Available on this iPhone"
        }
        #else
        appleIntelligenceStatus = "Not included in this build"
        #endif
    }

    /// Build 37: the three local-model claims, kept apart on purpose.
    ///
    ///   * `.installed`  — every pinned file is present at its exact size.
    ///   * `.verified`   — those files hashed to their pinned digests in this
    ///                    session (a download's trailing check or "Verify install").
    ///   * `.integrityFailed` — a hash did not match; the loader refuses the files.
    ///
    /// All of it is read from the off-main disk measurement cached in
    /// `SpeechEngineSettings`; nothing is stat'ed during a render.
    private enum QwenControlState: Equatable {
        case checking
        case downloading(Double)
        case integrityFailed
        case incomplete
        case missing
        case installed
        case verified
    }

    private var qwenControlState: QwenControlState {
        if case .downloading(let progress) = engineSettings.qwenModelState {
            return .downloading(progress)
        }
        guard let status = engineSettings.qwenInstallStatus[engineSettings.qwenSelection] else {
            return .checking
        }
        if status.verificationFailed { return .integrityFailed }
        if status.filesPresent { return isQwenVerified(status.weights) ? .verified : .installed }
        if status.hasCachedFiles { return .incomplete }
        return .missing
    }

    /// Session-only by design: a "verified" that outlived the process could
    /// describe files that have since changed.
    private func isQwenVerified(_ weights: QwenAskWeights) -> Bool {
        guard let record = engineSettings.qwenLastVerification, record.weights == weights else {
            return false
        }
        return engineSettings.qwenInstallStatus[weights]?.isInstalled == true
    }

    private func qwenSizeSummary(_ size: QwenAskWeights) -> String {
        guard let status = engineSettings.qwenInstallStatus[size] else { return "Checking…" }
        let bytes = status.cacheDirectoryBytes ?? status.requiredFileBytes
        var parts: [String]
        if status.verificationFailed {
            parts = ["Checksum mismatch"]
        } else if status.filesPresent {
            parts = [isQwenVerified(size) ? "Verified this session" : "Installed"]
        } else if bytes > 0 {
            parts = ["Partially downloaded"]
        } else {
            parts = [
                "Not downloaded · about \(size.approximateDownloadBytes.formatted(.byteCount(style: .file)))"
            ]
        }
        if bytes > 0 {
            parts.append("\(bytes.formatted(.byteCount(style: .file))) on this iPhone")
        }
        return parts.joined(separator: " · ")
    }

    /// Controls follow the measured disk picture above, never an in-memory
    /// flag, so the buttons can never contradict the status lines.
    @ViewBuilder
    private var qwenModelControls: some View {
        let selection = engineSettings.qwenSelection
        let status = engineSettings.qwenInstallStatus[selection]
        let downloadFailure: String? = {
            if case .failed(let message) = engineSettings.qwenModelState { return message }
            return nil
        }()

        switch qwenControlState {
        case .checking:
            Text("Checking this iPhone for model files…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .downloading(let progress):
            ProgressView(value: progress)
            // Built as a plain String first: a ternary mixing an interpolated
            // and a plain literal is needlessly hard for the type checker.
            let progressText: String = progress >= 0.99
                ? "Downloaded — checking every file's checksum…"
                : percentText(progress) + " downloaded"
            Text(progressText)
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                QwenAskModelDownloader.shared.cancel()
            } label: {
                Label("Stop download", systemImage: "pause.circle")
            }
            Text("Stopping keeps the files that finished downloading. Download again to continue from them.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .integrityFailed:
            Text("A file doesn't match its checksum, so Hootz won't load this model. "
                + "A retry would reuse the kept file — remove the model, then download it again.")
                .font(.caption)
                .foregroundStyle(HootzStateTone.danger)
                .fixedSize(horizontal: false, vertical: true)
        case .missing, .incomplete:
            // Same care as above: the title is a String, not a literal
            // ternary with an interpolated branch.
            let downloadTitle: String = qwenControlState == .incomplete
                ? "Resume download"
                : "Download model (about \(selection.approximateDownloadBytes.formatted(.byteCount(style: .file))))"
            Button {
                downloadQwenModel()
            } label: {
                Label(downloadTitle, systemImage: "square.and.arrow.down")
            }
            Text(qwenDownloadExplanation(status))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let downloadFailure {
                Text(downloadFailure)
                    .font(.caption)
                    .foregroundStyle(HootzStateTone.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .installed, .verified:
            Text(qwenInstallExplanation(status))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                verifyQwenModel()
            } label: {
                Label(engineSettings.qwenVerificationInProgress
                      ? "Checking every file's checksum…"
                      : "Verify install",
                      systemImage: "checkmark.seal")
            }
            .disabled(engineSettings.qwenVerificationInProgress)
        }

        if !engineSettings.qwenDownloadInProgress, status?.hasCachedFiles == true {
            Button(role: .destructive) {
                removeQwenModel()
            } label: {
                Label(engineSettings.qwenRemovalInProgress
                      ? "Removing model…"
                      : "Remove selected model",
                      systemImage: "trash")
            }
            .disabled(engineSettings.qwenVerificationInProgress
                      || engineSettings.qwenRemovalInProgress
                      || engineSettings.selfTestInProgress)
        }
    }

    /// What a download will do, from what is already on disk: a first
    /// download, or a continuation that reuses the files already present.
    private func qwenDownloadExplanation(_ status: QwenAskInstallStatus?) -> String {
        if let kept = status?.cacheDirectoryBytes, kept > 0 {
            return "Continuing: the \(kept.formatted(.byteCount(style: .file))) already on this iPhone are "
                + "kept and only the missing files are downloaded."
        }
        return "One download, kept in Hootz's own storage until you remove it. Nothing downloads on its own."
    }

    /// "Installed" and "Verified" say different things and are worded so.
    private func qwenInstallExplanation(_ status: QwenAskInstallStatus?) -> String {
        if let record = engineSettings.qwenLastVerification,
           record.weights == engineSettings.qwenSelection,
           let milliseconds = record.milliseconds {
            return "Verified: all \(status?.requiredFileCount ?? 0) pinned files matched their SHA-256 "
                + "checksums (\(Self.durationText(milliseconds) ?? "under a second"))."
        }
        let size = status?.cacheDirectoryBytes ?? status?.requiredFileBytes ?? 0
        return "Installed: all \(status?.requiredFileCount ?? 0) pinned files are present at their exact "
            + "expected sizes"
            + (size > 0 ? " (\(size.formatted(.byteCount(style: .file))) on this iPhone)" : "")
            + ". Contents were checksum-verified at download; Verify install repeats that check now."
    }

    private func downloadQwenModel() {
        guard !engineSettings.qwenDownloadInProgress, !engineSettings.qwenVerificationInProgress,
              !engineSettings.qwenRemovalInProgress else { return }
        let selection = engineSettings.qwenSelection
        qwenNote = nil
        engineSettings.setQwenModelState(.downloading(0))
        Task { @MainActor in
            do {
                try await QwenAskModelDownloader.shared.download(selection) { fraction in
                    engineSettings.setQwenModelState(.downloading(fraction))
                }
                // The downloader hashes every file before returning — but a
                // call it ignored because another download owned it returns
                // just as quietly. So "installed" is claimed only from what is
                // measured on disk now, never from the call having returned.
                await engineSettings.refreshQwenInstallStatus(keepingFailureMessage: true)
                if engineSettings.qwenInstallStatus[selection]?.isInstalled == true {
                    engineSettings.noteQwenFilesVerified(selection, milliseconds: nil)
                    engineSettings.setQwenModelState(.installed)
                    qwenNote = "\(selection.displayName) downloaded. Every file matched its checksum."
                } else {
                    let message = "The download ended but the files on this iPhone are incomplete. "
                        + "Download again; finished files are kept."
                    engineSettings.setQwenModelState(.failed(message))
                    qwenNote = message
                }
            } catch {
                let message = qwenDownloadFailureText(error)
                engineSettings.setQwenModelState(.failed(message))
                qwenNote = message
                await engineSettings.refreshQwenInstallStatus(keepingFailureMessage: true)
            }
            await refreshStorage()
        }
    }

    /// Build 37: a failed download says what happened and what a retry will
    /// do — in particular that a retry reuses finished files, so a checksum
    /// mismatch needs a removal first.
    private func qwenDownloadFailureText(_ error: Error) -> String {
        let stopped = "Download stopped. Files that finished downloading are kept; download again to continue."
        if error is CancellationError { return stopped }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return stopped }
            return "Couldn't reach Hugging Face (\(urlError.localizedDescription)). Nothing was installed. "
                + "Check the connection and try again; finished files are kept."
        }
        if let qwenError = error as? QwenAskError {
            switch qwenError {
            case .integrityMismatch:
                return "A downloaded file didn't match its checksum, so Hootz won't use it. "
                    + "A retry keeps that same file — remove the model, then download it again."
            case .incompleteDownload:
                return "The download didn't finish: some files are missing. "
                    + "Download again; finished files are kept."
            default:
                break
            }
        }
        return "Download stopped: \(error.localizedDescription)"
    }

    /// Build 37: the outcome comes back from `SpeechEngineSettings`, which
    /// coalesces a second tap into the check already running. The note is
    /// written only when a real verdict exists — never because a call
    /// returned early.
    private func verifyQwenModel() {
        qwenNote = nil
        Task { @MainActor in
            qwenNote = qwenVerificationNote(await engineSettings.verifyQwenModel())
        }
    }

    private func qwenVerificationNote(_ outcome: QwenVerificationOutcome) -> String {
        switch outcome {
        case .verified(let weights):
            return "Verified: all files of \(weights.displayName) match their pinned SHA-256 checksums."
        case .incomplete(let weights):
            return "Verify failed: files of \(weights.displayName) are missing or not the expected "
                + "size, so nothing was hashed. Download again; finished files are kept."
        case .integrityMismatch(let weights):
            return "Verify failed: a file of \(weights.displayName) doesn't match its checksum. "
                + "Hootz won't load it until you remove the model and download it again."
        case .failed(let weights, let cancelled):
            return cancelled
                ? "Check cancelled."
                : "Couldn't finish checking \(weights.displayName): a file couldn't be read. Try again."
        case .skippedDownloadInProgress:
            return "Verify skipped: a download is in progress."
        }
    }

    private func removeQwenModel() {
        qwenNote = nil
        Task { @MainActor in
            do {
                switch try await engineSettings.removeQwenModel() {
                case .removed(let weights, let bytes):
                    qwenNote = "\(weights.displayName) removed"
                        + (bytes > 0 ? " (\(bytes.formatted(.byteCount(style: .file))) freed)" : "")
                        + ". Search and Key points still work."
                case .nothingToRemove:
                    qwenNote = "No model files were found to remove."
                case .busy:
                    qwenNote = "Couldn't remove: a download or check is in progress. Try again when it finishes."
                }
            } catch {
                qwenNote = "Could not remove the model: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Build 37: model self-test

    /// "Test selected model": one content-free synthetic request on the engine
    /// chosen above. While it runs the current stage is shown live; when it is
    /// not running, the last checkpoint is summarised — including one left
    /// unfinished by a process that died mid-test.
    @ViewBuilder
    private var selfTestControls: some View {
        let inProgress = engineSettings.selfTestInProgress
        HStack(spacing: 12) {
            Button {
                engineSettings.startSelfTest()
            } label: {
                Label("Test selected model", systemImage: "stethoscope")
            }
            .disabled(!canStartSelfTest)
            if inProgress {
                Button("Cancel", role: .cancel) {
                    engineSettings.cancelSelfTest()
                }
            }
        }

        if inProgress, let checkpoint = engineSettings.selfTestCheckpoint {
            selfTestProgress(checkpoint)
        } else if let checkpoint = engineSettings.selfTestCheckpoint,
                  let summary = selfTestSummary(checkpoint) {
            Text(summary)
                .font(.caption)
                .foregroundStyle(checkpoint.isInterrupted || checkpoint.stage == .failed
                                 ? HootzStateTone.danger : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        Text("Sends one tiny made-up request on this iPhone with the engine selected above. "
            + "It never reads a recording, transcript or note, and only the stage and timings "
            + "are remembered — never the reply.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// A local model shares the phone's memory with transcription, so its test waits
    /// for a recording or transcription to finish; Apple Intelligence does
    /// not, and can be tested while they run.
    private var canStartSelfTest: Bool {
        let busy = engineSettings.selfTestInProgress
            || engineSettings.qwenDownloadInProgress
            || engineSettings.qwenVerificationInProgress
            || engineSettings.qwenRemovalInProgress
        if engineSettings.selfTestEngine == .qwen3 {
            return !busy && !probe.recording && !probe.busy
        }
        return !busy
    }

    @ViewBuilder
    private func selfTestProgress(_ checkpoint: ModelSelfTestCheckpoint) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let sinceStage = max(0, context.date.timeIntervalSince(checkpoint.stageUpdatedAt))
            switch checkpoint.stage {
            case .started:
                ProgressView()
                Text("Starting the test…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .waitingForLease:
                ProgressView()
                Text("Waiting for transcription to release memory… \(Int(sinceStage)) s")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .loadingWeights:
                ProgressView(value: engineSettings.selfTestLoadProgress)
                Text("Loading the model's weights… \(percentText(engineSettings.selfTestLoadProgress)) · \(Int(sinceStage)) s")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .loaded, .responding:
                let loadedSuffix = Self.durationText(checkpoint.loadMilliseconds).map { " in \($0)" } ?? ""
                let waitingText = checkpoint.engine == .qwen3
                    ? "Weights loaded\(loadedSuffix). Waiting for the test reply… \(Int(sinceStage)) s"
                    : "Waiting for Apple Intelligence to reply… \(Int(sinceStage)) s"
                Text(waitingText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .passed, .failed:
                EmptyView()
            }
        }
    }

    /// nil while no useful statement can be made (no checkpoint, or the very
    /// first instants of one).
    private func selfTestSummary(_ checkpoint: ModelSelfTestCheckpoint) -> String? {
        let name = selfTestName(checkpoint)
        let when = checkpoint.stageUpdatedAt.formatted(date: .abbreviated, time: .shortened)

        if checkpoint.isInterrupted {
            // Only reachable from a checkpoint left by an earlier process: a
            // running test is shown live above instead.
            let elapsed = max(0, checkpoint.stageUpdatedAt.timeIntervalSince(checkpoint.startedAt))
            var text = "The last test of \(name) didn't finish: Hootz stopped while "
                + interruptedStageText(checkpoint.stage)
                + ", at least \(Int(elapsed)) s after the test started."
            if checkpoint.engine == .qwen3, checkpoint.stage == .loadingWeights {
                text += " If that repeats, this model may not fit in this iPhone's memory; try the smaller size."
            }
            return text
        }

        let load = Self.durationText(checkpoint.loadMilliseconds).map { "loaded in \($0)" }
        let reply = Self.durationText(checkpoint.responseMilliseconds).map { "replied in \($0)" }
        switch checkpoint.stage {
        case .passed:
            let facts = [load, reply].compactMap { $0 }.joined(separator: " and ")
            return "Last test passed: \(name) \(facts.isEmpty ? "answered" : facts) (\(when))."
        case .failed:
            var text = "Last test failed — \(failureText(checkpoint.failure)) (\(name), \(when))."
            if let load {
                text += " The weights had \(load) before it failed."
            }
            return text
        case .started, .waitingForLease, .loadingWeights, .loaded, .responding:
            return nil
        }
    }

    /// Checkpoints store `QwenAskWeights.rawValue` in `modelName` (retained
    /// unchanged so older checkpoints keep decoding); the display name comes
    /// from the enum, falling back to the legacy "Qwen3 <raw>" wording for a
    /// stored value this build doesn't know.
    private func selfTestName(_ checkpoint: ModelSelfTestCheckpoint) -> String {
        guard checkpoint.engine == .qwen3 else { return "Apple Intelligence" }
        if let weights = QwenAskWeights(rawValue: checkpoint.modelName) {
            return weights.displayName
        }
        return "Qwen3 \(checkpoint.modelName)"
    }

    private func interruptedStageText(_ stage: ModelSelfTestStage) -> String {
        switch stage {
        case .started: "it was starting"
        case .waitingForLease: "waiting for transcription to release memory"
        case .loadingWeights: "it was loading the model's weights"
        case .loaded: "it had just loaded the model's weights"
        case .responding: "it was waiting for the model's reply"
        case .passed, .failed: "it was finishing"
        }
    }

    private func failureText(_ failure: ModelSelfTestFailure?) -> String {
        switch failure {
        case .appleIntelligenceUnavailable?: "Apple Intelligence isn't available on this iPhone"
        case .unsupportedBuild?: "this engine isn't included in this build"
        case .modelNotDownloaded?: "the model's files aren't downloaded"
        case .loadFailed?: "the model didn't finish loading"
        case .responseFailed?: "the model loaded, but the request failed"
        case .emptyResponse?: "the model loaded, but returned no text"
        case .cancelled?: "the test was cancelled"
        case nil: "the test stopped"
        }
    }

    private func percentText(_ fraction: Double) -> String {
        "\(Int((min(max(fraction, 0), 1) * 100).rounded(.down)))%"
    }

    /// "8.2 s" below a minute, then "1 m 05 s".
    private static func durationText(_ milliseconds: Int64?) -> String? {
        guard let milliseconds, milliseconds >= 0 else { return nil }
        let tenths = Int((milliseconds + 50) / 100)
        if tenths < 600 { return "\(tenths / 10).\(tenths % 10) s" }
        let totalSeconds = Int((milliseconds + 500) / 1000)
        let seconds = totalSeconds % 60
        return "\(totalSeconds / 60) m " + (seconds < 10 ? "0" : "") + String(seconds) + " s"
    }

    /// M5 controls: the summary language the founder wants, how much the
    /// persisted recap says, whether it lists action items, and a stored-only
    /// notification preference. Nothing here changes the transcript, and the
    /// notification toggle never puts meeting content on the lock screen.
    private var recapSection: some View {
        Section {
            Picker("Summary language", selection: summaryLanguageBinding) {
                ForEach(SummaryLanguagePreference.allCases) { preference in
                    Text(preference.displayName).tag(preference)
                }
            }
            Picker("Recap length", selection: recapLengthBinding) {
                ForEach(DayRecapLength.allCases) { length in
                    Text(length.displayName).tag(length)
                }
            }

            Toggle("Include action items in recap", isOn: includeActionItemsBinding)

            Toggle("Private notifications", isOn: privateNotificationsBinding)
            Text("Preference saved; notifications are not sent in this build.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text("Daily recap")
        }
    }

    private var summaryLanguageBinding: Binding<SummaryLanguagePreference> {
        Binding(
            get: { probe.summaryLanguage },
            set: { probe.summaryLanguage = $0 }
        )
    }

    private var recapLengthBinding: Binding<DayRecapLength> {
        Binding(
            get: { probe.recapPreferences.length },
            set: { preferences in
                var updated = probe.recapPreferences
                updated.length = preferences
                probe.recapPreferences = updated
            }
        )
    }

    private var includeActionItemsBinding: Binding<Bool> {
        Binding(
            get: { probe.recapPreferences.includeActionItems },
            set: { included in
                var updated = probe.recapPreferences
                updated.includeActionItems = included
                probe.recapPreferences = updated
            }
        )
    }

    private var privateNotificationsBinding: Binding<Bool> {
        Binding(
            get: { probe.recapPreferences.privateNotifications },
            set: { enabled in
                var updated = probe.recapPreferences
                updated.privateNotifications = enabled
                probe.recapPreferences = updated
            }
        )
    }

    /// C2 optional recording timer. OFF by default: capture no longer stops
    /// at an arbitrary limit. An older build's explicitly chosen limit is
    /// preserved (timer armed with those minutes); the minutes stepper only
    /// applies while the timer is on.
    private var recordingSection: some View {
        Section {
            Toggle("Auto-stop timer", isOn: recordingTimerBinding)
            Stepper(value: recordingLimitBinding, in: 1...120) {
                LabeledContent("Stops after", value: recordingLimitText)
            }
            .disabled(!probe.recordingTimerEnabled)
        } header: {
            Text("Recording")
        } footer: {
            Text("Recording continues until you finish unless you set a timer.")
        }
    }

    private var recordingTimerBinding: Binding<Bool> {
        Binding(
            get: { probe.recordingTimerEnabled },
            set: { probe.recordingTimerEnabled = $0 }
        )
    }

    private var recordingLimitBinding: Binding<Int> {
        Binding(
            get: { probe.recordingLimitMinutes },
            set: { probe.recordingLimitMinutes = $0 }
        )
    }

    private var recordingLimitText: String {
        let minutes = probe.recordingLimitMinutes
        return "\(minutes) \(minutes == 1 ? "minute" : "minutes")"
    }

    /// Gate 2, U2 personal vocabulary: the founder's own terms and the
    /// spellings they consider correct. Search-only and fully offline — an
    /// entry widens what Search matches (alias ↔ preferred spelling, case-
    /// insensitive); it never rewrites a saved transcript or note, never
    /// starts a transcription, and never changes a citation.
    private var vocabularySection: some View {
        Section {
            if probe.personalVocabulary.isEmpty {
                Text("No personal terms yet.")
                    .foregroundStyle(.secondary)
            }
            ForEach(probe.personalVocabulary) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.alias)
                            .font(.subheadline.weight(.semibold))
                        Text(entry.isPlainTerm ? "Extra term" : "also matches “\(entry.canonical)”")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button(role: .destructive) {
                        do {
                            try probe.removeVocabularyEntry(entry)
                            vocabularyNote = nil
                        } catch {
                            vocabularyNote = error.localizedDescription
                        }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(entry.alias)")
                }
            }

            TextField("Word or phrase you say", text: $vocabularyAlias)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Preferred spelling (optional)", text: $vocabularyCanonical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button {
                do {
                    try probe.setVocabularyEntry(
                        alias: vocabularyAlias,
                        canonical: vocabularyCanonical
                    )
                    vocabularyAlias = ""
                    vocabularyCanonical = ""
                    vocabularyNote = nil
                } catch {
                    vocabularyNote = error.localizedDescription
                }
            } label: {
                Label("Add to vocabulary", systemImage: "plus.circle")
            }
            .disabled(vocabularyAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if let vocabularyNote {
                Text(vocabularyNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Personal vocabulary")
        } footer: {
            Text("Search-only and stored on this iPhone. Add a name, product, or "
                + "phrase as you say it, plus the spelling you prefer: Search then "
                + "finds either form, in any case. Saved transcripts and notes are "
                + "never rewritten, and nothing is sent anywhere.")
        }
    }

    /// C7 storage & retention: bytes by category (attribute-only), both
    /// volume capacities, the remaining-recording-time estimate at the
    /// 16 kHz mono Int16 rate minus the safety reserve, the early-warning
    /// line once free space falls below the reserve, and the explicit
    /// "remove audio for completed transcriptions" action. Failed/queued
    /// work and legacy probe files are never offered for deletion here.
    private var storageSection: some View {
        Section {
            LabeledContent("Recording audio", value: storageBytesText(storageReport?.capturePartsTotalBytes))
            LabeledContent("Imported audio", value: importedAudioText)
            LabeledContent("Legacy recording", value: storageBytesText(storageReport?.legacyCAFBytes))
            LabeledContent("Library database", value: storageBytesText(storageReport?.librarySQLiteBytes))
            LabeledContent("Speech model", value: modelStorageText)
            // Build 37: the C7 "Speech model" figure covers Polyglot-Lion only.
            // Every local answer model lives in its own cache and is listed
            // by its display name from the same off-main measurement the
            // intelligence section uses.
            ForEach(QwenAskWeights.allCases, id: \.self) { size in
                LabeledContent("Answer model · \(size.displayName)", value: answerModelBytesText(size))
            }
            LabeledContent("Free space", value: freeSpaceText)
            LabeledContent("Recording time left", value: storageReport?.estimatedRemainingRecordingText ?? "—")

            if let warning = storageReport?.earlyWarningText {
                Label {
                    Text(warning)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.footnote)
                .foregroundStyle(.orange)
            }

            if let report = storageReport, report.hasScanErrors {
                ForEach(report.errors, id: \.self) { line in
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !probe.lastOrphanSweepFailures.isEmpty {
                Text("Old temporary audio could not be removed: \(probe.lastOrphanSweepFailures.count) item(s).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                deletableAudioItems = probe.deletableAudioItems()
                showingStorageCleanup = true
            } label: {
                Label("Remove audio for completed transcriptions", systemImage: "trash")
            }
            .disabled(deletableAudioItems.isEmpty)

            Button {
                Task { @MainActor in await refreshStorage() }
            } label: {
                Label("Refresh storage", systemImage: "arrow.triangle.2.circlepath")
            }
        } header: {
            Text("Storage")
        } footer: {
            Text("Recording audio is 16 kHz uncompressed: about 1.9 MB per minute. "
                + "Imported audio covers copied originals (staged plus queued). "
                + "The estimate keeps a safety reserve so the library and system "
                + "keep working; capture stops safely before the disk is full, "
                + "with unfinished audio preserved for retry.")
        }
        .sheet(isPresented: $showingStorageCleanup) {
            HootzStorageCleanupView(probe: probe, items: deletableAudioItems) {
                Task { @MainActor in await refreshStorage() }
            }
        }
    }

    private func storageBytesText(_ value: Int64?) -> String {
        guard let value else { return "—" }
        return value.formatted(.byteCount(style: .file))
    }

    /// C7 model figure: the same snapshot that drives readiness. Zero means
    /// no model files are on disk, said plainly.
    private var modelStorageText: String {
        guard let bytes = storageReport?.modelBytes, bytes > 0 else { return "Not installed" }
        return bytes.formatted(.byteCount(style: .file))
    }

    /// Build 37: measured bytes of one local answer model's cache directory, from the
    /// off-main snapshot. "—" until the first measurement has landed.
    private func answerModelBytesText(_ size: QwenAskWeights) -> String {
        guard QwenAskSupport.includedInBuild else { return "Not included in this build" }
        guard let status = engineSettings.qwenInstallStatus[size] else { return "—" }
        guard let bytes = status.cacheDirectoryBytes, bytes > 0 else { return "Not downloaded" }
        return bytes.formatted(.byteCount(style: .file))
    }

    private var importedAudioText: String {
        guard let report = storageReport else { return "—" }
        let staged = report.stagedImportsBytes.formatted(.byteCount(style: .file))
        let queued = report.committedImportsBytes.formatted(.byteCount(style: .file))
        return "Staged \(staged) · Queued \(queued)"
    }

    /// Both reported capacities: the important-usage figure (what a
    /// recording can realistically claim, including purgable space) first,
    /// the plain available figure second.
    private var freeSpaceText: String {
        guard let report = storageReport else { return "—" }
        let important = report.volumeImportantUsageBytes.map { $0.formatted(.byteCount(style: .file)) } ?? "unavailable"
        let available = report.volumeAvailableBytes.map { $0.formatted(.byteCount(style: .file)) } ?? "unavailable"
        return "\(important) usable · \(available) free"
    }

    /// The Siri phrases Build 6 registers through App Shortcuts, surfaced so
    /// the founder can see what to say. Registration itself depends on the
    /// App Intents metadata packaging step, not on anything in-app.
    private var siriSection: some View {
        Section {
            #if HOOTZ_PRIVACY
            Toggle("Ask with Siri", isOn: $siriAskEnabled)
            if siriAskEnabled {
                LabeledContent("“Ask Hootz” · “问 Hootz”", value: "Opens Ask after authentication")
            }
            #endif
            LabeledContent(
                "“Open Hootz Recorder” · “打开 Hootz 录音机”",
                value: "Opens the recording library"
            )
            LabeledContent(
                "“Start a Hootz recording” · “用 Hootz 开始录音”",
                value: "Starts recording on screen"
            )
        } header: {
            Text("Siri")
        } footer: {
            Text("Apple handles your spoken request. Private answers appear in Hootz.")
        }
    }

    private var diagnosticsSection: some View {
        Section {
            LabeledContent(
                "SpeechTranscriber",
                value: SpeechTranscriber.isAvailable ? "Available" : "Unavailable"
            )
            LabeledContent("Local model", value: qwenModelAvailability)
            // Build 37: the Apple Intelligence availability read is back in
            // Diagnostics, next to the other runtime capability facts.
            LabeledContent("Apple Intelligence", value: appleIntelligenceStatus)
            LabeledContent("Build", value: build)
            LabeledContent("Bundle identifier", value: Bundle.main.bundleIdentifier ?? "unknown")
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("Runtime capability checks on this device.")
        }
    }

    /// Build 37: read from the cached off-main measurement, and named for
    /// what it actually is — an exact-size fact ("Installed") or a checksum
    /// verdict ("Verified this session"), never one dressed as the other.
    private var qwenModelAvailability: String {
        guard QwenAskSupport.includedInBuild else { return "Unavailable in this build" }
        switch qwenControlState {
        case .checking: return "Checking…"
        case .downloading(let progress): return "Downloading · \(percentText(progress))"
        case .integrityFailed: return "Installed · checksum mismatch"
        case .incomplete: return "Partially downloaded"
        case .missing: return "Not downloaded"
        case .installed: return "Installed"
        case .verified: return "Verified this session"
        }
    }

    private var assetsSection: some View {
        Section {
            if probe.assets.isEmpty {
                HStack(spacing: 8) {
                    if probe.busy { ProgressView() }
                    Text(probe.busy ? "Checking asset status…" : "Not checked yet")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(probe.assets, id: \.self) { line in
                Text(line)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
            }
        } header: {
            Text("Speech Assets")
        } footer: {
            Text("Raw Apple asset status for the selected language, kept here as "
                + "evidence. Download, verify and engine readiness live in Speech "
                + "Engine above.")
        }
    }

    private var sampleDataSection: some View {
        Section {
            Button {
                loadSyntheticMeetings()
            } label: {
                Label("Load synthetic meetings", systemImage: "square.stack.3d.up")
            }
            .disabled(!probe.storageReady || probe.busy || probe.recording)

            if let syntheticIssue {
                Text(syntheticIssue)
                    .font(.footnote)
                    .foregroundStyle(HootzStateTone.danger)
            }
            if let simulatorReport {
                Text(simulatorReport)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        } header: {
            Text("Sample Data")
        } footer: {
            Text("Adds the original two synthetic meetings used by the "
                + "simulator smoke tests.")
        }
    }

    private func loadSyntheticMeetings() {
        do {
            try probe.loadSyntheticMeetings()
            syntheticIssue = nil
        } catch {
            syntheticIssue =
                "Could not load synthetic meetings: \(error.localizedDescription)"
        }
    }

    private var markerSection: some View {
        Section {
            TextField("Marker text", text: $draftMarker)
            Button("Save marker") {
                savedMarker = draftMarker
            }
            .disabled(draftMarker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            LabeledContent("Saved marker", value: savedMarker.isEmpty ? "None" : savedMarker)
        } header: {
            Text("Upgrade Marker")
        } footer: {
            Text("Stored in app storage and preserved across installs. Used to "
                + "verify that updating the app keeps its data.")
        }
    }
}

/// C7 "remove audio" confirmation sheet: lists every verified-complete
/// transcription with its name, date and the exact bytes that would be
/// freed; explains what remains; carries a per-item "keep audio" override
/// persisted as the job's retention flag; and reports each removal result
/// per item — a failure never disappears silently. Only jobs the probe
/// re-qualifies as verified-complete (state `.completed`, committed meeting,
/// not explicitly retained, not already removed) are ever deleted from;
/// failed/queued work is not even listed.
private struct HootzStorageCleanupView: View {
    let probe: SpeechProbe
    let items: [DeletableAudioItem]
    var onFinished: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var keptJobIDs: Set<UUID> = []
    @State private var results: [AudioRemovalResult] = []

    private var selectedItems: [DeletableAudioItem] {
        items.filter { !keptJobIDs.contains($0.id) }
    }
    private var totalBytes: Int64 {
        selectedItems.reduce(0) { $0 + $1.byteCount }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("What stays: every transcript and its corrections, summaries, notes, tasks, links and search. "
                        + "What goes: only the audio files listed below. After removal you can still find and read "
                        + "what was said, but playback and re-transcription of these recordings stop working.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    if items.isEmpty {
                        Text("No completed transcriptions have removable audio.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.meetingTitle)
                            Text("\(item.kind.rawValue) · \(item.occurrenceDate.formatted(date: .abbreviated, time: .shortened)) · "
                                + "frees \(item.byteCount.formatted(.byteCount(style: .file)))")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            if !item.hasOnDiskAudio {
                                Text("Audio already gone — marks the job done.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Toggle("Keep this audio for playback", isOn: keepBinding(for: item.id))
                                .font(.footnote)
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text(selectedItems.isEmpty
                        ? "Nothing selected"
                        : "Remove audio from \(selectedItems.count) "
                            + "\(selectedItems.count == 1 ? "item" : "items") · "
                            + "\(totalBytes.formatted(.byteCount(style: .file)))")
                }

                if !results.isEmpty {
                    Section("Results") {
                        ForEach(results) { result in
                            Label(result.displayName + ": " + result.summaryLine,
                                  systemImage: result.isFailure
                                    ? "exclamationmark.triangle.fill" : "checkmark.circle")
                                .font(.footnote)
                                .foregroundStyle(result.isFailure ? Color.red : Color.primary)
                        }
                    }
                }
            }
            .navigationTitle("Remove Audio")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        onFinished()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Remove Audio", role: .destructive) { removeSelected() }
                        .disabled(selectedItems.isEmpty)
                }
            }
        }
    }

    /// Toggling "keep" writes the durable per-job retention flag
    /// immediately, so the choice survives closing the sheet; the removal
    /// itself re-checks eligibility against the fresh store.
    private func keepBinding(for jobID: UUID) -> Binding<Bool> {
        Binding(
            get: { keptJobIDs.contains(jobID) },
            set: { keep in
                if keep { keptJobIDs.insert(jobID) } else { keptJobIDs.remove(jobID) }
                probe.setTranscriptionAudioRetention(jobID: jobID, retain: keep)
            }
        )
    }

    private func removeSelected() {
        results = probe.removeCompletedTranscriptionAudio(jobIDs: selectedItems.map(\.id))
        onFinished()
    }
}

private struct HootzPrivacyRow: View {
    let icon: String
    let title: LocalizedStringKey
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .foregroundStyle(PopiStyle.jade)
                .frame(minWidth: 34, minHeight: 34)
                .background(
                    PopiStyle.jade.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Palette

/// Semantic tones this file needs beyond `PopiStyle`: live-capture danger and
/// attention. Both resolve per appearance against the porcelain and charcoal
/// canvases so text and meaningful icons keep their contrast. The shared PoPi
/// palette (canvas, ink, secondaryInk, jade, persimmon, rule) is owned by
/// `PopiDesign.swift`.
private enum HootzStateTone {
    /// Destructive and live-capture red: deep in light, bright in dark.
    static let danger = dynamic(
        light: UIColor(red: 0.70, green: 0.16, blue: 0.12, alpha: 1),
        dark: UIColor(red: 1.00, green: 0.45, blue: 0.40, alpha: 1)
    )

    /// Text color on a `danger` fill.
    static let onDanger = dynamic(
        light: .white,
        dark: UIColor(red: 0.05, green: 0.07, blue: 0.07, alpha: 1)
    )

    /// Attention amber for a blocking notice icon: readable on both canvases.
    static let warning = dynamic(
        light: UIColor(red: 0.62, green: 0.35, blue: 0.02, alpha: 1),
        dark: UIColor(red: 0.98, green: 0.71, blue: 0.31, alpha: 1)
    )

    private static func dynamic(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }
}
