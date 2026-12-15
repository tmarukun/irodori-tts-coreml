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
