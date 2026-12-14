import SwiftUI
import AppKit
import MusicCore

@main struct MusicApp: App {
    @StateObject private var model = AppModel()
    @AppStorage("cadence.appearance") private var appearance = PlayerAppearance.system

    var body: some Scene {
        Window("Music", id: "main") {
            ContentView(model: model)
                .preferredColorScheme(appearance.colorScheme)
                .focusedSceneValue(\.musicWindow, .library)
                .frame(minWidth: 840, minHeight: 540)
                .alert("Music", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
                    Button("OK") { model.error = nil }
                } message: { Text(model.error ?? "") }
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1120, height: 740)
        .commands {
            PlaybackCommands(model: model)
            LibraryCommands(model: model)
            CommandGroup(after: .toolbar) {
                Divider()
                Toggle("Covers", isOn: $model.artworkEnabled)
                    .disabled(model.backgroundCommandsBlocked)
                Divider()
                Picker("Appearance", selection: $appearance) {
                    ForEach(PlayerAppearance.allCases, id: \.self) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .pickerStyle(.inline)
                .disabled(model.backgroundCommandsBlocked)
            }
        }

        Window("Mini Player", id: "mini") {
            MiniPlayer(model: model)
                .ignoresSafeArea()
                .preferredColorScheme(appearance.colorScheme)
                .focusedSceneValue(\.musicWindow, .mini)
                .frame(minWidth: MusicLayout.miniPlayerMinimumWidth,
                       minHeight: MusicLayout.miniPlayerMinimumWidth + MusicLayout.miniPlayerFooterHeight + MusicLayout.miniPlayerListMinimumHeight)
                .background(MiniWindowAccessor(floating: model.alwaysOnTop, isVisible: $model.isMiniPlayerVisible))
                .onAppear { model.isMiniPlayerVisible = true }
                .onDisappear { model.isMiniPlayerVisible = false }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultLaunchBehavior(.suppressed)
        .defaultSize(width: MusicLayout.miniPlayerDefaultWidth, height: 750)
    }
}

private enum MusicWindow { case library, mini }
private struct MusicWindowKey: FocusedValueKey { typealias Value = MusicWindow }
private extension FocusedValues {
    var musicWindow: MusicWindow? {
        get { self[MusicWindowKey.self] }
        set { self[MusicWindowKey.self] = newValue }
    }
}

private struct LibraryCommands: Commands {
    @ObservedObject var model: AppModel
    @ObservedObject var player: PlaybackController
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.musicWindow) private var musicWindow

    init(model: AppModel) {
        self.model = model
        player = model.player
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Group {
                Button("Choose Music Folder…", action: model.chooseFolder).keyboardShortcut("o").disabled(model.scanning || model.deletingTracks)
                Button("New Playlist…") {
                    openWindow(id: "main")
                    model.showPlaylistCreator = true
                }.keyboardShortcut("n")
            }.disabled(model.backgroundCommandsBlocked)
        }
        CommandMenu("Library") {
            Group {
                Button("Cycle Sort") {
                    openWindow(id: "main")
                    model.cycleSort()
                }.keyboardShortcut("s")
                Button("Edit Tags…") {
                    if musicWindow == .mini {
                        guard let track = player.currentTrack else { return }
                        model.selected = [track]
                    }
                    openWindow(id: "main")
                    model.showTags = true
                }.keyboardShortcut("t").disabled(musicWindow == .mini ? player.currentTrack == nil : model.selected.isEmpty)
                Button("Edit Track Information…") {
                    openWindow(id: "main")
                    model.editSelectedTrackInformation()
                }.keyboardShortcut("i").disabled(model.selected.isEmpty || model.deletingTracks)
                Button("Reveal in Finder", action: model.revealSelection).disabled(model.selected.isEmpty)
                Button("Audio Diagnostics…") {
                    openWindow(id: "main")
                    model.showDiagnostics = true
                }
                Button("Rescan Library", action: model.rescan).disabled(model.root == nil)
            }.disabled(model.backgroundCommandsBlocked)
        }
    }
}

private struct PlaybackCommands: Commands {
    @ObservedObject var model: AppModel
    @ObservedObject var player: PlaybackController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @FocusedValue(\.musicWindow) private var musicWindow

    init(model: AppModel) {
        self.model = model
        player = model.player
    }

    var body: some Commands {
        CommandMenu("Playback") {
            Button("Randomize: \(player.shuffleMode.buttonTitle)") {
                player.shuffleMode = player.nextShuffleMode
            }.keyboardShortcut("r")
            .disabled(!player.canSelectShuffleMode(.albums))
            Button("Play / Pause") { player.togglePlayPause() }.keyboardShortcut("p")
            Group {
                Button("Next Track") { player.next() }.keyboardShortcut(.rightArrow, modifiers: .command)
                Button("Previous Track") { player.previous() }.keyboardShortcut(.leftArrow, modifiers: .command)

                Divider()
                Button("Show Current Track") {
                    openWindow(id: "main")
                    model.revealCurrentTrack()
                }.keyboardShortcut("l").disabled(player.currentTrack == nil)
                Button("Search Selected Album") {
                    let track = musicWindow == .mini ? player.currentTrack : model.selected.first
                    guard let track else { return }
                    openWindow(id: "main")
                    model.searchSelectedAlbum(track: track)
                }.keyboardShortcut("k")
                    .disabled(musicWindow == .mini ? player.currentTrack == nil : model.selected.isEmpty)
                Divider()
                Button("Equalizer…") {
                    openWindow(id: "main")
                    model.showEQ = true
                }.keyboardShortcut("e", modifiers: [.command, .option])
                Button(model.isMiniPlayerVisible ? "Hide Mini Player" : "Show Mini Player") {
                    if model.isMiniPlayerVisible { dismissWindow(id: "mini") }
                    else { openWindow(id: "mini") }
                }.keyboardShortcut("m", modifiers: [.command, .option])
            }.disabled(model.backgroundCommandsBlocked)
        }
    }
}

/// Keeps AppKit's native rounded window frame while letting the mini player's
/// content cover the transparent titlebar. Native title/buttons stay hidden.
private struct MiniWindowAccessor: NSViewRepresentable {
    let floating: Bool
    @Binding var isVisible: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WindowAttachmentView {
        let view = WindowAttachmentView()
        view.windowChanged = { [weak coordinator = context.coordinator] window in coordinator?.attach(to: window) }
        return view
    }

    func updateNSView(_ view: WindowAttachmentView, context: Context) {
        context.coordinator.floating = floating
        context.coordinator.onVisibilityChanged = { isVisible = $0 }
        context.coordinator.attach(to: view.window)
        context.coordinator.scheduleUpdate()
    }

    static func dismantleNSView(_ view: WindowAttachmentView, coordinator: Coordinator) {
        view.windowChanged = nil
        coordinator.detach()
    }

    final class WindowAttachmentView: NSView {
        var windowChanged: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            windowChanged?(window)
        }
    }

    @MainActor final class Coordinator {
        weak var window: NSWindow?
        var floating = false
        var onVisibilityChanged: ((Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []
        private var configured = false
        private var updateScheduled = false
        private var generation = 0

        func attach(to window: NSWindow?) {
            guard self.window !== window else { return }
            detach()
            self.window = window
            guard let window else { return }
            let center = NotificationCenter.default
            let observedGeneration = generation
            observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self, weak window] _ in
                DispatchQueue.main.async {
                    guard let self, let window, self.generation == observedGeneration,
                          self.window === window, !window.isVisible else { return }
                    self.onVisibilityChanged?(false)
                }
            })
            observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self, weak window] _ in
                DispatchQueue.main.async {
                    guard let self, let window, self.generation == observedGeneration,
                          self.window === window, window.isVisible else { return }
                    self.onVisibilityChanged?(true)
                }
            })
            for name in [NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    DispatchQueue.main.async { self?.scheduleUpdate() }
                })
            }
            scheduleUpdate()
        }

        func detach() {
            generation += 1
            updateScheduled = false
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            window = nil
            configured = false
        }

        func scheduleUpdate() {
            guard !updateScheduled, window != nil else { return }
            updateScheduled = true
            let requested = generation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == requested else { return }
                self.applyConfiguration()
                self.updateScheduled = false
            }
        }

        private func applyConfiguration() {
            guard let window else { return }
            if !configured {
                window.styleMask.remove(.miniaturizable)
                window.styleMask.formUnion([.titled, .closable, .resizable, .fullSizeContentView])
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.titlebarSeparatorStyle = .none
                window.toolbar?.isVisible = false
                window.tabbingMode = .disallowed
                window.isMovableByWindowBackground = true
                window.collectionBehavior.subtract([.fullScreenPrimary, .fullScreenNone])
                window.collectionBehavior.insert(.fullScreenAuxiliary)
                for control: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                    window.standardWindowButton(control)?.isHidden = true
                }
                configured = true
            }
            window.level = floating ? .floating : .normal
            updateSizeLimits(of: window)
        }

        private func updateSizeLimits(of window: NSWindow) {
            let extraHeight = MusicLayout.miniPlayerFooterHeight + MusicLayout.miniPlayerListMinimumHeight
            let contentSize = window.contentRect(forFrameRect: window.frame).size
            let frameHeight = max(0, window.frame.height - contentSize.height)
            let screenHeight = max(0, (window.screen?.visibleFrame.height ?? 1080) - frameHeight)
            let minimumWidth = MusicLayout.miniPlayerMinimumWidth
            let maximumWidth = max(minimumWidth, min(600, screenHeight - extraHeight))
            let width = min(maximumWidth, max(minimumWidth, contentSize.width))
            let minimumHeight = width + extraHeight
            let maximumHeight = max(minimumHeight, screenHeight)
            let size = NSSize(width: width, height: min(maximumHeight, max(minimumHeight, contentSize.height)))
            let minimum = NSSize(width: minimumWidth, height: minimumHeight)
            let maximum = NSSize(width: maximumWidth, height: maximumHeight)
            if window.contentMinSize != minimum { window.contentMinSize = minimum }
            if window.contentMaxSize != maximum { window.contentMaxSize = maximum }
            guard abs(contentSize.width - size.width) > 0.5 || abs(contentSize.height - size.height) > 0.5 else { return }
            let oldFrame = window.frame
            var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
            frame.origin = NSPoint(x: oldFrame.minX, y: oldFrame.maxY - frame.height)
            window.setFrame(frame, display: true)
        }
    }
}
