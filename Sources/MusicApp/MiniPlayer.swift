import SwiftUI
import MusicCore

/// A second presentation of the app's existing playback controller. Closing
/// this window never stops playback or changes the library window's state.
struct MiniPlayer: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var player: PlaybackController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var hovered = false

    init(model: AppModel) {
        self.model = model
        player = model.player
    }

    private var palette: PlayerPalette {
        PlayerPalette(primaryColor: model.albumColor, isDark: colorScheme == .dark)
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                CoverArt(track: player.currentTrack, size: geometry.size.width,
                         revision: model.revision, cornerRadius: 0, pixelSize: 1024)
                    // Keep this view's image state across track changes. The
                    // fixed decode size also avoids new requests while resizing.
                    .gesture(WindowDragGesture())
                    .overlay(alignment: .topLeading) { closeButton.padding(12) }
                MiniPlayerFooter(model: model, hovered: hovered)
                MiniTrackList(model: model)
            }
        }
        .background(palette.background.color)
        .foregroundStyle(palette.foreground.color)
        .tint(palette.accent.color)
        .environment(\.playerPalette, palette)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }

    private var closeButton: some View {
        let visible = hovered || controlActiveState == .key
        return Button { dismissWindow(id: "mini") } label: {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(.black.opacity(0.55), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .accessibilityLabel("Close mini player")
        .help("Close mini player · ⌘W")
    }
}

private struct MiniPlayerFooter: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var player: PlaybackController
    let hovered: Bool
    @Environment(\.playerPalette) private var palette
    @Environment(\.openWindow) private var openWindow
    @State private var showingVolume = false
    @FocusState private var focusedControl: String?
    @AccessibilityFocusState private var accessibilityFocusedControl: String?

    init(model: AppModel, hovered: Bool) {
        self.model = model
        player = model.player
        self.hovered = hovered
    }

    private var showsControls: Bool {
        hovered || showingVolume || focusedControl != nil || accessibilityFocusedControl != nil
    }

    private var subtitle: String {
        guard let track = player.currentTrack else { return "Choose a track in the library" }
        return [track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " — ")
    }

    var body: some View {
        VStack(spacing: 8) {
            SeekControl(player: player, stacked: true)
                .controlSize(.mini)
            ZStack {
                VStack(spacing: 3) {
                    Text(player.currentTrack?.title ?? "Music")
                        .font(.system(size: 17))
                        .foregroundStyle(palette.titleForeground.color)
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(palette.secondaryForeground.color)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .opacity(showsControls ? 0 : 1)
                .allowsHitTesting(false)
                .accessibilityHidden(showsControls)

                controls
                    .opacity(showsControls ? 1 : 0)
                    .allowsHitTesting(showsControls)
            }
            .frame(height: 48)
        }
        .padding(.horizontal, 20)
        .frame(height: MusicLayout.miniPlayerFooterHeight)
    }

    private var controls: some View {
        HStack(spacing: 0) {
            button(model.alwaysOnTop ? "pin.fill" : "pin", "Keep on top") {
                model.alwaysOnTop.toggle()
            }
            .accessibilityValue(model.alwaysOnTop ? "On" : "Off")
            button("speaker.wave.2", "Volume") { showingVolume.toggle() }
                .popover(isPresented: $showingVolume, arrowEdge: .bottom) {
                    HStack(spacing: 10) {
                        Image(systemName: "speaker.wave.1")
                        Slider(value: $player.volume, in: 0...1)
                            .accessibilityLabel("Player volume")
                        Image(systemName: "speaker.wave.3")
                    }
                    .padding(16)
                    .frame(width: 220)
                }
            Spacer(minLength: 4)
            button("backward.end.fill", "Previous track", action: player.previous)
            Button(action: player.togglePlayPause) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 24))
                    .frame(width: 44, height: 40)
                    .contentShape(Rectangle())
            }
            .help("Play / Pause")
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            .focused($focusedControl, equals: "Play / Pause")
            .accessibilityFocused($accessibilityFocusedControl, equals: "Play / Pause")
            button("forward.end.fill", "Next track", action: player.next)
            Spacer(minLength: 4)
            optionsMenu
            button("list.bullet", "Play queue") {
                openWindow(id: "main")
                model.showQueue = true
            }
        }
        .font(.system(size: 16))
        .buttonStyle(.plain)
    }

    private var optionsMenu: some View {
        Menu {
            Picker("Shuffle", selection: $player.shuffleMode) {
                ForEach(ShuffleMode.allCases, id: \.self) { mode in
                    Text(mode.buttonTitle).tag(mode)
                        .disabled(!player.canSelectShuffleMode(mode))
                }
            }
            Picker("Repeat", selection: $player.repeatMode) {
                Text("Off").tag(RepeatMode.off)
                Text("All").tag(RepeatMode.all)
                Text("One").tag(RepeatMode.one)
            }
            Divider()
            Button("Edit Tags…") {
                guard let track = player.currentTrack else { return }
                model.selected = [track]
                openWindow(id: "main")
                model.showTags = true
            }.disabled(player.currentTrack == nil)
            Button("Equalizer…") {
                openWindow(id: "main")
                model.showEQ = true
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Playback options")
        .accessibilityLabel("Playback options")
        .focused($focusedControl, equals: "Playback options")
        .accessibilityFocused($accessibilityFocusedControl, equals: "Playback options")
    }

    private func button(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .help(title)
        .accessibilityLabel(title)
        .focused($focusedControl, equals: title)
        .accessibilityFocused($accessibilityFocusedControl, equals: title)
    }
}

private struct MiniTrackList: View {
    @ObservedObject var model: AppModel
    @Environment(\.playerPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(model.title(for: model.miniPlayerQuery))
                    .lineLimit(1)
                Spacer()
                Image(systemName: "clock").frame(width: 40)
            }
            .font(.system(size: 12))
            .foregroundStyle(palette.secondaryForeground.color)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            Divider()
            TrackTable(model: model, presentation: .mini)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if model.miniPlayerCount == 0 {
                        VStack(spacing: 8) {
                            Image(systemName: "music.note.list").font(.title2)
                            Text(model.root == nil ? "Choose a music folder in the full player" : "No tracks in this view")
                                .font(.callout)
                                .multilineTextAlignment(.center)
                        }
                        .foregroundStyle(palette.secondaryForeground.color)
                        .padding(20)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(palette.background.color)
                    } else if model.miniPlayerCount == nil {
                        ProgressView().controlSize(.small)
                    }
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
