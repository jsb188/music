import AppKit
import MusicCore


final class TrackCell: NSTableCellView {
    private let label = NSTextField(labelWithString: "")
    private let cover = NSImageView()
    private var artworkTask: Task<Void, Never>?
    private var trackID: String?
    private var primaryText = true
    private var accessibilityText = ""
    private var labelWithCover: NSLayoutConstraint?
    private var labelWithoutCover: NSLayoutConstraint?
    func apply(palette: PlayerPalette, playingTrackID: String?) {
        let playing = trackID != nil && trackID == playingTrackID
        let foreground = playing ? palette.playingForeground
            : (primaryText ? palette.titleForeground : palette.secondaryForeground)
        label.textColor = foreground.nsColor
        label.setAccessibilityValue(playing ? "Currently playing: " + accessibilityText : accessibilityText)
    }
    init(identifier: NSUserInterfaceItemIdentifier, artwork: Bool) {
        super.init(frame: .zero); self.identifier = identifier
        label.font = .systemFont(ofSize: 13, weight: artwork ? .medium : .regular)
        label.textColor = artwork ? .labelColor : .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false; addSubview(label)
        // AppKit places full-width cells half the column spacing from the edge.
        // Align title artwork with the bottom player's cover.
        let leadingInset = identifier.rawValue == "title" ? MusicLayout.contentInset - MusicLayout.tableColumnSpacing / 2 : 6
        labelWithoutCover = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset)
        if artwork {
            labelWithCover = label.leadingAnchor.constraint(equalTo: cover.trailingAnchor, constant: 12)
            cover.translatesAutoresizingMaskIntoConstraints = false; addSubview(cover)
            cover.wantsLayer = true; cover.layer?.cornerRadius = MusicLayout.coverCornerRadius; cover.layer?.masksToBounds = true
            NSLayoutConstraint.activate([cover.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset), cover.centerYAnchor.constraint(equalTo: centerYAnchor), cover.widthAnchor.constraint(equalToConstant: MusicLayout.coverSize), cover.heightAnchor.constraint(equalToConstant: MusicLayout.coverSize)])
            labelWithCover?.isActive = true
        } else { labelWithoutCover?.isActive = true }
        NSLayoutConstraint.activate([label.centerYAnchor.constraint(equalTo: centerYAnchor), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { artworkTask?.cancel() }
    func configure(track: Track?, key: String, artwork: Bool) {
        artworkTask?.cancel()
        artworkTask = nil
        primaryText = key == "title" && track?.isAvailable == true
        let sameTrack = trackID == track?.id
        trackID = track?.id
        if key == "title", !sameTrack || cover.image == nil {
            cover.image = NSImage(systemSymbolName: "music.note", accessibilityDescription: "Album artwork")
        }
        let showsCover = key == "title" && artwork
        cover.isHidden = !showsCover
        labelWithCover?.isActive = false
        labelWithoutCover?.isActive = false
        if showsCover { labelWithCover?.isActive = true }
        else { labelWithoutCover?.isActive = true }
        guard let track else {
            label.stringValue = "…"
            accessibilityText = "Loading track"
            toolTip = nil
            return
        }
        switch key {
        case "artist": label.stringValue = track.artist.isEmpty ? "Unknown artist" : track.artist
        case "album": label.stringValue = track.album.isEmpty ? "Unknown album" : track.album
        case "track":
            label.stringValue = track.trackNumber > 0
                ? (track.trackTotal > 0 ? "\(track.trackNumber) of \(track.trackTotal)" : String(track.trackNumber))
                : "—"
        case "duration": label.stringValue = timeLabel(track.duration)
        default: label.stringValue = track.title + (track.isAvailable ? "" : " · Missing")
        }
        label.textColor = track.isAvailable ? (key == "title" ? .labelColor : .secondaryLabelColor) : .tertiaryLabelColor
        accessibilityText = label.stringValue
        toolTip = track.isAvailable ? label.stringValue : "File unavailable: " + track.path
        guard key == "title", artwork else { return }
        artworkTask = Task { [weak self] in
            let image = await ArtworkCache.shared.image(for: URL(fileURLWithPath: track.path), pixelSize: Int(MusicLayout.coverSize * 2))
            guard !Task.isCancelled, self?.trackID == track.id else { return }
            self?.cover.image = image ?? NSImage(systemSymbolName: "music.note", accessibilityDescription: "Album artwork")
        }
    }
}

/// Compact presentation using the same table, row colors, and selection logic
/// as the full library. This cell deliberately has no position or artwork slot.
final class MiniTrackCell: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let artist = NSTextField(labelWithString: "")
    private let duration = NSTextField(labelWithString: "")
    private var trackID: String?
    private var available = false

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        let details = NSView()
        details.translatesAutoresizingMaskIntoConstraints = false
        addSubview(details)
        for label in [title, artist, duration] {
            label.translatesAutoresizingMaskIntoConstraints = false
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.setAccessibilityElement(false)
        }
        title.font = .systemFont(ofSize: 14, weight: .regular)
        artist.font = .systemFont(ofSize: 12, weight: .regular)
        duration.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        duration.alignment = .right
        details.addSubview(title)
        details.addSubview(artist)
        addSubview(duration)
        NSLayoutConstraint.activate([
            details.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            details.trailingAnchor.constraint(equalTo: duration.leadingAnchor, constant: -12),
            details.centerYAnchor.constraint(equalTo: centerYAnchor),
            details.heightAnchor.constraint(equalToConstant: 34),
            title.leadingAnchor.constraint(equalTo: details.leadingAnchor),
            title.trailingAnchor.constraint(equalTo: details.trailingAnchor),
            title.topAnchor.constraint(equalTo: details.topAnchor),
            artist.leadingAnchor.constraint(equalTo: details.leadingAnchor),
            artist.trailingAnchor.constraint(equalTo: details.trailingAnchor),
            artist.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            artist.bottomAnchor.constraint(equalTo: details.bottomAnchor),
            duration.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            duration.widthAnchor.constraint(equalToConstant: 40),
            duration.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        setAccessibilityElement(true)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(track: Track?) {
        trackID = track?.id
        available = track?.isAvailable == true
        guard let track else {
            title.stringValue = "…"
            artist.stringValue = ""
            duration.stringValue = ""
            toolTip = nil
            setAccessibilityLabel("Loading track")
            return
        }
        title.stringValue = track.title + (track.isAvailable ? "" : " · Missing")
        artist.stringValue = track.artist.isEmpty ? "Unknown artist" : track.artist
        duration.stringValue = timeLabel(track.duration)
        let description = "\(title.stringValue) — \(artist.stringValue), \(duration.stringValue)"
        toolTip = track.isAvailable ? description : "File unavailable: " + track.path
        setAccessibilityLabel(description)
    }

    func apply(palette: PlayerPalette, playingTrackID: String?) {
        let playing = trackID != nil && trackID == playingTrackID
        title.textColor = (playing ? palette.playingForeground
                          : available ? palette.titleForeground : palette.secondaryForeground).nsColor
        let secondary = playing ? palette.playingForeground : palette.secondaryForeground
        artist.textColor = secondary.nsColor
        duration.textColor = secondary.nsColor
        setAccessibilityValue(playing ? "Currently playing" : "")
    }
}

final class AlbumHeaderCell: NSTableHeaderCell {
    var palette = PlayerPalette(primaryColor: nil, isDark: false)
    var leadingInset: CGFloat = 0

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        palette.background.nsColor.setFill()
        cellFrame.fill()
        textColor = palette.secondaryForeground.nsColor
        let titleFrame = NSRect(x: cellFrame.minX + leadingInset, y: cellFrame.minY,
                                width: max(0, cellFrame.width - leadingInset), height: cellFrame.height)
        drawInterior(withFrame: titleFrame, in: controlView)
        let thickness = 1 / (controlView.window?.backingScaleFactor ?? 2)
        let bottom = controlView.isFlipped ? cellFrame.maxY - thickness : cellFrame.minY
        palette.foreground.nsColor.withAlphaComponent(0.16).setFill()
        NSRect(x: cellFrame.minX, y: bottom, width: cellFrame.width, height: thickness).fill()
    }
}

final class AlbumTrackRow: NSTableRowView {
    private var palette = PlayerPalette(primaryColor: nil, isDark: false)
    private var alternate = false
    private var playing = false

    func apply(palette: PlayerPalette, row: Int, isPlaying: Bool) {
        self.palette = palette
        alternate = row % 2 == 1
        playing = isPlaying
        needsDisplay = true
    }

    // TrackCell supplies contrast-aware colors for the actual row fill.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawBackground(in dirtyRect: NSRect) {
        (playing ? palette.playingBackground : (alternate ? palette.alternateRow : palette.row)).nsColor.setFill()
        bounds.fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        // Playback styling wins over selection, including its left accent strip.
        (playing ? palette.playingBackground : palette.selection).nsColor.setFill()
        bounds.fill()
        guard !playing else { return }
        palette.accent.nsColor.setFill()
        NSRect(x: bounds.minX, y: bounds.minY, width: 3, height: bounds.height).fill()
    }
}

final class MusicTableView: NSTableView {
    var didSelectContextRow: ((Int) -> Void)?
    var playSelection: (() -> Void)?
    var playPreviousTrack: (() -> Void)?
    var playNextTrack: (() -> Void)?
    var removeSelection: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        let index = row(at: convert(event.locationInWindow, from: nil))
        let unmodified = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        guard unmodified, index >= 0, selectedRowIndexes.count > 1, selectedRowIndexes.contains(index),
              delegate?.tableView?(self, shouldSelectRow: index) != false, let window else {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount > 1 {
            selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            super.mouseDown(with: event)
            return
        }
        window.makeFirstResponder(self)
        // Resolve only this ambiguous click ourselves. Native table tracking
        // can defer collapsing an existing group until after the next command.
        // A real drag is handed back with the original selection still intact.
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged],
                                          until: .distantFuture, inMode: .eventTracking, dequeue: true) {
            if next.type == .leftMouseUp {
                if index < numberOfRows, selectedRowIndexes.contains(index),
                   row(at: convert(next.locationInWindow, from: nil)) == index,
                   delegate?.tableView?(self, shouldSelectRow: index) != false {
                    selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                }
                return
            }
            let location = next.locationInWindow
            if abs(location.x - event.locationInWindow.x) >= 4 || abs(location.y - event.locationInWindow.y) >= 4 {
                window.postEvent(next, atStart: true)
                super.mouseDown(with: event)
                return
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        // Track shortcuts only act while the tracklist has focus.
        if event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            switch event.keyCode {
            case 36, 76:
                playSelection?()
                return
            case 51:
                removeSelection?()
                return
            case 123:
                playPreviousTrack?()
                return
            case 124:
                playNextTrack?()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let index = row(at: convert(event.locationInWindow, from: nil))
        guard index >= 0 else { return nil }
        if !selectedRowIndexes.contains(index) {
            selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            didSelectContextRow?(index)
        }
        return super.menu(for: event)
    }
}
