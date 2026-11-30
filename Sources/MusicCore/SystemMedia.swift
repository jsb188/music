import CoreServices
import Foundation
import MediaPlayer

@MainActor
protocol SystemMediaPublishing: AnyObject {
    func connect(to controller: PlaybackController)
    func publish(track: Track?, duration: Double, elapsed: Double, isPlaying: Bool)
    func clear()
}

/// Owns remote command registrations and the OS Now Playing session. Neither
/// audio decoding nor the scheduling model needs to depend on MediaPlayer.
@MainActor
final class SystemMediaSession: NSObject, SystemMediaPublishing {
    // Shh sends Cdnc/Intr with a UUID and a Boolean 'hold' parameter.
    nonisolated private static let interruptionSuite: AEEventClass = 0x43646E63
    nonisolated private static let interruptionCommand: AEEventID = 0x496E7472
    private static let holdKeyword: AEKeyword = 0x686F6C64
    private var targets: [(MPRemoteCommand, Any)] = []
    private weak var controller: PlaybackController?

    deinit {
        for (command, target) in targets { command.removeTarget(target) }
        NSAppleEventManager.shared().removeEventHandler(forEventClass: Self.interruptionSuite,
                                                       andEventID: Self.interruptionCommand)
    }

    func connect(to controller: PlaybackController) {
        self.controller = controller
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleInterruption(_:reply:)),
                                                    forEventClass: Self.interruptionSuite, andEventID: Self.interruptionCommand)
        for (command, target) in targets { command.removeTarget(target) }
        targets.removeAll()
        let center = MPRemoteCommandCenter.shared()
        func register(_ command: MPRemoteCommand, _ action: @escaping @MainActor (PlaybackController) -> Void) {
            command.isEnabled = true
            let target = command.addTarget { [weak controller] _ in
                Task { @MainActor [weak controller] in if let controller { action(controller) } }
                return .success
            }
            targets.append((command, target))
        }
        register(center.togglePlayPauseCommand) { $0.togglePlayPause() }
        register(center.playCommand) { $0.resume() }
        register(center.pauseCommand) { $0.pause() }
        register(center.nextTrackCommand) { $0.next() }
        register(center.previousTrackCommand) { $0.previous() }
        center.changePlaybackPositionCommand.isEnabled = true
        let seekTarget = center.changePlaybackPositionCommand.addTarget { [weak controller] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor [weak controller] in controller?.seek(to: position) }
            return .success
        }
        targets.append((center.changePlaybackPositionCommand, seekTarget))
        // Volume and mute remain system controls.
    }

    @objc private func handleInterruption(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let token = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let id = UUID(uuidString: token),
              let hold = event.paramDescriptor(forKeyword: Self.holdKeyword),
              hold.descriptorType == typeBoolean else {
            reply.setParam(NSAppleEventDescriptor(int32: Int32(errAEWrongDataType)), forKeyword: keyErrorNumber)
            return
        }
        if controller?.setPlaybackInterrupted(hold.booleanValue, id: id) == false {
            reply.setParam(NSAppleEventDescriptor(int32: Int32(errAEEventFailed)), forKeyword: keyErrorNumber)
        }
    }

    func publish(track: Track?, duration: Double, elapsed: Double, isPlaying: Bool) {
        guard let track else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
    }

    func clear() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }
}
