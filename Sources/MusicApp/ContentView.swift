import SwiftUI
import AppKit
import MusicCore

struct ContentView: View {
    @ObservedObject var model: AppModel
    private var search: String { model.searchText }
    @State private var showListeningSettings = false
    @State private var renamingTag: Tag?
    @State private var searchFocused = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.openWindow) private var openWindow
    private var palette: PlayerPalette { PlayerPalette(primaryColor: model.albumColor, isDark: colorScheme == .dark) }
    private var isSearching: Bool { !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var sidebarSelection: Color {
        Color(.sRGB, white: colorScheme == .dark ? 17.0 / 255 : 238.0 / 255, opacity: 1)
    }
    private var searchOutline: Color {
        (colorScheme == .dark ? Color.white : Color.black).opacity(searchFocused ? 0.40 : 0.12)
    }
    var body: some View {
        HSplitView {
            sidebar.frame(minWidth: 170, idealWidth: 190, maxWidth: 240)
            VStack(spacing: 0) {
                library
                    .frame(maxHeight: .infinity, alignment: .top)
                PlayerBar(player: model.player, model: model)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(palette.foreground.color.opacity(0.16))
                            .frame(height: 1 / displayScale)
                            .allowsHitTesting(false)
                    }
                    .anchorPreference(key: PlayerBarBoundsKey.self, value: .bounds) { $0 }
            }
            .frame(minWidth: 600, maxHeight: .infinity)
            .overlayPreferenceValue(PlayerBarBoundsKey.self) { anchor in
                GeometryReader { geometry in
                    if let anchor {
                        let playerFrame = geometry[anchor]
                        // The full column owns the slider so its native
                        // hit area can straddle the player's top border.
                        SeekControl(player: model.player, timeLabelsBelowRail: true)
                            .controlSize(.mini)
                            .padding(.horizontal, 8)
                            .frame(width: playerFrame.width)
                            .position(x: playerFrame.midX, y: playerFrame.minY)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background.color)
        .foregroundStyle(palette.foreground.color)
        .tint(palette.accent.color)
        .environment(\.playerPalette, palette)
        .sheet(isPresented: $model.showTags) { TagEditor(model: model) }
        .sheet(isPresented: $model.showPlaylistCreator) { PlaylistCreator(model: model) }
        .sheet(item: $model.trackEditRequest) { request in
            TrackEditor(model: model, tracks: request.tracks)
        }
        .sheet(isPresented: $model.showQueue) { QueueView(player: model.player) }
        .sheet(isPresented: $model.showDiagnostics) { AudioDiagnosticsView() }
        .sheet(item: $model.editingPlaylist) { PlaylistCreator(model: model, existing: $0) }
        .sheet(isPresented: $model.showEQ) { EqualizerView(player: model.player) }
        .onChange(of: model.tags.map(\.id)) { _, ids in
            if let renamingTag, !ids.contains(renamingTag.id) { self.renamingTag = nil }
        }
        .onChange(of: model.searchFocusRequest) { _, _ in
            if !searchFocused { searchFocused = true }
        }
        .onChange(of: model.playlistFocusRequest) { _, _ in
            searchFocused = false
        }
        .task(id: search) {
            try? await Task.sleep(for: .milliseconds(180))
            // Programmatic searches (including Command K) update the query
            // immediately. Only new text input reaches this debounced search.
            guard !Task.isCancelled, model.query.search != search else { return }
            model.updateSearch(search, scope: .all)
        }
    }
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 22) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("LIBRARY").font(.system(size: 10, weight: .semibold)).foregroundStyle(palette.secondaryForeground.color).padding(.bottom, 4)
                    SidebarRow(symbol: "magnifyingglass", iconColor: palette.secondaryForeground.color,
                               background: searchFocused ? palette.sidebar.color : .clear, outline: searchOutline) {
                        HStack(spacing: 6) {
                            SearchTextField(model: model, focused: $searchFocused)
                            if !search.isEmpty {
                                Button {
                                    model.clearSearch()
                                    searchFocused = true
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(palette.secondaryForeground.color)
                                        .frame(width: 18, height: 18)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Clear search")
                                .help("Clear search (Esc)")
                            }
                        }
                    }
                    .simultaneousGesture(TapGesture().onEnded { searchFocused = true })
                    libraryNavigation
                    HStack {
                        Text("PLAYLISTS").font(.system(size: 10, weight: .semibold)).foregroundStyle(palette.secondaryForeground.color)
                        Spacer()
                        Button { model.showPlaylistCreator = true } label: { Image(systemName: "plus") }.buttonStyle(.plain).help("New playlist")
                    }.padding(.top, 24)
                    playlistNavigation
                    Text("TAGS").font(.system(size: 10, weight: .semibold)).foregroundStyle(palette.secondaryForeground.color).padding(.top, 24)
                    tagNavigation
                }
            }
            Spacer(minLength: 0)
            Button {
                searchFocused = false
                model.chooseFolder()
            } label: {
                SidebarRow(symbol: "folder", iconColor: palette.secondaryForeground.color) { Text("Music folder") }
            }
                .buttonStyle(.plain).disabled(model.scanning).foregroundStyle(palette.secondaryForeground.color).help(model.root?.path ?? "Choose music folder")
        }.padding(EdgeInsets(top: 40, leading: 18, bottom: 18, trailing: 18))
            .frame(maxHeight: .infinity)
            .background(palette.sidebar.color)
    }

    private var libraryNavigation: some View {
        VStack(alignment: .leading, spacing: 0) {
            navigationButton("All music", symbol: "music.note.list", selected: !model.isMostPlayed && model.query.playlistID == nil && model.query.tagID == nil && !model.query.isRecentlyAdded) {
                navigate(to: LibraryQuery())
            }
            navigationButton("Most played", symbol: "chart.bar.fill", selected: model.isMostPlayed) {
                navigate(to: LibraryQuery(sort: .mostPlayed, ascending: false, mostPlayedIDs: []))
            }
            navigationButton("Recently added", symbol: "clock", selected: !model.isMostPlayed && model.query.playlistID == nil && model.query.tagID == nil && model.query.isRecentlyAdded) {
                navigate(to: LibraryQuery(sort: .added, ascending: false))
            }
        }
    }

    @ViewBuilder private var playlistNavigation: some View {
        if !model.playlists.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(model.playlists) { playlist in
                    let name = PlaylistSidebarName(playlist.name)
                    navigationButton(name.title, symbol: playlist.tagIDs.isEmpty ? "music.note.list" : "line.3.horizontal.decrease.circle", emoji: name.emoji, selected: model.query.playlistID == playlist.id,
                                     dragItem: SidebarDragItem(kind: .playlist, id: playlist.id, title: playlist.name,
                                                               acceptsTagDrops: !playlist.tagIDs.isEmpty)) {
                        navigate(to: LibraryQuery(playlistID: playlist.id))
                    }
                    .accessibilityLabel(playlist.name)
                    .contextMenu {
                        Button("Edit Playlist…") { model.editingPlaylist = playlist }
                        Button("Restore Excluded Tracks") { model.perform { try await $0.restoreExcludedTracks(playlistID: playlist.id) } }
                        Button("Delete Playlist", role: .destructive) {
                            model.perform { try await $0.deletePlaylist(id: playlist.id) }
                            if model.query.playlistID == playlist.id { navigate(to: LibraryQuery()) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var tagNavigation: some View {
        if !model.tags.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(model.tags) { tag in
                    if let editingTag = renamingTag, editingTag.id == tag.id {
                        SidebarTagRenamer(model: model, tag: editingTag,
                                          background: model.query.tagID == tag.id ? sidebarSelection : .clear) {
                            if renamingTag?.id == tag.id { renamingTag = nil }
                        }
                    } else {
                        navigationButton(tag.name, symbol: "number", selected: model.query.tagID == tag.id,
                                         dragItem: SidebarDragItem(kind: .tag, id: tag.id, title: "#" + tag.name)) {
                            navigate(to: LibraryQuery(tagID: tag.id))
                        }
                        .contextMenu {
                            Button("Rename Tag") {
                                searchFocused = false
                                // Wait for menu tracking to finish restoring focus
                                // before mounting the inline editor.
                                RunLoop.main.perform(inModes: [.default]) {
                                    renamingTag = tag
                                }
                            }
                            Button("Delete Tag", role: .destructive) {
                                model.perform { try await $0.deleteTag(id: tag.id) }
                                if model.query.tagID == tag.id { navigate(to: LibraryQuery()) }
                            }
                        }
                    }
                }
            }
        }
    }

    private func navigate(to destination: LibraryQuery) {
        model.searchText = ""
        model.query = destination
        model.updateQuery()
    }

    private func navigationButton(_ title: String, symbol: String, emoji: String? = nil, selected: Bool,
                                  dragItem: SidebarDragItem? = nil, action: @escaping () -> Void) -> some View {
        let activate = {
            searchFocused = false
            action()
        }
        return Button(action: activate) {
            SidebarRow(symbol: symbol, emoji: emoji, iconColor: palette.foreground.color, background: selected ? sidebarSelection : .clear) {
                Text(title)
            }.foregroundStyle(palette.foreground.color)
        }.buttonStyle(.plain)
            .overlay {
                if let dragItem {
                    SidebarDragDrop(model: model, item: dragItem, color: palette.foreground.nsColor, onClick: activate)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityHidden(true)
                }
            }
    }
    private var library: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.title).font(.system(size: 28, weight: .semibold))
                    HStack(spacing: 8) {
                        if model.scanning { ProgressView().controlSize(.mini) }
                        Text(librarySummary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !model.scanWarnings.isEmpty {
                            Button("Details") { model.error = model.scanWarnings.prefix(12).joined(separator: "\n") }
                                .buttonStyle(.plain)
                                .fixedSize()
                        }
                    }.font(.callout).foregroundStyle(palette.secondaryForeground.color)
                }
                Spacer()
                Button { openWindow(id: "mini") } label: { Image(systemName: "pip") }.buttonStyle(.plain).help("Mini player · ⌥⌘M")
            }.padding(24)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    libraryActions
                    if model.isMostPlayed { listeningSettingsButtons }
                    moreLibraryActions
                    Spacer()
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        libraryActions
                        if !model.isMostPlayed { moreLibraryActions }
                        Spacer()
                    }
                    if model.isMostPlayed {
                        HStack(spacing: 6) {
                            listeningSettingsButtons
                            moreLibraryActions
                            Spacer()
                        }
                    }
                }
            }.controlSize(.small).padding(.horizontal, 24).padding(.bottom, 18)
            Group {
                if model.root == nil {
                    ContentUnavailableView {
                        Label("Your music, in its place", systemImage: "music.note.house")
                    } description: {
                        Text("Choose your music folder. Music finds MP3 and M4A files in every subfolder, without importing copies.")
                    } actions: { Button("Choose Music Folder…", action: model.chooseFolder).buttonStyle(.borderedProminent) }
                } else if model.count == 0 && !model.scanning {
                    if model.isMostPlayed && !isSearching {
                        ContentUnavailableView {
                            Label("No listening history yet", systemImage: "chart.bar")
                        } description: {
                            Text("Play some music. Your most played songs from the last \(model.listeningSettings.retentionDays) days will appear here.")
                        }
                    } else { ContentUnavailableView.search(text: search) }
                } else { TrackTable(model: model) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .multilineTextAlignment(.center)
        }
    }

    @ViewBuilder private var libraryActions: some View {
        Button { model.showTags = true } label: { Label("Tags", systemImage: "number") }.disabled(model.selected.isEmpty)
        RandomizeButton(player: model.player)
        if isSearching {
            Button(model.query.searchScope.buttonTitle) {
                model.updateSearch(search, scope: model.query.searchScope.next)
            }
            .fixedSize()
            .help("Change search scope. Next: \(model.query.searchScope.next.buttonTitle).")
        }
        if model.query.playlistID != nil || model.query.tagID != nil {
            Button("Sort by tracks") { model.setSort(.position, ascending: true) }
                .help(model.query.playlistID != nil
                      ? "Sort by each track's position in this playlist. Drag rows to change that order."
                      : "Sort by each track's position in this tag, ordered alphabetically by title.")
        }
    }

    private var moreLibraryActions: some View {
        Menu {
            Button("Play Next") { model.player.playNext(model.selected) }
            Button("Add to Queue") { model.player.addToQueue(model.selected) }
            Menu("Add to Playlist") {
                ForEach(model.playlists) { playlist in
                    Button(playlist.name) {
                        let ids = model.selected.map(\.id)
                        model.perform { try await $0.addToPlaylist(id: playlist.id, trackIDs: ids) }
                    }
                }
            }.disabled(model.playlists.isEmpty)
            Button("Edit Track Information…", action: model.editSelectedTrackInformation).disabled(model.selected.isEmpty)
            Button("Reveal in Finder", action: model.revealSelection)
        } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24)
            .accessibilityLabel("More actions")
            .disabled(model.selected.isEmpty)
    }

    private var listeningSettingsButtons: some View {
        HStack(spacing: 6) {
            Button("Remember for \(model.listeningSettings.retentionDays) days") { showListeningSettings = true }
            Button("Show top \(model.listeningSettings.topPercent)%") { showListeningSettings = true }
        }
        .fixedSize()
        .popover(isPresented: $showListeningSettings) { ListeningSettingsView(model: model) }
    }

    private var librarySummary: String {
        var parts = ["\(model.count.formatted()) tracks"]
        if !model.selected.isEmpty { parts.append("\(model.selected.count.formatted()) selected") }
        if !model.status.isEmpty { parts.append(model.status) }
        return parts.joined(separator: " · ")
    }
}

private extension SearchScope {
    var buttonTitle: String {
        switch self {
        case .all: "Search everything"
        case .title: "Search title"
        case .album: "Search albums"
        case .artist: "Search artists"
        }
    }

    var next: Self {
        switch self {
        case .all: .title
        case .title: .album
        case .album: .artist
        case .artist: .all
        }
    }
}

private struct PlaylistSidebarName {
    let emoji: String?
    let title: String

    init(_ name: String) {
        if let first = name.first {
            let scalars = first.unicodeScalars
            // A Character preserves joined emoji and flags. Plain digits, #,
            // and * have the Emoji property too, but need a keycap to be icons.
            let isEmoji = scalars.contains { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 0x7F) }
                || (scalars.contains { $0.value == 0x20E3 } && scalars.contains { $0.properties.isEmoji })
            if isEmoji && !scalars.contains(where: { $0.value == 0xFE0E }) {
                emoji = String(first)
                title = String(name.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                return
            }
        }
        emoji = nil
        title = name
    }
}

/// Search, navigation, and the folder action share one geometry so native label
/// styles and varying SF Symbol widths cannot shift their icon/text columns.
private struct SidebarRow<Content: View>: View {
    let symbol: String
    var emoji: String? = nil
    let iconColor: Color
    var background: Color = .clear
    var outline: Color?
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7)
        HStack(spacing: 6) {
            Group {
                if let emoji { Text(emoji).accessibilityHidden(true) }
                else { Image(systemName: symbol).foregroundStyle(iconColor) }
            }.frame(width: 16, height: 18)
            content.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 13, weight: .regular))
        .lineLimit(1)
        .frame(maxWidth: .infinity, minHeight: 18, maxHeight: 18, alignment: .leading)
        .padding(8)
        .background(background, in: shape)
        .overlay {
            if let outline { shape.strokeBorder(outline, lineWidth: 1).allowsHitTesting(false) }
        }
        .contentShape(Rectangle())
    }
}

private struct SidebarTagRenamer: View {
    @ObservedObject var model: AppModel
    let tag: Tag
    let background: Color
    let onFinish: () -> Void
    @Environment(\.playerPalette) private var palette
    @State private var name: String
    @State private var saving = false
    @State private var error: String?
    @State private var focusRequest = 0

    init(model: AppModel, tag: Tag, background: Color, onFinish: @escaping () -> Void) {
        self.model = model
        self.tag = tag
        self.background = background
        self.onFinish = onFinish
        _name = State(initialValue: tag.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SidebarRow(symbol: "number", iconColor: palette.foreground.color, background: background,
                       outline: palette.foreground.color.opacity(0.4)) {
                TagNameField(text: $name, label: "Tag name", isInline: true,
                             textColor: palette.foreground.nsColor, focusRequest: focusRequest,
                             onSubmit: save, onCancel: cancel, onEndEditing: cancel)
                    .disabled(saving)
                    .help("Enter to save · Esc to cancel")
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
            }
        }
        .onChange(of: name) { _, _ in error = nil }
    }

    private func cancel() {
        guard !saving else { return }
        onFinish()
    }

    private func save() {
        guard !saving else { return }
        let newName = Tag.normalizedName(name)
        guard newName != tag.name else { onFinish(); return }
        guard !newName.isEmpty else { showError("Enter a tag name."); return }
        guard let store = model.store else {
            showError("The music library is unavailable. Try again shortly.")
            return
        }
        saving = true
        error = nil
        Task {
            do {
                try await store.renameTag(id: tag.id, name: newName)
                await model.refresh()
                onFinish()
            } catch {
                saving = false
                showError(error.localizedDescription)
            }
        }
    }

    private func showError(_ message: String) {
        error = message
        focusRequest += 1
    }
}

private struct ListeningSettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var days: String
    @State private var percent: String

    init(model: AppModel) {
        self.model = model
        _days = State(initialValue: String(model.listeningSettings.retentionDays))
        _percent = State(initialValue: String(model.listeningSettings.topPercent))
    }

    private var valid: Bool {
        guard let days = Int(days), let percent = Int(percent) else { return false }
        return ListeningHistorySettings.retentionRange.contains(days) && ListeningHistorySettings.percentageRange.contains(percent)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Most played settings").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    Text("Remember for")
                    TextField("14", text: $days).frame(width: 65).accessibilityLabel("Days to remember")
                    Text("days")
                }
                GridRow {
                    Text("Show top")
                    TextField("75", text: $percent).frame(width: 65).accessibilityLabel("Most played percentage")
                    Text("%")
                }
            }.textFieldStyle(.roundedBorder)
            Text("Choose 1–3,650 days and 1–100% of songs with listening history. Songs are ranked by time played.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Older listening history is permanently deleted. Increasing the window won’t restore it.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    guard valid, let days = Int(days), let percent = Int(percent) else { return }
                    model.setListeningSettings(retentionDays: days, topPercent: percent)
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }.padding(20).frame(width: 340)
    }
}

struct CoverArt: View {
    @Environment(\.playerPalette) private var palette
    let track: Track?
    let size: CGFloat
    var revision: Int = 0
    var cornerRadius: CGFloat = MusicLayout.coverCornerRadius
    var pixelSize: Int? = nil
    @State private var image: NSImage?
    private var requestedPixels: Int { min(1024, max(32, pixelSize ?? Int(size * 2))) }
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius).fill(palette.alternateRow.color)
            if let image { Image(nsImage: image).resizable().scaledToFill() }
            else { Image(systemName: "music.note").font(.system(size: size * 0.35)).foregroundStyle(palette.secondaryForeground.color) }
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .task(id: "\(track?.path ?? "")|\(revision)|\(requestedPixels)") {
                guard !Task.isCancelled else { return }
                guard let track else {
                    image = nil
                    return
                }
                // Keep the displayed cover while the next request resolves.
                // A confirmed missing cover then replaces it with the placeholder.
                let loaded = await ArtworkCache.shared.image(for: URL(fileURLWithPath: track.path), pixelSize: requestedPixels, priority: .playing)
                guard !Task.isCancelled else { return }
                image = loaded
            }
    }
}

private struct PlayerBarBoundsKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct PlayerBar: View {
    @Environment(\.playerPalette) private var palette
    @ObservedObject var player: PlaybackController
    @ObservedObject var model: AppModel
    var body: some View {
        HStack(spacing: 12) {
            CoverArt(track: player.currentTrack, size: MusicLayout.coverSize, revision: model.revision)
            VStack(alignment: .leading, spacing: 4) {
                Text(player.currentTrack?.title ?? "Ready when you are").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(palette.titleForeground.color)
                Text(player.currentTrack?.artist ?? "Choose a track to start listening").font(.caption).foregroundStyle(palette.secondaryForeground.color).lineLimit(1)
            }.frame(minWidth: 80, maxWidth: .infinity, alignment: .leading)
            TransportControls(player: player, spacing: 12)
                .fixedSize()
            HStack(spacing: 6) {
                Image(systemName: "speaker.wave.2").foregroundStyle(palette.secondaryForeground.color)
                Slider(value: $player.volume, in: 0...1).frame(width: 70).accessibilityLabel("Player volume")
            }
            HStack(spacing: 12 - 2 * MusicLayout.playerButtonPadding) {
                Button { model.showQueue = true } label: {
                    Image(systemName: "list.bullet").playerButtonHitPadding()
                }.help("Play queue")
                Button { model.showEQ = true } label: {
                    Image(systemName: "slider.vertical.3").playerButtonHitPadding()
                }.help("Equalizer")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, -MusicLayout.playerButtonPadding)
            if let error = player.errorMessage {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help(error)
                    .accessibilityLabel("Playback error: \(error)")
            }
        }
        .padding(.horizontal, MusicLayout.contentInset)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }
}

private struct RandomizeButton: View {
    @ObservedObject var player: PlaybackController

    var body: some View {
        Button { player.shuffleMode = player.nextShuffleMode } label: {
            Label(player.shuffleMode.buttonTitle, systemImage: "shuffle")
        }
        .fixedSize()
        .accessibilityLabel("Randomize: \(player.shuffleMode.buttonTitle)")
        .disabled(!player.canSelectShuffleMode(.albums))
        .help("Randomize · ⌘R. Next: \(player.nextShuffleMode.buttonTitle).")
    }
}

struct TransportControls: View {
    @Environment(\.playerPalette) private var palette
    @ObservedObject var player: PlaybackController
    var spacing: CGFloat = 24
    var body: some View {
        HStack(spacing: spacing - 2 * MusicLayout.playerButtonPadding) {
            Menu {
                ForEach(ShuffleMode.allCases, id: \.self) { mode in
                    Button(mode.buttonTitle) { player.shuffleMode = mode }
                        .disabled(!player.canSelectShuffleMode(mode))
                }
            } label: {
                Image(systemName: "shuffle")
                    .foregroundStyle(player.shuffleMode == .off ? palette.secondaryForeground.color : palette.accent.color)
                    .playerButtonHitPadding()
            }
            .menuStyle(.borderlessButton)
            .frame(width: 24 + 2 * MusicLayout.playerButtonPadding)
            .help("Shuffle")
            Button(action: player.previous) {
                Image(systemName: "backward.end.fill").playerButtonHitPadding()
            }.help("Previous track")
            Button(action: player.togglePlayPause) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 18)).frame(width: 36, height: 32)
                    .playerButtonHitPadding()
            }.help("Play / Pause")
            Button(action: player.next) {
                Image(systemName: "forward.end.fill").playerButtonHitPadding()
            }.help("Next track")
            Menu {
                Button("Repeat off") { player.repeatMode = .off }
                Button("Repeat all") { player.repeatMode = .all }
                Button("Repeat one") { player.repeatMode = .one }
            } label: {
                Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                    .foregroundStyle(player.repeatMode == .off ? palette.secondaryForeground.color : palette.accent.color)
                    .playerButtonHitPadding()
            }
            .menuStyle(.borderlessButton)
            .frame(width: 24 + 2 * MusicLayout.playerButtonPadding)
            .help("Repeat")
        }
        .buttonStyle(.plain)
        // Padding grows each target; smaller gaps and these outer insets keep
        // every visible icon center and the group's allocated width unchanged.
        .padding(.horizontal, -MusicLayout.playerButtonPadding)
    }
}

private extension View {
    func playerButtonHitPadding() -> some View {
        padding(MusicLayout.playerButtonPadding).contentShape(Rectangle())
    }
}

struct SeekControl: View {
    @Environment(\.playerPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var player: PlaybackController
    var timeLabelsBelowRail = false
    var stacked = false
    @State private var scrubbing = false
    @State private var pendingSeek: Double?
    var body: some View {
        Group {
            if stacked {
                VStack(spacing: 6) {
                    HStack {
                        Text(timeLabel(pendingSeek ?? player.elapsed))
                        Spacer()
                        Text(timeLabel(player.duration))
                    }
                    .font(.system(size: 13).monospacedDigit())
                    .allowsHitTesting(false)
                    slider.frame(height: 16)
                }
            } else {
                HStack(spacing: 10) {
                    timestamp(pendingSeek ?? player.elapsed, alignment: .trailing)
                    slider
                    timestamp(player.duration, alignment: .leading)
                }
                .font(.system(size: 10, design: .monospaced))
            }
        }
        .foregroundStyle(palette.secondaryForeground.color)
        .onChange(of: player.currentTrack?.id) { _, _ in
            scrubbing = false
            pendingSeek = nil
        }
    }

    private var slider: some View {
        SeekSlider(value: Binding(get: { pendingSeek ?? min(player.elapsed, max(player.duration, 0.01)) }, set: { pendingSeek = $0 }),
                       maximum: max(player.duration, 0.01), progressColor: palette.playingBackground.nsColor,
                       unplayedTint: (colorScheme == .dark ? NSColor.white : NSColor.black).withAlphaComponent(0.04)) { editing in
                if editing { scrubbing = true }
                else {
                    if scrubbing, let pendingSeek { player.seek(to: pendingSeek) }
                    self.pendingSeek = nil
                    scrubbing = false
                }
            }.frame(maxWidth: .infinity).disabled(player.currentTrack == nil)
    }

    private func timestamp(_ seconds: Double, alignment: Alignment) -> some View {
        Text(timeLabel(seconds))
            .frame(width: 40, alignment: alignment)
            .visualEffect { [timeLabelsBelowRail] content, geometry in
                // Keep the rail centered on the player's edge while placing
                // the full label below it, without changing slider geometry.
                content.offset(y: timeLabelsBelowRail ? geometry.size.height / 2 : 0)
            }
            .allowsHitTesting(false)
    }
}

/// Native seeking keeps mouse, keyboard and accessibility behavior while its
/// thumb stays white independently of the artwork-colored played portion.
private struct SeekSlider: NSViewRepresentable {
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled
    @Binding var value: Double
    let maximum: Double
    let progressColor: NSColor
    let unplayedTint: NSColor
    let onEditingChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WhiteThumbSlider {
        let slider = WhiteThumbSlider(frame: .zero)
        slider.cell = WhiteThumbSliderCell()
        slider.sliderType = .linear
        slider.isVertical = false
        slider.minValue = 0
        slider.isContinuous = true
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.valueChanged(_:))
        slider.onEditingChanged = { [weak coordinator = context.coordinator] editing in
            coordinator?.parent.onEditingChanged(editing)
        }
        slider.setAccessibilityLabel("Playback position")
        return slider
    }

    func updateNSView(_ slider: WhiteThumbSlider, context: Context) {
        context.coordinator.parent = self
        slider.maxValue = maximum
        slider.doubleValue = min(maximum, max(0, value))
        slider.isEnabled = isEnabled
        slider.trackFillColor = progressColor
        if let cell = slider.cell as? WhiteThumbSliderCell {
            cell.progressColor = progressColor
            cell.unplayedTint = unplayedTint
        }
        slider.needsDisplay = true
        switch controlSize {
        case .mini: slider.controlSize = .mini
        case .small: slider.controlSize = .small
        case .large: slider.controlSize = .large
        default: slider.controlSize = .regular
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WhiteThumbSlider, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 200, height: nsView.intrinsicContentSize.height)
    }

    final class Coordinator: NSObject {
        var parent: SeekSlider
        init(_ parent: SeekSlider) { self.parent = parent }

        @objc func valueChanged(_ slider: WhiteThumbSlider) {
            // Keyboard and accessibility adjustments have no mouse-tracking
            // session, so commit each of those native actions immediately.
            if !slider.isTrackingMouse { parent.onEditingChanged(true) }
            parent.value = slider.doubleValue
            if !slider.isTrackingMouse { parent.onEditingChanged(false) }
        }
    }
}

private final class WhiteThumbSlider: NSSlider {
    var onEditingChanged: ((Bool) -> Void)?
    private(set) var isTrackingMouse = false

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isTrackingMouse = true
        onEditingChanged?(true)
        defer {
            isTrackingMouse = false
            onEditingChanged?(false)
        }
        super.mouseDown(with: event)
    }
}

private final class WhiteThumbSliderCell: NSSliderCell {
    var progressColor = NSColor.controlAccentColor
    var unplayedTint = NSColor.clear

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        // Gently strengthen the native rail, then paint the exact album color
        // over its played portion. Both passes keep AppKit's bar geometry.
        super.drawBar(inside: rect, flipped: flipped)
        let rail = barRect(flipped: flipped)
        guard !rail.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(roundedRect: rail, xRadius: rail.height / 2, yRadius: rail.height / 2).addClip()
        NSGraphicsContext.current?.cgContext.setAlpha(1)
        unplayedTint.setFill()
        rail.fill()
        guard maxValue > minValue, doubleValue > minValue else { return }
        let end = min(rail.maxX, max(rail.minX, knobRect(flipped: flipped).midX))
        progressColor.withAlphaComponent(1).setFill()
        NSRect(x: rail.minX, y: rail.minY, width: end - rail.minX, height: rail.height).fill()
    }

    override func drawKnob(_ knobRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
        shadow.shadowBlurRadius = 1
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.set()
        // AppKit's regular control can reserve a taller knob rectangle. Keep
        // the visible thumb circular within that native hit-testing geometry.
        let diameter = min(knobRect.width, knobRect.height)
        let circle = NSRect(x: knobRect.midX - diameter / 2, y: knobRect.midY - diameter / 2,
                            width: diameter, height: diameter)
        let knob = NSBezierPath(ovalIn: circle.insetBy(dx: 0.5, dy: 0.5))
        NSColor.white.setFill()
        knob.fill()
        NSColor.black.withAlphaComponent(0.12).setStroke()
        knob.lineWidth = 0.5
        knob.stroke()
    }
}

