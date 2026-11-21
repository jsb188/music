import Foundation

/// Best-effort listening time, driven by rendered audio frames rather than UI
/// duration or time spent in a playing state. Holds only one sample and one batch.
/// No file/database work, tasks, or unbounded history live on the playback path.
struct ListeningTimeAccumulator {
    struct Segment {
        let start: Double
        let trackID: String
        let occurrence: Int
    }
    struct Record: Equatable {
        let trackID: String
        let seconds: Double
        let date: Date
    }
    private struct Sample {
        let position: Double
        let monotonic: TimeInterval
        let date: Date
    }
    private struct Batch {
        let trackID: String
        let occurrence: Int
        var seconds = 0.0
        var date: Date
    }

    private let flushInterval: Double
    private let maximumObservationGap: Double
    private var previous: Sample?
    private var batch: Batch?
    // Render timestamps advance in hardware-sized quanta. Carry a small amount
    // of unused real time between progressing samples, rather than losing every
    // faster-than-wall-time quantum independently. This can never manufacture time.
    private var timingCredit = 0.0
    private let maximumTimingCredit = 0.05

    init(flushInterval: Double = 30, maximumObservationGap: Double = 5) {
        self.flushInterval = flushInterval.isFinite && flushInterval > 0 ? flushInterval : 30
        self.maximumObservationGap = maximumObservationGap.isFinite && maximumObservationGap > 0 ? maximumObservationGap : 5
    }

    mutating func observe(position: Double, segments: [Segment], monotonic: TimeInterval,
                         date: Date, active: Bool) -> [Record] {
        guard active, position.isFinite, position >= 0, monotonic.isFinite,
              date.timeIntervalSince1970.isFinite, !segments.isEmpty, segments.count <= 64,
              segments.allSatisfy({ $0.start.isFinite && $0.start >= 0 && !$0.trackID.isEmpty }) else {
            return finish()
        }
        let sample = Sample(position: position, monotonic: monotonic, date: date)
        defer { previous = sample }
        guard let previous else { return [] }
        let audioDelta = position - previous.position
        let clockDelta = monotonic - previous.monotonic
        let wallDelta = date.timeIntervalSince(previous.date)
        // Long gaps may be sleep, a stalled main thread, or an output interruption.
        // Discard the uncertain interval rather than crediting unattended time.
        guard clockDelta > 0, clockDelta <= maximumObservationGap,
              wallDelta <= maximumObservationGap, audioDelta >= 0 else {
            timingCredit = 0
            return drain()
        }
        guard audioDelta > 0 else {
            // Brief duplicate render samples are normal; actual buffering must
            // not build a time budget for a later clock jump.
            if clockDelta >= maximumTimingCredit { timingCredit = 0 }
            return []
        }
        let availableTime = clockDelta + timingCredit
        let scale = min(1, availableTime / audioDelta)
        timingCredit = min(maximumTimingCredit, max(0, availableTime - audioDelta))
        let ordered = segments.sorted { $0.start < $1.start }
        var records: [Record] = []
        for index in ordered.indices {
            let segment = ordered[index]
            let end = index + 1 < ordered.count ? ordered[index + 1].start : position
            let amount = max(0, min(position, end) - max(previous.position, segment.start)) * scale
            guard amount.isFinite, amount > 0 else { continue }
            if batch?.trackID != segment.trackID || batch?.occurrence != segment.occurrence {
                records += drain()
                batch = Batch(trackID: segment.trackID, occurrence: segment.occurrence, date: date)
            }
            batch?.seconds += amount
            batch?.date = date
            if let seconds = batch?.seconds, seconds >= flushInterval { records += drain() }
        }
        // Reaching the exact next-track boundary has zero new-track duration,
        // but still flushes the previous occurrence immediately.
        if let current = ordered.last(where: { $0.start <= position }), let batch,
           batch.trackID != current.trackID || batch.occurrence != current.occurrence {
            records += drain()
        }
        return records
    }

    /// Flush before pause, seek, queue replacement or shutdown, and forget the
    /// sample baseline so a future seek/resume cannot look like listened audio.
    mutating func finish() -> [Record] {
        previous = nil
        timingCredit = 0
        return drain()
    }

    private mutating func drain() -> [Record] {
        defer { batch = nil }
        guard let batch, batch.seconds.isFinite, batch.seconds > 0 else { return [] }
        return [Record(trackID: batch.trackID, seconds: batch.seconds, date: batch.date)]
    }
}
