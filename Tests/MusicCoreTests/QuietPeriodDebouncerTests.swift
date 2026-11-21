import XCTest
@testable import MusicCore

final class QuietPeriodDebouncerTests: XCTestCase {
    func testBurstWaitsThreeSecondsAfterFinalEventAndFiresOnce() async throws {
        let fired = expectation(description: "one refresh after the quiet period")
        fired.assertForOverFulfill = true
        let recorder = FireRecorder()
        let debouncer = QuietPeriodDebouncer {
            recorder.record()
            fired.fulfill()
        }
        debouncer.signal()
        try await Task.sleep(for: .milliseconds(800))
        debouncer.signal()
        try await Task.sleep(for: .milliseconds(800))
        let finalEvent = Date()
        debouncer.signal()
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(recorder.count, 0, "Earlier events must not cause intermediate refreshes")
        await fulfillment(of: [fired], timeout: 2)
        XCTAssertEqual(recorder.count, 1)
        XCTAssertGreaterThanOrEqual(recorder.first!.timeIntervalSince(finalEvent), 2.95)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(recorder.count, 1)
    }

    func testCancellationAndSeparateBursts() async throws {
        let recorder = FireRecorder()
        let debouncer = QuietPeriodDebouncer(delay: 0.05) { recorder.record() }
        debouncer.signal(); debouncer.cancel()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(recorder.count, 0)
        debouncer.signal()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(recorder.count, 1)
        debouncer.signal(); debouncer.signal()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(recorder.count, 2)
    }
}

private final class FireRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var dates: [Date] = []
    func record() { lock.lock(); defer { lock.unlock() }; dates.append(Date()) }
    var count: Int { lock.lock(); defer { lock.unlock() }; return dates.count }
    var first: Date? { lock.lock(); defer { lock.unlock() }; return dates.first }
}
