import AVFoundation
import CoreAudio
import Foundation

public struct AudioOutputInfo: Equatable, Sendable {
    public var name: String
    public var sampleRate: Double?
    public var isBluetooth: Bool
    public var description: String {
        let rate = sampleRate.map { String(format: "%.1f kHz", $0 / 1_000) } ?? "rate unavailable"
        return "\(name) · \(rate)" + (isBluetooth ? " · Bluetooth" : "")
    }

    static func current() -> AudioOutputInfo {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr, device != 0 else {
            return AudioOutputInfo(name: "System output", sampleRate: nil, isBluetooth: false)
        }
        var nameValue: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioObjectPropertyName
        _ = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &nameValue)
        let name = nameValue?.takeRetainedValue() as String? ?? "System output"
        var rate: Float64 = 0
        size = UInt32(MemoryLayout<Float64>.size)
        address.mSelector = kAudioDevicePropertyNominalSampleRate
        _ = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
        var transport: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyTransportType
        _ = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport)
        return AudioOutputInfo(name: name, sampleRate: rate > 0 ? rate : nil,
                               isBluetooth: transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE)
    }
}

/// The controller schedules PCM and owns playback policy; this adapter owns all
/// audio-unit and device lifetime. Tests use a silent implementation of this seam.
@MainActor
protocol AudioOutput: AnyObject {
    var isRunning: Bool { get }
    var isPlaying: Bool { get }
    var sampleTime: Int64? { get }
    var volume: Float { get set }
    var information: AudioOutputInfo { get }
    var configurationChanged: (@MainActor () -> Void)? { get set }
    func start() throws
    func play()
    func pause()
    func stop()
    func pauseEngine()
    func shutdown()
    func schedule(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void)
    func configureEQ(enabled: Bool, gains: [Float], preamp: Float)
}

@MainActor
final class EngineAudioOutput: AudioOutput {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let equalizer = AVAudioUnitEQ(numberOfBands: 10)
    private var configurationObserver: NSObjectProtocol?
    var configurationChanged: (@MainActor () -> Void)?

    init() {
        let format = AVAudioFormat(standardFormatWithSampleRate: PCMReader.sampleRate, channels: 2)!
        engine.attach(player)
        engine.attach(equalizer)
        engine.connect(player, to: equalizer, format: format)
        engine.connect(equalizer, to: engine.mainMixerNode, format: format)
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.configurationChanged?() }
        }
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    var isRunning: Bool { engine.isRunning }
    var isPlaying: Bool { player.isPlaying }
    var information: AudioOutputInfo { .current() }
    var volume: Float {
        get { player.volume }
        set { player.volume = newValue }
    }
    var sampleTime: Int64? {
        guard let renderTime = player.lastRenderTime else { return nil }
        return player.playerTime(forNodeTime: renderTime)?.sampleTime
    }
    func start() throws { if !engine.isRunning { try engine.start() } }
    func play() { player.play() }
    func pause() { player.pause() }
    func stop() { player.stop() }
    func pauseEngine() { engine.pause() }
    func shutdown() { engine.stop() }
    func schedule(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) {
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in completion() }
    }
    func configureEQ(enabled: Bool, gains: [Float], preamp: Float) {
        equalizer.bypass = !enabled
        for (index, band) in equalizer.bands.enumerated() {
            band.filterType = .parametric
            band.frequency = PlaybackController.eqFrequencies[index]
            band.bandwidth = 1
            band.gain = gains.indices.contains(index) ? min(12, max(-12, gains[index])) : 0
            band.bypass = false
        }
        // Reserve headroom rather than inserting a clipping limiter.
        let boost = max(0, equalizer.bands.map(\.gain).max() ?? 0)
        equalizer.globalGain = min(0, max(-24, preamp)) - boost
    }
}
