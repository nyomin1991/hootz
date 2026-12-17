import CoreTransferable
import Foundation
import SwiftUI

// Linked notes for the beta.
//
// BetaNotesView is the notes tab root and lives inside the root's shared
// NavigationStack, so it pushes with NavigationLink instead of embedding its
// own stack. BetaNoteDetail navigates by stable note IDs, so pushes survive
// edits and deletions elsewhere. BetaNoteEditor is the create/edit sheet; the
// meeting worker also presents it directly in a sheet to create a note linked
// to that meeting (it embeds its own NavigationStack for the Cancel/Save bar).
//
// Build 19 keeps the writing page calm: the note body gets the page, Edit is a
// visible toolbar action, and links and backlinks follow as short lists. The
// draft stays local to the editor, so Cancel still discards and Save is the
// only write — nothing here implies autosave.
//
// The shared controller (SpeechProbe with notes, saveNote, and deleteNote),
// the record types (NoteRecord, MemoryKind, MemoryLink, MeetingRecord), and
// BetaMeetingView are owned by the other beta files.
//
// Build 40 restyles both pages for the indigo field notebook with no
// behavioral change: the tab root gains the shared page header and an inline
// bar title, the search field and each note row sit on paper panels, and the
// detail reads like a document (serif title, body on paper). Editing,
// linking, navigation, delete/undo semantics and the local draft model are
// untouched.

// MARK: - Tab root

struct BetaNotesView: View {
    let probe: SpeechProbe

    @State private var searchText = ""
    @State private var draftNote: NoteRecord?

    private var sortedNotes: [NoteRecord] {
        probe.notes.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    private var results: [NoteRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sortedNotes }
        return sortedNotes.filter { note in
            note.title.range(of: query, options: .caseInsensitive) != nil
                || note.body.range(of: query, options: .caseInsensitive) != nil
        }
    }

    var body: some View {
        List {
            // No sections at all while empty, so the overlay below is the
            // only thing on screen instead of an orphan search field.
            if !sortedNotes.isEmpty {
                Section {
                    pageHeader
                        .listRowBackground(PopiStyle.canvas)
                        .listRowSeparator(.hidden)
                    searchField
                        .listRowBackground(PopiStyle.canvas)
                        .listRowSeparator(.hidden)
                }
                Section {
                    ForEach(results) { note in
                        NavigationLink {
                            BetaNoteDetail(noteID: note.id, probe: probe)
                        } label: {
                            noteRow(note)
                        }
                        .listRowBackground(PopiStyle.canvas)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(PopiStyle.canvas)
        .overlay {
            if probe.notes.isEmpty {
                ContentUnavailableView {
                    Label("No Notes", systemImage: "note.text")
                } description: {
                    Text("Capture decisions and follow-ups, then link them to meetings and other notes.")
                } actions: {
                    Button("New Note") { startNewNote() }
                        .foregroundStyle(PopiStyle.jade)
                }
            } else if results.isEmpty {
                ContentUnavailableView.search(text: searchText)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    startNewNote()
                } label: {
                    Label("New Note", systemImage: "square.and.pencil")
                }
            }
        }
        .navigationTitle("Notes")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $draftNote) { draft in
            BetaNoteEditor(probe: probe, note: draft)
        }
    }

    /// Shared page heading; the navigation bar keeps the short "Notes" title
    /// inline above it.
    private var pageHeader: some View {
        HootzPageHeader(
            kicker: "Library tools",
            title: "Notes",
            subtitle: "Capture decisions and follow-ups, then link them to meetings and other notes.",
            symbol: "note.text"
        )
    }

    // Inline search field on a paper panel: the tab roots share the root
    // NavigationStack, so .searchable here could fight other tabs' search
    // registration.
    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(PopiStyle.jade)
                .accessibilityHidden(true)
            TextField("Search notes", text: $searchText)
                .textFieldStyle(.plain)
                .foregroundStyle(PopiStyle.ink)
                .accessibilityLabel("Search notes")
            if !searchText.isEmpty {
                Button {
                    searchText = ""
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
    }

    /// Title, body preview, then the modified date: the words lead, the
    /// metadata follows. One note is one paper card.
    private func noteRow(_ note: NoteRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(note.title)
                .font(.headline)
                .foregroundStyle(PopiStyle.ink)
            if !note.body.isEmpty {
                Text(note.body)
                    .font(.subheadline)
                    .foregroundStyle(PopiStyle.secondaryInk)
                    .lineLimit(3)
            }
            HStack(spacing: 10) {
                Text(note.modifiedAt, format: .dateTime.year().month().day().hour().minute())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(PopiStyle.secondaryInk)
                if !note.links.isEmpty {
                    Label("\(note.links.count) link\(note.links.count == 1 ? "" : "s")", systemImage: "link")
                        .font(.caption)
                        .foregroundStyle(PopiStyle.secondaryInk)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .hootzPanel()
    }

    private func startNewNote() {
        draftNote = NoteRecord(id: UUID(), title: "", body: "", modifiedAt: Date(), links: [])
    }
}

// MARK: - Note detail

struct BetaNoteDetail: View {
    let noteID: UUID
    let probe: SpeechProbe

    @Environment(\.dismiss) private var dismiss
    @State private var editingNote: NoteRecord?
    @State private var confirmingDelete = false
    @State private var showingDeleteFailure = false
    @State private var deleteFailureText = ""
    // Holds the last known content while a confirmed delete pops this view, so
    // the pop animation never flashes the "note unavailable" state.
    @State private var heldNote: NoteRecord?

    private var backlinks: [NoteRecord] {
        probe.notes
            .filter { $0.id != noteID && $0.links.contains { $0.kind == .note && $0.id == noteID } }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    private var displayedNote: NoteRecord? {
        if let heldNote { return heldNote }
        return probe.notes.first { $0.id == noteID }
    }

    var body: some View {
        if let note = displayedNote {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(note.title)
                            .font(.system(.title2, design: .serif).weight(.semibold))
                            .foregroundStyle(PopiStyle.ink)
                            .textSelection(.enabled)
                        Text(note.modifiedAt, format: .dateTime.year().month().day().hour().minute())
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(PopiStyle.secondaryInk)
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 4)
                    .listRowSeparator(.hidden)
                    if note.body.isEmpty {
                        Text("This note has no content yet.")
                            .foregroundStyle(PopiStyle.secondaryInk)
                            .listRowSeparator(.hidden)
                    } else {
                        // The document body reads on a paper panel.
                        Text(note.body)
                            .font(.body)
                            .foregroundStyle(PopiStyle.ink)
                            .lineSpacing(2)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .hootzPanel()
                            .listRowBackground(PopiStyle.canvas)
                            .listRowSeparator(.hidden)
                    }
                }
                Section {
                    if note.links.isEmpty {
                        Text("No outgoing links. Use Edit to link this note to meetings or other notes.")
                            .font(.subheadline)
                            .foregroundStyle(PopiStyle.secondaryInk)
                    } else {
                        ForEach(note.links.indices, id: \.self) { index in
                            linkRow(note.links[index])
                        }
                    }
                } header: {
                    sectionHeader("Links")
                }
                Section {
                    if backlinks.isEmpty {
                        Text("No other notes link here yet.")
                            .font(.subheadline)
                            .foregroundStyle(PopiStyle.secondaryInk)
                    } else {
                        ForEach(backlinks) { backlink in
                            NavigationLink {
                                BetaNoteDetail(noteID: backlink.id, probe: probe)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(backlink.title)
                                        .foregroundStyle(PopiStyle.ink)
                                    Text("Links to this note")
                                        .font(.caption)
                                        .foregroundStyle(PopiStyle.secondaryInk)
                                }
                            }
                        }
                    }
                } header: {
                    sectionHeader("Backlinks")
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(PopiStyle.canvas)
            // The page heading carries the title; the bar keeps native Back,
            // visible Edit, and the overflow menu without repeating it.
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Edit is a first-class action on the page, not buried.
                ToolbarItem(placement: .primaryAction) {
                    Button("Edit") {
                        editingNote = note
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        ShareLink(item: markdown(for: note), preview: SharePreview(note.title)) {
                            Label("Export Markdown", systemImage: "square.and.arrow.up")
                        }
                        Button(role: .destructive) {
                            confirmingDelete = true
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    } label: {
                        Label("Note Actions", systemImage: "ellipsis.circle")
                    }
                }
            }
            .sheet(item: $editingNote) { draft in
                BetaNoteEditor(probe: probe, note: draft)
            }
            .alert("Delete Note?", isPresented: $confirmingDelete) {
                Button("Delete", role: .destructive) { delete() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently deletes the note and its outgoing links. Other notes that link here will show it as removed.")
            }
            .alert("Could Not Delete Note", isPresented: $showingDeleteFailure) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(deleteFailureText)
            }
        } else {
            ContentUnavailableView {
                Label("Note Unavailable", systemImage: "doc")
            } description: {
                Text("This note was deleted.")
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(PopiStyle.secondaryInk)
            .textCase(nil)
    }

    @ViewBuilder
    private func linkRow(_ link: MemoryLink) -> some View {
        let display = betaLinkDisplay(link, probe: probe)
        if display.title != nil {
            switch link.kind {
            case .note:
                NavigationLink {
                    BetaNoteDetail(noteID: link.id, probe: probe)
                } label: {
                    Label(display.displayName, systemImage: display.systemImage)
                        .foregroundStyle(PopiStyle.ink)
                }
            case .meeting:
                NavigationLink {
                    BetaMeetingView(meetingID: link.id, focusSegmentID: nil, probe: probe)
                } label: {
                    Label(display.displayName, systemImage: display.systemImage)
                        .foregroundStyle(PopiStyle.ink)
                }
            }
        } else {
            Label(display.displayName, systemImage: display.systemImage)
                .foregroundStyle(PopiStyle.secondaryInk)
        }
    }

    private func delete() {
        heldNote = displayedNote
        do {
            try probe.deleteNote(noteID)
            dismiss()
        } catch {
            heldNote = nil
            deleteFailureText = "Deleting the note failed: \(error.localizedDescription)"
            showingDeleteFailure = true
        }
    }

    // Text-only export: ShareLink hands the Markdown string to the share
    // sheet without writing any extra file, persistent or temporary.
    private func markdown(for note: NoteRecord) -> String {
        var document = "# \(Self.escapedMarkdownText(note.title))\n\n"
        document += "Modified \(note.modifiedAt.formatted(date: .long, time: .shortened))\n"
        // The body is exported exactly as typed; notes may hold Markdown.
        document += note.body.isEmpty ? "\nNo content yet.\n" : "\n\(note.body)\n"
        document += "\n## Links\n\n"
        if note.links.isEmpty {
            document += "No links.\n"
        } else {
            for link in note.links {
                let display = betaLinkDisplay(link, probe: probe)
                document += "- \(display.kindName): \(Self.escapedMarkdownText(display.displayName))\n"
            }
        }
        if !backlinks.isEmpty {
            document += "\n## Backlinks\n\n"
            for backlink in backlinks {
                document += "- Note: \(Self.escapedMarkdownText(backlink.title))\n"
            }
        }
        return document
    }

    private static func escapedMarkdownText(_ text: String) -> String {
        let singleLine = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        let markdownPunctuation = "\\`*_{}[]<>()#+-.!|&~"
        return singleLine.reduce(into: "") { escaped, character in
            if markdownPunctuation.contains(character) {
                escaped.append("\\")
            }
            escaped.append(character)
        }
    }
}

// MARK: - Create/edit sheet

struct BetaNoteEditor: View {
    let probe: SpeechProbe

    @Environment(\.dismiss) private var dismiss
    @State private var draft: NoteRecord
    @State private var showingSaveFailure = false
    @State private var saveFailureText = ""
    @FocusState private var titleFocused: Bool
    @FocusState private var bodyFocused: Bool

    // Presenters pass a record directly: a blank one to create, an existing
    // one to edit, or a new one pre-linked to a meeting. The draft is local,
    // so Cancel discards changes and Save is the only write.
    init(probe: SpeechProbe, note: NoteRecord) {
        self.probe = probe
        _draft = State(initialValue: note)
    }

    private var isNewNote: Bool {
        !probe.notes.contains { $0.id == draft.id }
    }

    private var trimmedTitle: String {
        draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var linkableMeetings: [MeetingRecord] {
        probe.meetings
            .filter { meeting in
                !draft.links.contains { $0.kind == .meeting && $0.id == meeting.id }
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    private var linkableNotes: [NoteRecord] {
        probe.notes
            .filter { $0.id != draft.id }
            .filter { note in
                !draft.links.contains { $0.kind == .note && $0.id == note.id }
            }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Title") {
                    TextField("Title", text: $draft.title)
                        .focused($titleFocused)
                }
                Section("Body") {
                    TextEditor(text: $draft.body)
                        .frame(minHeight: 160)
                        .focused($bodyFocused)
                        .accessibilityLabel("Note body")
                }
                Section("Links") {
                    if draft.links.isEmpty {
                        Text("No links yet. Link this note to meetings or other notes.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(draft.links.indices, id: \.self) { index in
                        linkEditorRow(draft.links[index], at: index)
                    }
                    .onDelete { offsets in
                        draft.links.remove(atOffsets: offsets)
                    }
                    addLinkControl
                }
            }
            .navigationTitle(isNewNote ? "New Note" : "Edit Note")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        save()
                    }
                    .disabled(trimmedTitle.isEmpty)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        titleFocused = false
                        bodyFocused = false
                    }
                }
            }
            .alert("Could Not Save Note", isPresented: $showingSaveFailure) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(saveFailureText)
            }
        }
    }

    @ViewBuilder
    private var addLinkControl: some View {
        if linkableMeetings.isEmpty && linkableNotes.isEmpty {
            Label("Nothing available to link yet", systemImage: "link")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else {
            Menu {
                if !linkableMeetings.isEmpty {
                    Section("Meetings") {
                        ForEach(linkableMeetings) { meeting in
                            Button {
                                addLink(kind: .meeting, id: meeting.id)
                            } label: {
                                Label(meeting.title, systemImage: "waveform")
                            }
                        }
                    }
                }
                if !linkableNotes.isEmpty {
                    Section("Notes") {
                        ForEach(linkableNotes) { note in
                            Button {
                                addLink(kind: .note, id: note.id)
                            } label: {
                                Label(note.title, systemImage: "note.text")
                            }
                        }
                    }
                }
            } label: {
                Label("Add Link", systemImage: "plus.circle")
            }
        }
    }

    private func linkEditorRow(_ link: MemoryLink, at index: Int) -> some View {
        let display = betaLinkDisplay(link, probe: probe)
        return HStack {
            Label(display.displayName, systemImage: display.systemImage)
                .foregroundStyle(display.title == nil ? Color.secondary : Color.primary)
            Spacer()
            Button(role: .destructive) {
                draft.links.remove(at: index)
            } label: {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove link to \(display.displayName)")
        }
    }

    private func addLink(kind: MemoryKind, id: UUID) {
        let link = MemoryLink(kind: kind, id: id)
        guard !draft.links.contains(link) else { return }
        draft.links.append(link)
    }

    private func save() {
        let trimmed = trimmedTitle
        guard !trimmed.isEmpty else { return }
        var updated = draft
        updated.title = trimmed
        updated.modifiedAt = Date()
        do {
            try probe.saveNote(updated)
            dismiss()
        } catch {
            saveFailureText = "Saving the note failed: \(error.localizedDescription)"
            showingSaveFailure = true
        }
    }
}

// MARK: - Shared link display

private struct BetaLinkDisplay {
    // nil once the linked meeting or note no longer exists.
    let title: String?
    let systemImage: String
    let kindName: String

    var displayName: String {
        title ?? "Removed \(kindName.lowercased())"
    }
}

@MainActor
private func betaLinkDisplay(_ link: MemoryLink, probe: SpeechProbe) -> BetaLinkDisplay {
    switch link.kind {
    case .note:
        return BetaLinkDisplay(
            title: probe.notes.first { $0.id == link.id }?.title,
            systemImage: "note.text",
            kindName: "Note"
        )
    case .meeting:
        return BetaLinkDisplay(
            title: probe.meetings.first { $0.id == link.id }?.title,
            systemImage: "waveform",
            kindName: "Meeting"
        )
    }
}
