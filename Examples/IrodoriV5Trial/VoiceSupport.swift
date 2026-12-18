import AVFoundation
import Combine
import Foundation

// Shared voice plumbing for the conversation and translation tabs
// (Phase 3, Step 2+): microphone capture with an energy VAD, a WAV
// writer for the ASR engines (both consume audio files), and a small
// clip player for spoken replies outside the conversation tab's own
// pipeline.

// MARK: - WAV writing

/// Writes 16 kHz mono float samples as a 16-bit PCM WAV file. Both
/// ASR routes take a file URL (ReazonSpeech converts internally;
/// WhisperKit loads and resamples itself), so this is the single
/// hand-off format from the microphone.
enum WAVWriter {
    static let sampleRate: Double = 16_000

    static func write(samples: [Float], to url: URL) throws {
        var data = Data()
        data.reserveCapacity(44 + samples.count * 2)
        func appendUInt16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func appendUInt32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let dataBytes = UInt32(samples.count * 2)
        data.append(contentsOf: "RIFF".utf8)
        appendUInt32(36 + dataBytes)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendUInt32(16)
        appendUInt16(1) // PCM
        appendUInt16(1) // mono
        appendUInt32(UInt32(Self.sampleRate))
        appendUInt32(UInt32(Self.sampleRate) * 2) // byte rate
        appendUInt16(2) // block align
        appendUInt16(16) // bits per sample
        data.append(contentsOf: "data".utf8)
        appendUInt32(dataBytes)
        for sample in samples {
            let clamped = max(-1, min(1, sample))
            appendUInt16(UInt16(bitPattern: Int16(clamped * 32_767)))
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

enum MicRecorderError: Error, LocalizedError {
    case permissionDenied
    case noInput
    case engineStartFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "マイクの使用が許可されていません。設定アプリで許可してください。"
        case .noInput:
            return "マイク入力が見つかりませんでした。"
        case .engineStartFailed(let detail):
            return "録音を開始できませんでした: \(detail)"
        }
    }
}

// MARK: - Microphone recorder

/// Records the microphone as 16 kHz mono float samples.
///
/// Two modes share one capture path:
/// - Push-to-talk: `start(continuous: false)`, then `stop()` returns
///   everything recorded (capped at 60 s, the ReazonSpeech file
///   limit).
/// - Continuous: `start(continuous: true)` and each finished utterance
///   is delivered through `onSegment`. An energy VAD cuts a segment
///   after ~0.9 s of trailing silence once at least ~0.35 s of speech
///   was heard; 0.4 s of pre-roll is kept so word onsets survive, and
///   a segment is force-cut at 30 s. Segments shorter than the speech
///   minimum are dropped as noise.
///
/// The recorder owns the audio session while running (.playAndRecord
/// on iOS). Callers stop it before playing replies, so the app never
/// records its own voice.
final class MicRecorder: @unchecked Sendable {
    /// Input level 0...1 for the capsule bar's waveform, ~20 Hz.
    var onLevel: (@Sendable (Float) -> Void)?
    /// Continuous mode only: one finished utterance's samples.
    var onSegment: (@Sendable ([Float]) -> Void)?
    /// Capture died underneath us (audio route/config change, or an
    /// iOS audio-session interruption). The recorder has already
    /// stopped itself; the owner should reset its UI state.
    var onInterruption: (@Sendable () -> Void)?

    /// Recreated for every `start`: reusing one engine across route
    /// changes leaves it silently dead while the UI still says it is
    /// listening.
    private var engine = AVAudioEngine()
    private var engineStarted = false
    private var startedAt = Date.distantPast
    private var configObserver: NSObjectProtocol?
    private var sessionObserver: NSObjectProtocol?
    private let queue = DispatchQueue(label: "IrodoriV5Trial.mic-recorder")
    /// Recursive: tearDownEngine holds it while markStopped re-takes
    /// it, and capture teardown can be triggered from a notification
    /// thread while the main thread is inside stop()/cancel().
    private let lock = NSRecursiveLock()
    private var converter: AVAudioConverter?
    private var running = false
    private var continuous = false

    // Capture state (touched on the tap thread and `queue` only).
    private var samples: [Float] = []
    private var preRoll: [Float] = []
    private var inSpeech = false
    private var speechSeconds: Double = 0
    private var trailingSilenceSeconds: Double = 0
    private var chunksSinceLevel = 0

    private static let speechThreshold: Float = 0.015
    private static let preRollLimit = 6_400 // 0.4 s at 16 kHz
    private static let silenceCutSeconds: Double = 0.9
    private static let minSpeechSeconds: Double = 0.35
    private static let maxSegmentSeconds: Double = 30
    private static let maxTotalSeconds: Double = 60

    static func requestPermission() async -> Bool {
        #if os(iOS) || os(macOS)
        // AVAudioApplication covers both platforms (iOS 17+); the old
        // AVAudioSession entry point is deprecated on iOS.
        return await AVAudioApplication.requestRecordPermission()
        #else
        return false
        #endif
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    func start(continuous: Bool) throws {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        lock.unlock()
        engine = AVAudioEngine()
        engineStarted = false
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)
            #endif
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw MicRecorderError.noInput
            }
            guard let target = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: WAVWriter.sampleRate,
                channels: 1, interleaved: false),
                let converter = AVAudioConverter(from: format, to: target)
            else { throw MicRecorderError.noInput }
            queue.sync {
                self.converter = converter
                self.continuous = continuous
                self.samples = []
                self.preRoll = []
                self.inSpeech = false
                self.speechSeconds = 0
                self.trailingSilenceSeconds = 0
            }
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                self?.process(buffer)
            }
            engine.prepare()
            try engine.start()
            engineStarted = true
            startedAt = Date()
            observeInterruptions()
        } catch let error as MicRecorderError {
            markStopped()
            throw error
        } catch {
            markStopped()
            throw MicRecorderError.engineStartFailed(error.localizedDescription)
        }
    }

    /// Stops capture and returns everything recorded (push-to-talk).
    /// In continuous mode any partial segment is discarded; finished
    /// segments were already delivered through `onSegment`.
    func stop() -> [Float] {
        tearDownEngine()
        var result: [Float] = []
        queue.sync {
            result = samples
            samples = []
            preRoll = []
            inSpeech = false
        }
        let cap = Int(Self.maxTotalSeconds * WAVWriter.sampleRate)
        if result.count > cap { result = Array(result.prefix(cap)) }
        return result
    }

    /// Stops capture and discards everything.
    func cancel() {
        tearDownEngine()
        queue.sync {
            samples = []
            preRoll = []
            inSpeech = false
        }
    }

    private func markStopped() {
        lock.lock()
        running = false
        lock.unlock()
    }

    private func tearDownEngine() {
        lock.lock()
        defer { lock.unlock() }
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        if let sessionObserver {
            NotificationCenter.default.removeObserver(sessionObserver)
            self.sessionObserver = nil
        }
        // Only touch the engine if a start actually got it running:
        // touching inputNode on a never-started recorder can itself
        // trigger microphone access (and a crash where no usage
        // description exists).
        if engineStarted {
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
            engineStarted = false
        }
        markStopped()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func observeInterruptions() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            // The notification can also fire from the engine's own
            // startup settling; only a change well after start means
            // the route or format moved underneath a live capture.
            guard Date().timeIntervalSince(self.startedAt) > 0.5 else { return }
            self.captureInterrupted()
        }
        #if os(iOS)
        sessionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
        ) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self?.captureInterrupted()
        }
        #endif
    }

    private func captureInterrupted() {
        guard isRunning else { return }
        tearDownEngine()
        queue.sync {
            samples = []
            preRoll = []
            inSpeech = false
        }
        onInterruption?()
    }

    // MARK: Capture

    private func process(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = WAVWriter.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity)
        else { return }
        var consumed = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard error == nil, converted.frameLength > 0,
              let channel = converted.floatChannelData?[0] else { return }
        let chunk = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
        queue.async { [weak self] in self?.ingest(chunk) }
    }

    private func ingest(_ chunk: [Float]) {
        guard !chunk.isEmpty else { return }
        var sum: Float = 0
        for sample in chunk { sum += sample * sample }
        let rms = (sum / Float(chunk.count)).squareRoot()
        chunksSinceLevel += 1
        if chunksSinceLevel >= 3 {
            chunksSinceLevel = 0
            onLevel?(min(1, rms * 4))
        }
        let chunkSeconds = Double(chunk.count) / WAVWriter.sampleRate
        if continuous {
            ingestContinuous(chunk, rms: rms, chunkSeconds: chunkSeconds)
        } else {
            // Push-to-talk keeps the first 60 s (the ASR file limit);
            // anything past that is dropped, not rotated in.
            let cap = Int(Self.maxTotalSeconds * WAVWriter.sampleRate)
            if samples.count < cap {
                samples += chunk
                if samples.count > cap { samples.removeLast(samples.count - cap) }
            }
        }
    }

    private func ingestContinuous(_ chunk: [Float], rms: Float, chunkSeconds: Double) {
        if rms > Self.speechThreshold {
            if !inSpeech {
                inSpeech = true
                speechSeconds = 0
                samples = preRoll
                preRoll = []
            }
            speechSeconds += chunkSeconds
            trailingSilenceSeconds = 0
            samples += chunk
        } else if inSpeech {
            trailingSilenceSeconds += chunkSeconds
            samples += chunk
            if trailingSilenceSeconds >= Self.silenceCutSeconds {
                emitSegment()
            }
        } else {
            preRoll += chunk
            if preRoll.count > Self.preRollLimit {
                preRoll.removeFirst(preRoll.count - Self.preRollLimit)
            }
        }
        if inSpeech, Double(samples.count) / WAVWriter.sampleRate >= Self.maxSegmentSeconds {
            emitSegment()
        }
    }

    private func emitSegment() {
        // Drop the trailing silence beyond a short tail so the ASR
        // does not see a long quiet stretch (and the reply comes
        // sooner); keep 0.25 s of it as a natural word ending.
        let silenceSamples = Int(trailingSilenceSeconds * WAVWriter.sampleRate)
        let keepTail = 4_000
        var segment = samples
        if silenceSamples > keepTail, segment.count > silenceSamples - keepTail {
            segment.removeLast(silenceSamples - keepTail)
        }
        let heard = speechSeconds
        samples = []
        preRoll = []
        inSpeech = false
        speechSeconds = 0
        trailingSilenceSeconds = 0
        guard heard >= Self.minSpeechSeconds, segment.count > 1_600 else { return }
        onSegment?(segment)
    }
}

// MARK: - Clip player

/// A minimal sequential WAV player for the translation tab: enqueue
/// one or more files and they play in order; `onDrained` fires when
/// the queue empties. (The conversation tab keeps its own pipeline,
/// which interleaves playback with generation.)
@MainActor
final class AudioClipPlayer: ObservableObject {
    @Published private(set) var isPlaying = false
    var onDrained: (@MainActor () -> Void)?

    private var queue: [URL] = []
    private var player: AVAudioPlayer?
    private let delegate = ClipPlayerDelegate()

    init() {
        delegate.onFinish = { [weak self] in
            Task { @MainActor in self?.playbackFinished() }
        }
    }

    func enqueue(_ url: URL) {
        enqueue(contentsOf: [url])
    }

    /// Queues every file before playback starts, so a first file
    /// that fails instantly cannot fire `onDrained` (and, in
    /// continuous mode, reopen the microphone) while the caller is
    /// still handing over the rest of the utterance.
    func enqueue(contentsOf urls: [URL]) {
        queue.append(contentsOf: urls)
        if player == nil { playNext() }
    }

    func stop() {
        queue.removeAll()
        player?.stop()
        player = nil
        isPlaying = false
    }

    private func playNext() {
        guard !queue.isEmpty else {
            player = nil
            isPlaying = false
            onDrained?()
            return
        }
        let url = queue.removeFirst()
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            #endif
            let audio = try AVAudioPlayer(contentsOf: url)
            audio.delegate = delegate
            guard audio.play() else {
                playNext()
                return
            }
            player = audio
            isPlaying = true
        } catch {
            playNext()
        }
    }

    private func playbackFinished() {
        player = nil
        playNext()
    }
}

/// AVAudioPlayer delegate trampoline (the delegate protocol is not
/// actor-isolated, so it forwards through a closure).
private final class ClipPlayerDelegate: NSObject, AVAudioPlayerDelegate {
    var onFinish: () -> Void = {}

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        onFinish()
    }
}
