import AVFoundation
import AudioToolbox
import Foundation

enum AudioReadError: LocalizedError {
    case invalidFormat, invalidPosition, noAudio
    var errorDescription: String? {
        switch self {
        case .invalidFormat: return "This track's audio format could not be decoded."
        case .invalidPosition: return "The requested playback position is outside the supported range."
        case .noAudio: return "No playable audio was found."
        }
    }
}

/// Each key identifies a decoding session. Return fresh stereo Float32 PCM at
/// 48 kHz, at most 8,192 frames per buffer; nil means EOF. Output keeps a returned
/// buffer until playback completes, so implementations must not reuse its storage.
protocol AudioDecoding: Sendable {
    func read(path: String, key: String, start: Double) async throws -> AVAudioPCMBuffer?
}

/// Core Audio file handles and converters are confined to one serial queue. C APIs
/// return errors for unsupported codecs; AVAudioFile position access can instead
/// raise an Objective-C exception if codec initialization fails.
final class PCMReader: AudioDecoding, @unchecked Sendable {
    static let sampleRate: Double = 48_000
    static let framesPerBuffer: AVAudioFrameCount = 8_192
    let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
    private let worker = DispatchQueue(label: "app.cadence.audio.decode", qos: .userInitiated)
    private var file: ExtAudioFileRef?
    private var inputBuffer: AVAudioPCMBuffer?
    private var converter: AVAudioConverter?
    private var activeKey = ""
    private var atEnd = false
    private var inputEnded = false
    private var leadingFramesToDiscard: Int64 = 0
    private var remainingValidFrames: Int64?

    deinit { if let file { ExtAudioFileDispose(file) } }

    func read(path: String, key: String, start: Double) async throws -> AVAudioPCMBuffer? {
        try Task.checkCancellation()
        guard start.isFinite else { throw AudioReadError.invalidPosition }
        let buffer: AVAudioPCMBuffer? = try await withCheckedThrowingContinuation { continuation in
            worker.async {
                do { continuation.resume(returning: try self.readChunk(path: path, key: key, start: start)) }
                catch { continuation.resume(throwing: error) }
            }
        }
        try Task.checkCancellation()
        return buffer
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: "The audio decoder returned error \(status)."])
        }
    }

    private func open(path: String, key: String, start: Double) throws {
        if let file { ExtAudioFileDispose(file) }
        file = nil; converter = nil; inputBuffer = nil; activeKey = ""
        var opened: ExtAudioFileRef?
        try check(ExtAudioFileOpenURL(URL(fileURLWithPath: path) as CFURL, &opened))
        guard let opened else { throw AudioReadError.invalidFormat }
        do {
            var description = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(ExtAudioFileGetProperty(opened, kExtAudioFileProperty_FileDataFormat, &size, &description))
            guard description.mSampleRate.isFinite, description.mSampleRate > 0, description.mChannelsPerFrame > 0,
                  let inputFormat = AVAudioFormat(standardFormatWithSampleRate: description.mSampleRate, channels: description.mChannelsPerFrame),
                  let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: Self.framesPerBuffer),
                  let conversion = AVAudioConverter(from: inputFormat, to: format) else { throw AudioReadError.invalidFormat }
            try check(ExtAudioFileSetProperty(opened, kExtAudioFileProperty_ClientDataFormat, size, inputFormat.streamDescription))
            var reportedFrames: Int64 = 0
            var lengthSize = UInt32(MemoryLayout<Int64>.size)
            _ = ExtAudioFileGetProperty(opened, kExtAudioFileProperty_FileLengthFrames, &lengthSize, &reportedFrames)
            var packetFrames: Int64?
            var audioFile: AudioFileID?
            var fileSize = UInt32(MemoryLayout<AudioFileID?>.size)
            if ExtAudioFileGetProperty(opened, kExtAudioFileProperty_AudioFile, &fileSize, &audioFile) == noErr, let audioFile {
                var packetTable = AudioFilePacketTableInfo()
                var packetSize = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
                if AudioFileGetProperty(audioFile, kAudioFilePropertyPacketTableInfo, &packetSize, &packetTable) == noErr,
                   packetTable.mNumberValidFrames > 0 { packetFrames = packetTable.mNumberValidFrames }
            }
            var window: MP3GaplessInfo.TrimWindow?
            if let gapless = MP3GaplessInfo.read(url: URL(fileURLWithPath: path)), gapless.sampleRate == description.mSampleRate {
                // ExtAudioFile compensates decoder priming itself. Host waveform
                // comparison against a gapless FFmpeg decode confirms that only
                // LAME's encoder delay remains; adding the MPEG decoder's 529
                // samples here would cut real audio a second time.
                window = gapless.trimWindow(reportedFrames: reportedFrames, packetTableValidFrames: packetFrames, decoderDelay: 0)
            }
            let requestedFrame = max(0, start) * description.mSampleRate
            // Double(Int64.max) rounds up to 2^63, so this must be a strict bound.
            guard requestedFrame.isFinite, requestedFrame < Double(Int64.max) else { throw AudioReadError.invalidPosition }
            let position = Int64(requestedFrame)
            let boundedPosition = window.map { min(position, $0.count) } ?? position
            remainingValidFrames = window.map { $0.count - boundedPosition }
            leadingFramesToDiscard = window?.start ?? 0
            if position > 0 {
                try check(ExtAudioFileSeek(opened, leadingFramesToDiscard + boundedPosition))
                leadingFramesToDiscard = 0
            }
            conversion.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            file = opened; self.inputBuffer = inputBuffer; converter = conversion
            activeKey = key; atEnd = false; inputEnded = false
        } catch {
            ExtAudioFileDispose(opened)
            throw error
        }
    }

    private func readChunk(path: String, key: String, start: Double) throws -> AVAudioPCMBuffer? {
        if activeKey != key { try open(path: path, key: key, start: start) }
        guard !atEnd, let file, let inputBuffer, let converter,
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.framesPerBuffer) else { return nil }
        var conversionError: NSError?
        var readError: Error?
        let status = converter.convert(to: output, error: &conversionError) { count, inputStatus in
            if self.inputEnded { inputStatus.pointee = .endOfStream; return nil }
            do {
                while self.leadingFramesToDiscard > 0 {
                    let skip = AVAudioFrameCount(min(Int64(Self.framesPerBuffer), self.leadingFramesToDiscard))
                    inputBuffer.frameLength = skip
                    var frames = skip
                    try self.check(ExtAudioFileRead(file, &frames, inputBuffer.mutableAudioBufferList))
                    if frames == 0 { self.inputEnded = true; inputStatus.pointee = .endOfStream; return nil }
                    self.leadingFramesToDiscard -= Int64(frames)
                }
                var capacity = min(AVAudioFrameCount(count), Self.framesPerBuffer)
                if let remaining = self.remainingValidFrames { capacity = AVAudioFrameCount(min(Int64(capacity), max(0, remaining))) }
                guard capacity > 0 else { self.inputEnded = true; inputStatus.pointee = .endOfStream; return nil }
                var frames = capacity
                // The converter consumes each input before requesting the next;
                // reuse this reader-owned buffer instead of allocating per callback.
                inputBuffer.frameLength = capacity
                try self.check(ExtAudioFileRead(file, &frames, inputBuffer.mutableAudioBufferList))
                inputBuffer.frameLength = frames
                if let remaining = self.remainingValidFrames { self.remainingValidFrames = max(0, remaining - Int64(frames)) }
                self.inputEnded = frames == 0
                inputStatus.pointee = frames == 0 ? .endOfStream : .haveData
                return frames == 0 ? nil : inputBuffer
            } catch {
                readError = error
                inputStatus.pointee = .endOfStream
                return nil
            }
        }
        if let readError { throw readError }
        if let conversionError { throw conversionError }
        if status == .error { throw AudioReadError.invalidFormat }
        if status == .endOfStream { atEnd = true }
        return output.frameLength > 0 ? output : nil
    }
}

