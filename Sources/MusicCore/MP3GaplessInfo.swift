import Foundation

/// Xing/Info frame counts and the LAME-compatible 12-bit delay/padding fields.
/// This parser reads only the first audio frame, never the whole music file.
/// Format references:
/// https://github.com/lameproject/lame/blob/master/libmp3lame/VbrTag.c
/// https://github.com/lameproject/lame/blob/master/frontend/get_audio.c
public struct MP3GaplessInfo: Equatable, Sendable {
    public let encodedFrames: Int64
    public let encoderDelay: Int64
    public let encoderPadding: Int64
    public let sampleRate: Double
    public var validFrames: Int64 { encodedFrames - encoderDelay - encoderPadding }
    public var duration: Double { Double(validFrames) / sampleRate }

    struct TrimWindow: Equatable {
        var start: Int64
        var count: Int64
    }

    /// Apply manual trimming only when Core Audio explicitly exposes the raw Xing
    /// frame count and no authoritative packet-table trimming. Unknown layouts
    /// remain untouched rather than risking a second trim of real audio.
    func trimWindow(reportedFrames: Int64, packetTableValidFrames: Int64?, decoderDelay: Int64) -> TrimWindow? {
        guard packetTableValidFrames == nil || packetTableValidFrames == 0,
              reportedFrames == encodedFrames,
              reportedFrames != validFrames,
              decoderDelay >= 0,
              encoderPadding >= decoderDelay else { return nil }
        let start = encoderDelay + decoderDelay
        guard start + validFrames <= reportedFrames else { return nil }
        return TrimWindow(start: start, count: validFrames)
    }

    public static func read(url: URL) -> MP3GaplessInfo? {
        guard url.pathExtension.lowercased() == "mp3", let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            let header = try handle.read(upToCount: 10) ?? Data()
            var offset: UInt64 = 0
            if header.count == 10, header.prefix(3) == Data("ID3".utf8) {
                guard header[6..<10].allSatisfy({ $0 < 128 }) else { return nil }
                let length = header[6..<10].reduce(UInt64(0)) { ($0 << 7) | UInt64($1) }
                offset = 10 + length
                if header[3] == 4 && header[5] & 0x10 != 0 { offset += 10 }
            }
            try handle.seek(toOffset: offset)
            return parseAudioPrefix(try handle.read(upToCount: 4096) ?? Data())
        } catch { return nil }
    }

    static func parseAudioPrefix(_ data: Data) -> MP3GaplessInfo? {
        let bytes = [UInt8](data)
        guard bytes.count >= 36 else { return nil }
        // Allow a small amount of junk before the first valid MPEG frame.
        for start in 0..<min(bytes.count - 35, 1024) {
            guard bytes[start] == 0xff, bytes[start + 1] & 0xe0 == 0xe0 else { continue }
            let version = (bytes[start + 1] >> 3) & 3
            let layer = (bytes[start + 1] >> 1) & 3
            let rateIndex = Int((bytes[start + 2] >> 2) & 3)
            let bitRateIndex = (bytes[start + 2] >> 4) & 15
            guard version != 1, layer == 1, rateIndex < 3, bitRateIndex != 0, bitRateIndex != 15 else { continue }
            let mono = (bytes[start + 3] >> 6) == 3
            let sideBytes = version == 3 ? (mono ? 17 : 32) : (mono ? 9 : 17)
            let crcBytes = bytes[start + 1] & 1 == 0 ? 2 : 0
            let candidates = crcBytes == 0 ? [start + 4 + sideBytes] : [start + 4 + sideBytes + 2, start + 4 + sideBytes]
            for xing in candidates {
                guard xing + 8 <= bytes.count else { continue }
                let signature = String(bytes: bytes[xing..<xing + 4], encoding: .ascii)
                guard signature == "Xing" || signature == "Info" else { continue }
                func uint32(_ offset: Int) -> UInt32? {
                    guard offset + 4 <= bytes.count else { return nil }
                    return bytes[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                }
                guard let flags = uint32(xing + 4), flags & 1 != 0, flags & ~UInt32(15) == 0,
                      let frameCount = uint32(xing + 8), frameCount > 0 else { continue }
                var encoder = xing + 12
                if flags & 2 != 0 { encoder += 4 }
                if flags & 4 != 0 { encoder += 100 }
                if flags & 8 != 0 { encoder += 4 }
                guard encoder + 24 <= bytes.count,
                      let name = String(bytes: bytes[encoder..<encoder + 9], encoding: .ascii),
                      name.hasPrefix("LAME") || name.hasPrefix("Lavc") || name.hasPrefix("Lavf"),
                      bytes[encoder + 9] >> 4 <= 1 else { continue }
                let delay = Int64(bytes[encoder + 21]) << 4 | Int64(bytes[encoder + 22] >> 4)
                let padding = Int64(bytes[encoder + 22] & 15) << 8 | Int64(bytes[encoder + 23])
                let total = Int64(frameCount) * (version == 3 ? 1152 : 576)
                guard delay + padding > 0, total > delay + padding else { continue }
                let divisor: Double = version == 3 ? 1 : (version == 2 ? 2 : 4)
                let sampleRate = [44_100.0, 48_000.0, 32_000.0][rateIndex] / divisor
                return MP3GaplessInfo(encodedFrames: total, encoderDelay: delay, encoderPadding: padding, sampleRate: sampleRate)
            }
        }
        return nil
    }
}
