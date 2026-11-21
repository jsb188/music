import XCTest
@testable import MusicCore

@MainActor
final class ListeningHistoryRecorderTests: XCTestCase {
    func testImmediateMultipleRecordsAreWrittenInOrder() async throws {
        let writer = ListeningWriterProbe()
        var refreshes = 0
        let recorder = ListeningHistoryRecorder(writer: { try await writer.write(id: $0, seconds: $1, date: $2) }, didRecord: { refreshes += 1 })
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        recorder.record(trackID: "A", seconds: 0.1, at: date)
        recorder.record(trackID: "B", seconds: 0.2, at: date)
        recorder.record(trackID: "C", seconds: 0.3, at: date)
        try await eventually { recorder.isIdle }
        let saved = await writer.saved
        XCTAssertEqual(saved.map(\.id), ["A", "B", "C"])
        XCTAssertEqual(saved.map(\.seconds), [0.1, 0.2, 0.3])
        XCTAssertEqual(saved.map(\.date), [date, date, date])
        XCTAssertEqual(refreshes, 3)
    }

    func testFailureSilentlyDropsPendingSamplesAndLaterSampleRecovers() async throws {
        let writer = ListeningWriterProbe(blocked: true)
        var refreshes = 0
        let recorder = ListeningHistoryRecorder(writer: { try await writer.write(id: $0, seconds: $1, date: $2) }, didRecord: { refreshes += 1 })
        recorder.record(trackID: "failed", seconds: 1)
        recorder.record(trackID: "queued", seconds: 2)
        try await eventually { await writer.waiting }
        await writer.release(failing: true)
        try await eventually { recorder.isIdle }
        XCTAssertEqual(refreshes, 0)
        XCTAssertEqual(recorder.bufferedCount, 0)
        recorder.record(trackID: "recovered", seconds: 3)
        try await eventually { recorder.isIdle }
        let saved = await writer.saved
        let attempts = await writer.attempts
        XCTAssertEqual(saved.map(\.id), ["recovered"])
        XCTAssertEqual(attempts, ["failed", "recovered"])
        XCTAssertEqual(refreshes, 1)
    }

    func testSlowWriterBoundsPendingAndInFlightSamples() async throws {
        let writer = ListeningWriterProbe(blocked: true)
        let recorder = ListeningHistoryRecorder(writer: { try await writer.write(id: $0, seconds: $1, date: $2) })
        recorder.record(trackID: "first", seconds: 1)
        try await eventually { await writer.waiting }
        for index in 1...100 { recorder.record(trackID: "\(index)", seconds: 1) }
        XCTAssertEqual(recorder.bufferedCount, 16)
        let activeAttempts = await writer.attempts
        XCTAssertEqual(activeAttempts, ["first"], "Only one writer may be in flight")
        await writer.release(failing: false)
        try await eventually { recorder.isIdle }
        let saved = await writer.saved
        XCTAssertEqual(saved.map(\.id), ["first"] + (1...15).map(String.init))
        XCTAssertEqual(recorder.bufferedCount, 0)
    }

    func testBlockedWriterDoesNotRetainRecorderOrInvokeItsCallbackAfterRelease() async throws {
        let writer = ListeningWriterProbe(blocked: true)
        var refreshes = 0
        var recorder: ListeningHistoryRecorder? = ListeningHistoryRecorder(
            writer: { try await writer.write(id: $0, seconds: $1, date: $2) },
            didRecord: { refreshes += 1 })
        weak let released = recorder
        recorder?.record(trackID: "A", seconds: 1)
        try await eventually { await writer.waiting }
        recorder = nil
        XCTAssertNil(released, "A suspended storage call must not retain the UI-facing recorder")
        await writer.release(failing: false)
        try await eventually { await writer.saved.count == 1 }
        await Task.yield()
        XCTAssertEqual(refreshes, 0)
    }

    private func eventually(_ condition: @MainActor () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<1_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Recorder did not reach the expected state", file: file, line: line)
        throw NSError(domain: "ListeningRecorderTestTimeout", code: 1)
    }
}

private actor ListeningWriterProbe {
    struct Saved: Sendable { let id: String; let seconds: Double; let date: Date }
    private(set) var saved: [Saved] = []
    private(set) var attempts: [String] = []
    private var blocked: Bool
    private var continuation: CheckedContinuation<Void, Error>?
    var waiting: Bool { continuation != nil }

    init(blocked: Bool = false) { self.blocked = blocked }

    func write(id: String, seconds: Double, date: Date) async throws {
        attempts.append(id)
        if blocked { try await withCheckedThrowingContinuation { continuation = $0 } }
        saved.append(Saved(id: id, seconds: seconds, date: date))
    }

    func release(failing: Bool) {
        blocked = false
        let current = continuation
        continuation = nil
        if failing { current?.resume(throwing: NSError(domain: "FakeListeningWriter", code: 1)) }
        else { current?.resume() }
    }
}
