import FluidAudio
import Foundation

/// English synthesis via FluidAudio's Kokoro-82M Core ML models
/// (KokoroAneManager, legacy 7-stage chain, CPU-only compute units). The
/// models are downloaded by the SDK into Application Support on first
/// use, so they survive an overwrite install and never touch the
/// Japanese model's storage. The files also survive an app restart;
/// `restoreIfDownloaded()` re-loads them at launch so the in-memory
/// state matches what is on disk.
///
/// Why not the ANE v3 pipeline: since iOS 27, the Neural Engine is
/// off-limits to backgrounded apps without a continued-processing
/// entitlement this app does not carry, so every LAN request that
/// arrived while the app was in the background failed with "Error in
/// building plan" — while the mostly-CPU Japanese models kept working.
/// The v3 loader accepts only its ANE-based routings (.default /
/// .aneTailGpu), so the ANE cannot be avoided within v3. The legacy
/// chain honors `computeUnits: .cpuOnly` through its public API, which
/// keeps every stage off both the Neural Engine and the GPU (also
/// revoked in the background) at the cost of slower synthesis — and
/// the BART G2P fallback model is loaded CPU-only by the SDK itself
/// (FluidAudio 0.17.6; re-check on a bump), so the whole English path
/// stays off the ANE. CPU inference remains
/// available to a background-running process, so requests that reach
/// the server can now run to completion. Assets downloaded for
/// the earlier v3 build live in a separate SDK folder and are ignored
/// here: the legacy path reports "not downloaded" until its own asset
/// set has been fetched.
///
/// The SDK's own documentation notes that physical-device inference is not
/// yet validated by its authors, and its initialize() logs a Core ML
/// advisory for this backend on recent iOS versions. Failures are
/// therefore surfaced to the UI verbatim instead of being hidden.
@MainActor
final class KokoroEngine: ObservableObject {
    enum State: Equatable {
        case notDownloaded
        case downloading
        case ready
        case failed(String)
    }

    @Published private(set) var state: State = .notDownloaded
    /// Message of the most recent warm-up failure, if any. The
    /// models themselves loaded fine when this is set; only the warm-up
    /// syntheses failed, so it is shown as a warning in the UI rather
    /// than flipping the state to .failed.
    @Published private(set) var warmupError: String?
    /// True while the post-download warm-up synthesis is still running.
    @Published private(set) var isWarmingUp = false
    /// True while a launch-time restore — loading a previously downloaded
    /// model back from disk — is in flight, so the UI can label it as a
    /// load rather than a fresh download.
    @Published private(set) var isRestoring = false
    private var manager: KokoroAneManager?
    private var downloadTask: Task<Void, Never>?
    private var downloadID: UUID?

    /// English voices offered in the UI pickers: the American and British
    /// English subset of the Kokoro-82M voice packs.
    static let uiVoices: [String] = KokoroAneConstants.englishVoices.filter {
        $0.hasPrefix("af_") || $0.hasPrefix("am_") || $0.hasPrefix("bf_") || $0.hasPrefix("bm_")
    }

    /// Any voice pack name the SDK publishes for the English variant is a
    /// valid per-request selection, including the ones the UI does not list.
    static func isKnownVoice(_ name: String) -> Bool {
        KokoroAneConstants.englishVoices.contains(name)
    }

    var isReady: Bool { state == .ready }

    /// Downloads (first time) or loads the models. Progress is not reported
    /// by the SDK, so the UI shows an indeterminate indicator.
    func download() {
        guard state != .downloading, state != .ready else { return }
        // A load started here is a fresh download unless restoreIfDownloaded
        // marks it as a restore right after this returns.
        isRestoring = false
        state = .downloading
        let id = UUID()
        downloadID = id
        downloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                // A fresh manager per attempt: a superseded task may still
                // be inside initialize() on the previous manager after a
                // cancel, and two initialize() calls must not share one.
                // Legacy chain + CPU-only units: see the class comment for
                // why the ANE v3 pipeline cannot serve background requests.
                let manager = KokoroAneManager(computeUnits: .cpuOnly, version: .legacy)
                self.manager = manager
                try await manager.initialize()
                // A cancelled (or superseded) download must not flip the
                // state afterwards.
                guard self.downloadID == id else { return }
                self.state = .ready
                await self.warmUp(manager: manager, id: id)
            } catch {
                guard self.downloadID == id else { return }
                self.state = .failed(error.localizedDescription)
            }
            if self.downloadID == id { self.downloadTask = nil }
        }
    }

    /// The line the model tab's test button uses; the warm-up uses it
    /// too, so a successful warm-up exercises exactly the path the UI
    /// test exercises.
    static let testText = "Hello, this is a test of the English voice."

    /// A longer paragraph for the second warm-up pass. The legacy chain
    /// caps one pass at 512 phoneme tokens and auto-chunks longer input,
    /// so a single short line would leave the chunking path and the
    /// longer-sequence shapes unexercised; a paragraph covers both.
    private static let warmupLongText =
        "The quick brown fox jumps over the lazy dog while the morning sun "
        + "climbs over the quiet hills. A gentle wind moves through the "
        + "trees, and somewhere in the distance a river keeps running over "
        + "smooth grey stones toward the sea. People in the small town are "
        + "just beginning their day, opening windows, brewing coffee, and "
        + "talking about the weather, the news, and the little plans they "
        + "have made for the weekend ahead of them."

    /// A line with a word no English lexicon contains, so the warm-up
    /// also exercises the BART G2P fallback path (used for
    /// out-of-vocabulary words such as proper nouns in server texts),
    /// not just the lexicon path the other two lines take.
    private static let warmupG2PText = "Irodori speaks English now."

    /// Runs real syntheses right after the models load. On the earlier
    /// ANE build this existed to move the first predictions — when Core
    /// ML builds its execution plans — into the foreground, because iOS
    /// will not build ANE/GPU plans in the background. The CPU-only
    /// legacy chain has no such restriction, so the warm-up is no longer
    /// load-bearing; it is kept because it exercises the whole path
    /// (phonemizer, BART G2P fallback, chunking, all seven stages) at
    /// download time, while the user is still looking at the model tab,
    /// and records any failure in `warmupError` instead of letting the
    /// first LAN request discover it. A warm-up failure does not fail
    /// the download: the models are loaded, and a later synthesis (e.g.
    /// the test button) retries the same path.
    private func warmUp(manager: KokoroAneManager, id: UUID) async {
        isWarmingUp = true
        defer { if downloadID == id { isWarmingUp = false } }
        do {
            _ = try await manager.synthesize(text: Self.testText, voice: nil)
            _ = try await manager.synthesize(text: Self.warmupLongText, voice: nil)
            _ = try await manager.synthesize(text: Self.warmupG2PText, voice: nil)
            if downloadID == id { warmupError = nil }
        } catch {
            if downloadID == id { warmupError = error.localizedDescription }
        }
    }

    /// Re-loads a model that a previous session already downloaded.
    ///
    /// `state` is purely in-memory, so without this every relaunch would
    /// report "not downloaded" — in the model tab and to LAN callers —
    /// even though the SDK keeps the files in Application Support, which
    /// iOS neither purges nor drops on an overwrite install. The probe
    /// mirrors the SDK's own "already downloaded" test for the legacy
    /// chain (FluidAudio 0.17.6, KokoroAneResourceDownloader.ensureModels):
    /// the download is complete exactly when every entry of
    /// `ModelNames.KokoroAne.requiredModels` — the seven stage bundles,
    /// the vocab, and the default voice pack — is present in the repo
    /// directory. When they are, this simply runs the normal load path
    /// and the SDK reuses what is on disk. The test is existence-only —
    /// the SDK's own check is the same — so a bundle left half-written
    /// by an interrupted download is not re-fetched; it surfaces as a
    /// load failure instead, the same as it would on a manual download.
    /// When the markers are not all there, the state stays
    /// .notDownloaded and nothing is downloaded. The ANE-v3 assets an
    /// older build fetched live in a different folder (`ANE-v3/…`) and
    /// deliberately do not count: the legacy chain needs its own set.
    func restoreIfDownloaded() async {
        guard state == .notDownloaded else { return }
        let present = await Task.detached { Self.completedDownloadOnDisk() }.value
        // No await between this re-check and download(), so on the main
        // actor the load below is known to be the one this restore owns.
        guard present, state == .notDownloaded else { return }
        download()
        guard let id = downloadID else { return }
        isRestoring = true
        await downloadTask?.value
        // A cancel clears the flag itself, and a newer load owns it now;
        // only clear it while this restore's load is still the current one.
        if downloadID == id { isRestoring = false }
    }

    /// Whether a completed English legacy download exists in the SDK's
    /// cache directory (Application Support/fluidaudio/Models/... on
    /// iOS). The marker list is exactly `ModelNames.KokoroAne.
    /// requiredModels` in FluidAudio 0.17.6 — the same set the SDK's
    /// ensureModels() checks before deciding to download — including
    /// the renamed v2 stage bundles; if the SDK dependency is ever
    /// bumped, re-check that set. The `.mlmodelc` entries are bundle
    /// directories, for which fileExists is the right test.
    nonisolated private static func completedDownloadOnDisk() -> Bool {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return false }
        let english = support.appendingPathComponent(
            "fluidaudio/Models/kokoro-82m-coreml/ANE")
        let fileManager = FileManager.default
        let markers = [
            "KokoroAlbert.mlmodelc", "KokoroPostAlbert.mlmodelc",
            "KokoroAlignment.mlmodelc", "KokoroProsody_v2.mlmodelc",
            "KokoroNoise_v2.mlmodelc", "KokoroVocoder.mlmodelc",
            "KokoroTail_v2.mlmodelc", "vocab.json", "af_heart.bin",
        ]
        return markers.allSatisfy {
            fileManager.fileExists(atPath: english.appendingPathComponent($0).path)
        }
    }

    func cancelDownload() {
        downloadID = nil
        downloadTask?.cancel()
        downloadTask = nil
        // The warm-up's defer only clears the flag while its download is
        // still current; a cancel supersedes it, so clear it here too.
        isWarmingUp = false
        // Same for the restore flag: the restore caller may still be
        // suspended on the cancelled task, and its guarded clear would
        // leave the flag set if a newer load has taken over meanwhile.
        isRestoring = false
        if state == .downloading { state = .notDownloaded }
    }

    /// Synthesizes English text to 24 kHz mono WAV data. Throws a clear
    /// Japanese message when the models have not been downloaded yet, so
    /// LAN callers get an actionable error instead of a long stall.
    func synthesize(text: String, voice: String) async throws -> Data {
        // A LAN request can arrive before the launch-time restore has run
        // (or in a session where nothing triggered it). If a completed
        // download is on disk, load it on the spot instead of reporting
        // "not downloaded" for a model the device already has.
        if state == .notDownloaded {
            await restoreIfDownloaded()
        }
        // A restore (or a manual download) may already be loading the
        // models; wait for it rather than reporting "not downloaded"
        // while the load is under way.
        if state == .downloading {
            await downloadTask?.value
        }
        if case .failed(let message) = state {
            throw KokoroEngineError.loadFailed(message)
        }
        guard state == .ready, let manager else {
            throw KokoroEngineError.notDownloaded
        }
        // The download task only finishes after its warm-up pass, so
        // awaiting it here keeps any caller (UI test or LAN server) from
        // racing the warm-up on the shared manager. On the CPU route the
        // warm-up takes noticeably longer than it did on the ANE build,
        // so the first request after a load can wait a while. The
        // warm-up calls the manager directly, never this method, so this
        // cannot deadlock.
        await downloadTask?.value
        let data = try await manager.synthesize(text: text, voice: voice.isEmpty ? nil : voice)
        // A success means the whole path works now, whatever an earlier
        // warm-up attempt reported.
        warmupError = nil
        return data
    }
}

enum KokoroEngineError: Error, LocalizedError {
    case notDownloaded
    case loadFailed(String)

    var errorDescription: String? {
        switch self {
        case .notDownloaded:
            return "英語モデルがまだダウンロードされていません。アプリの画面からダウンロードしてください。"
        case .loadFailed(let message):
            return "英語モデルの読み込みに失敗しました: \(message)"
        }
    }
}
