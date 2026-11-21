import AppKit
import Combine
import MusicCore

extension TrackTable {
    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation {
        let model: AppModel
        private let presentation: Presentation
        private var query: LibraryQuery { presentation == .mini ? model.miniPlayerQuery : model.query }
        private var requestedArtworkEnabled: Bool { presentation == .library && model.artworkEnabled }
        weak var table: NSTableView?
        private var palette = PlayerPalette(primaryColor: nil, isDark: false)
        private var requestedSelectionResetRevision = -1
        private var requestedRevision = -1
        private var requestedQuery: LibraryQuery?
        private var requestedArtwork = true
        private var refreshGeneration = 0
        private var refreshTask: Task<Void, Never>?
        private var selectionTask: Task<Void, Never>?
        private var keyboardPlaybackTask: Task<Void, Never>?
        private var displayedRevision = -1
        private var selectedMetadataRevision = -1
        private var snapshot = TrackListSnapshot()
        private var displayedQuery: LibraryQuery? { snapshot.query }
        private var displayedIDs: [String] { snapshot.ids }
        private var displayedCount: Int { snapshot.count }
        private var pages: [Int: [Track]] { snapshot.pages }
        private var artwork: Bool { snapshot.artworkEnabled }
        private var suppressSelection = false
        private var suppressSortChanges = false
        private var generation = 0
        private var artworkVersions: [String: String] = [:]
        private var loading: [Int: Task<Void, Never>] = [:]
        private let pageSize = TrackListSnapshot.pageSize
        private var playingTrackID: String?
        private var updatingTrackIDs = Set<String>()
        private var playingTrackSubscription: AnyCancellable?
        private var revealSubscription: AnyCancellable?
        private var focusSubscription: AnyCancellable?
        private var completedFocusRequest: UUID?
        private var pendingPlayingReveal: String?
        init(model: AppModel, presentation: Presentation) {
            self.model = model
            self.presentation = presentation
            super.init()
            if presentation == .library {
                focusSubscription = model.$playlistFocusRequest
                    .receive(on: RunLoop.main)
                    .sink { [weak self] _ in self?.focusPlaylistIfRequested() }
                revealSubscription = model.$trackRevealRequest
                    .receive(on: RunLoop.main)
                    .sink { [weak self] _ in self?.revealPendingTrack() }
            }
            playingTrackSubscription = model.player.$currentTrack
                .map { $0?.id }
                .removeDuplicates()
                .receive(on: RunLoop.main)
                .sink { [weak self] id in
                    guard let self, id == self.model.player.currentTrack?.id,
                          id != self.playingTrackID else { return }
                    self.playingTrackID = id
                    self.restyleVisibleRows()
                    self.requestMiniPlayingReveal()
                }
        }
        func cancelPendingWork() {
            refreshGeneration += 1
            generation += 1
            refreshTask?.cancel()
            selectionTask?.cancel()
            keyboardPlaybackTask?.cancel()
            loading.values.forEach { $0.cancel() }
            loading.removeAll()
            revealSubscription?.cancel()
            focusSubscription?.cancel()
            playingTrackSubscription?.cancel()
            pendingPlayingReveal = nil
            table = nil
        }

        var canInteract: Bool { displayedQuery == query }

        private func focusPlaylistIfRequested() {
            guard presentation == .library,
                  let request = model.playlistFocusRequest, request != completedFocusRequest,
                  let table, let window = table.window,
                  window.makeFirstResponder(table) else { return }
            completedFocusRequest = request
        }

        /// Called only from deferred publisher delivery or asynchronous snapshot
        /// completion, never synchronously while SwiftUI updates its native view.
        private func revealPendingTrack() {
            guard presentation == .library, let request = model.trackRevealRequest, let table else { return }
            guard request.query.isSameView(as: query) else {
                model.completeTrackReveal(request)
                return
            }
            guard canInteract, displayedRevision == model.revision, refreshTask == nil else { return }
            guard let row = displayedIDs.firstIndex(of: request.trackID) else {
                // A scan or live ranking may have removed the target since the
                // model checked membership. Never scroll to an unrelated row.
                model.completeTrackReveal(request)
                return
            }
            let scroll = table.enclosingScrollView
            scroll?.layoutSubtreeIfNeeded()
            table.layoutSubtreeIfNeeded()
            // The explicit reveal shortcut also makes this the sole selection.
            // Publish even when AppKit considers the row already selected.
            suppressSelection = true
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            suppressSelection = false
            publishSelection()
            table.scrollRowToVisible(row)
            if let scroll { scroll.reflectScrolledClipView(scroll.contentView) }
            model.completeTrackReveal(request)
        }

        private func requestMiniPlayingReveal() {
            guard presentation == .mini else { return }
            pendingPlayingReveal = playingTrackID
            // Native layout may not yet have its final viewport during a SwiftUI
            // update. Keep the request pending while a new query is being read.
            DispatchQueue.main.async { [weak self] in self?.revealMiniPlayingTrack() }
        }

        private func revealMiniPlayingTrack() {
            guard presentation == .mini, let id = pendingPlayingReveal, id == playingTrackID,
                  canInteract, displayedRevision == model.revision, refreshTask == nil, let table else { return }
            pendingPlayingReveal = nil
            guard let row = displayedIDs.firstIndex(of: id) else { return }
            let scroll = table.enclosingScrollView
            scroll?.layoutSubtreeIfNeeded()
            table.layoutSubtreeIfNeeded()
            table.scrollRowToVisible(row)
            if let scroll { scroll.reflectScrolledClipView(scroll.contentView) }
        }

        func updatePalette(_ newPalette: PlayerPalette) {
            guard let table else { return }
            // Playback identity updates independently while the previous album's
            // palette stays visible until the new artwork color is ready.
            let currentTrackID = model.player.currentTrack?.id
            let playingChanged = playingTrackID != currentTrackID
            playingTrackID = currentTrackID
            let changed = palette != newPalette || table.backgroundColor != newPalette.background.nsColor
            guard changed || playingChanged else { return }
            palette = newPalette
            table.backgroundColor = palette.background.nsColor
            table.enclosingScrollView?.backgroundColor = palette.background.nsColor
            for column in table.tableColumns {
                (column.headerCell as? AlbumHeaderCell)?.palette = palette
            }
            table.headerView?.needsDisplay = true
            restyleVisibleRows()
            if playingChanged { requestMiniPlayingReveal() }
        }

        func updateEditingTracks(_ ids: Set<String>) {
            // Keep the indicator until this table has displayed the new metadata.
            let awaitingMetadata = displayedRevision != model.revision && refreshTask != nil
            let visibleIDs = awaitingMetadata ? updatingTrackIDs.union(ids) : ids
            guard visibleIDs != updatingTrackIDs else { return }
            updatingTrackIDs = visibleIDs
            restyleVisibleRows()
        }

        private func contentOpacity(at row: Int) -> CGFloat {
            displayedIDs.indices.contains(row) && updatingTrackIDs.contains(displayedIDs[row]) ? 0.45 : 1
        }

        private func restyleVisibleRows() {
            guard let table else { return }
            // Restyle only instantiated rows. A theme change never reloads library data or artwork.
            table.enumerateAvailableRowViews { rowView, row in
                (rowView as? AlbumTrackRow)?.apply(palette: self.palette, row: row, isPlaying: self.isPlayingRow(row))
                for column in 0..<table.numberOfColumns {
                    let cell = table.view(atColumn: column, row: row, makeIfNecessary: false)
                    cell?.alphaValue = self.contentOpacity(at: row)
                    (cell as? TrackCell)?.apply(palette: self.palette, playingTrackID: self.playingTrackID)
                    (cell as? MiniTrackCell)?.apply(palette: self.palette, playingTrackID: self.playingTrackID)
                }
            }
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = AlbumTrackRow()
            view.apply(palette: palette, row: row, isPlaying: isPlayingRow(row))
            return view
        }

        func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
            (rowView as? AlbumTrackRow)?.apply(palette: palette, row: row, isPlaying: isPlayingRow(row))
        }

        private func isPlayingRow(_ row: Int) -> Bool {
            displayedIDs.indices.contains(row) && displayedIDs[row] == playingTrackID
        }

        // Keep the displayed snapshot intact while a replacement is fetched. In
        // particular, row count and page offsets must change together, not when
        // AppModel publishes its count ahead of the asynchronous page reads.
        func refreshIfNeeded() {
            // Query updates clear command selection even when SwiftUI coalesces
            // a search/clear cycle back to the already requested query. Commit
            // again so native highlighted rows are republished to commands.
            let selectionResetRevision = presentation == .library ? model.selectionResetRevision : 0
            guard requestedSelectionResetRevision != selectionResetRevision ||
                  requestedRevision != model.revision || requestedQuery != query ||
                  requestedArtwork != requestedArtworkEnabled,
                  let store = model.store else { return }
            requestedSelectionResetRevision = selectionResetRevision
            requestedRevision = model.revision; requestedQuery = query
            requestedArtwork = requestedArtworkEnabled
            refreshGeneration += 1
            let version = refreshGeneration, query = self.query, newArtwork = requestedArtworkEnabled
            let metadataRevision = requestedRevision
            refreshTask?.cancel()
            refreshTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let ids = try await store.trackIDs(query: query)
                    let indices = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) })
                    var prepared: [Int: [Track]] = [:]
                    while true {
                        try Task.checkCancellation()
                        guard version == refreshGeneration, table != nil else { return }
                        let viewport = self.viewport(for: ids.count, indices: indices, query: query)
                        let wanted = neededPages(top: viewport.top, visibleRows: viewport.visibleRows, count: ids.count)
                            .union(neededPages(top: min(viewport.oldTop, max(0, ids.count - viewport.visibleRows)), visibleRows: viewport.visibleRows, count: ids.count))
                        let missing = wanted.filter { prepared[$0] == nil }.sorted()
                        if !missing.isEmpty {
                            for page in missing {
                                prepared[page] = try await readPage(page, ids: ids, store: store)
                                try Task.checkCancellation()
                            }
                            // A user can scroll while these reads are in flight.
                            // Recheck the viewport before replacing the snapshot.
                            prepared = prepared.filter { wanted.contains($0.key) }
                            continue
                        }
                        let visibleTracks = (viewport.top..<min(ids.count, viewport.top + viewport.visibleRows + 1)).compactMap { self.cachedTrack(at: $0, in: prepared) }
                        let newArtworkVersions = newArtwork ? await Self.fileVersions(for: visibleTracks) : [:]
                        try Task.checkCancellation()
                        guard version == refreshGeneration else { return }
                        let latestViewport = self.viewport(for: ids.count, indices: indices, query: query)
                        if latestViewport.oldTop != viewport.oldTop || latestViewport.top != viewport.top || latestViewport.visibleRows != viewport.visibleRows { continue }
                        let next = TrackListSnapshot(ids: ids, query: query, artworkEnabled: newArtwork,
                                                     pages: prepared.filter { wanted.contains($0.key) })
                        commit(next, metadataRevision: metadataRevision, artworkVersions: newArtworkVersions, viewport: viewport, indices: indices)
                        refreshTask = nil
                        focusPlaylistIfRequested()
                        revealPendingTrack()
                        revealMiniPlayingTrack()
                        return
                    }
                } catch is CancellationError {
                } catch {
                    guard version == refreshGeneration else { return }
                    model.error = error.localizedDescription
                    refreshTask = nil
                    updateEditingTracks(model.updatingTrackIDs)
                    if presentation == .library, let request = model.trackRevealRequest { model.completeTrackReveal(request) }
                }
            }
        }

        /// Commit the prepared data and restore native selection/scroll state as
        /// one main-actor operation. All asynchronous preparation happens before it.
        private func commit(_ next: TrackListSnapshot, metadataRevision: Int, artworkVersions nextArtworkVersions: [String: String],
                            viewport: TrackListViewport, indices: [String: Int]) {
            guard let table else { return }
            let ids = next.ids, query = next.query, newArtwork = next.artworkEnabled
            let sameQuery = query?.isSameView(as: displayedQuery) == true
            let selectedIDs = sameQuery ? self.selectedIDs(in: table) : []
            let oldVisible = table.rows(in: table.visibleRect)
            let oldRange = oldVisible.location == NSNotFound ? 0..<0 : oldVisible.location..<min(displayedCount, NSMaxRange(oldVisible))
            let unchanged = query == displayedQuery && displayedCount == ids.count && artwork == newArtwork &&
                viewport.top == viewport.oldTop && oldRange.allSatisfy { row in
                    guard let old = self.cachedTrack(at: row, in: self.pages), let new = self.cachedTrack(at: row, in: next.pages), old == new else { return false }
                    return !newArtwork || self.artworkVersions[old.id] == nextArtworkVersions[new.id]
                }
            let oldClipOrigin = table.enclosingScrollView?.contentView.bounds.origin
            let oldAnchorY = displayedIDs.indices.contains(viewport.oldTop) ? table.rect(ofRow: viewport.oldTop).minY : 0
            generation += 1
            loading.values.forEach { $0.cancel() }; loading.removeAll()
            snapshot = next
            if presentation == .mini, !sameQuery { pendingPlayingReveal = playingTrackID }
            displayedRevision = metadataRevision
            artworkVersions = nextArtworkVersions
            synchronizeSortDescriptors(in: table)
            suppressSelection = true
            if !unchanged { table.reloadData() }
            let restoredSelection = IndexSet(selectedIDs.compactMap { indices[$0] })
            table.selectRowIndexes(restoredSelection, byExtendingSelection: false)
            if !unchanged, let scroll = table.enclosingScrollView {
                let clip = scroll.contentView
                if sameQuery, viewport.top != viewport.oldTop, let oldClipOrigin {
                    // visibleRect includes the table header's obscured
                    // portion. Preserve the clip origin, including its
                    // native inset, and adjust only for moved rows.
                    let newAnchorY = ids.isEmpty ? 0 : table.rect(ofRow: viewport.top).minY
                    var targetBounds = clip.bounds
                    targetBounds.origin = NSPoint(x: oldClipOrigin.x, y: oldClipOrigin.y + newAnchorY - oldAnchorY)
                    clip.scroll(to: clip.constrainBoundsRect(targetBounds).origin)
                } else if !sameQuery, !ids.isEmpty {
                    // AppKit accounts for the header/top inset when
                    // revealing row zero after a new query.
                    table.scrollRowToVisible(0)
                }
                scroll.reflectScrolledClipView(clip)
            }
            suppressSelection = false
            publishSelection()
            updateEditingTracks(model.updatingTrackIDs)
        }

        private func synchronizeSortDescriptors(in table: NSTableView) {
            guard presentation == .library, let query = displayedQuery else { return }
            if let trackColumn = table.tableColumn(withIdentifier: .init("track")) {
                trackColumn.isHidden = false
                if query.sort == .album {
                    let albumIndex = table.column(withIdentifier: .init("album"))
                    let trackIndex = table.column(withIdentifier: .init("track"))
                    if albumIndex >= 0, trackIndex != albumIndex + 1 {
                        table.moveColumn(trackIndex, toColumn: trackIndex < albumIndex ? albumIndex : albumIndex + 1)
                    }
                }
            }
            let key = query.sort.rawValue
            let descriptors = table.tableColumns.contains { $0.identifier.rawValue == key }
                ? [NSSortDescriptor(key: key, ascending: query.ascending)] : []
            guard table.sortDescriptors != descriptors else { return }
            suppressSortChanges = true
            table.sortDescriptors = descriptors
            suppressSortChanges = false
        }

        private func viewport(for count: Int, indices: [String: Int], query: LibraryQuery) -> TrackListViewport {
            let range = table.map { $0.rows(in: $0.visibleRect) } ?? NSRange(location: 0, length: 1)
            let oldTop = range.location == NSNotFound ? 0 : range.location
            let visibleRows = max(range.length, table.map { Int(ceil($0.visibleRect.height / $0.rowHeight)) + 1 } ?? 1)
            return TrackListViewport(oldTop: oldTop, visibleRows: visibleRows, previousIDs: displayedIDs,
                                     newIndices: indices, count: count, sameQuery: query.isSameView(as: displayedQuery))
        }

        private func neededPages(top: Int, visibleRows: Int, count: Int) -> Set<Int> {
            TrackListSnapshot.neededPages(top: top, visibleRows: visibleRows, count: count)
        }

        private func readPage(_ page: Int, ids: [String], store: LibraryStore) async throws -> [Track] {
            let start = page * pageSize
            guard start < ids.count else { return [] }
            let expected = Array(ids[start..<min(ids.count, start + pageSize)])
            // Read the snapshot's IDs directly: no deep OFFSET scans and no
            // per-track fallback queries if a library scan changes the ordering.
            let tracks = try await store.tracks(ids: expected)
            guard tracks.count == expected.count else {
                throw LibraryError("The library changed while reading tracks. Please refresh again.")
            }
            return tracks
        }

        private static func fileVersions(for tracks: [Track]) async -> [String: String] {
            await Task.detached(priority: .utility) {
                var versions: [String: String] = [:]
                for track in tracks {
                    let values = try? URL(fileURLWithPath: track.path).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                    versions[track.id] = "\(values?.contentModificationDate?.timeIntervalSince1970 ?? -1)|\(values?.fileSize ?? -1)"
                }
                return versions
            }.value
        }

        func numberOfRows(in tableView: NSTableView) -> Int { displayedCount }
        private func cachedTrack(at row: Int, in cache: [Int: [Track]]) -> Track? {
            TrackListSnapshot.track(at: row, in: cache)
        }
        func track(at row: Int) -> Track? {
            guard row >= 0, row < displayedCount else { return nil }
            if let track = cachedTrack(at: row, in: pages) { return track }
            load(row / pageSize); return nil
        }
        private func load(_ page: Int) {
            guard loading[page] == nil, let store = model.store, displayedQuery != nil else { return }
            let version = generation, ids = displayedIDs
            loading[page] = Task { [weak self] in
                guard let self else { return }
                do {
                    let tracks = try await readPage(page, ids: ids, store: store)
                    let versions = artwork ? await Self.fileVersions(for: tracks) : [:]
                    guard !Task.isCancelled, version == generation else { return }
                    guard snapshot.store(tracks, on: page) else { return }
                    artworkVersions.merge(versions, uniquingKeysWith: { _, new in new })
                    let retainedIDs = Set(pages.values.flatMap { $0.map(\.id) })
                    artworkVersions = artworkVersions.filter { retainedIDs.contains($0.key) }
                    loading[page] = nil
                    let start = page * pageSize; let end = min(start + tracks.count, displayedCount)
                    if end > start, let table {
                        table.reloadData(forRowIndexes: IndexSet(integersIn: start..<end),
                                         columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
                    }
                } catch is CancellationError {
                } catch {
                    // An old task must never clear a newer generation's request.
                    guard version == generation else { return }
                    loading[page] = nil; model.error = error.localizedDescription
                }
            }
        }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let key = tableColumn?.identifier.rawValue ?? "title"
            let identifier = NSUserInterfaceItemIdentifier(key)
            let value = track(at: row)
            if presentation == .mini {
                let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? MiniTrackCell) ?? MiniTrackCell(identifier: identifier)
                cell.configure(track: value)
                cell.alphaValue = contentOpacity(at: row)
                cell.apply(palette: palette, playingTrackID: playingTrackID)
                return cell
            }
            let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? TrackCell) ?? TrackCell(identifier: identifier, artwork: key == "title")
            cell.configure(track: value, key: key, artwork: artwork)
            cell.alphaValue = contentOpacity(at: row)
            cell.apply(palette: palette, playingTrackID: playingTrackID)
            return cell
        }
        private func selectedIDs(in table: NSTableView) -> [String] {
            snapshot.selectedIDs(at: table.selectedRowIndexes)
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            publishSelection()
        }
        private func publishSelection() {
            guard presentation == .library, !suppressSelection, canInteract, let table, let store = model.store else { return }
            selectionTask?.cancel()
            let ids = selectedIDs(in: table), version = generation
            let metadataRevision = displayedRevision
            // Selected rows can outlive the eight cached pages. After a file edit
            // or rename, their old Track values are no longer valid metadata.
            var known: [String: Track] = selectedMetadataRevision == metadataRevision
                ? Dictionary(model.selected.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
                : [:]
            for tracks in pages.values { for track in tracks { known[track.id] = track } }
            let missing = ids.filter { known[$0] == nil }
            if missing.isEmpty {
                model.selected = ids.compactMap { known[$0] }
                selectedMetadataRevision = metadataRevision
                return
            }
            // Do not leave actions pointing at an older selection while resolving
            // uncached tracks (e.g. Select All in a large library).
            model.selected = []
            selectionTask = Task {
                do {
                    for track in try await store.tracks(ids: missing) { known[track.id] = track }
                    guard !Task.isCancelled, version == generation, canInteract, selectedIDs(in: table) == ids else { return }
                    model.selected = ids.compactMap { known[$0] }
                    // Only a successful, still-current publication makes these
                    // cached selection values eligible for reuse again.
                    selectedMetadataRevision = metadataRevision
                } catch is CancellationError {
                } catch {
                    if !Task.isCancelled, version == generation { model.error = error.localizedDescription }
                }
            }
        }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { canInteract }
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard presentation == .library, !suppressSortChanges, let descriptor = tableView.sortDescriptors.first,
                  let key = descriptor.key, let sort = TrackSort(rawValue: key) else { return }
            model.setSort(sort, ascending: descriptor.ascending)
        }
        @objc func doubleClick(_ sender: NSTableView) {
            if canInteract, let track = track(at: sender.clickedRow) { model.play(track, in: query) }
        }
        func playKeyboardNeighbor(movingForward: Bool) {
            guard !model.backgroundCommandsBlocked, canInteract, !displayedIDs.isEmpty,
                  let store = model.store else { return }
            keyboardPlaybackTask?.cancel()
            let currentID = model.player.currentTrack?.id
            // Retain the player's previous-track restart convention.
            if !movingForward, model.player.elapsed > 3,
               let currentID, displayedIDs.contains(currentID) {
                model.player.seek(to: 0)
                return
            }
            guard let id = snapshot.playbackNeighbor(of: currentID, movingForward: movingForward,
                                                     repeatAll: model.player.repeatMode == .all) else {
                model.player.stop()
                return
            }
            let version = generation, requestedQuery = query
            keyboardPlaybackTask = Task {
                do {
                    guard let track = try await store.track(id: id), !Task.isCancelled,
                          version == generation, canInteract, requestedQuery == query,
                          !model.backgroundCommandsBlocked, model.player.currentTrack?.id == currentID else { return }
                    model.play(track, in: requestedQuery)
                } catch is CancellationError {
                } catch {
                    if !Task.isCancelled { model.error = error.localizedDescription }
                }
            }
        }
        func playKeyboardSelection() {
            guard !model.backgroundCommandsBlocked, canInteract, let table, let id = selectedIDs(in: table).first,
                  let store = model.store else { return }
            let version = generation, requestedQuery = query
            Task {
                do {
                    guard let track = try await store.track(id: id),
                          version == generation, canInteract, requestedQuery == query,
                          selectedIDs(in: table).first == id else { return }
                    model.play(track, in: requestedQuery)
                } catch { model.error = error.localizedDescription }
            }
        }
        @objc func playSelected() { if let track = model.selected.first { model.play(track, in: query) } }
        @objc func tagSelected() { model.showTags = true }
        @objc func editSelected() { model.editSelectedTrackInformation() }
        @objc func revealSelected() { model.revealSelection() }
        @objc func deleteSelectedFromComputer() {
            guard canInteract, let table else { return }
            // Native row IDs are authoritative even while selection metadata is
            // loading, and in the mini player whose selection is independent.
            model.deleteTracksFromComputer(ids: selectedIDs(in: table), in: table.window)
        }
        @objc func removeSelected() {
            guard !model.backgroundCommandsBlocked, !model.deletingTracks, canInteract,
                  let id = query.playlistID, let table else { return }
            let ids = selectedIDs(in: table)
            guard !ids.isEmpty else { return }
            model.perform { try await $0.removeFromPlaylist(id: id, trackIDs: ids) }
        }
        func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            guard canInteract else { return false }
            if menuItem.action == #selector(deleteSelectedFromComputer) {
                return !model.deletingTracks && model.trackEditRequest == nil && model.root != nil &&
                    !(table?.selectedRowIndexes.isEmpty ?? true)
            }
            if menuItem.action == #selector(editSelected) { return !model.deletingTracks && !model.selected.isEmpty }
            if menuItem.action == #selector(removeSelected) {
                return !model.backgroundCommandsBlocked && !model.deletingTracks && query.playlistID != nil &&
                    !(table?.selectedRowIndexes.isEmpty ?? true)
            }
            return !model.selected.isEmpty
        }
        var canReorder: Bool {
            presentation == .library && canInteract && query.playlistID != nil && query.search.isEmpty &&
                query.ascending && (query.sort == .playlist || query.sort == .position)
        }
        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard canInteract, displayedIDs.indices.contains(row), !displayedIDs[row].isEmpty else { return nil }
            // Dragging a large selection must not depend on which metadata
            // pages happen to be cached, or fetch pages just to obtain IDs.
            let item = NSPasteboardItem()
            guard item.setString(displayedIDs[row], forType: TrackDragDrop.pasteboardType) else { return nil }
            return item
        }
        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            guard canReorder, info.draggingSource as? NSTableView === tableView,
                  (0...displayedCount).contains(row),
                  info.draggingPasteboard.availableType(from: [TrackDragDrop.pasteboardType]) != nil else { return [] }
            tableView.setDropRow(row, dropOperation: .above); return .move
        }
        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard canReorder, info.draggingSource as? NSTableView === tableView,
                  dropOperation == .above, (0...displayedCount).contains(row),
                  let playlist = query.playlistID,
                  let items = info.draggingPasteboard.pasteboardItems, !items.isEmpty else { return false }
            var moved = Set<String>()
            for item in items {
                guard let id = item.string(forType: TrackDragDrop.pasteboardType), !id.isEmpty,
                      moved.insert(id).inserted else { return false }
            }
            guard moved.isSubset(of: Set(displayedIDs)) else { return false }
            let insertion = displayedIDs.prefix(row).filter { !moved.contains($0) }.count
            var reordered = displayedIDs.filter { !moved.contains($0) }
            reordered.insert(contentsOf: displayedIDs.filter { moved.contains($0) }, at: insertion)
            guard reordered != displayedIDs else { return false }
            model.perform { store in
                // Save the order the user actually dragged. The store validates
                // complete membership atomically before changing any positions.
                try await store.reorderPlaylist(id: playlist, orderedIDs: reordered)
            }
            return true
        }
    }
}
