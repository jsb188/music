import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MusicCore

enum TrackDragDrop {
    static let contentType = UTType(exportedAs: "app.cadence.tracks", conformingTo: .data)
    static var typeIdentifier: String { contentType.identifier }
    static let pasteboardType = NSPasteboard.PasteboardType(typeIdentifier)
}

enum SidebarCollectionKind {
    case playlist, tag

    private static let playlistType = UTType(exportedAs: "app.cadence.playlist", conformingTo: .data)
    private static let tagType = UTType(exportedAs: "app.cadence.tag", conformingTo: .data)

    var contentType: UTType { self == .playlist ? Self.playlistType : Self.tagType }

    func reorder(_ id: String, relativeTo target: String, after: Bool, in store: LibraryStore) async throws -> Bool {
        let ids: [String]
        switch self {
        case .playlist: ids = try await store.playlists().map(\.id)
        case .tag: ids = try await store.tags().map(\.id)
        }
        guard id != target, ids.contains(id) else { return false }
        var reordered = ids.filter { $0 != id }
        guard let targetIndex = reordered.firstIndex(of: target) else { return false }
        reordered.insert(id, at: targetIndex + (after ? 1 : 0))
        guard reordered != ids else { return false }
        switch self {
        case .playlist: try await store.reorderPlaylists(orderedIDs: reordered)
        case .tag: try await store.reorderTags(orderedIDs: reordered)
        }
        return true
    }
}

struct SidebarDragItem {
    let kind: SidebarCollectionKind
    let id: String
    let title: String
    var acceptsTagDrops = false

    var acceptedTypes: [UTType] {
        guard kind == .playlist else { return [kind.contentType] }
        return [kind.contentType, TrackDragDrop.contentType] + (acceptsTagDrops ? [SidebarCollectionKind.tag.contentType] : [])
    }
}

enum SidebarDropAction {
    case reorder, addTracks, addTags
}

/// Keep the SwiftUI button's keyboard, accessibility and context-menu behavior,
/// while AppKit handles primary clicks and both ends of the drag operation.
struct SidebarDragDrop: NSViewRepresentable {
    let model: AppModel
    let item: SidebarDragItem
    let color: NSColor
    let onClick: () -> Void

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.item = item
        view.color = color
        view.onClick = onClick
        view.registerForDraggedTypes(item.acceptedTypes.map { .init($0.identifier) })
        view.onDrop = { ids, action, after in
            guard let store = model.store else { return }
            Task { @MainActor in
                guard model.store === store else { return }
                do {
                    switch action {
                    case .reorder:
                        guard try await item.kind.reorder(ids[0], relativeTo: item.id, after: after, in: store) else { return }
                    case .addTracks:
                        try await store.addToPlaylist(id: item.id, trackIDs: ids)
                    case .addTags:
                        try await store.addTagsToPlaylist(id: item.id, tagIDs: ids)
                    }
                    guard model.store === store else { return }
                    await model.refresh()
                } catch {
                    guard model.store === store else { return }
                    model.error = error.localizedDescription
                }
            }
        }
    }

    static func dismantleNSView(_ view: DragView, coordinator: ()) {
        view.onClick = nil
        view.onDrop = nil
        view.item = nil
        view.unregisterDraggedTypes()
    }

    final class DragView: NSView, NSDraggingSource {
        var item: SidebarDragItem?
        var color: NSColor = .labelColor
        var onClick: (() -> Void)?
        var onDrop: (([String], SidebarDropAction, Bool) -> Void)?
        private enum Highlight { case contents, before, after }
        private var highlight: Highlight? { didSet { needsDisplay = true } }
        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            if let event = NSApp.currentEvent,
               event.type == .rightMouseDown || event.type == .rightMouseUp || event.type == .rightMouseDragged ||
               (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) { return nil }
            return super.hitTest(point)
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window, let item else { return }
            let origin = event.locationInWindow
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                              until: .distantFuture, inMode: .eventTracking, dequeue: true) {
                guard self.window === window, self.item?.id == item.id else { return }
                if next.type == .leftMouseUp {
                    if bounds.contains(convert(next.locationInWindow, from: nil)) { onClick?() }
                    return
                }
                let location = next.locationInWindow
                guard hypot(location.x - origin.x, location.y - origin.y) >= 4 else { continue }
                let pasteboardItem = NSPasteboardItem()
                pasteboardItem.setString(item.id, forType: .init(item.kind.contentType.identifier))
                let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
                draggingItem.setDraggingFrame(bounds, contents: dragImage(title: item.title))
                beginDraggingSession(with: [draggingItem], event: next, source: self)
                return
            }
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            guard context == .withinApplication else { return [] }
            return item?.kind == .tag ? [.move, .copy] : .move
        }

        func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { updateHighlight(sender) }
        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { updateHighlight(sender) }
        override func draggingExited(_ sender: NSDraggingInfo?) { highlight = nil }
        override func draggingEnded(_ sender: NSDraggingInfo) { highlight = nil }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            defer { highlight = nil }
            guard let type = acceptedType(sender), let item, let onDrop else { return false }
            let action: SidebarDropAction
            if type.rawValue == item.kind.contentType.identifier { action = .reorder }
            else if type.rawValue == SidebarCollectionKind.tag.contentType.identifier { action = .addTags }
            else { action = .addTracks }
            let entries = sender.draggingPasteboard.pasteboardItems ?? []
            var ids: [String] = [], seen = Set<String>()
            for entry in entries {
                guard let id = entry.string(forType: type), !id.isEmpty else { return false }
                if seen.insert(id).inserted { ids.append(id) }
            }
            guard !ids.isEmpty, action != .reorder || ids.count == 1 else { return false }
            let after = convert(sender.draggingLocation, from: nil).y >= bounds.midY
            onDrop(ids, action, after)
            return true
        }

        private func acceptedType(_ sender: NSDraggingInfo) -> NSPasteboard.PasteboardType? {
            guard let item else { return nil }
            return sender.draggingPasteboard.availableType(from: item.acceptedTypes.map { .init($0.identifier) })
        }

        private func updateHighlight(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard let type = acceptedType(sender), let item else { highlight = nil; return [] }
            if type.rawValue == item.kind.contentType.identifier {
                highlight = convert(sender.draggingLocation, from: nil).y < bounds.midY ? .before : .after
                return .move
            }
            highlight = .contents
            return .copy
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let highlight else { return }
            if highlight == .contents {
                let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
                color.withAlphaComponent(0.08).setFill()
                path.fill()
                color.withAlphaComponent(0.5).setStroke()
                path.stroke()
            } else {
                color.setFill()
                NSRect(x: 0, y: highlight == .before ? 0 : bounds.height - 2, width: bounds.width, height: 2).fill()
            }
        }

        private func dragImage(title: String) -> NSImage {
            NSImage(size: bounds.size, flipped: false) { rect in
                NSColor.windowBackgroundColor.withAlphaComponent(0.95).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineBreakMode = .byTruncatingTail
                (title as NSString).draw(in: NSRect(x: 8, y: (rect.height - 18) / 2, width: max(0, rect.width - 16), height: 18),
                                        withAttributes: [.font: NSFont.systemFont(ofSize: 13),
                                                         .foregroundColor: NSColor.labelColor,
                                                         .paragraphStyle: paragraph])
                return true
            }
        }
    }
}
