import Foundation

/// A pure frame-based timeline. The decoder may run ahead of the audible track;
/// only output sample time chooses which queued occurrence the user is hearing.
/// Generations make completions from stopped/replaced schedules harmless.
struct PlaybackSchedule {
    struct Marker: Equatable {
        let sample: Int64
        let offset: Double
        let index: Int
        let serial: Int
    }

    private(set) var generation = UUID()
    private(set) var decodeIndex = 0
    private(set) var decodeOffset = 0.0
    private(set) var decodeSerial = 0
    private(set) var pendingBuffers = 0
    private(set) var exhausted = false
    private(set) var markers: [Marker] = []
    private(set) var scheduledFrames: Int64 = 0
    private var emptyTracks = 0
    private var trackProducedAudio = false

    mutating func reset(index: Int, offset: Double) {
        self = PlaybackSchedule()
        decodeIndex = index
        decodeOffset = offset
    }

    mutating func stop() {
        self = PlaybackSchedule()
        exhausted = true
    }

    mutating func finish() { exhausted = true }

    mutating func scheduled(frames: Int64, sampleRate: Double) -> Marker {
        let marker = Marker(sample: scheduledFrames, offset: decodeOffset, index: decodeIndex, serial: decodeSerial)
        markers.append(marker)
        scheduledFrames += frames
        decodeOffset += Double(frames) / sampleRate
        pendingBuffers += 1
        trackProducedAudio = true
        emptyTracks = 0
        return marker
    }

    /// Returns false when a whole pass contains no audio, including repeat-one.
    mutating func reachedEnd(queueCount: Int, repeatMode: RepeatMode) -> Bool {
        if !trackProducedAudio { emptyTracks += 1 }
        guard emptyTracks < max(1, repeatMode == .one ? 1 : queueCount) else {
            exhausted = true
            return false
        }
        trackProducedAudio = false
        if repeatMode == .one { resumeDecoding(at: decodeIndex) }
        else if decodeIndex + 1 < queueCount { resumeDecoding(at: decodeIndex + 1) }
        else if repeatMode == .all { resumeDecoding(at: 0) }
        else { exhausted = true }
        return true
    }

    /// Decoder errors do not loop forever over broken tracks, even under repeat.
    mutating func failed(queueCount: Int, repeatMode: RepeatMode) {
        trackProducedAudio = false
        if repeatMode != .one, decodeIndex + 1 < queueCount { resumeDecoding(at: decodeIndex + 1) }
        else { exhausted = true }
    }

    mutating func resumeDecoding(at index: Int) {
        decodeIndex = index
        decodeOffset = 0
        decodeSerial += 1
        trackProducedAudio = false
        exhausted = false
    }

    /// Appending does not invalidate any scheduled index. Repeat-all may have
    /// already queued the old wraparound, which requires an explicit reschedule.
    mutating func appended(after oldCount: Int, repeatMode: RepeatMode) -> Bool {
        guard repeatMode != .all else { return false }
        if exhausted { resumeDecoding(at: oldCount) }
        return true
    }

    /// A Play Next edit can retain PCM only while decoding the audible track.
    /// If later tracks are already prefetched, the controller must reschedule.
    mutating func insertedNext(after currentIndex: Int, repeatMode: RepeatMode) -> Bool {
        guard repeatMode != .all, decodeIndex == currentIndex else { return false }
        if exhausted { resumeDecoding(at: currentIndex + 1) }
        return true
    }

    /// Retain output only if every still-audible buffer and the in-flight read
    /// belong to surviving occurrences. A removed past marker can be discarded;
    /// removed future PCM requires the controller to rebuild the output queue.
    mutating func remapQueueIndices(_ newIndices: [Int?], at sample: Int64?) -> Bool {
        guard newIndices.indices.contains(decodeIndex), let index = newIndices[decodeIndex] else { return false }
        let audibleSample = sample.flatMap { audible(at: $0)?.sample }
        var retained: [Marker] = []
        retained.reserveCapacity(markers.count)
        for marker in markers {
            if newIndices.indices.contains(marker.index), let newIndex = newIndices[marker.index] {
                retained.append(Marker(sample: marker.sample, offset: marker.offset, index: newIndex, serial: marker.serial))
            } else if let audibleSample, marker.sample < audibleSample {
                continue
            } else { return false }
        }
        decodeIndex = index
        markers = retained
        // The old pass may include removed empty tracks. Count a fresh pass
        // against the surviving queue so deletion cannot end playback early.
        emptyTracks = 0
        return true
    }

    @discardableResult
    mutating func completed(generation token: UUID, sample: Int64) -> Bool {
        guard token == generation else { return false }
        pendingBuffers = max(0, pendingBuffers - 1)
        // Keep the latest completed marker as the time reference until the next
        // marker is actually audible (callbacks and render clocks can differ).
        while markers.count > 1, markers[1].sample <= sample { markers.removeFirst() }
        return true
    }

    func audible(at sample: Int64) -> Marker? { markers.last { $0.sample <= sample } }
}
