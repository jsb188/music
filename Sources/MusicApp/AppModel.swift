import AppKit
import Combine
import SwiftUI
import MusicCore

struct TrackRevealRequest: Equatable {
    let id = UUID()
    let trackID: String
    let query: LibraryQuery
}

struct TrackEditRequest: Identifiable {
    let id = UUID()
    let tracks: [Track]
}

@MainActor final class AppModel: ObservableObject {
    private typealias SortOrder = (sort: TrackSort, ascending: Bool)

    @Published var store: LibraryStore?
    @Published var searchText = ""
    weak var searchField: NSTextField?
    @Published private(set) var searchFocusRequest = UUID()
    @Published private(set) var playlistFocusRequest: UUID?
    @Published var query = LibraryQuery()
    private var sortBeforeAlbumSearch: SortOrder?
    /// Browsing/selection stays local; starting playback shares its source view.
    @Published private(set) var miniPlayerQuery = LibraryQuery()
    private var miniPlayerSortBeforeAlbumSearch: SortOrder?
    @Published private(set) var miniPlayerCount: Int?
    @Published private(set) var trackRevealRequest: TrackRevealRequest?
    @Published var revision = 0
    @Published var count = 0
    @Published var tags: [Tag] = []
    @Published var playlists: [Playlist] = []
    @Published var selected: [Track] = []
    @Published private(set) var selectionResetRevision = 0
    @Published var root: URL?
    @Published var status = "Choose your music folder to get started."
    @Published var scanning = false
    @Published private(set) var deletingTracks = false
    @Published private(set) var updatingTrackIDs = Set<String>()
    @Published var error: String?
    @Published var showTags = false
    @Published var trackEditRequest: TrackEditRequest?
    @Published var showPlaylistCreator = false
    @Published var showEQ = false
    @Published var showQueue = false
    @Published var showDiagnostics = false
    @Published var editingPlaylist: Playlist?
    @Published var scanWarnings: [String] = []
    @Published var isMiniPlayerVisible = false
    @Published var alwaysOnTop = false
    @Published var artworkEnabled = true
    @Published private(set) var listeningSettings = ListeningHistorySettings(
        retentionDays: UserDefaults.standard.object(forKey: "cadence.history.retentionDays") as? Int ?? ListeningHistorySettings.defaultRetentionDays,
        topPercent: UserDefaults.standard.object(forKey: "cadence.history.topPercent") as? Int ?? ListeningHistorySettings.defaultTopPercent
    )
    @Published private(set) var albumColor: AlbumColor?
    let player = PlaybackController()
    private var scanner: LibraryScanner?
    private var monitor: FolderMonitor?
    private var scanTask: Task<Void, Never>?
    private var pendingScan = false
    private var pendingFullScan = false
    private var pendingChanges = FolderChangeBatch()
    private var scopedURL: URL?
    private var refreshVersion = 0
    private var pendingMetadataRefresh = false
    private var trackUpdateBatches: [UUID: Set<String>] = [:]
    private var savedTrackUpdateBatches = Set<UUID>()
    private var playTask: Task<Void, Never>?
    private var hasPlaybackSource = false
    private var queryTask: Task<Void, Never>?
    private var revealTrackTask: Task<Void, Never>?
    private var albumColorTask: Task<Void, Never>?
    private var albumColorGeneration = 0
    private var folderEventGeneration = 0
    private var lastFolderEvent: ContinuousClock.Instant?
    private lazy var folderChanges = QuietPeriodDebouncer(queue: .main) { [weak self] in
        Task { @MainActor in self?.scanAfterQuietPeriod() }
    }
    private var subscriptions = Set<AnyCancellable>()
    private var keyMonitor: Any?
    private var listeningHistory: ListeningHistoryStore?
    private var historyRecorder: ListeningHistoryRecorder?
    private var historyRefreshTask: Task<Void, Never>?
    private var historySettingsTask: Task<Void, Never>?

    @Published private var nativeDialogOpen = false
    var backgroundCommandsBlocked: Bool {
        nativeDialogOpen || NSApp.modalWindow != nil ||
        NSApp.windows.contains { $0.attachedSheet != nil } ||
        showTags || showPlaylistCreator || trackEditRequest != nil ||
        showQueue || showDiagnostics || editingPlaylist != nil || showEQ || error != nil
    }

    var isMostPlayed: Bool { query.mostPlayedIDs != nil }

    init() {
        let center = NotificationCenter.default
        Publishers.Merge3(
            center.publisher(for: NSWindow.willBeginSheetNotification),
            center.publisher(for: NSWindow.didEndSheetNotification),
            center.publisher(for: NSWindow.didBecomeKeyNotification)
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            self?.nativeDialogOpen = NSApp.modalWindow != nil ||
                NSApp.windows.contains { $0.attachedSheet != nil }
        }.store(in: &subscriptions)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if (modifiers == [.command] || modifiers == [.command, .shift]),
               [123, 124, 125, 126].contains(event.keyCode),
               let editor = (event.window ?? NSApp.keyWindow)?.firstResponder as? NSTextView {
                // Deliver navigation to the text editor before menu shortcuts
                // can turn Command-arrow into a playback command.
                editor.keyDown(with: event)
                return nil
            }
            if backgroundCommandsBlocked {
                // Let the focused form and system handle their own shortcuts.
                // Conflicting background commands are disabled at their source.
                return event
            }
            if modifiers.intersection([.command, .control]).isEmpty,
               event.keyCode != 49,
               let characters = event.characters, !characters.isEmpty,
               characters.unicodeScalars.allSatisfy({
                   !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
               }),
               let window = event.window ?? NSApp.keyWindow,
               !(window.firstResponder is NSTextView),
               let field = searchField, let searchWindow = field.window,
               searchWindow.isVisible, searchWindow.attachedSheet == nil {
                if searchWindow !== window { searchWindow.makeKeyAndOrderFront(nil) }
                if searchWindow.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView {
                    editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
                    editor.keyDown(with: event)
                    return nil
                }
            }
            guard event.keyCode == 49 || event.keyCode == 53,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  NSApp.modalWindow == nil,
                  let window = NSApp.keyWindow,
                  window.sheetParent == nil,
                  window.attachedSheet == nil else { return event }
            if event.keyCode == 53 {
                guard !TagNameField.handlesEscape(in: window) else { return event }
                if !searchText.isEmpty || !query.search.isEmpty {
                    clearSearch()
                } else {
                    searchFocusRequest = UUID()
                }
            } else {
                guard !(window.firstResponder is NSTextView) else { return event }
                player.togglePlayPause()
            }
            return nil
        }
        player.$elapsed.throttle(for: .seconds(5), scheduler: RunLoop.main, latest: true).sink { [weak self] elapsed in
            guard let track = self?.player.currentTrack else { return }
            UserDefaults.standard.set(track.id, forKey: "lastTrackID")
            UserDefaults.standard.set(elapsed, forKey: "lastElapsed")
        }.store(in: &subscriptions)
        // Track changes (including edited artwork) drive extraction, never the playback clock.
        player.$currentTrack.sink { [weak self] track in
            self?.updateAlbumColor(for: track)
        }.store(in: &subscriptions)
        player.$currentTrack.map { $0?.id }.removeDuplicates().sink { [weak self] id in
            guard let self, id != nil, hasPlaybackSource else { return }
            synchronizePlaybackView(miniPlayerQuery, previousSort: miniPlayerSortBeforeAlbumSearch)
        }.store(in: &subscriptions)
        // Pause/resume preserves the browsing query, search, and selection.
        // Explicit track starts synchronize their source in play(_:in:).
        player.listeningTimeRecorded = { [weak self] trackID, seconds, date in
            self?.historyRecorder?.record(trackID: trackID, seconds: seconds, at: date)
        }
        Task { await initialize() }
    }

    private func startListeningHistory(in directory: URL) {
        let days = listeningSettings.retentionDays
        // Optional history has its own database and initialization path. A broken
        // history file must never prevent library restoration or audio playback.
        Task { [weak self] in
            let history = await Task.detached(priority: .utility) {
                try? ListeningHistoryStore(url: directory.appendingPathComponent("ListeningHistory.sqlite"), retentionDays: days)
            }.value
            guard let self, let history else { return }
            listeningHistory = history
            historyRecorder = ListeningHistoryRecorder(store: history) { [weak self] in
                self?.scheduleHistoryRefresh()
            }
            synchronizeListeningSettings()
            Timer.publish(every: 60, on: .main, in: .common).autoconnect().sink { [weak self] _ in
                self?.synchronizeListeningSettings()
            }.store(in: &subscriptions)
        }
    }

    /// One path owns startup, preference changes, and periodic expiry. Cancelling
    /// an obsolete operation prevents a queued maintenance pass restoring an old
    /// policy; the next minute also retries any transient storage failure.
    private func synchronizeListeningSettings() {
        guard let listeningHistory else { return }
        let settings = listeningSettings
        historySettingsTask?.cancel()
        historySettingsTask = Task { [weak self] in
            do { try await listeningHistory.setRetentionDays(settings.retentionDays) }
            catch { return }
            guard !Task.isCancelled, let self, settings == listeningSettings else { return }
            scheduleHistoryRefresh()
        }
    }

    private func scheduleHistoryRefresh() {
        guard isMostPlayed || miniPlayerQuery.mostPlayedIDs != nil else { return }
        historyRefreshTask?.cancel()
        historyRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self,
                  isMostPlayed || miniPlayerQuery.mostPlayedIDs != nil else { return }
            await refreshMostPlayed()
        }
    }

    private func mostPlayedIDs(in store: LibraryStore, settings: ListeningHistorySettings) async throws -> [String]? {
        guard let listeningHistory else { return nil }
        let totals = try await listeningHistory.totals()
        try Task.checkCancellation()
        return try await store.mostPlayedTrackIDs(totals: totals, topPercent: settings.topPercent)
    }

    /// Statistics do not change track metadata or artwork. Publish only a changed
    /// ranking, without reloading library sections or restarting cover lookups.
    private func refreshMostPlayed() async {
        guard !Task.isCancelled, !scanning, let store,
              isMostPlayed || miniPlayerQuery.mostPlayedIDs != nil else { return }
        let requested = query, requestedMini = miniPlayerQuery, settings = listeningSettings
        let version = refreshVersion, libraryRevision = revision
        do {
            guard let ids = try await mostPlayedIDs(in: store, settings: settings) else { return }
            var resolved = requested
            var resolvedMini = requestedMini
            if resolved.mostPlayedIDs != nil { resolved.mostPlayedIDs = ids }
            if resolvedMini.mostPlayedIDs != nil { resolvedMini.mostPlayedIDs = ids }
            var newCount: (count: Int, singleAlbum: Bool)?
            var newMiniCount: Int?
            if resolved != requested { newCount = try await store.searchSummary(query: resolved) }
            if resolvedMini != requestedMini || (resolvedMini.mostPlayedIDs != nil && miniPlayerCount == nil) {
                if resolvedMini == resolved, let newCount { newMiniCount = newCount.count }
                else { newMiniCount = try await store.trackCount(query: resolvedMini) }
            }
            guard !Task.isCancelled, !scanning, libraryRevision == revision,
                  settings == listeningSettings else { return }
            if version == refreshVersion, requested == query, let newCount {
                query = resolved
                applySearchSummary(newCount)
            }
            // Browsing elsewhere in the full window must not leave a ranked
            // mini view stale, or navigate the full view back to Most played.
            if requestedMini == miniPlayerQuery, let newMiniCount {
                if miniPlayerQuery != resolvedMini { miniPlayerQuery = resolvedMini }
                miniPlayerCount = newMiniCount
            }
            // The query itself invalidates the table snapshot. A metadata revision
            // would also invalidate unrelated artwork and player presentation.
        } catch {
            // Preserve the last valid ranking during an optional history failure.
        }
    }

    func setListeningSettings(retentionDays: Int, topPercent: Int) {
        let settings = ListeningHistorySettings(retentionDays: retentionDays, topPercent: topPercent)
        guard settings != listeningSettings else { return }
        listeningSettings = settings
        UserDefaults.standard.set(settings.retentionDays, forKey: "cadence.history.retentionDays")
        UserDefaults.standard.set(settings.topPercent, forKey: "cadence.history.topPercent")
        synchronizeListeningSettings()
    }

    private func updateAlbumColor(for track: Track?) {
        albumColorTask?.cancel()
        albumColorTask = nil
        albumColorGeneration += 1
        let generation = albumColorGeneration
        guard let track else {
            if albumColor != nil { albumColor = nil }
            return
        }
        // Retain the complete previous palette while this artwork resolves.
        // A nil result means the new track has no usable artwork and only then
        // switches to the neutral palette. Superseded requests cannot publish.
        albumColorTask = Task { [weak self] in
            let color = await ArtworkCache.shared.primaryColor(for: URL(fileURLWithPath: track.path))
            guard !Task.isCancelled, let self, generation == albumColorGeneration else { return }
            if albumColor != color { albumColor = color }
        }
    }

    private func initialize() async {
        do {
            let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("Cadence", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let database = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
            store = database
            scanner = LibraryScanner(store: database)
            startListeningHistory(in: directory)
            await refresh()
            if let bookmark = UserDefaults.standard.data(forKey: "libraryBookmark") {
                var stale = false
                let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
                connect(url)
                if stale { try saveBookmark(url) }
            }
            // Restore only after reopening the security scope, so cover/decoder
            // lookups can access the saved music folder on sandboxed launches.
            if !hasPlaybackSource, let id = UserDefaults.standard.string(forKey: "lastTrackID"),
               let track = try await database.track(id: id), !hasPlaybackSource {
                player.restore(tracks: [track], startingAt: 0, elapsed: UserDefaults.standard.double(forKey: "lastElapsed"))
                // Historical sessions did not persist their source query. Use
                // All music for the first resume, without navigating on restore.
                hasPlaybackSource = player.currentTrack?.id == track.id
            }
            await ArtworkCache.shared.trimDiskCache()
        } catch { self.error = error.localizedDescription }
    }

    func chooseFolder() {
        guard !scanning, !deletingTracks else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose the folder containing your MP3 and M4A files. Music plays files in place."
        panel.directoryURL = root ?? URL(fileURLWithPath: "/Users/saeho/Music/Music/Media.localized/Music")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try saveBookmark(url); connect(url) } catch { self.error = error.localizedDescription }
    }

    private func saveBookmark(_ url: URL) throws {
        let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(bookmark, forKey: "libraryBookmark")
    }

    private func connect(_ url: URL) {
        completeTrackUpdates(Set(trackUpdateBatches.keys))
        monitor = nil
        folderChanges.cancel()
        pendingScan = false
        pendingFullScan = false
        pendingChanges = FolderChangeBatch()
        lastFolderEvent = nil
        folderEventGeneration += 1
        scopedURL?.stopAccessingSecurityScopedResource()
        _ = url.startAccessingSecurityScopedResource()
        scopedURL = url; root = url
        do {
            monitor = try FolderMonitor(root: url) { [weak self] changes in
                Task { @MainActor in
                    guard let self, self.root?.standardizedFileURL == url.standardizedFileURL else { return }
                    self.folderEventGeneration += 1
                    self.lastFolderEvent = .now
                    self.pendingChanges.paths = Array(Set(self.pendingChanges.paths).union(changes.paths))
                    self.pendingChanges.requiresFullScan = self.pendingChanges.requiresFullScan || changes.requiresFullScan
                    self.pendingScan = true
                    self.folderChanges.signal()
                }
            }
        } catch { self.error = error.localizedDescription }
        rescan()
    }

    private func scanAfterQuietPeriod() {
        // A new event can arrive after the timer fires but before this actor runs.
        // Completed in-app writes are already stable. If another scan was in
        // flight when Save finished, start their follow-up without debouncing.
        if savedTrackUpdateBatches.isEmpty,
           let lastFolderEvent, lastFolderEvent.duration(to: .now) < .seconds(3) {
            folderChanges.signal()
            return
        }
        startPendingScan()
    }

    func rescan() {
        pendingFullScan = true
        pendingScan = true
        startPendingScan()
    }

    func rescan(changedPaths: [String]) {
        pendingChanges.paths = Array(Set(pendingChanges.paths).union(changedPaths))
        pendingScan = true
        startPendingScan()
    }

    func beginUpdatingTracks(_ tracks: [Track]) -> UUID {
        let token = UUID()
        trackUpdateBatches[token] = Set(tracks.map(\.id))
        publishUpdatingTracks()
        return token
    }

    func finishUpdatingTracks(_ token: UUID, tracks: [Track], successfulPaths: [String]) {
        guard trackUpdateBatches[token] != nil else { return }
        let paths = Set(successfulPaths)
        let savedIDs = Set(tracks.filter { paths.contains($0.path) }.map(\.id))
        if savedIDs.isEmpty { trackUpdateBatches[token] = nil }
        else {
            trackUpdateBatches[token] = savedIDs
            savedTrackUpdateBatches.insert(token)
        }
        publishUpdatingTracks()
        if !paths.isEmpty { rescan(changedPaths: successfulPaths) }
    }

    private func completeTrackUpdates(_ tokens: Set<UUID>) {
        // A newer edit of the same song has its own token and stays dimmed.
        for token in tokens { trackUpdateBatches[token] = nil }
        savedTrackUpdateBatches.subtract(tokens)
        publishUpdatingTracks()
    }

    private func publishUpdatingTracks() {
        let ids = trackUpdateBatches.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        if ids != updatingTrackIDs { updatingTrackIDs = ids }
    }

    private func startPendingScan() {
        guard pendingScan, !scanning, !deletingTracks, let root, let scanner else { return }
        folderChanges.cancel()
        let changes: FolderChangeBatch? = pendingFullScan ? nil : pendingChanges
        pendingScan = false
        pendingFullScan = false
        pendingChanges = FolderChangeBatch()
        let scanGeneration = folderEventGeneration
        // Only a scan started after a write finished can retire its indicator.
        let completedEdits = savedTrackUpdateBatches
        scanning = true; status = "Checking your music folder…"
        scanTask = Task {
            do {
                let result = try await scanner.scan(root: root, changes: changes) { [weak self] count in
                    Task { @MainActor in
                        guard let self, self.scanning, scanGeneration == self.folderEventGeneration else { return }
                        self.status = "Checking library · \(count.formatted()) files"
                    }
                }
                // Our atomic metadata writes also produce delayed watcher events.
                // Publish a scan containing completed edits immediately; leave
                // those events queued for the normal external-change follow-up.
                // Other scans still wait for the folder's quiet period.
                let includesSavedEdits = !completedEdits.isEmpty
                if includesSavedEdits || scanGeneration == folderEventGeneration {
                    await refresh(expectedFolderGeneration: includesSavedEdits ? nil : scanGeneration)
                }
                if includesSavedEdits || scanGeneration == folderEventGeneration {
                    scanWarnings = result.warnings
                    status = result.warnings.isEmpty ? "Library is up to date" : statusAfterScanWarnings
                    completeTrackUpdates(completedEdits)
                } else { status = "Waiting for folder changes to settle…" }
            } catch is CancellationError {
                // File deletion waits for cancellation before changing the index.
            } catch {
                completeTrackUpdates(completedEdits)
                self.error = error.localizedDescription; status = "Library scan could not finish"
            }
            scanning = false
            if pendingScan {
                if pendingFullScan { startPendingScan() }
                else { scanAfterQuietPeriod() }
            }

        }
    }

    func refresh(expectedFolderGeneration: Int? = nil) async {
        guard !Task.isCancelled, let store else { return }
        // A newer query may supersede this task. Keep metadata work pending until
        // a full refresh succeeds, so a count-only query cannot discard scan edits.
        pendingMetadataRefresh = true
        refreshVersion += 1
        let version = refreshVersion, requested = query, requestedMini = miniPlayerQuery
        let requestedSettings = listeningSettings
        do {
            let newTags = try await store.tags()
            let newPlaylists = try await store.playlists()
            let tagIDs = Set(newTags.map(\.id)), playlistIDs = Set(newPlaylists.map(\.id))
            var resolved = removingMissingCollections(from: requested, tags: tagIDs, playlists: playlistIDs)
            var resolvedMini = removingMissingCollections(from: requestedMini, tags: tagIDs, playlists: playlistIDs)
            let needsRanking = resolved.mostPlayedIDs != nil || resolvedMini.mostPlayedIDs != nil
            if needsRanking, let ids = try? await mostPlayedIDs(in: store, settings: requestedSettings) {
                if resolved.mostPlayedIDs != nil { resolved.mostPlayedIDs = ids }
                if resolvedMini.mostPlayedIDs != nil { resolvedMini.mostPlayedIDs = ids }
            }
            try Task.checkCancellation()
            let counts = try await queryCounts(main: resolved, mini: resolvedMini, in: store)
            guard !Task.isCancelled, version == refreshVersion, requested == query else { return }
            guard !needsRanking || requestedSettings == listeningSettings else { return }
            if let expectedFolderGeneration, expectedFolderGeneration != folderEventGeneration { return }
            if requested.tagID != resolved.tagID || requested.playlistID != resolved.playlistID {
                selected = []
                revealTrackTask?.cancel()
                revealTrackTask = nil
                trackRevealRequest = nil
            }
            if query != resolved { query = resolved }
            if requestedMini == miniPlayerQuery {
                if miniPlayerQuery != resolvedMini { miniPlayerQuery = resolvedMini }
                miniPlayerCount = counts.mini
            }
            tags = newTags
            playlists = newPlaylists
            applySearchSummary(counts.main)
            revision += 1
            if selected.count == 1, let id = selected.first?.id,
               let updated = try await store.track(id: id),
               !Task.isCancelled, version == refreshVersion, resolved == query,
               expectedFolderGeneration == nil || expectedFolderGeneration == folderEventGeneration,
               selected.count == 1, selected.first?.id == id {
                selected = [updated]
            }
            if let id = player.currentTrack?.id,
               let updated = try await store.track(id: id),
               !Task.isCancelled, version == refreshVersion, player.currentTrack?.id == id,
               expectedFolderGeneration == nil || expectedFolderGeneration == folderEventGeneration {
                // Artwork-only edits leave Track's metadata equal. Refresh its
                // versioned color cache without publishing an unchanged queue.
                if player.currentTrack == updated { updateAlbumColor(for: updated) }
                player.updateTrack(updated)
            }
            if !Task.isCancelled, version == refreshVersion,
               expectedFolderGeneration == nil || expectedFolderGeneration == folderEventGeneration {
                pendingMetadataRefresh = false
            }
        } catch is CancellationError {
        } catch {
            if version == refreshVersion { self.error = error.localizedDescription }
        }
    }

    private func removingMissingCollections(from requested: LibraryQuery, tags: Set<String>, playlists: Set<String>) -> LibraryQuery {
        var resolved = requested
        if let id = resolved.tagID, !tags.contains(id) { resolved.tagID = nil }
        if let id = resolved.playlistID, !playlists.contains(id) {
            resolved.playlistID = nil
            if resolved.sort == .playlist { resolved.sort = .title; resolved.ascending = true }
        }
        return resolved
    }

    private func applySearchSummary(_ summary: (count: Int, singleAlbum: Bool)) {
        count = summary.count
        player.updateShuffleAvailability(for: query, singleAlbum: summary.singleAlbum)
    }

    private func queryCounts(main: LibraryQuery, mini: LibraryQuery, in store: LibraryStore) async throws -> (main: (count: Int, singleAlbum: Bool), mini: Int) {
        let mainCount = try await store.searchSummary(query: main)
        try Task.checkCancellation()
        let miniCount: Int
        if mini == main { miniCount = mainCount.count }
        else { miniCount = try await store.trackCount(query: mini) }
        return (mainCount, miniCount)
    }

    func cycleSort() {
        var sorts: [TrackSort] = [.title, .artist, .album, .duration]
        if query.playlistID != nil || query.tagID != nil { sorts.append(.position) }
        if query.isRecentlyAdded { sorts.append(.added) }
        if isMostPlayed { sorts.append(.mostPlayed) }
        let current = query.sort == .playlist ? TrackSort.position : query.sort
        let nextIndex = sorts.firstIndex(of: current).map { ($0 + 1) % sorts.count } ?? 0
        let sort = sorts[nextIndex]
        setSort(sort, ascending: sort != .added && sort != .mostPlayed)
    }

    func setSort(_ sort: TrackSort, ascending: Bool) {
        sortBeforeAlbumSearch = nil
        query.sort = sort
        query.ascending = ascending
        updateQuery()
    }

    func updateQuery() {
        if !query.isAlbumSearch { sortBeforeAlbumSearch = nil }
        revealTrackTask?.cancel()
        revealTrackTask = nil
        trackRevealRequest = nil
        selected = []
        selectionResetRevision += 1
        queryTask?.cancel()
        queryTask = Task { await refreshQuery() }
        if !query.isAlbumSearch { player.updateShuffleAvailability(for: query) }
    }

    func revealCurrentTrack() {
        guard let track = player.currentTrack, let store else { return }
        playlistFocusRequest = UUID()
        revealTrackTask?.cancel()
        trackRevealRequest = nil
        let requested = query
        let requestedSearch = searchText
        revealTrackTask = Task {
            do {
                var destination = requested
                if try await !store.containsTrack(id: track.id, query: requested) {
                    destination = LibraryQuery()
                    guard try await store.containsTrack(id: track.id, query: destination) else { return }
                }
                guard !Task.isCancelled, requested == query, requestedSearch == searchText,
                      player.currentTrack?.id == track.id else { return }
                // End this task's ownership before updateQuery cancels obsolete
                // navigation. The table consumes the request after loading IDs.
                revealTrackTask = nil
                searchText = destination.search
                if query != destination {
                    query = destination
                    updateQuery()
                }
                trackRevealRequest = TrackRevealRequest(trackID: track.id, query: destination)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled, requested == query, requestedSearch == searchText { self.error = error.localizedDescription }
            }
        }
    }

    func completeTrackReveal(_ request: TrackRevealRequest) {
        if trackRevealRequest == request { trackRevealRequest = nil }
    }

    func updateSearch(_ text: String, scope: SearchScope? = nil) {
        updateSearch(text, scope: scope ?? query.searchScope, in: query)
    }

    private func updateSearch(_ text: String, scope: SearchScope, in destination: LibraryQuery) {
        var updated = destination
        let hasSearchText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        updated.search = text
        updated.searchScope = hasSearchText ? scope : .all
        if updated.isAlbumSearch {
            if !destination.isAlbumSearch {
                sortBeforeAlbumSearch = (destination.sort, destination.ascending)
                updated.sort = .album
                updated.ascending = true
            }
        } else if destination.isAlbumSearch {
            if let previous = sortBeforeAlbumSearch {
                updated.sort = previous.sort
                updated.ascending = previous.ascending
            }
        } else if hasSearchText {
            updated.sort = .title
            updated.ascending = true
        }
        query = updated
        updateQuery()
    }

    func clearSearch() {
        searchText = ""
        guard !query.search.isEmpty || query.searchScope != .all else { return }
        updateSearch("")
    }

    func searchSelectedAlbum(track: Track? = nil) {
        guard let track = track ?? selected.first else { return }
        let value = track.album.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = value.isEmpty ? "Unknown Album" : value
        searchText = album
        var destination = LibraryQuery()
        let previousSort = query.isAlbumSearch ? sortBeforeAlbumSearch?.sort ?? query.sort : query.sort
        if previousSort == .album {
            destination.sort = .album
            destination.ascending = sortBeforeAlbumSearch?.ascending ?? query.ascending
        }
        updateSearch(album, scope: .album, in: destination)
        playlistFocusRequest = UUID()
    }

    /// Search, scope and navigation change membership, not file metadata. Avoid
    /// reading every sidebar section and invalidating artwork on each keystroke.
    private func refreshQuery() async {
        guard !Task.isCancelled, let store else { return }
        if pendingMetadataRefresh {
            await refresh()
            return
        }
        refreshVersion += 1
        let version = refreshVersion, requested = query, requestedMini = miniPlayerQuery, settings = listeningSettings
        do {
            var resolved = requested
            var resolvedMini = requestedMini
            if requested.mostPlayedIDs != nil,
               let ids = try? await mostPlayedIDs(in: store, settings: settings) {
                resolved.mostPlayedIDs = ids
                if resolvedMini.mostPlayedIDs != nil { resolvedMini.mostPlayedIDs = ids }
            }
            try Task.checkCancellation()
            let counts = try await queryCounts(main: resolved, mini: resolvedMini, in: store)
            guard !Task.isCancelled, version == refreshVersion, requested == query,
                  requested.mostPlayedIDs == nil || settings == listeningSettings else { return }
            if query != resolved { query = resolved }
            applySearchSummary(counts.main)
            if requestedMini == miniPlayerQuery,
               requestedMini.mostPlayedIDs == nil || settings == listeningSettings {
                if miniPlayerQuery != resolvedMini { miniPlayerQuery = resolvedMini }
                miniPlayerCount = counts.mini
            }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled, version == refreshVersion { self.error = error.localizedDescription }
        }
    }

    func play(_ track: Track) {
        play(track, in: query)
    }

    func play(_ track: Track, in source: LibraryQuery) {
        guard !deletingTracks, let store else { return }
        let previousSort = source == query ? sortBeforeAlbumSearch : miniPlayerSortBeforeAlbumSearch
        playTask?.cancel()
        playTask = Task {
            do {
                let tracks = try await store.queueTracks(query: source)
                // Mini-player playback can precede the main view's count refresh.
                let singleAlbum = source.isAlbumSearch ? try await store.searchSummary(query: source).singleAlbum : false
                try Task.checkCancellation()
                guard let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }
                if tracks[index].isAvailable {
                    hasPlaybackSource = true
                    miniPlayerSortBeforeAlbumSearch = previousSort
                    synchronizePlaybackView(source, previousSort: previousSort)
                    player.updateShuffleAvailability(for: source, singleAlbum: singleAlbum)
                    miniPlayerCount = tracks.count
                }
                playTask = nil
                player.play(tracks: tracks, startingAt: index)
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
    }

    private func synchronizePlaybackView(_ source: LibraryQuery, previousSort: SortOrder?) {
        if miniPlayerQuery != source {
            miniPlayerQuery = source
            miniPlayerCount = nil
        }
        guard query != source || searchText != source.search else { return }
        sortBeforeAlbumSearch = previousSort
        searchText = source.search
        query = source
        updateQuery()
    }

    func perform(_ action: @escaping (LibraryStore) async throws -> Void) {
        guard let store else { return }
        Task {
            do { try await action(store); await refresh() }
            catch { self.error = error.localizedDescription }
        }
    }

    func editSelectedTrackInformation() {
        guard !deletingTracks, !selected.isEmpty, trackEditRequest == nil else { return }
        // A scan or table refresh can replace selection metadata while the
        // sheet is open. Keep its target files fixed for this editing session.
        trackEditRequest = TrackEditRequest(tracks: selected)
    }

    func deleteTracksFromComputer(ids: [String], in window: NSWindow?) {
        guard !deletingTracks, !ids.isEmpty, trackEditRequest == nil, let store, let root else { return }
        deletingTracks = true
        Task {
            defer {
                deletingTracks = false
                if pendingFullScan { startPendingScan() }
                else if pendingScan { scanAfterQuietPeriod() }
            }
            do {
                // Drain staged scans before taking the confirmation snapshot.
                // Their imports must not replace a selected file's identity or
                // reinsert it while this operation owns the filesystem changes.
                if scanning {
                    pendingScan = true
                    pendingFullScan = true
                    scanTask?.cancel()
                    await scanTask?.value
                }
                let tracks = try await store.tracks(ids: ids)
                guard !tracks.isEmpty else { return }
                let records = try await store.scanRecords(ids: tracks.map(\.id))
                let alert = NSAlert()
                alert.messageText = tracks.count == 1 ? "Delete “\(tracks[0].title)” from computer?" : "Delete \(tracks.count) songs from computer?"
                alert.informativeText = "The selected music files will move to the Trash and be removed from your library, playlists, and playback queue. You can recover the files from the Trash."
                alert.addButton(withTitle: "Move to Trash")
                alert.addButton(withTitle: "Cancel")
                alert.buttons[0].hasDestructiveAction = true
                let response: NSApplication.ModalResponse = await withCheckedContinuation { continuation in
                    if let window {
                        alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
                    } else { continuation.resume(returning: alert.runModal()) }
                }
                guard response == .alertFirstButtonReturn else { return }

                playTask?.cancel()
                playTask = nil
                status = "Moving \(records.count) files to the Trash…"
                let result = try await TrackFileDeletion.moveToTrash(records: records, root: root)
                let removed = Set(result.removedIDs)
                if !removed.isEmpty {
                    player.removeTracks(withIDs: removed)
                    selected.removeAll { removed.contains($0.id) }
                    if let lastID = UserDefaults.standard.string(forKey: "lastTrackID"), removed.contains(lastID) {
                        UserDefaults.standard.removeObject(forKey: "lastTrackID")
                        UserDefaults.standard.removeObject(forKey: "lastElapsed")
                    }
                    // Also retry the filesystem reconciliation if persistence
                    // fails after files have already reached the Trash.
                    rescan(changedPaths: result.removedPaths)
                    do { try await store.removeTracks(ids: result.removedIDs) }
                    catch {
                        throw LibraryError("The files were moved to the Trash, but the library could not be updated: \(error.localizedDescription)")
                    }
                    await refresh()
                }
                status = scanWarnings.isEmpty ? "Library is up to date" : statusAfterScanWarnings
                if !result.failures.isEmpty {
                    let details = result.failures.prefix(10).joined(separator: "\n")
                    let more = result.failures.count > 10 ? "\n…and \(result.failures.count - 10) more." : ""
                    self.error = "\(result.failures.count) files could not be moved to the Trash and were kept in the library.\n\n\(details)\(more)"
                }
            } catch { self.error = error.localizedDescription; status = "File deletion could not finish" }
        }
    }

    private var statusAfterScanWarnings: String {
        scanWarnings.count == 1 ? "1 file needs attention. Rescan to retry." : "\(scanWarnings.count) files need attention. Rescan to retry."
    }

    func revealSelection() { NSWorkspace.shared.activateFileViewerSelecting(selected.map { URL(fileURLWithPath: $0.path) }) }
    var title: String { title(for: query) }

    func title(for source: LibraryQuery) -> String {
        if source.mostPlayedIDs != nil { return "Most played" }
        if let id = source.playlistID { return playlists.first { $0.id == id }?.name ?? "Playlist" }
        if let id = source.tagID { return "#" + (tags.first { $0.id == id }?.name ?? "Tag") }
        if source.isRecentlyAdded { return "Recently added" }
        return "All music"
    }
}
