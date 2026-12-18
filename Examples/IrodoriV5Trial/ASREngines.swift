import Foundation
#if canImport(IrodoriSpeechCpp)
import IrodoriSpeechCpp
#endif
import WhisperKit

// Speech recognition for the conversation and translation tabs
// (Phase 3, Step 2+). Two engines, mirroring the engine research:
// ReazonSpeech NeMo v2 (GGUF, speech.cpp) for Japanese conversation,
// and WhisperKit large-v3-turbo for bilingual transcription with
// per-utterance language detection (the translation tab, especially
// its mix mode).
//
// Memory discipline follows the research report: the two ASR engines
// are never resident at the same time. `ASRService` is the only owner
// of both engines and releases the other before loading one. The LLM
// and the TTS engines stay as Step 1 left them — the operating point
// is LLM + one ASR, never LLM + two.

/// Which engine transcribes the conversation tab's Japanese speech.
/// Selectable in the model tab; ReazonSpeech is the default (it is
/// the Japanese specialist and the engine the original demo used).
enum ConversationASREngine: String, CaseIterable, Identifiable {
    case reazon
    case whisper

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .reazon: return "ReazonSpeech（日本語）"
        case .whisper: return "Whisper（日英）"
        }
    }
}

enum ASREngineError: Error, LocalizedError {
    case reazonNotDownloaded
    case whisperNotDownloaded
    case reazonUnavailableOnThisPlatform
    case emptyResult
    case unsupportedLanguage(String)

    var errorDescription: String? {
        switch self {
        case .reazonNotDownloaded:
            return "ReazonSpeech モデルが未ダウンロードです。モデルタブからダウンロードしてください。"
        case .whisperNotDownloaded:
            return "Whisper モデルが未ダウンロードです。モデルタブからダウンロードしてください。"
        case .reazonUnavailableOnThisPlatform:
            return "ReazonSpeech は iPhone でのみ使えます。"
        case .emptyResult:
            return "音声を聞き取れませんでした。"
        case .unsupportedLanguage(let language):
            return "日本語か英語で話してください（検出: \(language)）。"
        }
    }
}

// MARK: - Model store

/// Owns the ASR model files on disk and their downloads, in the same
/// arrangement as the LLM store: state is in-memory, a launch-time
/// probe re-derives it from disk, and nothing downloads implicitly.
@MainActor
final class ASRModelStore: ObservableObject {
    enum State: Equatable {
        case notDownloaded
        case downloading
        case ready
        case failed(String)
    }

    // ReazonSpeech (Japanese, conversation tab)

    @Published private(set) var reazonState: State = .notDownloaded
    @Published private(set) var reazonProgress: LLMDownloadProgress?
    /// Exact size of the published Q4_K file; the launch probe and
    /// the package's own validator both use it.
    static let reazonBytes: Int64 = 357_216_832
    static let reazonFileName = "reazonspeech-nemo-619M-v2-Q4_K.gguf"
    let reazonDirectory: URL
    var reazonFileURL: URL { reazonDirectory.appendingPathComponent(Self.reazonFileName) }
    private var reazonTask: Task<Void, Never>?
    private var reazonDownloadID: UUID?

    // Whisper (bilingual, translation tab)

    @Published private(set) var whisperState: State = .notDownloaded
    /// Download fraction 0...1 while downloading (nil = indeterminate).
    @Published private(set) var whisperProgress: Double?
    @Published private(set) var whisperFolder: URL?
    /// Which compute-unit route the loaded Whisper ended up on
    /// (filled in by ASRService after the first successful load).
    @Published var whisperComputeSummary: String?
    /// The compressed large-v3-turbo distribution the research
    /// picked: multilingual, language detection, ~626 MB.
    static let whisperVariant = "large-v3-v20240930_626MB"
    let whisperBase: URL
    private var whisperTask: Task<Void, Never>?
    private var whisperDownloadID: UUID?
    private static let whisperFolderKey = "whisperModelFolderPath"

    /// The conversation tab's ASR engine choice (model tab picker).
    @Published var conversationEngine: ConversationASREngine {
        didSet { UserDefaults.standard.set(conversationEngine.rawValue, forKey: "conversationASREngine") }
    }

    init(support: URL) {
        let asrDirectory = support.appendingPathComponent("IrodoriVoiceLab/ASR", isDirectory: true)
        reazonDirectory = asrDirectory
        whisperBase = support.appendingPathComponent("IrodoriVoiceLab/Whisper", isDirectory: true)
        conversationEngine = ConversationASREngine(
            rawValue: UserDefaults.standard.string(forKey: "conversationASREngine") ?? "") ?? .reazon
        if Self.fileSize(at: reazonFileURL) == Self.reazonBytes {
            reazonState = .ready
        }
        // The persisted Whisper location is relative to whisperBase:
        // an absolute path breaks whenever the app's data container
        // moves (reinstall, some updates).
        if let relative = UserDefaults.standard.string(forKey: Self.whisperFolderKey),
           !relative.isEmpty {
            let folder = whisperBase.appendingPathComponent(relative)
            if Self.whisperFolderIsComplete(folder) {
                whisperFolder = folder
                whisperState = .ready
            }
        }
        if whisperState != .ready, let found = Self.findCompleteWhisperFolder(under: whisperBase) {
            // Older absolute-path values and moved containers land
            // here: adopt whatever complete folder is on disk.
            whisperFolder = found
            whisperState = .ready
            UserDefaults.standard.set(Self.relativePath(of: found, under: whisperBase),
                                      forKey: Self.whisperFolderKey)
        }
    }

    private static func relativePath(of folder: URL, under base: URL) -> String {
        let basePath = base.path
        let path = folder.path
        return path.hasPrefix(basePath + "/")
            ? String(path.dropFirst(basePath.count + 1)) : folder.lastPathComponent
    }

    private static func findCompleteWhisperFolder(under base: URL) -> URL? {
        let root = base.appendingPathComponent(
            "models/argmaxinc/whisperkit-coreml", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path)
        else { return nil }
        for name in names where name.contains(whisperVariant) {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            if whisperFolderIsComplete(folder) { return folder }
        }
        return nil
    }

    private static func fileSize(at url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// A downloaded Whisper folder counts as complete when it holds
    /// at least one compiled model bundle. (WhisperKit additionally
    /// verifies and repairs individual files when it loads.)
    private static func whisperFolderIsComplete(_ url: URL) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: url.path)
        else { return false }
        return entries.contains { $0.hasSuffix(".mlmodelc") }
    }

    var conversationEngineReady: Bool {
        switch conversationEngine {
        case .reazon: return reazonState == .ready
        case .whisper: return whisperState == .ready
        }
    }

    // MARK: ReazonSpeech download

    func downloadReazon() {
        #if canImport(IrodoriSpeechCpp)
        // reazonTask stays set after a cancel until the transfer
        // really ends, so a restart can't race it writing the file.
        guard reazonState != .downloading, reazonState != .ready, reazonTask == nil else { return }
        reazonState = .downloading
        reazonProgress = LLMDownloadProgress(receivedBytes: 0, totalBytes: UInt64(Self.reazonBytes))
        let id = UUID()
        reazonDownloadID = id
        let destination = reazonFileURL
        reazonTask = Task { [weak self] in
            do {
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                // The package's downloader verifies the exact byte
                // count and the published SHA-256 before the file is
                // accepted, so a truncated or substituted download
                // never reaches the engine.
                try await ReazonSpeechModel.download(to: destination) { received in
                    Task { @MainActor in
                        guard let self, self.reazonDownloadID == id else { return }
                        self.reazonProgress = LLMDownloadProgress(
                            receivedBytes: UInt64(max(0, received)),
                            totalBytes: UInt64(Self.reazonBytes))
                    }
                }
                guard let self else { return }
                if self.reazonDownloadID == id || self.reazonDownloadID == nil { self.reazonTask = nil }
                guard self.reazonDownloadID == id else { return }
                self.reazonState = .ready
                self.reazonProgress = nil
            } catch {
                guard let self else { return }
                if self.reazonDownloadID == id || self.reazonDownloadID == nil { self.reazonTask = nil }
                guard self.reazonDownloadID == id else { return }
                self.reazonProgress = nil
                if error is CancellationError {
                    self.reazonState = Self.fileSize(at: destination) == Self.reazonBytes
                        ? .ready : .notDownloaded
                } else {
                    self.reazonState = .failed(error.localizedDescription)
                }
            }
        }
        #else
        reazonState = .failed("ReazonSpeech は iPhone 専用です。")
        #endif
    }

    func cancelReazonDownload() {
        reazonDownloadID = nil
        reazonTask?.cancel()
        // reazonTask is cleared by the task itself when it ends.
        reazonProgress = nil
        if reazonState == .downloading { reazonState = .notDownloaded }
    }

    func deleteReazon() {
        cancelReazonDownload()
        try? FileManager.default.removeItem(at: reazonFileURL)
        reazonState = .notDownloaded
    }

    // MARK: Whisper download

    func downloadWhisper() {
        guard whisperState != .downloading, whisperState != .ready, whisperTask == nil else { return }
        whisperState = .downloading
        whisperProgress = nil
        let id = UUID()
        whisperDownloadID = id
        let base = whisperBase
        whisperTask = Task { [weak self] in
            do {
                try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
                let folder = try await WhisperKit.download(
                    variant: Self.whisperVariant, downloadBase: base,
                    progressCallback: { progress in
                        let fraction = progress.totalUnitCount > 0 ? progress.fractionCompleted : nil
                        Task { @MainActor in
                            guard let self, self.whisperDownloadID == id else { return }
                            self.whisperProgress = fraction
                        }
                    })
                guard let self else { return }
                if self.whisperDownloadID == id || self.whisperDownloadID == nil { self.whisperTask = nil }
                guard self.whisperDownloadID == id else { return }
                self.whisperFolder = folder
                UserDefaults.standard.set(Self.relativePath(of: folder, under: base),
                                          forKey: Self.whisperFolderKey)
                var placed = folder
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? placed.setResourceValues(values)
                self.whisperState = .ready
                self.whisperProgress = nil
            } catch {
                guard let self else { return }
                if self.whisperDownloadID == id || self.whisperDownloadID == nil { self.whisperTask = nil }
                guard self.whisperDownloadID == id else { return }
                self.whisperProgress = nil
                self.whisperState = error is CancellationError
                    ? .notDownloaded
                    : .failed(error.localizedDescription)
            }
        }
    }

    func cancelWhisperDownload() {
        whisperDownloadID = nil
        whisperTask?.cancel()
        // whisperTask is cleared by the task itself when it ends.
        whisperProgress = nil
        if whisperState == .downloading { whisperState = .notDownloaded }
    }

    func deleteWhisper() {
        cancelWhisperDownload()
        // The whole base goes: the model folder plus the tokenizer
        // and hub caches WhisperKit keeps next to it.
        try? FileManager.default.removeItem(at: whisperBase)
        whisperFolder = nil
        UserDefaults.standard.removeObject(forKey: Self.whisperFolderKey)
        whisperState = .notDownloaded
        whisperComputeSummary = nil
    }
}

// MARK: - Exclusive ASR service

/// The single owner of both ASR engines. Every transcription goes
/// through this actor, which keeps at most one engine resident:
/// asking for the other engine releases the current one first. This
/// is the research report's exclusive-loading rule, enforced by
/// construction rather than by convention.
///
/// Actor isolation alone does not enforce it: a method suspends at
/// every `await`, so two calls could interleave their load/release
/// steps and end up with both engines resident (or one engine freed
/// mid-transcription). All public entry points therefore run under a
/// small async mutex; the `Locked` internals assume it is held.
actor ASRService {
    #if canImport(IrodoriSpeechCpp)
    private var reazon: SpeechRecognitionEngine?
    private var reazonPrepared = false
    #endif
    private var whisper: WhisperKit?
    private var whisperLoadedFolder: URL?
    /// Set once per Whisper load; the model tab shows it so the user
    /// can see which compute route the device ended up on.
    private(set) var whisperComputeSummary: String?
    /// Called (on an arbitrary queue) when a Whisper load resolves
    /// its compute route, so the store can publish it.
    private var onWhisperComputeSummary: (@Sendable (String) -> Void)?

    func setComputeSummaryHandler(_ handler: @escaping @Sendable (String) -> Void) {
        onWhisperComputeSummary = handler
    }

    // MARK: Async mutex

    private var mutexHeld = false
    private var mutexWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquireMutex() async {
        if !mutexHeld {
            mutexHeld = true
            return
        }
        await withCheckedContinuation { mutexWaiters.append($0) }
    }

    private func releaseMutex() {
        if mutexWaiters.isEmpty {
            mutexHeld = false
        } else {
            mutexWaiters.removeFirst().resume()
        }
    }

    /// Transcribes a Japanese utterance with the conversation tab's
    /// selected engine. `file` is a WAV (see WAVWriter).
    func transcribeJapanese(file: URL, engine: ConversationASREngine,
                            reazonFile: URL?, whisperFolder: URL?,
                            whisperBase: URL) async throws -> String {
        await acquireMutex()
        defer { releaseMutex() }
        return try await transcribeJapaneseLocked(
            file: file, engine: engine, reazonFile: reazonFile,
            whisperFolder: whisperFolder, whisperBase: whisperBase)
    }

    private func transcribeJapaneseLocked(file: URL, engine: ConversationASREngine,
                                          reazonFile: URL?, whisperFolder: URL?,
                                          whisperBase: URL) async throws -> String {
        switch engine {
        case .reazon:
            #if canImport(IrodoriSpeechCpp)
            guard let reazonFile else { throw ASREngineError.reazonNotDownloaded }
            unloadWhisper()
            let engine = reazonEngine()
            if !reazonPrepared {
                _ = try await engine.prepare(modelFile: reazonFile)
                reazonPrepared = true
            }
            let result = try await engine.transcribe(file, decoding: .beam)
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw ASREngineError.emptyResult }
            return text
            #else
            throw ASREngineError.reazonUnavailableOnThisPlatform
            #endif
        case .whisper:
            guard let whisperFolder else { throw ASREngineError.whisperNotDownloaded }
            let (text, _) = try await transcribeBilingualLocked(
                file: file, whisperFolder: whisperFolder, whisperBase: whisperBase, language: "ja")
            return text
        }
    }

    /// Transcribes with WhisperKit. With `language` nil the language
    /// is detected per utterance (mix mode); the raw detected
    /// language string is returned alongside the text, and the
    /// caller normalizes it (`normalizedLanguage`).
    func transcribeBilingual(file: URL, whisperFolder: URL, whisperBase: URL,
                             language: String?) async throws -> (text: String, language: String) {
        await acquireMutex()
        defer { releaseMutex() }
        return try await transcribeBilingualLocked(
            file: file, whisperFolder: whisperFolder, whisperBase: whisperBase, language: language)
    }

    private func transcribeBilingualLocked(file: URL, whisperFolder: URL, whisperBase: URL,
                                           language: String?) async throws -> (text: String, language: String) {
        #if canImport(IrodoriSpeechCpp)
        await releaseReazon()
        #endif
        let pipe = try await loadWhisper(folder: whisperFolder, base: whisperBase)
        let options = DecodingOptions(
            language: language, detectLanguage: language == nil,
            skipSpecialTokens: true, withoutTimestamps: true)
        let results = try await pipe.transcribe(audioPath: file.path, decodeOptions: options)
        guard let result = results.first else { throw ASREngineError.emptyResult }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ASREngineError.emptyResult }
        return (text, result.language)
    }

    /// Maps a Whisper language report to the two languages the
    /// translation tab supports; nil for anything else.
    static func normalizedLanguage(_ raw: String) -> String? {
        let code = raw.lowercased()
        if code.hasPrefix("ja") || code == "japanese" { return "ja" }
        if code.hasPrefix("en") || code == "english" { return "en" }
        return nil
    }

    func releaseAll() async {
        await acquireMutex()
        defer { releaseMutex() }
        #if canImport(IrodoriSpeechCpp)
        await releaseReazon()
        #endif
        unloadWhisper()
    }

    // MARK: ReazonSpeech

    #if canImport(IrodoriSpeechCpp)
    private func reazonEngine() -> SpeechRecognitionEngine {
        if let reazon { return reazon }
        let engine = SpeechRecognitionEngine()
        reazon = engine
        return engine
    }

    func releaseReazon() async {
        guard let reazon else { return }
        await reazon.release()
        self.reazon = nil
        reazonPrepared = false
    }
    #endif

    // MARK: Whisper

    private func unloadWhisper() {
        whisper = nil
        whisperLoadedFolder = nil
    }

    /// Loads WhisperKit with a compute-unit fallback chain. The plain
    /// large-v3 family is known to fail ANE compilation on some
    /// iPhones (the research report cites Error -14 reports), and
    /// this app already learned from the Kokoro v3 episode that ANE
    /// routes are the fragile ones — so a failed load retries on GPU
    /// units, then on CPU only, and whichever route worked is
    /// reported back for the model tab.
    private func loadWhisper(folder: URL, base: URL) async throws -> WhisperKit {
        if let whisper, whisperLoadedFolder == folder { return whisper }
        unloadWhisper()
        let attempts: [(label: String, options: ModelComputeOptions)] = [
            ("ANE併用", ModelComputeOptions(
                melCompute: .cpuOnly, audioEncoderCompute: .cpuAndNeuralEngine,
                textDecoderCompute: .cpuAndNeuralEngine)),
            ("GPU併用", ModelComputeOptions(
                melCompute: .cpuOnly, audioEncoderCompute: .cpuAndGPU,
                textDecoderCompute: .cpuAndGPU)),
            ("CPUのみ", ModelComputeOptions(
                melCompute: .cpuOnly, audioEncoderCompute: .cpuOnly,
                textDecoderCompute: .cpuOnly)),
        ]
        var lastError: Error?
        for attempt in attempts {
            do {
                let config = WhisperKitConfig(
                    downloadBase: base,
                    modelFolder: folder.path,
                    computeOptions: attempt.options,
                    verbose: false, logLevel: .error,
                    prewarm: true, load: true, download: true)
                let pipe = try await WhisperKit(config)
                whisper = pipe
                whisperLoadedFolder = folder
                whisperComputeSummary = attempt.label
                onWhisperComputeSummary?(attempt.label)
                return pipe
            } catch {
                lastError = error
            }
        }
        throw lastError ?? ASREngineError.whisperNotDownloaded
    }
}
