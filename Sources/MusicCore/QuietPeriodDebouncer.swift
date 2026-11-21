import Foundation

/// Delivers one notification only after the latest event has been quiet for `delay`.
/// All timer state is confined to the supplied serial queue.
public final class QuietPeriodDebouncer: @unchecked Sendable {
    private let delay: TimeInterval
    private let queue: DispatchQueue
    private let action: @Sendable () -> Void
    private var pending: DispatchWorkItem?
    private var generation: UInt64 = 0

    public init(delay: TimeInterval = 3, queue: DispatchQueue = DispatchQueue(label: "Music.folder-debounce"), action: @escaping @Sendable () -> Void) {
        self.delay = delay; self.queue = queue; self.action = action
    }

    public func signal() {
        queue.async { [weak self] in
            guard let self else { return }
            pending?.cancel()
            generation &+= 1
            let expected = generation
            let work = DispatchWorkItem { [weak self] in
                guard let self, generation == expected else { return }
                pending = nil
                action()
            }
            pending = work
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    public func cancel() {
        queue.async { [weak self] in
            self?.generation &+= 1
            self?.pending?.cancel()
            self?.pending = nil
        }
    }

    deinit { pending?.cancel() }
}
