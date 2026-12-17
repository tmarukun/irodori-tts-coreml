#if os(iOS)
import AVFoundation
import Foundation

/// Keeps the app alive in the background while server mode is on by looping
/// a silent audio file. With the `audio` background mode declared in the
/// Info.plist, iOS lets an app that is actively playing audio keep running
/// after the user leaves it, so the LAN server keeps answering.
///
/// This is a best-effort mechanism, not a guarantee: iOS may still suspend
/// or kill the app (memory pressure, Low Power Mode, a phone call taking
/// the audio session, the user force-quitting). The UI therefore reports
/// the server state honestly instead of promising it is up.
///
/// The track is truly silent (all-zero samples) at zero volume, mixed with
/// other audio so it never ducks or interrupts the user's music or calls.
final class ServerKeepalive {
    private var player: AVAudioPlayer?
    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?

    /// While suspended, nothing in this class may touch the audio
    /// session or restart the loop. Conversation mode (Phase 3) sets
    /// this: its spoken replies take the session over (a different
    /// category, no mixing), and the silent loop fighting back would
    /// break the playback. The two modes are time-shared instead.
    private(set) var suspended = false

    var isPlaying: Bool { player?.isPlaying == true }

    /// Pauses the silent loop and stops re-asserting the session
    /// until `resume()`. The player is kept so resuming is cheap.
    func suspend() {
        suspended = true
        player?.pause()
    }

    /// Clears the suspension; the caller re-runs `maintain()` (or the
    /// periodic display refresh does) to actually restart the loop.
    func resume() {
        suspended = false
    }

    func start() {
        guard !suspended else { return }
        guard player == nil else {
            maintain()
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let url = try Self.silentTrackURL()
            let audio = try AVAudioPlayer(contentsOf: url)
            audio.numberOfLoops = -1
            audio.volume = 0
            guard audio.play() else { return }
            player = audio
            observeInterruptions()
        } catch {
            // Keepalive is best-effort: the server still works in the
            // foreground, and the UI shows the honest state.
            player = nil
        }
    }

    /// Re-asserts the session category and playback. UI clip playback
    /// switches the shared session to .spokenAudio without .mixWithOthers;
    /// without this, the silent loop would start ducking other apps' audio.
    func maintain() {
        guard !suspended else { return }
        guard let player else {
            start()
            return
        }
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback || !session.categoryOptions.contains(.mixWithOthers) {
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setActive(true)
        }
        if !player.isPlaying { player.play() }
    }

    func stop() {
        // `suspended` is deliberately not cleared here: stop() can be
        // reached mid-conversation (server restart after a preset
        // edit, keepalive toggle), and clearing it would let the loop
        // restart over conversation playback. resume() is the only
        // way out of a suspension; if the server comes back while a
        // turn is still running, the turn's end resumes the loop.
        player?.stop()
        player = nil
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        if let routeObserver {
            NotificationCenter.default.removeObserver(routeObserver)
            self.routeObserver = nil
        }
    }

    /// If a phone call or Siri took the audio session, resume the silent
    /// loop when the interruption ends so the server stays reachable.
    private func observeInterruptions() {
        let center = NotificationCenter.default
        interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self,
                  let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            guard !self.suspended else { return }
            try? AVAudioSession.sharedInstance().setActive(true)
            if self.player?.isPlaying == false { self.player?.play() }
        }
        routeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, !self.suspended else { return }
            if self.player?.isPlaying == false { self.player?.play() }
        }
    }

    /// Ten seconds of digital silence (8 kHz, mono, 16-bit PCM) in the
    /// caches directory. Regenerated when missing; never user data.
    private static func silentTrackURL() throws -> URL {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = directory.appendingPathComponent("irodori-silence.wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let sampleRate = 8000
        let frames = sampleRate * 10
        var data = Data()
        func appendUInt16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func appendUInt32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let byteRate = UInt32(sampleRate * 2)
        let dataBytes = UInt32(frames * 2)
        data.append(contentsOf: "RIFF".utf8)
        appendUInt32(36 + dataBytes)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendUInt32(16)
        appendUInt16(1)          // PCM
        appendUInt16(1)          // mono
        appendUInt32(UInt32(sampleRate))
        appendUInt32(byteRate)
        appendUInt16(2)          // block align
        appendUInt16(16)         // bits per sample
        data.append(contentsOf: "data".utf8)
        appendUInt32(dataBytes)
        data.append(Data(count: Int(dataBytes)))
        try data.write(to: url, options: .atomic)
        return url
    }
}
#endif
