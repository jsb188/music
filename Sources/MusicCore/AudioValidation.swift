import Foundation
import AVFoundation
import AudioToolbox

/// Silent diagnostics for development builds. Never opens an output device or writes media.
public enum AudioValidation {
    public static func inspect(path: String) async -> String {
        guard !Task.isCancelled else { return "Inspection cancelled." }
        var lines = ["File: \(path)"]
        if let gapless = MP3GaplessInfo.read(url: URL(fileURLWithPath: path)) {
            lines.append("Xing/LAME: raw \(gapless.encodedFrames), delay \(gapless.encoderDelay), padding \(gapless.encoderPadding), valid \(gapless.validFrames)")
        }
        var file: ExtAudioFileRef?
        let status = ExtAudioFileOpenURL(URL(fileURLWithPath: path) as CFURL, &file)
        guard status == noErr, let file else { return "Open failed: \(status)" }
        defer { ExtAudioFileDispose(file) }
        var source = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let sourceStatus = ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &size, &source)
        lines.append("Source: \(sourceStatus), \(source.mSampleRate) Hz, \(source.mChannelsPerFrame) channels")
        guard sourceStatus == noErr, source.mSampleRate.isFinite, source.mSampleRate > 0,
              source.mChannelsPerFrame > 0 else { return lines.joined(separator: "\n") }
        var length: Int64 = 0
        size = UInt32(MemoryLayout<Int64>.size)
        _ = ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &size, &length)
        lines.append("Reported frames: \(length)")
        guard let format = AVAudioFormat(standardFormatWithSampleRate: source.mSampleRate, channels: source.mChannelsPerFrame) else { return lines.joined(separator: "\n") }
        let setup = ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), format.streamDescription)
        lines.append("Client format setup: \(setup)")
        guard setup == noErr else { return lines.joined(separator: "\n") }
        var audioConverter: AudioConverterRef?
        size = UInt32(MemoryLayout<AudioConverterRef?>.size)
        _ = ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &size, &audioConverter)
        if let audioConverter {
            var prime = AudioConverterPrimeInfo()
            size = UInt32(MemoryLayout<AudioConverterPrimeInfo>.size)
            let primeStatus = AudioConverterGetProperty(audioConverter, kAudioConverterPrimeInfo, &size, &prime)
            var method: UInt32 = 99
            size = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioConverterGetProperty(audioConverter, kAudioConverterPrimeMethod, &size, &method)
            lines.append("Prime: \(primeStatus), leading \(prime.leadingFrames), trailing \(prime.trailingFrames), method \(method)")
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            return (lines + ["Could not allocate a decoding buffer."]).joined(separator: "\n")
        }
        var total = 0
        var samplesForComparison: [Float] = []
        var firstSignal: Int?
        var lastSignal: Int?
        while true {
            guard !Task.isCancelled else { return "Inspection cancelled." }
            var frames: UInt32 = 8192
            buffer.frameLength = frames
            let read = ExtAudioFileRead(file, &frames, buffer.mutableAudioBufferList)
            guard read == noErr else { lines.append("Read error: \(read)"); break }
            if frames == 0 { break }
            if let samples = buffer.floatChannelData?[0] {
                if samplesForComparison.count + Int(frames) <= 200_000 {
                    samplesForComparison.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(frames)))
                }
                for index in 0..<Int(frames) where abs(samples[index]) > 0.001 {
                    if firstSignal == nil { firstSignal = total + index }
                    lastSignal = total + index
                }
            }
            total += Int(frames)
        }
        lines.append("Decoded raw: \(total), first signal >0.001: \(firstSignal ?? -1), last: \(lastSignal ?? -1)")
        let referenceURL = URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("reference.wav")
        if let reference = try? AVAudioFile(forReading: referenceURL),
           let referenceBuffer = AVAudioPCMBuffer(pcmFormat: reference.processingFormat, frameCapacity: 8192) {
            var referenceSamples: [Float] = []
            while referenceSamples.count < 200_000 {
                guard !Task.isCancelled else { return "Inspection cancelled." }
                do { try reference.read(into: referenceBuffer) } catch { break }
                guard referenceBuffer.frameLength > 0, let samples = referenceBuffer.floatChannelData?[0] else { break }
                referenceSamples.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(referenceBuffer.frameLength)))
            }
            let count = referenceSamples.count
            if count > 0, samplesForComparison.count >= count {
                var bestOffset = 0, bestError = Double.greatestFiniteMagnitude
                for offset in 0...min(3000, samplesForComparison.count - count) {
                    guard !Task.isCancelled else { return "Inspection cancelled." }
                    var error = 0.0
                    for index in 0..<count {
                        let difference = Double(samplesForComparison[offset + index] - referenceSamples[index])
                        error += difference * difference
                    }
                    if error < bestError { bestError = error; bestOffset = offset }
                }
                lines.append("Reference match: start \(bestOffset), count \(count), RMSE \(sqrt(bestError / Double(count)))")
            }
        }
        do {
            let reader = PCMReader()
            var converted = 0
            while let buffer = try await reader.read(path: path, key: "validate", start: 0) { converted += Int(buffer.frameLength) }
            lines.append("Pipeline output: \(converted) at 48000 Hz")
        } catch { lines.append("Pipeline error: \(error)") }
        return lines.joined(separator: "\n")
    }
}
