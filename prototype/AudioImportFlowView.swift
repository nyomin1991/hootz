//  Hootz — AudioImportFlowView.swift
//  Build 16 · C4 second slice (Files / Open-in import preview).
//
//  One preview sheet serves both intake routes: the Library file importer
//  and system "Open in Hootz" deliveries. It stages the selected files
//  through the `AudioImportStore` actor (copy, SHA-256 and AVFoundation
//  validation all run off the main actor), shows each staged item's name,
//  duration and an editable occurrence date seeded from the suggested
//  date, and lists per-file errors without letting one failure block the
//  distinct files that staged fine. Queueing commits each remaining
//  staged manifest with its confirmed occurrence date; committed imports
//  are adopted into the durable C5 transcription queue by SpeechProbe
//  (nothing here claims transcription readiness and nothing starts it).
//
//  Ownership / cancellation rule (load-bearing): this sheet tracks the
//  candidate IDs it staged itself (`ownedStagedIDs`) and the subset it
//  committed (`committedIDs`). Cancelling the preview — Cancel button,
//  per-item Remove, or disappearing without queueing — discards a staged
//  candidate only when it is in `ownedStagedIDs` and not in
//  `committedIDs`. Candidates staged by an earlier sheet or session, and
//  imports committed earlier, are never removed here. Source files are
//  never modified (the store copies byte-for-byte), and a cancelled
//  staging/commit task cleans up only its own temporary work.
//
//  This view never touches the recorder: it can be presented while a
//  recording is running, and staging stays on the store actor so the
//  recording UI remains responsive.

import Foundation
import SwiftUI

struct AudioImportPreviewSheet: View {
    /// Files handed to this sheet by the Library importer or Open-in.
    /// Staging starts on first appearance, while any security-scoped
    /// access for picker URLs is still valid.
    let urls: [URL]
    /// Called once, after queued items are committed and this sheet's
    /// uncommitted staged copies are discarded, with the queued count.
    var onQueued: (Int) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss

    private let store = AudioImportStore()

    @State private var didStartStaging = false
    @State private var isStaging = false
    @State private var stagingTask: Task<Void, Never>?
    @State private var isCommitting = false
    @State private var commitTask: Task<Void, Never>?

    @State private var readyItems: [StagedAudioImport] = []
    @State private var occurrenceDates: [UUID: Date] = [:]
    @State private var stagingErrors: [AudioImportPreviewErrorRow] = []
    @State private var commitErrors: [AudioImportPreviewErrorRow] = []

    /// Candidates staged by this sheet instance, and the subset this
    /// sheet committed. Cleanup discards owned-minus-committed only.
    @State private var ownedStagedIDs: Set<UUID> = []
    @State private var committedIDs: Set<UUID> = []
    @State private var didCleanUpOwnedStaged = false

    @State private var queuedCount = 0
    @State private var showsQueuedSummary = false

    var body: some View {
        NavigationStack {
            List {
                HootzPageHeader(
                    kicker: "Archive",
                    title: "Import Audio",
                    symbol: "waveform"
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

                if showsQueuedSummary {
                    queuedSection
                } else if isStaging {
                    stagingSection
                } else {
                    previewSections
                }

                if !stagingErrors.isEmpty {
                    errorsSection(title: "Could not import", rows: stagingErrors)
                }
                if !commitErrors.isEmpty {
                    errorsSection(title: "Could not queue", rows: commitErrors)
                }
            }
            .scrollContentBackground(.hidden)
            .background(PopiStyle.canvas)
            .tint(PopiStyle.jade)
            .navigationTitle("Import Audio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isCommitting ? "Cancel Queueing" : "Cancel", role: .cancel) {
                        cancelButtonTapped()
                    }
                    .disabled(showsQueuedSummary || didCleanUpOwnedStaged)
                }
            }
            // While work is in flight the only exits are the buttons
            // above, so no dismissal path can strand a half-staged copy
            // without running the owned-staged cleanup below.
            .interactiveDismissDisabled(isStaging || isCommitting)
            .onAppear { startStagingIfNeeded() }
            .onDisappear { discardOwnedUncommittedOnDisappear() }
        }
    }

    // MARK: Sections

    private var stagingSection: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 3) {
                    Text("Preparing imports…")
                        .font(.headline)
                    Text(
                        "\(urls.count) \(urls.count == 1 ? "file is" : "files are") "
                            + "being copied into protected staging on this iPhone and checked."
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 4)
            .listRowBackground(PopiStyle.surface)
        } header: {
            Text("Importing")
        }
    }

    @ViewBuilder
    private var previewSections: some View {
        if !readyItems.isEmpty {
            Section {
                ForEach(readyItems) { item in
                    previewRow(item)
                        .listRowBackground(PopiStyle.surface)
                }
            } header: {
                Text("Review files")
            } footer: {
                Text(
                    "Queueing saves these recordings on this iPhone with the "
                        + "occurrence dates above, queued for transcription."
                )
            }

            Section {
                Button {
                    queueSelectedItems()
                } label: {
                    Label(queueButtonTitle, systemImage: "tray.and.arrow.down.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isCommitting)

                if isCommitting {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Queueing…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text(
                    "Only the recordings listed in the preview are queued. "
                        + "Cancelling discards only the staged copies made by "
                        + "this preview; previously queued imports and your "
                        + "original files are unchanged."
                )
            }
        } else {
            Section {
                ContentUnavailableView {
                    Label("Nothing to queue", systemImage: "waveform.slash")
                } description: {
                    Text(
                        "No selected file passed the import checks. See the "
                            + "errors below — your library and previously "
                            + "queued imports are unchanged."
                    )
                }
            }
        }
    }

    private var queuedSection: some View {
        Section {
            Label(
                "Queued \(queuedCount) \(queuedCount == 1 ? "import" : "imports")",
                systemImage: "checkmark.circle.fill"
            )
            .font(.headline)
            .foregroundStyle(PopiStyle.success)

            Text(
                "Stored on this iPhone and queued for transcription; "
                    + "nothing is transcribed yet."
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if !commitErrors.isEmpty {
                Text(
                    "Some items were not queued. Their staged copies from "
                        + "this preview will be discarded when you close this "
                        + "sheet; previously queued imports are unchanged "
                        + "and your original files were never modified."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                finishAfterQueueing()
            } label: {
                Text("Done")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
        } header: {
            Text("Queued")
        }
    }

    private func errorsSection(
        title: String,
        rows: [AudioImportPreviewErrorRow]
    ) -> some View {
        Section {
            ForEach(rows) { row in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(PopiStyle.warning)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                        Text(row.message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text(title)
        }
    }

    private func previewRow(_ item: StagedAudioImport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.displayName)
                        .font(.headline)
                        .foregroundStyle(PopiStyle.ink)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(
                        "\(formatDuration(item.durationSeconds)) · "
                            + "\(item.format.rawValue.uppercased())"
                    )
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(PopiStyle.secondaryInk)

                    Text(
                        "Suggested \(item.suggestedDate.formatted(date: .abbreviated, time: .shortened)) "
                            + "(\(dateSourceText(item.suggestedDateSource)))"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                // Removing a preview row discards that item's staged copy
                // (staged by this sheet, not committed) and nothing else.
                Button(role: .destructive) {
                    remove(item)
                } label: {
                    Image(systemName: "trash")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .disabled(isCommitting)
                .accessibilityLabel("Remove \(item.displayName) from this import")
            }

            DatePicker(
                "Occurred",
                selection: occurrenceBinding(for: item),
                displayedComponents: [.date, .hourAndMinute]
            )
        }
        .padding(.vertical, 4)
    }

    private var queueButtonTitle: String {
        let count = readyItems.count
        return "Queue \(count) \(count == 1 ? "Recording" : "Recordings")"
    }

    // MARK: Staging

    private func startStagingIfNeeded() {
        guard !didStartStaging else { return }
        didStartStaging = true
        isStaging = true
        let requests = urls.map { AudioImportRequest(url: $0) }
        stagingTask = Task { @MainActor in
            // The store actor copies, hashes and validates off the main
            // actor; each file succeeds or fails independently.
            let outcomes = await store.stage(requests)
            let wasCancelled = Task.isCancelled
            for outcome in outcomes {
                switch outcome.result {
                case .success(let candidate):
                    // Record ownership even when cancelling, so the
                    // cancel cleanup can discard exactly these copies.
                    readyItems.append(candidate)
                    ownedStagedIDs.insert(candidate.candidateID)
                    occurrenceDates[candidate.candidateID] = candidate.occurrenceDate
                case .failure(let error):
                    if !wasCancelled {
                        stagingErrors.append(
                            AudioImportPreviewErrorRow(
                                name: AudioImportStore.sanitizedDisplayName(
                                    outcome.request.url.lastPathComponent
                                ),
                                message: error.localizedDescription
                            )
                        )
                    }
                }
            }
            isStaging = false
            stagingTask = nil
        }
    }

    // MARK: Queueing

    private func queueSelectedItems() {
        guard !isCommitting, !readyItems.isEmpty else { return }
        commitErrors = []
        isCommitting = true
        let itemsToQueue = readyItems
        commitTask = Task { @MainActor in
            var queued = 0
            var failures: [AudioImportPreviewErrorRow] = []
            for item in itemsToQueue {
                if Task.isCancelled {
                    failures.append(
                        AudioImportPreviewErrorRow(
                            name: item.displayName,
                            message: "Queueing was cancelled before this recording was queued. "
                                + "Staged copies from this preview that were not queued "
                                + "are discarded when the sheet closes."
                        )
                    )
                    break
                }
                let date = occurrenceDates[item.id] ?? item.occurrenceDate
                do {
                    _ = try await store.commit(
                        candidateID: item.candidateID,
                        occurrenceDate: date
                    )
                    committedIDs.insert(item.candidateID)
                    queued += 1
                } catch let error as AudioImportError {
                    failures.append(
                        AudioImportPreviewErrorRow(
                            name: item.displayName,
                            message: error.localizedDescription
                        )
                    )
                } catch {
                    failures.append(
                        AudioImportPreviewErrorRow(
                            name: item.displayName,
                            message: error.localizedDescription
                        )
                    )
                }
            }
            queuedCount = queued
            commitErrors = failures
            isCommitting = false
            commitTask = nil
            if queued > 0 {
                showsQueuedSummary = true
            }
        }
    }

    private func finishAfterQueueing() {
        let queued = queuedCount
        Task { @MainActor in
            // Committed imports stay queued; only this sheet's staged,
            // uncommitted copies (failed or never attempted) go away.
            await discardOwnedUncommittedStaged()
            onQueued(queued)
            dismiss()
        }
    }

    // MARK: Cancellation / removal

    private func cancelButtonTapped() {
        if isCommitting {
            // Stop queueing the remaining items; already-committed ones
            // stay queued, and the sheet stays up to report the outcome.
            commitTask?.cancel()
            return
        }
        stagingTask?.cancel()
        Task { @MainActor in
            if let task = stagingTask {
                await task.value
            }
            await discardOwnedUncommittedStaged()
            dismiss()
        }
    }

    private func remove(_ item: StagedAudioImport) {
        guard ownedStagedIDs.contains(item.candidateID),
              !committedIDs.contains(item.candidateID) else { return }
        readyItems.removeAll { $0.id == item.id }
        occurrenceDates.removeValue(forKey: item.id)
        ownedStagedIDs.remove(item.candidateID)
        let candidateID = item.candidateID
        Task {
            try? await store.discard(candidateID: candidateID)
        }
    }

    private func discardOwnedUncommittedOnDisappear() {
        guard !didCleanUpOwnedStaged else { return }
        Task { @MainActor in
            await discardOwnedUncommittedStaged()
        }
    }

    /// Discards only the staged candidates this sheet staged itself and
    /// has not committed. Previously queued imports and candidates from
    /// any other sheet/session are never in `ownedStagedIDs`, and a
    /// candidate committed anywhere is refused by the store itself, so
    /// this sweep can never remove a queued import.
    private func discardOwnedUncommittedStaged() async {
        guard !didCleanUpOwnedStaged else { return }
        didCleanUpOwnedStaged = true
        let targets = ownedStagedIDs.subtracting(committedIDs)
        ownedStagedIDs.subtract(targets)
        for candidateID in targets.sorted(by: { $0.uuidString < $1.uuidString }) {
            try? await store.discard(candidateID: candidateID)
        }
    }

    // MARK: Helpers

    private func occurrenceBinding(for item: StagedAudioImport) -> Binding<Date> {
        Binding(
            get: { occurrenceDates[item.id] ?? item.occurrenceDate },
            set: { occurrenceDates[item.id] = $0 }
        )
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    private func dateSourceText(_ source: AudioImportDateSource) -> String {
        switch source {
        case .sourceCreationDate:
            return "from file creation date"
        case .sourceMetadata:
            return "from recording metadata"
        case .sourceModificationDate:
            return "from file modification date"
        case .importTime:
            return "suggested as import time"
        }
    }
}

private struct AudioImportPreviewErrorRow: Identifiable {
    let id = UUID()
    let name: String
    let message: String
}
