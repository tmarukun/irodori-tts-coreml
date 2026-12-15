import FluidAudio
import Foundation

/// English synthesis via FluidAudio's Kokoro-82M Core ML models
/// (KokoroAneManager, ANE v3 pipeline). The models (~224 MB) are downloaded
/// by the SDK into Application Support on first use, so they survive an
/// overwrite install and never touch the Japanese model's storage. The
/// files also survive an app restart; `restoreIfDownloaded()` re-loads
/// them at launch so the in-memory state matches what is on disk.
///
/// The SDK's own documentation notes that physical-device inference is not
/// yet validated by its authors, and that some iOS versions carry a Core ML
/// advisory for this pipeline. Failures are therefore surfaced to the UI
/// verbatim instead of being hidden.
@MainActor
final class KokoroEngine: ObservableObject {
    enum State: Equatable {
        case notDownloaded
        case downloading
        case ready
        case failed(String)
    }

    @Published private(set) var state: State = .notDownloaded
    /// Message of the most recent foreground warm-up failure, if any. The
    /// models themselves loaded fine when this is set; only the first
    /// prediction's plan building failed, so it is shown as a warning in
    /// the UI rather than flipping the state to .failed.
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
                let manager = KokoroAneManager(version: .v3)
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

    /// A longer paragraph for the second warm-up pass. The v3 pipeline
    /// keeps several size-bucketed variants of its stages and picks one
    /// per input length, so a single short line may leave the larger
    /// buckets' plans unbuilt; a paragraph exercises the large end.
    private static let warmupLongText =
        "The quick brown fox jumps over the lazy dog while the morning sun "
        + "climbs over the quiet hills. A gentle wind moves through the "
        + "trees, and somewhere in the distance a river keeps running over "
        + "smooth grey stones toward the sea. People in the small town are "
        + "just beginning their day, opening windows, brewing coffee, and "
        + "talking about the weather, the news, and the little plans they "
        + "have made for the weekend ahead of them."

    /// A line with a word no English lexicon contains, so the warm-up
    /// also forces the BART G2P model's first prediction (the fallback
    /// for out-of-vocabulary words) into the foreground. Without it, a
    /// server text containing a proper noun could hit that model's
    /// first prediction — and its plan build — in the background.
    private static let warmupG2PText = "Irodori speaks English now."

    /// Runs real syntheses right after the models load. Loading the
    /// models does not build the Core ML execution plans — the ANE/GPU
    /// plans are built at the first prediction — and iOS will not build
    /// them while the app is backgrounded (neither the Neural Engine nor
    /// Metal is available there), which made the first LAN request fail
    /// with "Error in building plan" even though the same synthesis from
    /// the model tab (always foreground) worked. Downloads start from
    /// the model tab, i.e. in the foreground, so warming up here moves
    /// those first predictions into the foreground and later server
    /// requests reuse the built plans. (A launch-time restore can also
    /// start a load; if the app is backgrounded before the warm-up runs,
    /// the warm-up can fail the same way — that stays a recorded warning,
    /// and the next foreground synthesis rebuilds the plans.) A warm-up
    /// failure is
    /// recorded in `warmupError` instead of failing the download: the
    /// models are loaded, and a later foreground synthesis (e.g. the
    /// test button) can still build the plans.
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
    /// mirrors the SDK's on-disk layout (FluidAudio 0.17.6,
    /// KokoroAneV3Assets): `manifest.json` only lands in the cache
    /// directory as the final step of a completed download, so its
    /// presence next to the vocab and the stage packages is a reliable
    /// "download finished" marker. When the markers are there, this
    /// simply runs the normal load path: the SDK checksum-verifies every
    /// file and reuses what is on disk (a file that is missing or corrupt
    /// despite the markers would be re-fetched by the SDK on its own).
    /// When they are not, the state stays .notDownloaded and nothing is
    /// downloaded.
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

    /// The cache revision FluidAudio 0.17.6 pins for the ANE-v3 assets
    /// (KokoroAneV3Assets.revision). The probe deliberately checks this
    /// exact folder — the one the SDK's initialize() will use — instead
    /// of accepting any revision: a folder left by a different SDK pin
    /// must not trigger a "restore" that would actually download into a
    /// new folder. If the SDK dependency is ever bumped, update this.
    private static let sdkCacheRevision = "6c0750dd02ef9d981fb82f147d784a3f171755ee"

    /// Whether a completed English v3 download exists in the SDK's cache
    /// directory (Application Support/fluidaudio/Models/... on iOS).
    nonisolated private static func completedDownloadOnDisk() -> Bool {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return false }
        let english = support.appendingPathComponent(
            "fluidaudio/Models/kokoro-82m-coreml/ANE-v3/\(sdkCacheRevision)/en")
        let fileManager = FileManager.default
        // manifest.json is written last by the SDK's download, so it
        // certifies the rest; the package manifests and base/ rule out a
        // skeleton directory left by an interrupted run.
        let markers = [
            "manifest.json", "vocab.json", "base", "fast/native-source.json",
            "fast/KokoroAlbert_32.mlpackage/Manifest.json",
            "fast/KokoroAlbert_64.mlpackage/Manifest.json",
            "decoder/KokoroDecoderPre_120.mlpackage/Manifest.json",
            "decoder/KokoroDecoderPre_200.mlpackage/Manifest.json",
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
        // racing the first prediction the warm-up is meant to perform in
        // the foreground. The warm-up calls the manager directly, never
        // this method, so this cannot deadlock.
        await downloadTask?.value
        let data = try await manager.synthesize(text: text, voice: voice.isEmpty ? nil : voice)
        // A success means the plans are built now, whatever an earlier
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
