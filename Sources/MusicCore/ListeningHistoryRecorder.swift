import Foundation

/// Bounded, best-effort persistence for playback samples. Recording never waits
/// for SQLite: a single task drains at most sixteen buffered/in-flight samples.
/// Storage failures discard that batch silently; a later sample can try again.
@MainActor
public final class ListeningHistoryRecorder {
    typealias Writer = @Sendable (String, Double, Date) async throws -> Void
    private struct Sample {
        let trackID: String
        let seconds: Double
        let date: Date
    }

    private static let capacity = 16
    private let writer: Writer
    private let didRecord: () -> Void
    private var pending: [Sample] = []
    private var writing = false
    private var drainTask: Task<Void, Never>?

    /// Called on the main actor after a successful write; enqueue any refresh work.
    public convenience init(store: ListeningHistoryStore, didRecord: @escaping () -> Void = {}) {
        self.init(writer: { trackID, seconds, date in
            try await store.record(trackID: trackID, seconds: seconds, at: date)
        }, didRecord: didRecord)
    }

    init(writer: @escaping Writer, didRecord: @escaping () -> Void = {}) {
        self.writer = writer
        self.didRecord = didRecord
        pending.reserveCapacity(Self.capacity)
    }

    deinit { drainTask?.cancel() }

    public func record(trackID: String, seconds: Double, at date: Date = Date()) {
        guard !trackID.isEmpty, seconds.isFinite, seconds > 0, seconds <= 86_400,
              date.timeIntervalSince1970.isFinite, bufferedCount < Self.capacity else { return }
        pending.append(Sample(trackID: trackID, seconds: seconds, date: date))
        guard drainTask == nil else { return }
        drainTask = Task { [weak self, writer] in
            defer { self?.writing = false; self?.drainTask = nil }
            // Copy only the next sample across the suspension. A blocked writer
            // must not keep the recorder and its UI callback alive indefinitely.
            while let sample = self?.takeNext() {
                do {
                    try await writer(sample.trackID, sample.seconds, sample.date)
                    guard !Task.isCancelled else { return }
                    self?.writing = false
                    self?.didRecord()
                } catch {
                    // No alerts, playback changes, retry loop, or retained backlog.
                    self?.pending.removeAll(keepingCapacity: true)
                    return
                }
            }
        }
    }

    private func takeNext() -> Sample? {
        guard !pending.isEmpty else { return nil }
        writing = true
        return pending.removeFirst()
    }

    // Internal visibility permits deterministic backpressure tests without timers.
    var bufferedCount: Int { pending.count + (writing ? 1 : 0) }
    var isIdle: Bool { drainTask == nil }
}
