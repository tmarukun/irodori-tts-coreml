import FluidAudio
import Foundation

/// English synthesis via FluidAudio's Kokoro-82M Core ML models
/// (KokoroAneManager, ANE v3 pipeline). The models (~224 MB) are downloaded
/// by the SDK into Application Support on first use, so they survive an
/// overwrite install and never touch the Japanese model's storage.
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
        state = .downloading
        let id = UUID()
        downloadID = id
        downloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let manager = self.manager ?? KokoroAneManager(version: .v3)
                self.manager = manager
                try await manager.initialize()
                // A cancelled (or superseded) download must not flip the
                // state afterwards.
                guard self.downloadID == id else { return }
                self.state = .ready
            } catch {
                guard self.downloadID == id else { return }
                self.state = .failed(error.localizedDescription)
            }
            if self.downloadID == id { self.downloadTask = nil }
        }
    }

    func cancelDownload() {
        downloadID = nil
        downloadTask?.cancel()
        downloadTask = nil
        if state == .downloading { state = .notDownloaded }
    }

    /// Synthesizes English text to 24 kHz mono WAV data. Throws a clear
    /// Japanese message when the models have not been downloaded yet, so
    /// LAN callers get an actionable error instead of a long stall.
    func synthesize(text: String, voice: String) async throws -> Data {
        guard state == .ready, let manager else {
            throw KokoroEngineError.notDownloaded
        }
        return try await manager.synthesize(text: text, voice: voice.isEmpty ? nil : voice)
    }
}

enum KokoroEngineError: Error, LocalizedError {
    case notDownloaded

    var errorDescription: String? {
        switch self {
        case .notDownloaded:
            return "英語モデルがまだダウンロードされていません。アプリの画面からダウンロードしてください。"
        }
    }
}
