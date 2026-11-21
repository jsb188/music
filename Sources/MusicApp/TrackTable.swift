import AppKit
import Combine
import SwiftUI
import MusicCore

struct TrackTable: NSViewRepresentable {
    enum Presentation: Equatable { case library, mini }

    @ObservedObject var model: AppModel
    var presentation: Presentation = .library
    @Environment(\.playerPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    func makeCoordinator() -> Coordinator { Coordinator(model: model, presentation: presentation) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = presentation == .library
        scroll.autohidesScrollers = true
        if presentation == .mini {
            scroll.frame.size = NSSize(width: MusicLayout.miniPlayerDefaultWidth, height: MusicLayout.miniPlayerListMinimumHeight)
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentInsets = .init()
        }
        let table = MusicTableView()
        table.delegate = context.coordinator; table.dataSource = context.coordinator
        table.rowSizeStyle = .custom
        table.usesAutomaticRowHeights = false
        table.rowHeight = presentation == .mini ? 56 : 52
        table.intercellSpacing = NSSize(width: presentation == .mini ? 0 : MusicLayout.tableColumnSpacing, height: 0)
        table.style = .fullWidth; table.usesAlternatingRowBackgroundColors = false
        table.backgroundColor = .clear; table.allowsMultipleSelection = true
        table.target = context.coordinator; table.doubleAction = #selector(Coordinator.doubleClick(_:))
        table.playSelection = { [weak coordinator = context.coordinator] in
            coordinator?.playKeyboardSelection()
        }
        table.playPreviousTrack = { [weak coordinator = context.coordinator] in
            coordinator?.playKeyboardNeighbor(movingForward: false)
        }
        table.playNextTrack = { [weak coordinator = context.coordinator] in
            coordinator?.playKeyboardNeighbor(movingForward: true)
        }
        table.removeSelection = { [weak coordinator = context.coordinator] in
            coordinator?.removeSelected()
        }
        table.registerForDraggedTypes([TrackDragDrop.pasteboardType])
        table.setDraggingSourceOperationMask(presentation == .library ? [.copy, .move] : .copy, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        if presentation == .mini {
            table.headerView = nil
            table.cornerView = nil
            table.frame.size = scroll.contentSize
            table.autoresizingMask = [.width]
            table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
            table.allowsColumnReordering = false
            table.allowsColumnResizing = false
            let column = NSTableColumn(identifier: .init("compact"))
            column.width = scroll.contentSize.width
            column.minWidth = 0
            column.resizingMask = .autoresizingMask
            table.addTableColumn(column)
            table.setAccessibilityLabel("Playback playlist")
        } else {
            configureLibraryTable(table, coordinator: context.coordinator)
        }
        configureContextMenu(table, coordinator: context.coordinator)
        scroll.documentView = table
        context.coordinator.table = table
        return scroll
    }

    private func configureLibraryTable(_ table: MusicTableView, coordinator: Coordinator) {
        table.allowsColumnReordering = true
        for (id, title, width) in [("title", "TITLE", 310.0), ("artist", "ARTIST", 170.0), ("album", "ALBUM", 210.0), ("track", "TRACK", 100.0), ("duration", "TIME", 70.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            let header = AlbumHeaderCell(textCell: title)
            // Native header drawing contributes 8 points beyond its supplied frame.
            if id == "title" { header.leadingInset = MusicLayout.contentInset - 8 }
            column.headerCell = header
            column.title = title; column.width = width
            column.minWidth = id == "duration" ? 60 : 100
            if id != "track" {
                column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true)
            }
            table.addTableColumn(column)
        }
        table.didSelectContextRow = { [weak coordinator] row in
            guard let coordinator else { return }
            if coordinator.canInteract, let track = coordinator.track(at: row) { coordinator.model.selected = [track] }
        }
    }

    private func configureContextMenu(_ table: MusicTableView, coordinator: Coordinator) {
        let menu = NSMenu()
        if presentation == .library {
            for (title, action) in [("Play", #selector(Coordinator.playSelected)), ("Edit Tags…", #selector(Coordinator.tagSelected)), ("Edit Track Information…", #selector(Coordinator.editSelected)), ("Reveal in Finder", #selector(Coordinator.revealSelected)), ("Remove from Playlist", #selector(Coordinator.removeSelected))] {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = coordinator; menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        let delete = NSMenuItem(title: "Delete from computer", action: #selector(Coordinator.deleteSelectedFromComputer), keyEquivalent: "")
        delete.target = coordinator
        menu.addItem(delete)
        table.menu = menu
    }
    func updateNSView(_ view: NSScrollView, context: Context) {
        view.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        context.coordinator.updatePalette(palette)
        context.coordinator.refreshIfNeeded()
        context.coordinator.updateEditingTracks(model.updatingTrackIDs)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard presentation == .mini else { return nil }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? MusicLayout.miniPlayerDefaultWidth
        let height = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? MusicLayout.miniPlayerListMinimumHeight
        return CGSize(width: max(0, width), height: max(0, height))
    }
    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) {
        coordinator.cancelPendingWork()
    }

}
