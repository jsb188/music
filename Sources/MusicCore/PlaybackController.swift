import AVFoundation
import Combine
import Foundation

@MainActor
public final class PlaybackController: ObservableObject {
    @Published public private(set) var currentTrack: Track?
    @Published public private(set) var isPlaying = false
    @Published public private(set) var elapsed: Double = 0
    @Published public private(set) var duration: Double = 0
    @Published public private(set) var queue: [Track] = []
    @Published public private(set) var currentIndex = 0
    @Published public var errorMessage: String?
    /// Best-effort batches (track ID, listened seconds, timestamp), delivered on
    /// the main actor. Handlers should only enqueue asynchronous persistence;
    /// failures must remain silent and must never affect playback.
    public var listeningTimeRecorded: ((String, Double, Date) -> Void)?
    @Published public var volume: Float = 0.75 {
        didSet {
            guard oldValue != volume else { return }
            output.volume = min(1, max(0, volume))
            defaults.set(volume, forKey: "cadence.playback.volume")
        }
    }
    @Published private var effectiveShuffleMode: ShuffleMode = .off {
        didSet {
            guard oldValue != effectiveShuffleMode else { return }
            reorderQueue()
        }
    }
    private enum ShuffleAvailability { case all, albumsOnly, disabled }
    @Published private var shuffleAvailability: ShuffleAvailability = .all
    private var preferredShuffleMode: ShuffleMode

    public var shuffleMode: ShuffleMode {
        get { effectiveShuffleMode }
        set {
            guard canSelectShuffleMode(newValue), newValue != effectiveShuffleMode else { return }
            if shuffleAvailability == .all {
                preferredShuffleMode = newValue
                defaults.set(newValue.rawValue, forKey: "cadence.playback.shuffle")
            }
            effectiveShuffleMode = newValue
        }
    }

    public var nextShuffleMode: ShuffleMode {
        switch shuffleMode {
        case .off: canSelectShuffleMode(.tracks) ? .tracks : (canSelectShuffleMode(.albums) ? .albums : .off)
        case .tracks: .albums
        case .albums: .off
        }
    }

    public func canSelectShuffleMode(_ mode: ShuffleMode) -> Bool {
        switch shuffleAvailability {
        case .all: true
        case .albumsOnly: mode != .tracks
        case .disabled: mode == .off
        }
    }

    public func updateShuffleAvailability(for query: LibraryQuery, singleAlbum: Bool = false) {
        let availability: ShuffleAvailability
        if query.isAlbumSearch && singleAlbum { availability = .disabled }
        else if query.sort == .album || query.isAlbumSearch { availability = .albumsOnly }
        else { availability = .all }
        guard availability != shuffleAvailability else { return }
        shuffleAvailability = availability
        let mode = canSelectShuffleMode(preferredShuffleMode) ? preferredShuffleMode : (availability == .disabled ? .off : .albums)
        if effectiveShuffleMode != mode { effectiveShuffleMode = mode }
    }

    @Published public var repeatMode: RepeatMode = .off {
        didSet {
            guard oldValue != repeatMode else { return }
            defaults.set(repeatMode.rawValue, forKey: "cadence.playback.repeat")
            if currentTrack != nil { restart(at: elapsed, resume: isPlaying) }
        }
    }
    @Published public var eqEnabled = false {
        didSet {
            guard oldValue != eqEnabled else { return }
            updateEQ()
            defaults.set(eqEnabled, forKey: "cadence.playback.eqEnabled")
        }
    }
    @Published public var eqGains: [Float] = Array(repeating: 0, count: 10) {
        didSet {
            guard oldValue != eqGains else { return }
            updateEQ()
            defaults.set(eqGains, forKey: "cadence.playback.eqGains")
        }
    }
    @Published public var preamp: Float = 0 {
        didSet {
            guard oldValue != preamp else { return }
            updateEQ()
            defaults.set(preamp, forKey: "cadence.playback.preamp")
        }
    }
    public static let eqFrequencies: [Float] = [32, 64, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
    public let bitPerfectAvailable = false
    @Published public private(set) var outputInfo: AudioOutputInfo
    public var outputDescription: String { "Standard · 48 kHz processing → " + outputInfo.description }
    public var bitPerfectExplanation: String {
        if outputInfo.isBluetooth { return "Bluetooth playback does not preserve decoded samples end-to-end. Standard playback supports volume control and EQ." }
        return "Bit-perfect output is not verified. This version uses a shared 48 kHz output path with software volume and optional EQ; exclusive native-rate output is not implemented."
    }

    private let listeningTimeSource: () -> (monotonic: TimeInterval, date: Date)
    private var listeningTime = ListeningTimeAccumulator()
    private let defaults: UserDefaults
    private var preparedOnly = false
    private let output: any AudioOutput
    private let reader: any AudioDecoding
    private let media: any SystemMediaPublishing
    private var sourceQueue: [Track] = []
    private var schedule = PlaybackSchedule()
    private var fillTask: Task<Void, Never>?
    private var clock: AnyCancellable?
    private var configurationTask: Task<Void, Never>?
    private var audibleSerial = -1
    private var shuttingDown = false
    private var interruption: UUID?

    public convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, reader: PCMReader(), output: EngineAudioOutput(), media: SystemMediaSession())
    }

    /// Injected adapters let scheduling, seeks and device recovery run in tests
    /// without opening audio hardware or registering OS media commands.
    init(defaults: UserDefaults, reader: any AudioDecoding, output: any AudioOutput, media: any SystemMediaPublishing,
         listeningTimeSource: @escaping () -> (monotonic: TimeInterval, date: Date) = { (ProcessInfo.processInfo.systemUptime, Date()) }) {
        self.listeningTimeSource = listeningTimeSource
        self.defaults = defaults
        self.reader = reader
        self.output = output
        self.media = media
        _outputInfo = Published(initialValue: output.information)
        let storedVolume = defaults.object(forKey: "cadence.playback.volume") as? NSNumber
        _volume = Published(initialValue: min(1, max(0, storedVolume?.floatValue ?? 0.75)))
        preferredShuffleMode = ShuffleMode(rawValue: defaults.string(forKey: "cadence.playback.shuffle") ?? "") ?? .off
        _effectiveShuffleMode = Published(initialValue: preferredShuffleMode)
        _repeatMode = Published(initialValue: RepeatMode(rawValue: defaults.string(forKey: "cadence.playback.repeat") ?? "") ?? .off)
        _eqEnabled = Published(initialValue: defaults.bool(forKey: "cadence.playback.eqEnabled"))
        let gains = (defaults.array(forKey: "cadence.playback.eqGains") as? [NSNumber])?.map { min(12, max(-12, $0.floatValue)) }
        _eqGains = Published(initialValue: gains?.count == 10 ? gains! : Array(repeating: 0, count: 10))
        _preamp = Published(initialValue: min(0, max(-24, defaults.float(forKey: "cadence.playback.preamp"))))
        output.volume = volume
        updateEQ()
        media.connect(to: self)
        output.configurationChanged = { [weak self] in self?.outputConfigurationChanged() }
    }

    private func outputConfigurationChanged() {
        guard !shuttingDown else { return }
        refreshOutputInformation()
        configurationTask?.cancel()
        configurationTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled, !shuttingDown,
                  currentTrack != nil, !output.isRunning else { return }
            restart(at: elapsed, resume: isPlaying)
        }
    }

    deinit {
        fillTask?.cancel()
        configurationTask?.cancel()
    }

    public func play(tracks: [Track], startingAt index: Int = 0) {
        guard tracks.indices.contains(index) else { return }
        let selected = tracks[index]
        guard selected.isAvailable else {
            errorMessage = "This track is currently unavailable."
            return
        }
        finishListeningTime()
        sourceQueue = tracks.filter(\.isAvailable)
        queue = QueueOrdering.shuffled(sourceQueue, mode: shuffleMode, startingWith: selected.id)
        guard let selectedIndex = queue.firstIndex(where: { $0.id == selected.id }) else {
            errorMessage = "This track is currently unavailable."
            return
        }
        currentIndex = selectedIndex
        restart(at: 0, resume: true)
    }

    /// Restore the visible session without opening codecs or starting output.
    public func restore(tracks: [Track], startingAt index: Int = 0, elapsed position: Double = 0) {
        guard tracks.indices.contains(index) else { return }
        guard tracks[index].isAvailable else {
            errorMessage = "This track is currently unavailable."
            return
        }
        stop()
        sourceQueue = tracks.filter(\.isAvailable)
        queue = sourceQueue
        guard let restoredIndex = queue.firstIndex(where: { $0.id == tracks[index].id }) else { return }
        currentIndex = restoredIndex
        currentTrack = queue[restoredIndex]
        duration = currentTrack?.duration ?? 0
        elapsed = min(max(0, position.isFinite ? position : 0), duration > 0 ? duration : .greatestFiniteMagnitude)
        preparedOnly = true
        publishNowPlaying()
    }

    public func togglePlayPause() {
        interruption = nil
        guard currentTrack != nil else {
            if !queue.isEmpty { currentIndex = 0; restart(at: 0, resume: true) }
            return
        }
        if isPlaying {
            updateClock()
            finishListeningTime()
            output.pause()
            isPlaying = false
            clock = nil
        } else if preparedOnly || (schedule.exhausted && schedule.pendingBuffers == 0) {
            restart(at: preparedOnly ? elapsed : 0, resume: true)
        } else {
            do {
                if !output.isRunning { try output.start() }
                output.play()
                isPlaying = true
                sampleListeningTime()
                startClock()
            } catch { errorMessage = error.localizedDescription }
        }
        publishNowPlaying()
    }

    public func pause() { if isPlaying { togglePlayPause() } }
    public func resume() { if !isPlaying { togglePlayPause() } }

    /// Resume only playback paused by this interruption. Device recovery and
    /// queue edits can rebuild the paused output without ending the hold.
    @discardableResult
    func setPlaybackInterrupted(_ interrupted: Bool, id: UUID) -> Bool {
        guard !shuttingDown else { return true }
        if interrupted {
            guard isPlaying else { return true }
            pause()
            interruption = id
        } else if interruption == id {
            resume()
            if !isPlaying {
                interruption = id
                return false
            }
        }
        return true
    }

    public func next() {
        guard !queue.isEmpty else { return }
        if currentIndex + 1 < queue.count { currentIndex += 1 }
        else if repeatMode == .all { currentIndex = 0 }
        else { stop(); return }
        restart(at: 0, resume: true)
    }
    public func previous() {
        if elapsed > 3 { seek(to: 0); return }
        guard !queue.isEmpty else { return }
        currentIndex = max(0, currentIndex - 1)
        restart(at: 0, resume: true)
    }
    public func seek(to seconds: Double) {
        guard seconds.isFinite, currentTrack != nil else { return }
        restart(at: min(max(0, seconds), max(0, duration - 0.001)), resume: isPlaying)
    }
    public func stop() {
        interruption = nil
        finishListeningTime()
        schedule.stop()
        fillTask?.cancel(); fillTask = nil
        output.stop(); output.pauseEngine(); clock = nil
        isPlaying = false; preparedOnly = false
        publishNowPlaying()
    }
    public func playNext(_ tracks: [Track]) {
        let additions = tracks.filter(\.isAvailable)
        guard !additions.isEmpty else { return }
        updateClock()
        finishListeningTime()
        queue.insert(contentsOf: additions, at: min(currentIndex + 1, queue.count))
        sourceQueue = queue
        guard currentTrack != nil else { return }
        if !preparedOnly, (isPlaying || schedule.pendingBuffers > 0),
           schedule.insertedNext(after: currentIndex, repeatMode: repeatMode) {
            sampleListeningTime()
            fillPipeline()
        } else { restart(at: elapsed, resume: isPlaying) }
    }
    public func addToQueue(_ tracks: [Track]) {
        let additions = tracks.filter(\.isAvailable)
        guard !additions.isEmpty else { return }
        updateClock()
        let previousCount = queue.count
        queue.append(contentsOf: additions)
        sourceQueue = queue
        guard currentTrack != nil else { return }
        if !preparedOnly, (isPlaying || schedule.pendingBuffers > 0),
           schedule.appended(after: previousCount, repeatMode: repeatMode) {
            fillPipeline()
        } else { restart(at: elapsed, resume: isPlaying) }
    }

    /// Remove every occurrence, including the source order restored when
    /// shuffle changes. Deleting the audible track stops without auto-advancing.
    public func removeTracks(withIDs ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let removal = PlaybackQueueRemoval(tracks: queue, removingIDs: ids)
        guard removal.removedTracks || currentTrack.map({ ids.contains($0.id) }) == true
                || sourceQueue.contains(where: { ids.contains($0.id) }) else { return }
        updateClock()
        finishListeningTime()
        sourceQueue.removeAll { ids.contains($0.id) }

        if let currentTrack, ids.contains(currentTrack.id) {
            stop()
            queue = removal.tracks
            self.currentTrack = nil
            currentIndex = 0
            elapsed = 0
            duration = 0
            audibleSerial = -1
            errorMessage = nil
            media.clear()
            return
        }
        guard removal.removedTracks else { return }
        let position = elapsed, resume = isPlaying
        let hasTimeline = isPlaying || schedule.pendingBuffers > 0 || fillTask != nil
        let retainTimeline = !hasTimeline || schedule.remapQueueIndices(removal.newIndices, at: output.sampleTime)
        if !retainTimeline { schedule.stop() }
        queue = removal.tracks
        currentIndex = removal.newIndices.indices.contains(currentIndex) ? (removal.newIndices[currentIndex] ?? 0) : 0
        if !retainTimeline { restart(at: position, resume: resume) }
        else {
            sampleListeningTime()
            if hasTimeline { fillPipeline() }
            publishNowPlaying()
        }
    }

    /// Refresh tags, artwork references, and paths after reconciliation without
    /// interrupting the decoder or changing the independent playback order.
    public func updateTrack(_ track: Track) {
        for index in queue.indices where queue[index].id == track.id && queue[index] != track { queue[index] = track }
        for index in sourceQueue.indices where sourceQueue[index].id == track.id && sourceQueue[index] != track { sourceQueue[index] = track }
        guard currentTrack?.id == track.id else { return }
        if currentTrack != track {
            currentTrack = track
            duration = track.duration
        }
        // An artwork-only edit invalidates the cache without changing Track.
        publishNowPlaying()
    }

    public func refreshOutputInformation() { outputInfo = output.information }
    public func resetEQ() { eqGains = Array(repeating: 0, count: 10); preamp = 0 }
    public func shutdown() {
        shuttingDown = true
        configurationTask?.cancel()
        stop()
        output.shutdown()
        output.configurationChanged = nil
        media.clear()
    }

    private func reorderQueue() {
        updateClock()
        guard let currentTrack else { return }
        finishListeningTime()
        let reordered = QueueOrdering.shuffled(sourceQueue, mode: shuffleMode, startingWith: currentTrack.id)
        // Match occurrences, not just IDs: Play Next can introduce duplicates.
        // Reserve the first matching occurrence for the audible track.
        var available = Dictionary(grouping: reordered.indices.reversed(), by: { reordered[$0].id })
        var indices = [Int?](repeating: nil, count: queue.count)
        if queue.indices.contains(currentIndex) {
            indices[currentIndex] = available[currentTrack.id]?.popLast()
        }
        for index in queue.indices where index != currentIndex {
            indices[index] = available[queue[index].id]?.popLast()
        }
        let hasTimeline = !preparedOnly && (isPlaying || schedule.pendingBuffers > 0 || fillTask != nil)
        let retained = !hasTimeline || schedule.remapQueueIndices(indices, at: output.sampleTime)
        queue = reordered
        currentIndex = indices.indices.contains(currentIndex) ? (indices[currentIndex] ?? 0) : 0
        guard retained else { restart(at: elapsed, resume: isPlaying); return }
        if hasTimeline {
            // EOF may have been reached in the old order while its final PCM
            // is still playing. Continue from that occurrence in the new order.
            if schedule.exhausted, schedule.pendingBuffers > 0 {
                if repeatMode == .one { schedule.resumeDecoding(at: schedule.decodeIndex) }
                else if schedule.decodeIndex + 1 < queue.count { schedule.resumeDecoding(at: schedule.decodeIndex + 1) }
                else if repeatMode == .all { schedule.resumeDecoding(at: 0) }
            }
            sampleListeningTime()
            fillPipeline()
        }
        publishNowPlaying()
    }
    private func updateEQ() {
        output.configureEQ(enabled: eqEnabled, gains: eqGains, preamp: preamp)
    }
    private func restart(at position: Double, resume: Bool) {
        finishListeningTime()
        schedule.reset(index: currentIndex, offset: position)
        fillTask?.cancel(); fillTask = nil
        output.stop(); clock = nil
        guard queue.indices.contains(currentIndex) else { isPlaying = false; return }
        if resume || currentTrack?.id != queue[currentIndex].id { interruption = nil }
        currentTrack = queue[currentIndex]
        duration = currentTrack?.duration ?? 0
        elapsed = position
        errorMessage = nil
        audibleSerial = -1
        isPlaying = resume
        preparedOnly = !resume
        if resume { fillPipeline() }
        publishNowPlaying()
    }

    private func fillPipeline() {
        guard fillTask == nil, !schedule.exhausted else { return }
        let token = schedule.generation
        fillTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.schedule.generation == token { self.fillTask = nil } }
            // Eight buffers are ~1.37 seconds / 512 KiB of stereo Float32 PCM.
            while self.schedule.generation == token, !Task.isCancelled, self.schedule.pendingBuffers < 8, !self.schedule.exhausted {
                guard self.queue.indices.contains(self.schedule.decodeIndex) else { self.schedule.finish(); break }
                let index = self.schedule.decodeIndex
                let track = self.queue[index]
                let offset = self.schedule.decodeOffset
                do {
                    // A queue edit can move this occurrence to another index
                    // while its decoder and buffered PCM remain valid.
                    let key = "\(token)-\(self.schedule.decodeSerial)"
                    let buffer = try await self.reader.read(path: track.path, key: key, start: offset)
                    guard self.schedule.generation == token, !Task.isCancelled else { return }
                    guard let buffer else {
                        if !self.schedule.reachedEnd(queueCount: self.queue.count, repeatMode: self.repeatMode) {
                            self.errorMessage = AudioReadError.noAudio.localizedDescription
                        }
                        continue
                    }
                    let marker = self.schedule.scheduled(frames: Int64(buffer.frameLength), sampleRate: PCMReader.sampleRate)
                    self.output.schedule(buffer) { [weak self] in
                        Task { @MainActor [weak self] in self?.bufferFinished(generation: token, sample: marker.sample) }
                    }
                    if self.schedule.pendingBuffers >= 3, self.isPlaying, !self.output.isPlaying {
                        do { try self.startEngine() }
                        catch { self.outputFailed(error); return }
                    }
                } catch {
                    guard self.schedule.generation == token else { return }
                    self.errorMessage = "Could not play \(track.title): \(error.localizedDescription)"
                    self.schedule.failed(queueCount: self.queue.count, repeatMode: self.repeatMode)
                }
            }
            if self.schedule.generation == token, self.schedule.pendingBuffers > 0, self.isPlaying, !self.output.isPlaying {
                do { try self.startEngine() }
                catch { self.outputFailed(error); return }
            }
            if self.schedule.generation == token, self.schedule.exhausted, self.schedule.pendingBuffers == 0 {
                self.interruption = nil
                self.finishListeningTime()
                self.isPlaying = false; self.clock = nil; self.publishNowPlaying()
            }
        }
    }
    private func outputFailed(_ error: Error) {
        finishListeningTime()
        schedule.stop()
        fillTask = nil
        output.stop()
        preparedOnly = true
        isPlaying = false
        clock = nil
        errorMessage = "Audio output could not start: \(error.localizedDescription)"
        publishNowPlaying()
    }
    private func startEngine() throws {
        if !output.isRunning { try output.start() }
        refreshOutputInformation()
        output.play()
        sampleListeningTime()
        startClock()
    }
    private func bufferFinished(generation token: UUID, sample: AVAudioFramePosition) {
        guard schedule.generation == token else { return }
        // A completed buffer is evidence of playback even if the node has just
        // stopped at EOF. Ordinary timer samples must require an active node.
        updateClock(completedPlayback: true)
        schedule.completed(generation: token, sample: sample)
        if schedule.exhausted && schedule.pendingBuffers == 0 {
            interruption = nil
            finishListeningTime()
            elapsed = duration; isPlaying = false; output.pause(); output.pauseEngine(); clock = nil
            publishNowPlaying()
        } else { fillPipeline() }
    }
    private func startClock() {
        guard clock == nil else { return }
        clock = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            MainActor.assumeIsolated { self?.updateClock() }
        }
    }
    private func updateClock(completedPlayback: Bool = false) {
        sampleListeningTime(completedPlayback: completedPlayback)
        guard let sampleTime = output.sampleTime,
              let marker = schedule.audible(at: sampleTime), queue.indices.contains(marker.index) else { return }
        let track = queue[marker.index]
        let changed = currentIndex != marker.index || currentTrack?.id != track.id || audibleSerial != marker.serial
        audibleSerial = marker.serial
        if currentIndex != marker.index { currentIndex = marker.index }
        if changed { currentTrack = track; duration = track.duration }
        elapsed = min(duration > 0 ? duration : .greatestFiniteMagnitude, marker.offset + Double(sampleTime - marker.sample) / PCMReader.sampleRate)
        if changed { publishNowPlaying() }
    }
    private func sampleListeningTime(completedPlayback: Bool = false) {
        guard let sample = output.sampleTime else { return }
        let now = listeningTimeSource()
        let position = Double(min(max(0, sample), schedule.scheduledFrames)) / PCMReader.sampleRate
        let segments = schedule.markers.compactMap { marker -> ListeningTimeAccumulator.Segment? in
            guard queue.indices.contains(marker.index) else { return nil }
            return .init(start: Double(marker.sample) / PCMReader.sampleRate,
                         trackID: queue[marker.index].id, occurrence: marker.serial)
        }
        emitListeningTime(listeningTime.observe(position: position, segments: segments,
            monotonic: now.monotonic, date: now.date,
            active: isPlaying && output.isRunning && (output.isPlaying || completedPlayback)))
    }

    private func finishListeningTime() {
        sampleListeningTime()
        emitListeningTime(listeningTime.finish())
    }

    private func emitListeningTime(_ records: [ListeningTimeAccumulator.Record]) {
        for record in records { listeningTimeRecorded?(record.trackID, record.seconds, record.date) }
    }

    private func publishNowPlaying() {
        media.publish(track: currentTrack, duration: duration, elapsed: elapsed, isPlaying: isPlaying)
    }
}
