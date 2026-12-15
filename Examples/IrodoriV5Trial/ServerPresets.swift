import Combine
import Foundation

/// One user-registered port preset. The user assigns a port (50025 and up)
/// to a fixed combination of language, reference voice, seed and style, so a
/// caller can switch voices just by choosing a different port. Empty fields
/// mean "fall back to whatever is selected in the UI".
struct ServerPreset: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var port: Int = 50025
    /// "ja" (Irodori) or "en" (Kokoro).
    var lang: String = "ja"
    /// Japanese reference voice title; "" = UI selection.
    var referenceName: String = ""
    /// Seed as typed in the UI; "" = UI seed.
    var seed: String = ""
    /// Style text; "" = UI style.
    var style: String = ""
    /// Kokoro voice name (e.g. "af_heart"); "" = UI-selected English voice.
    var englishVoice: String = ""

    /// The port's contribution to request resolution.
    var portDefaults: ServerPortDefaults {
        var defaults = ServerPortDefaults()
        defaults.lang = lang
        if !referenceName.isEmpty { defaults.referenceName = referenceName }
        if let value = UInt32(seed.trimmingCharacters(in: .whitespaces)) { defaults.seed = value }
        if !style.isEmpty { defaults.style = style }
        if !englishVoice.isEmpty { defaults.englishVoice = englishVoice }
        return defaults
    }
}

/// Defaults contributed by the port a request arrived on. Every field is
/// optional; resolution order is: request field, then port default, then
/// the current UI selection.
struct ServerPortDefaults: Equatable {
    var lang: String? = nil
    var referenceName: String? = nil
    var seed: UInt32? = nil
    var style: String? = nil
    var englishVoice: String? = nil

    static let none = ServerPortDefaults()
}

/// One parsed synthesis request from the LAN. The view model resolves the
/// name-based fields against the live libraries.
///
/// Voice-field semantics (see NOTES for the full rationale):
/// - On /v1/audio/speech the `voice` field is *tolerant*: a value that
///   exactly matches a registered voice name selects it; any other value
///   (including speech.cpp voice names sent by existing clients such as the
///   Atom gadget) is ignored and resolution falls back. It never errors.
/// - On /tts the `voice` field is *strict*: a non-empty value that matches
///   no registered voice is rejected with HTTP 400, because /tts is the
///   explicit-selection path for callers that want to know their selection
///   was understood.
struct ServerSynthesisRequest {
    let text: String
    let voice: String?
    let seed: UInt32?
    let style: String?
    let lang: String?
    let strictVoice: Bool
    let portDefaults: ServerPortDefaults
    /// The port the request arrived on (50022, 50024, a preset port…),
    /// kept for the synthesis history.
    let port: Int
}

/// A selection problem the caller caused; SpeechServer maps this to
/// HTTP 400 while every other error surfaces as a 500.
enum ServerRequestError: Error, LocalizedError {
    case unknownVoice(String)

    var errorDescription: String? {
        switch self {
        case .unknownVoice(let name): return "登録されていない声の名前です: \(name)"
        }
    }
}

// MARK: - Server synthesis history

/// In-memory log of the synthesis requests the LAN server handled,
/// newest first, capped at the most recent `limit` entries. Kept in
/// memory only on purpose: it is a diagnostic view (which port, which
/// voice, did it work), not a record worth persisting, and it dies with
/// the app. Recorded in the view model's server-synthesis funnel, so an
/// entry exists for every request that reached the engines — including
/// ones that then failed (unknown voice, engine error) and ones whose
/// caller had already been answered with a timeout (recorded as a
/// timeout failure when the job unwinds, never as a success). Requests
/// the server rejects before the funnel (unparseable body, invalid
/// seed/lang, or the fail-fast while a previous job is stuck) are not
/// recorded.
@MainActor
final class ServerSynthesisHistory: ObservableObject {
    struct Entry: Identifiable {
        enum Outcome {
            case success(durationSeconds: Double?)
            case failure(message: String)
        }

        let id = UUID()
        let date: Date
        let port: Int
        /// "ja" or "en", after resolution.
        let lang: String
        /// The voice actually used (reference title or Kokoro pack name);
        /// for failures before resolution, the best-known requested name.
        let voiceName: String
        /// Input text, truncated at recording time.
        let text: String
        let outcome: Outcome
    }

    static let limit = 50
    private static let textLimit = 60

    @Published private(set) var entries: [Entry] = []

    func record(port: Int, lang: String, voiceName: String, text: String, outcome: Entry.Outcome) {
        let truncated = text.count > Self.textLimit ? String(text.prefix(Self.textLimit)) + "…" : text
        entries.insert(
            Entry(date: Date(), port: port, lang: lang, voiceName: voiceName, text: truncated, outcome: outcome),
            at: 0)
        if entries.count > Self.limit {
            entries.removeLast(entries.count - Self.limit)
        }
    }

    func clear() {
        entries.removeAll()
    }
}

/// Duration of a RIFF/WAVE blob, parsed from its header. Walks the chunk
/// list instead of assuming fixed offsets, because producers may insert
/// extra chunks (LIST, fact…) before the data chunk.
enum WAVDuration {
    static func seconds(of data: Data) -> Double? {
        // Index relative to startIndex; the WAVs handled here are whole
        // in-memory blobs, but Data slices would otherwise shift offsets.
        let base = data.startIndex
        guard data.count >= 12,
              fourCC(data, at: base) == "RIFF",
              fourCC(data, at: base + 8) == "WAVE"
        else { return nil }
        var byteRate: UInt32?
        var dataBytes: UInt32?
        var offset = 12
        while offset + 8 <= data.count {
            let id = fourCC(data, at: base + offset)
            guard let size = uint32LE(data, at: base + offset + 4) else { break }
            if id == "fmt ", size >= 12 {
                // fmt layout: format(2) channels(2) sampleRate(4) byteRate(4)…
                byteRate = uint32LE(data, at: base + offset + 8 + 8)
            } else if id == "data" {
                // A size field can overstate the payload (streaming
                // placeholders, truncation); never count bytes the blob
                // does not actually hold.
                dataBytes = min(size, UInt32(data.count - (offset + 8)))
            }
            // Chunk payloads are padded to even sizes.
            offset += 8 + Int(size) + (Int(size) & 1)
        }
        guard let byteRate, byteRate > 0, let dataBytes else { return nil }
        return Double(dataBytes) / Double(byteRate)
    }

    private static func fourCC(_ data: Data, at index: Int) -> String? {
        guard index + 4 <= data.endIndex else { return nil }
        return String(bytes: data[index..<(index + 4)], encoding: .ascii)
    }

    private static func uint32LE(_ data: Data, at index: Int) -> UInt32? {
        guard index + 4 <= data.endIndex else { return nil }
        return UInt32(data[index])
            | UInt32(data[index + 1]) << 8
            | UInt32(data[index + 2]) << 16
            | UInt32(data[index + 3]) << 24
    }
}
