import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers
import MusicCore

private struct TagSelection {
    private let pageSize = 20
    var activeID: String?
    var page = 0

    func lastPage(in tags: [Tag]) -> Int {
        max(0, tags.count - 1) / pageSize
    }

    func visibleTags(in tags: [Tag]) -> ArraySlice<Tag> {
        tags.dropFirst(min(page, lastPage(in: tags)) * pageSize).prefix(pageSize)
    }

    mutating func navigate(_ step: Int, in tags: [Tag]) {
        guard !tags.isEmpty else { return }
        let start = min(page, lastPage(in: tags)) * pageSize
        let current = tags.firstIndex { $0.id == activeID }
        let index = current.map { min(max(0, $0 + step), tags.count - 1) }
            ?? (step > 0 ? start : min(start + pageSize, tags.count) - 1)
        activeID = tags[index].id
        page = index / pageSize
    }
}

private struct TagRows: View {
    let tags: [Tag]
    @Binding var selection: TagSelection
    var trackCount: Int? = nil
    let count: (Tag) -> Int
    let toggle: (Tag) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(selection.visibleTags(in: tags)) { tag in
                let count = self.count(tag)
                let total = trackCount ?? 1
                let checked = count > 0 && count == total
                let action = trackCount == nil
                    ? (checked ? "Remove playlist tag" : "Add playlist tag")
                    : (checked ? "Remove from selected tracks" : "Add to untagged selected tracks")
                Button {
                    selection.activeID = tag.id
                    toggle(tag)
                } label: {
                    HStack {
                        Text("#\(tag.name)").lineLimit(1)
                        Spacer()
                        if count > 0 && !checked {
                            Text("\(count)/\(total)").font(.caption)
                        }
                        Image(systemName: checked ? "checkmark.square.fill" : count > 0 ? "minus.square" : "square")
                            .foregroundStyle(checked ? Color.accentColor : .secondary)
                    }
                    .padding(.horizontal, 6).frame(height: 22)
                    .background(selection.activeID == tag.id ? Color.accentColor.opacity(0.2) : .clear,
                                in: RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(action)
                .accessibilityValue(trackCount == nil ? (checked ? "Checked" : "Unchecked") : "\(count) of \(total) selected tracks tagged")
                .accessibilityHint(action)
            }
        }
    }
}

private struct TagPageControls: View {
    let tags: [Tag]
    @Binding var selection: TagSelection

    var body: some View {
        let lastPage = selection.lastPage(in: tags)
        let currentPage = min(selection.page, lastPage)
        if lastPage > 0 {
            Button { selection = TagSelection(page: currentPage - 1) } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("Previous tags").disabled(currentPage == 0)
            Text("\(currentPage + 1) / \(lastPage + 1)").monospacedDigit()
            Button { selection = TagSelection(page: currentPage + 1) } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("Next tags").disabled(currentPage == lastPage)
        }
    }
}

struct TagEditor: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var membership: [String: Int]?
    @State private var selection = TagSelection()
    @State private var saving = false
    @State private var trackIDs: [String]

    init(model: AppModel) {
        self.model = model
        _trackIDs = State(initialValue: model.selected.map(\.id))
    }

    private var filteredTags: [Tag] {
        let filter = Tag.normalizedName(name)
        return filter.isEmpty ? model.tags : model.tags.filter { $0.name.localizedCaseInsensitiveContains(filter) }
    }

    var body: some View {
        let tags = filteredTags
        VStack(alignment: .leading, spacing: 10) {
            Text("Tag your music").font(.title2.bold())
            Text("\(trackIDs.count) selected tracks · tags stay in Music").foregroundStyle(.secondary)
            HStack {
                TagNameField(text: $name, label: "Find or create a tag", focusRequest: 0,
                             onSubmit: { submit(tags) }, onNavigate: { selection.navigate($0, in: tags) })
                Button("Add", action: create).disabled(name.isEmpty || trackIDs.isEmpty || membership == nil || saving)
            }
            TagRows(tags: tags, selection: $selection, trackCount: trackIDs.count,
                    count: { membership?[$0.id] ?? 0 }, toggle: toggle)
                .disabled(membership == nil || trackIDs.isEmpty || saving)
            HStack {
                TagPageControls(tags: tags, selection: $selection)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 440)
        .onChange(of: name) { selection = TagSelection() }
        .onKeyPress(.downArrow) { selection.navigate(1, in: tags); return .handled }
        .onKeyPress(.upArrow) { selection.navigate(-1, in: tags); return .handled }
        .onKeyPress(.return) {
            guard let tag = tags.first(where: { $0.id == selection.activeID }) else { return .ignored }
            toggle(tag)
            return .handled
        }
        .task {
            do { membership = try await model.store?.tagCounts(trackIDs: trackIDs) }
            catch { model.error = error.localizedDescription }
        }
    }

    private func submit(_ tags: [Tag]) {
        if let tag = tags.first(where: { $0.id == selection.activeID }) {
            toggle(tag)
        } else {
            create()
        }
    }

    private func create() {
        let cleaned = Tag.normalizedName(name)
        guard !cleaned.isEmpty, !trackIDs.isEmpty, membership != nil, !saving, let store = model.store else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                let tag = try await store.createTag(name: cleaned, trackIDs: trackIDs)
                membership?[tag.id] = trackIDs.count
                name = ""
                await model.refresh()
            } catch { model.error = error.localizedDescription }
        }
    }

    private func toggle(_ tag: Tag) {
        guard let counts = membership, !trackIDs.isEmpty, !saving, let store = model.store else { return }
        let present = counts[tag.id, default: 0] < trackIDs.count
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                try await store.setTag(id: tag.id, trackIDs: trackIDs, present: present)
                membership?[tag.id] = present ? trackIDs.count : 0
                await model.refresh()
            } catch { model.error = error.localizedDescription }
        }
    }
}

/// Filter the native editor immediately, including when an invalid keystroke
/// leaves the SwiftUI binding unchanged. Preserve the caret and IME composition.
struct TagNameField: NSViewRepresentable {
    private static let mountedFields = NSHashTable<TagNameTextField>.weakObjects()

    @Binding var text: String
    var label = "New tag"
    var isInline = false
    var textColor: NSColor? = nil
    var focusRequest: Int? = nil
    let onSubmit: () -> Void
    var onNavigate: ((Int) -> Void)? = nil
    var onCancel: (() -> Void)? = nil
    var onEndEditing: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> TagNameTextField {
        let field = TagNameTextField(string: text)
        field.placeholderString = label
        field.setAccessibilityLabel(label)
        field.font = .systemFont(ofSize: isInline ? 13 : NSFont.systemFontSize)
        if isInline {
            field.isBezeled = false
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.usesSingleLineMode = true
            field.cell?.isScrollable = true
        }
        field.textColor = textColor ?? .textColor
        field.isEnabled = context.environment.isEnabled
        field.handlesEscape = onCancel != nil
        field.formatter = TagNameFormatter()
        field.delegate = context.coordinator
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.field = field
        field.windowChanged = { [weak coordinator = context.coordinator] in coordinator?.requestFocus() }
        Self.mountedFields.add(field)
        return field
    }

    func updateNSView(_ field: TagNameTextField, context: Context) {
        context.coordinator.parent = self
        field.isEnabled = context.environment.isEnabled
        field.handlesEscape = onCancel != nil
        field.textColor = textColor ?? .textColor
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true, field.stringValue != text {
            field.stringValue = text
        }
        context.coordinator.requestFocus()
    }

    static func dismantleNSView(_ field: TagNameTextField, coordinator: Coordinator) {
        coordinator.invalidate()
        mountedFields.remove(field)
        field.windowChanged = nil
        field.delegate = nil
    }

    /// Let AppKit deliver Escape to this editor before the library's global
    /// search-clearing shortcut, including while an IME has marked text.
    static func handlesEscape(in window: NSWindow) -> Bool {
        guard let editor = window.firstResponder as? NSTextView else { return false }
        return mountedFields.allObjects.contains {
            $0.window === window && $0.handlesEscape && $0.currentEditor() === editor
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: TagNameField
        weak var field: TagNameTextField?
        private var active = true
        private var cancelled = false
        private var focusedRequest: Int?
        private var scheduledRequest: Int?
        private var focusGeneration = 0

        init(_ parent: TagNameField) { self.parent = parent }

        func requestFocus() {
            guard active else { return }
            guard let requested = parent.focusRequest else {
                focusGeneration += 1
                scheduledRequest = nil
                focusedRequest = nil
                return
            }
            guard requested != focusedRequest, requested != scheduledRequest,
                  let field, field.window != nil, field.isEnabled else { return }
            focusGeneration += 1
            let generation = focusGeneration
            scheduledRequest = requested
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self, active, focusGeneration == generation else { return }
                scheduledRequest = nil
                guard let field, let window = field.window, window.isKeyWindow,
                      field.isEnabled, parent.focusRequest == requested,
                      (field.currentEditor() as? NSTextView)?.hasMarkedText() != true,
                      window.makeFirstResponder(field) else { return }
                focusedRequest = requested
                cancelled = false
                field.selectText(nil)
            }
        }

        func invalidate() {
            active = false
            focusGeneration += 1
            scheduledRequest = nil
            field = nil
        }

        func controlTextDidChange(_ notification: Notification) {
            guard active, !cancelled, let field = notification.object as? NSTextField else { return }
            guard (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            parent.text = Tag.normalizedName(field.stringValue)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard active, !cancelled else { return }
            controlTextDidChange(notification)
            // Menu dismissal and initial focus transfer can briefly end editing.
            // Only dismiss after focus has settled outside this field.
            DispatchQueue.main.async { [weak self] in
                guard let self, active, !cancelled, let field,
                      field.currentEditor() == nil else { return }
                if parent.focusRequest != nil && focusedRequest == nil {
                    requestFocus()
                    return
                }
                parent.onEndEditing?()
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard active, !textView.hasMarkedText() else { return false }
            if let navigate = parent.onNavigate {
                if commandSelector == #selector(NSResponder.moveDown(_:)) { navigate(1); return true }
                if commandSelector == #selector(NSResponder.moveUp(_:)) { navigate(-1); return true }
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)), let cancel = parent.onCancel {
                cancelled = true
                cancel()
                // The owner can ignore cancellation while saving. If the
                // field survives, do not suppress its future editing events.
                DispatchQueue.main.async { [weak self] in
                    guard let self, active else { return }
                    cancelled = false
                }
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            return false
        }
    }
}

final class TagNameTextField: NSTextField {
    var handlesEscape = false
    var windowChanged: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowChanged?()
    }
}

private final class TagNameFormatter: Formatter {
    override func string(for obj: Any?) -> String? { obj as? String }

    override func getObjectValue(_ obj: AutoreleasingUnsafeMutablePointer<AnyObject?>?, for string: String,
                                 errorDescription error: AutoreleasingUnsafeMutablePointer<NSString?>?) -> Bool {
        obj?.pointee = Tag.normalizedName(string) as NSString
        return true
    }

    override func isPartialStringValid(_ partialString: AutoreleasingUnsafeMutablePointer<NSString>,
                                       proposedSelectedRange selection: NSRangePointer?, originalString: String,
                                       originalSelectedRange originalSelection: NSRange,
                                       errorDescription error: AutoreleasingUnsafeMutablePointer<NSString?>?) -> Bool {
        let input = partialString.pointee
        let normalized = Tag.normalizedName(input as String)
        guard normalized != input as String else { return true }

        // A forbidden insertion must also leave an existing selection intact.
        let suffixLength = (originalString as NSString).length - NSMaxRange(originalSelection)
        let insertedLength = input.length - originalSelection.location - suffixLength
        if insertedLength > 0, originalSelection.location + insertedLength <= input.length,
           Tag.normalizedName(input.substring(with: NSRange(location: originalSelection.location, length: insertedLength))).isEmpty {
            partialString.pointee = originalString as NSString
            selection?.pointee = originalSelection
        } else {
            if let selection {
                let start = Tag.normalizedName(input.substring(to: min(selection.pointee.location, input.length))).utf16.count
                let end = Tag.normalizedName(input.substring(to: min(NSMaxRange(selection.pointee), input.length))).utf16.count
                selection.pointee = NSRange(location: start, length: max(0, end - start))
            }
            partialString.pointee = normalized as NSString
        }
        return false
    }
}

struct PlaylistCreator: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var tagIDs = Set<String>()
    @State private var readdedTagIDs = Set<String>()
    @State private var matchAll = false
    @State private var addSelection = false
    @State private var filter = ""
    @State private var selection = TagSelection()
    let existing: Playlist?
    init(model: AppModel, existing: Playlist? = nil) {
        self.model = model; self.existing = existing
        _name = State(initialValue: existing?.name ?? "")
        _tagIDs = State(initialValue: Set(existing?.tagIDs ?? []))
        _matchAll = State(initialValue: existing?.matchAll ?? false)
    }
    var body: some View {
        let tags = filter.isEmpty ? model.tags : model.tags.filter { $0.name.localizedCaseInsensitiveContains(filter) }
        VStack(alignment: .leading, spacing: 10) {
            Text(existing == nil ? "New playlist" : "Edit playlist").font(.title2.bold())
            TextField("Playlist name", text: $name)
            Text("Choose tags for a live playlist, or leave them empty to add tracks yourself.").font(.callout).foregroundStyle(.secondary)
            TagNameField(text: $filter, label: "Find a tag", focusRequest: existing == nil ? nil : 0,
                         onSubmit: { toggleActive(in: tags) }, onNavigate: { selection.navigate($0, in: tags) })
            TagRows(tags: tags, selection: $selection,
                    count: { tagIDs.contains($0.id) ? 1 : 0 }, toggle: toggle)
            Toggle("Match all selected tags", isOn: $matchAll).disabled(tagIDs.count < 2)
            if !model.selected.isEmpty { Toggle("Also add the \(model.selected.count) selected tracks", isOn: $addSelection) }
            Text("New matches append at the bottom. Choose Sort by tracks, then drag tracks to arrange them.").font(.caption).foregroundStyle(.secondary)
            HStack {
                TagPageControls(tags: tags, selection: $selection)
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(existing == nil ? "Create" : "Save") {
                    let ids = addSelection ? model.selected.map(\.id) : []
                    let restoredTagIDs = Array(readdedTagIDs)
                    model.perform { store in
                        let playlist: Playlist
                        if let existing {
                            try await store.renamePlaylist(id: existing.id, name: name)
                            try await store.updatePlaylistTags(id: existing.id, tagIDs: Array(tagIDs), matchAll: matchAll, readdedTagIDs: restoredTagIDs)
                            playlist = existing
                        } else {
                            playlist = try await store.createPlaylist(name: name, tagIDs: Array(tagIDs), matchAll: matchAll)
                        }
                        if !ids.isEmpty { try await store.addToPlaylist(id: playlist.id, trackIDs: ids) }
                    }
                    dismiss()
                }.keyboardShortcut(selection.activeID == nil ? .defaultAction : nil).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width: 440)
        .onChange(of: filter) { selection = TagSelection() }
        .onKeyPress(.downArrow) { selection.navigate(1, in: tags); return .handled }
        .onKeyPress(.upArrow) { selection.navigate(-1, in: tags); return .handled }
        .onKeyPress(.return) {
            guard selection.activeID != nil else { return .ignored }
            toggleActive(in: tags)
            return .handled
        }
    }

    private func toggleActive(in tags: [Tag]) {
        if let tag = tags.first(where: { $0.id == selection.activeID }) { toggle(tag) }
    }

    private func toggle(_ tag: Tag) {
        if tagIDs.remove(tag.id) != nil {
            readdedTagIDs.remove(tag.id)
        } else {
            tagIDs.insert(tag.id)
            if existing?.tagIDs.contains(tag.id) == true { readdedTagIDs.insert(tag.id) }
        }
    }
}

private enum TrackInformationField: CaseIterable, Hashable {
    case title, artist, album, albumArtist, trackNumber, trackTotal, discNumber, discTotal

    var label: String {
        switch self {
        case .title: "Title"
        case .artist: "Artist"
        case .album: "Album"
        case .albumArtist: "Album artist"
        case .trackNumber: "Track number"
        case .trackTotal: "Track total"
        case .discNumber: "Disc number"
        case .discTotal: "Disc total"
        }
    }

    func value(in track: Track) -> String {
        switch self {
        case .title: track.title
        case .artist: track.artist
        case .album: track.album
        case .albumArtist: track.albumArtist
        case .trackNumber: track.trackNumber == 0 ? "" : String(track.trackNumber)
        case .trackTotal: track.trackTotal == 0 ? "" : String(track.trackTotal)
        case .discNumber: track.discNumber == 0 ? "" : String(track.discNumber)
        case .discTotal: track.discTotal == 0 ? "" : String(track.discTotal)
        }
    }

    func apply(_ value: String, to changes: inout MetadataChanges) throws {
        switch self {
        case .title: changes.title = value
        case .artist: changes.artist = value
        case .album: changes.album = value
        case .albumArtist: changes.albumArtist = value
        case .trackNumber, .trackTotal, .discNumber, .discTotal:
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let number = trimmed.isEmpty ? 0 : Int(trimmed), (0...65535).contains(number) else {
                throw LibraryError("\(label) must be a whole number between 0 and 65,535.")
            }
            switch self {
            case .trackNumber: changes.trackNumber = number
            case .trackTotal: changes.trackTotal = number
            case .discNumber: changes.discNumber = number
            case .discTotal: changes.discTotal = number
            default: break
            }
        }
    }
}

struct TrackEditor: View {
    @ObservedObject var model: AppModel
    let tracks: [Track]
    @State private var values: [TrackInformationField: String]
    @State private var cleanupChanges: [String: MetadataChanges] = [:]
    @State private var cleanupPreviewFields = Set<TrackInformationField>()
    @State private var trackNumberWasEdited = false
    @State private var cleanupWasRequested = false
    @State private var artwork: Data?
    @State private var artworkName: String?
    @State private var existingArtwork: NSImage?
    @State private var saving = false
    @State private var completed = 0
    @State private var error: String?
    @State private var result: MetadataBatchResult?
    @State private var saveTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    private var multiple: Bool { tracks.count > 1 }
    private var artworkPreview: NSImage? {
        if let artwork { return NSImage(data: artwork) }
        return existingArtwork
    }
    private var cleanedTrackCount: Int { cleanupChanges.values.filter { !$0.isEmpty }.count }
    private var hasChanges: Bool {
        !multiple || artwork != nil || cleanedTrackCount > 0 || values.values.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    init(model: AppModel, tracks: [Track]) {
        self.model = model
        self.tracks = tracks
        var values: [TrackInformationField: String] = [:]
        for field in TrackInformationField.allCases {
            let first = tracks.first.map { field.value(in: $0) } ?? ""
            if tracks.dropFirst().contains(where: { field.value(in: $0) != first }) {
                values[field] = ""
            } else { values[field] = first }
        }
        _values = State(initialValue: values)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(multiple ? "Information for \(tracks.count) tracks" : "Track information").font(.title2.bold())
            Text(multiple
                 ? (cleanedTrackCount > 0
                    ? "Filled fields apply to every file. Clean data applies each track’s individual cleanup; other empty fields keep existing values. Audio is preserved."
                    : "Filled fields are saved to all selected files. Empty fields keep each file’s existing value. Audio is preserved.")
                 : "Changes are saved directly to this music file. Audio is preserved without re-encoding.")
                .font(.callout).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 12) {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                    ForEach(TrackInformationField.allCases, id: \.self) { field in
                        GridRow {
                            Text(field.label)
                            TextField(field.label, text: Binding(
                                get: { values[field, default: ""] },
                                set: { updateValue($0, for: field) }
                            ), prompt: Text(""))
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(field.label)
                        }
                    }
                }
                if let image = artworkPreview {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 120, height: 120)
                        .accessibilityLabel("Album cover")
                }
                HStack {
                    Button("Choose Artwork…", action: chooseArtwork)
                    Button("Remove Artwork") { artwork = Data(); artworkName = "Artwork will be removed" }
                    if artwork != nil {
                        Button("Keep Existing") { artwork = nil; artworkName = nil }
                    }
                }
                if let artworkName { Text(artworkName).font(.caption).foregroundStyle(.secondary) }
            }.disabled(saving)
            if cleanupWasRequested {
                Text(cleanedTrackCount > 0
                     ? "Cleaned data is ready for \(cleanedTrackCount) \(cleanedTrackCount == 1 ? "track" : "tracks"). Save to apply."
                     : "No numbered titles to clean.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !multiple, let track = tracks.first {
                Text(URL(fileURLWithPath: track.path).lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            if let result, !result.failures.isEmpty {
                Text("\(result.successfulPaths.count) of \(tracks.count) files updated. \(result.failures.count) could not be saved.")
                    .font(.callout).foregroundStyle(.red)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(result.failures.indices, id: \.self) { index in
                            let failure = result.failures[index]
                            Text("\(URL(fileURLWithPath: failure.path).lastPathComponent): \(failure.message)")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.font(.caption).textSelection(.enabled).frame(maxHeight: 100)
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button("Clean data", action: cleanData)
                    .disabled(saving || tracks.isEmpty)
                    .help("Remove leading track numbers from titles and fill missing track numbers.")
                Spacer()
                if saving {
                    ProgressView().controlSize(.small)
                    Text("Saving \(completed) of \(tracks.count)…").font(.caption)
                }
                Button(multiple ? "Save to \(tracks.count) Files" : "Save to File", action: save)
                    .keyboardShortcut(.defaultAction).disabled(saving || !hasChanges)
            }
        }
        .padding(24).frame(width: 510)
        .interactiveDismissDisabled(saving)
        .task(id: tracks.map(\.path)) {
            existingArtwork = nil
            guard !multiple, let track = tracks.first else { return }
            let image = await ArtworkCache.shared.image(for: URL(fileURLWithPath: track.path), pixelSize: 240)
            guard !Task.isCancelled else { return }
            existingArtwork = image
        }
        .onDisappear { saveTask?.cancel() }
    }

    private func updateValue(_ value: String, for field: TrackInformationField) {
        guard values[field, default: ""] != value else { return }
        values[field] = value
        cleanupPreviewFields.remove(field)
        if field == .trackNumber { trackNumberWasEdited = true }
        guard field == .title || field == .trackNumber else { return }
        // A manual value supersedes the preview. In a batch, clearing the
        // field also cancels its cleanup so blank still means keep existing.
        for track in tracks {
            guard var changes = cleanupChanges[track.id] else { continue }
            if field == .title { changes.title = nil }
            else { changes.inferredTrackNumber = nil }
            cleanupChanges[track.id] = changes.isEmpty ? nil : changes
        }
    }

    private func cleanData() {
        cleanupWasRequested = true
        let titleIsPreview = cleanupPreviewFields.contains(.title)
        let enteredTitle = values[.title, default: ""]
        let usesEnteredTitle = !titleIsPreview && (!multiple || !enteredTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        var pending = cleanupChanges
        for track in tracks {
            var changes = pending[track.id] ?? MetadataChanges()
            // Repeated clicks must not strip another number from a title that
            // has already been cleaned, such as "01 99 Problems".
            if changes.title == nil {
                let source = usesEnteredTitle ? enteredTitle : track.title
                if let cleaned = TrackTitleCleanup(title: source) {
                    changes.title = cleaned.title
                    if track.trackNumber == 0, !trackNumberWasEdited {
                        changes.inferredTrackNumber = cleaned.trackNumber
                    }
                }
            }
            pending[track.id] = changes.isEmpty ? nil : changes
        }
        cleanupChanges = pending
        if pending.values.contains(where: { $0.title != nil }) {
            values[.title] = commonValue(tracks.map {
                pending[$0.id]?.title ?? (usesEnteredTitle ? enteredTitle : $0.title)
            })
            cleanupPreviewFields.insert(.title)
        }
        if !pending.isEmpty, !trackNumberWasEdited {
            values[.trackNumber] = commonValue(tracks.map {
                let number = $0.trackNumber == 0 ? pending[$0.id]?.inferredTrackNumber ?? 0 : $0.trackNumber
                return number == 0 ? "" : String(number)
            })
            cleanupPreviewFields.insert(.trackNumber)
        }
    }

    private func commonValue(_ values: [String]) -> String {
        guard let first = values.first, values.dropFirst().allSatisfy({ $0 == first }) else { return "" }
        return first
    }

    private func chooseArtwork() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.jpeg, .png, .webP]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= 20 * 1024 * 1024 else { error = "Choose artwork smaller than 20 MB."; return }
            let original = try Data(contentsOf: url)
            let prepared = try ArtworkImport.prepare(original)
            artwork = prepared
            artworkName = prepared == original ? url.lastPathComponent
                : url.deletingPathExtension().lastPathComponent + ".jpg (converted from WebP)"
        } catch { self.error = error.localizedDescription }
    }

    private func save() {
        guard !saving, hasChanges else { return }
        var changes = MetadataChanges()
        do {
            for field in TrackInformationField.allCases {
                // Common cleanup previews are display-only; individual values
                // must remain per-file, including inferred-number safeguards.
                if cleanupPreviewFields.contains(field) { continue }
                let value = values[field, default: ""]
                if multiple && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                try field.apply(value, to: &changes)
            }
        } catch { self.error = error.localizedDescription; return }
        changes.artwork = artwork
        let pendingChanges = changes
        let pendingCleanup = cleanupChanges
        saving = true; error = nil; result = nil; completed = 0
        let editedTracks = tracks.filter { !(pendingCleanup[$0.id] ?? MetadataChanges()).merging(pendingChanges).isEmpty }
        let updateToken = model.beginUpdatingTracks(editedTracks)
        saveTask = Task {
            let result = await MetadataEditor.write(tracks: tracks, changes: pendingChanges, perTrackChanges: pendingCleanup) { count in
                Task { @MainActor in completed = count }
            }
            if !result.successfulPaths.isEmpty {
                ArtworkCache.shared.clearMemory()
            }
            model.finishUpdatingTracks(updateToken, tracks: editedTracks, successfulPaths: result.successfulPaths)
            self.result = result
            saving = false
            saveTask = nil
            if result.cancelled { error = "Saving stopped. Files already updated have been kept." }
            else if result.failures.isEmpty { dismiss() }
        }
    }
}

struct EqualizerView: View {
    @ObservedObject var player: PlaybackController
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("Equalizer").font(.title2.bold()); Spacer()
                Toggle("Enabled", isOn: $player.eqEnabled).toggleStyle(.switch)
            }
            ForEach(0..<10) { index in
                HStack {
                    Text(frequencyLabel(PlaybackController.eqFrequencies[index])).frame(width: 60, alignment: .leading)
                    Slider(value: Binding(get: { player.eqGains[index] }, set: { player.eqGains[index] = $0 }), in: -12...12)
                    Text(String(format: "%+.0f dB", player.eqGains[index])).monospacedDigit().frame(width: 56)
                }
            }
            HStack {
                Text("Preamp").frame(width: 60, alignment: .leading)
                Slider(value: $player.preamp, in: -12...0)
                Text(String(format: "%+.0f dB", player.preamp)).monospacedDigit().frame(width: 56)
            }
            Text("Reduce preamp when boosting bands to leave room for peaks and avoid distortion.").font(.caption).foregroundStyle(.secondary)
            Divider()
            Text(player.outputDescription).font(.callout.bold())
            Text(player.bitPerfectExplanation).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Reset", action: player.resetEQ)
                Menu("Presets") {
                    Button("Warm") { player.eqGains = [3, 2, 1, 0, 0, 0, -1, -1, 0, 0]; player.preamp = -3; player.eqEnabled = true }
                    Button("Vocal") { player.eqGains = [-2, -2, -1, 0, 1, 2, 3, 2, 0, -1]; player.preamp = -3; player.eqEnabled = true }
                }.frame(width: 100)
                Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 480)
    }
    private func frequencyLabel(_ value: Float) -> String { value >= 1000 ? "\(Int(value / 1000))k Hz" : "\(Int(value)) Hz" }
}

struct QueueView: View {
    let player: PlaybackController
    @State private var queue: [Track] = []
    @State private var currentIndex = 0
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("Play queue").font(.title2.bold()); Spacer(); Button("Done") { dismiss() } }
            Text("A snapshot of your playback order. Playlist edits do not interrupt this queue.").font(.caption).foregroundStyle(.secondary)
            List(queue.indices, id: \.self) { index in
                let track = queue[index]
                HStack {
                    Image(systemName: index == currentIndex ? "speaker.wave.2.fill" : "music.note").frame(width: 20)
                    VStack(alignment: .leading) { Text(track.title); Text(track.artist).font(.caption).foregroundStyle(.secondary) }
                    Spacer(); Text(timeLabel(track.duration)).font(.caption.monospacedDigit())
                }
            }
        }.padding(24).frame(width: 520, height: 480)
            // Queue rows do not depend on the playback clock. Subscribe only to
            // the two values they display, avoiding full-list work every tick.
            .onReceive(player.$queue) { queue = $0 }
            .onReceive(player.$currentIndex.removeDuplicates()) { currentIndex = $0 }
    }
}

struct AudioDiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var report = "Select a short audio file to inspect decoding without playing sound. This does not modify the file."
    @State private var busy = false
    @State private var inspectionTask: Task<Void, Never>?
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Audio diagnostics").font(.title2.bold())
            ScrollView { Text(report).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            HStack {
                Button("Inspect File…") {
                    let panel = NSOpenPanel(); panel.allowedContentTypes = [.mp3, .mpeg4Audio]
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    busy = true
                    inspectionTask?.cancel()
                    inspectionTask = Task {
                        let result = await AudioValidation.inspect(path: url.path)
                        guard !Task.isCancelled else { return }
                        report = result
                        busy = false
                    }
                }.disabled(busy)
                if busy { ProgressView().controlSize(.small) }
                Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 640, height: 420)
            .onDisappear { inspectionTask?.cancel() }
    }
}
