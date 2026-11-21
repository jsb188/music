import Foundation

public enum ArtworkPriority: Int, Sendable { case visible, playing }

/// Coalesces consumers by key, bounds active work, and favors the playing track.
/// A cancelled consumer leaves the shared job running only while another needs it.
actor ArtworkScheduler<Value: Sendable> {
    typealias Priority = ArtworkPriority
    private struct Job {
        let token = UUID()
        let sequence: UInt64
        var priority: Priority
        let operation: @Sendable () async -> Value?
        var consumers: [UUID: CheckedContinuation<Value?, Never>]
        var task: Task<Void, Never>?
    }
    private let concurrency: Int
    private let capacity: Int
    private var active = 0
    private var sequence: UInt64 = 0
    private var jobs: [String: Job] = [:]

    init(concurrency: Int = 2, capacity: Int = 48) {
        self.concurrency = max(1, concurrency)
        self.capacity = max(1, capacity)
    }

    func value(for key: String, priority: Priority, operation: @escaping @Sendable () async -> Value?) async -> Value? {
        let consumer = UUID()
        let value: Value? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                if var job = jobs[key] {
                    job.consumers[consumer] = continuation
                    if priority.rawValue > job.priority.rawValue { job.priority = priority }
                    jobs[key] = job
                } else {
                    if jobs.count >= capacity {
                        // A current-track lookup can displace queued row artwork, but
                        // never interrupts a decode that still has consumers.
                        guard priority == .playing,
                              let victim = jobs.filter({ $0.value.task == nil && $0.value.priority == .visible })
                                .max(by: { $0.value.sequence < $1.value.sequence }) else {
                            continuation.resume(returning: nil); return
                        }
                        cancelJob(victim.key)
                    }
                    sequence &+= 1
                    jobs[key] = Job(sequence: sequence, priority: priority, operation: operation, consumers: [consumer: continuation])
                }
                startReadyJobs()
            }
        } onCancel: {
            Task { await self.cancelConsumer(consumer, key: key) }
        }
        return Task.isCancelled ? nil : value
    }

    private func cancelConsumer(_ consumer: UUID, key: String) {
        guard var job = jobs[key], let continuation = job.consumers.removeValue(forKey: consumer) else { return }
        continuation.resume(returning: nil)
        jobs[key] = job
        if job.consumers.isEmpty { cancelJob(key) }
    }

    private func cancelJob(_ key: String) {
        guard let job = jobs.removeValue(forKey: key) else { return }
        for continuation in job.consumers.values { continuation.resume(returning: nil) }
        job.task?.cancel()
        // A cancelled active operation holds its slot until it actually finishes.
    }

    private func startReadyJobs() {
        while active < concurrency {
            guard let next = jobs.filter({ $0.value.task == nil }).min(by: {
                if $0.value.priority != $1.value.priority { return $0.value.priority.rawValue > $1.value.priority.rawValue }
                return $0.value.sequence < $1.value.sequence
            }) else { return }
            let key = next.key, job = next.value
            active += 1
            let task = Task.detached(priority: job.priority == .playing ? .userInitiated : .utility) {
                let value = await job.operation()
                await self.finish(key: key, token: job.token, value: Task.isCancelled ? nil : value)
            }
            jobs[key]?.task = task
        }
    }

    private func finish(key: String, token: UUID, value: Value?) {
        active -= 1
        // An abandoned job may finish after another consumer requested the same key.
        if let job = jobs[key], job.token == token {
            jobs[key] = nil
            for continuation in job.consumers.values { continuation.resume(returning: value) }
        }
        startReadyJobs()
    }

    // Useful for deterministic coordination in scheduler tests and diagnostics.
    func consumerCount(for key: String) -> Int { jobs[key]?.consumers.count ?? 0 }
}
