import Foundation
import Network

/// A synthesis job that produced no result within the server's time
/// budget. Surfaced as HTTP 500 instead of leaving the caller hanging
/// until the connection itself times out.
struct ServerSynthesisTimeoutError: Error, LocalizedError {
    var errorDescription: String? {
        "合成が時間内に終わりませんでした。エンジンが応答していない可能性があります。"
    }
}

/// An earlier job is still running past its timeout. The engines are
/// serial, so a new job could only queue behind a job that may never
/// finish; failing fast (and saying why) beats another silent wait. If
/// the stuck job ever completes, requests succeed again on their own.
struct ServerEngineBusyError: Error, LocalizedError {
    var errorDescription: String? {
        "前の合成が終わっていません。エンジンが止まっている場合は、アプリを再起動してください。"
    }
}

/// Minimal HTTP text-to-speech server for the local network.
///
/// The server listens on several ports at once. Port 50022 keeps its
/// original meaning (Japanese synthesis with the settings selected in the
/// UI) so existing clients — the Atom gadget among them — keep working
/// unchanged. Port 50024 defaults to English (Kokoro). Ports from 50025 up
/// are user-registered presets (see ServerPreset). One request per
/// connection; synthesis is serialized through a gate shared by all ports
/// so the engines never run two jobs at once. Connections are tracked so
/// stop() tears everything down, and any connection left open for over
/// three minutes is cancelled.
///
/// Routes (on every port):
///   GET  /health            -> 200 "ok"
///   POST /v1/audio/speech   -> JSON {"input": "text", ...} (speech.cpp shape)
///   POST /tts               -> JSON {"text": "text", ...}
/// Both POST routes answer with the synthesized WAV (audio/wav). The POST
/// bodies may carry optional "voice", "seed", "style" and "lang" fields
/// that override the port's defaults; see ServerSynthesisRequest for the
/// resolution and strictness rules.
final class SpeechServer {
    static let port: NWEndpoint.Port = 50022
    static let englishPort: NWEndpoint.Port = 50024
    static let serviceType = "_irodori._tcp"
    static let maxBodyBytes = 65_536
    /// Hard budget for one synthesis job. A healthy job — even a cold
    /// session load plus a long multi-segment text — finishes well inside
    /// this; a job that exceeds it is stuck, not slow, and the caller is
    /// told so instead of waiting forever.
    static let synthesisTimeoutSeconds: Double = 60

    /// One listening port plus the defaults it contributes to resolution.
    struct Endpoint {
        let port: NWEndpoint.Port
        let defaults: ServerPortDefaults
        /// The 50022 listener: its failure stops the whole server, matching
        /// the original single-port behaviour. Other listeners only warn.
        let isPrimary: Bool
    }

    private let endpoints: [Endpoint]
    private let synthesize: @Sendable (ServerSynthesisRequest) async throws -> Data
    private let onStatus: @Sendable (String) -> Void
    private let onFailure: @Sendable (String) -> Void
    private let onWarning: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "irodori.speech-server")
    private let gate: SynthesisGate
    private var listeners: [NWListener] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init(endpoints: [Endpoint],
         gate: SynthesisGate,
         synthesize: @escaping @Sendable (ServerSynthesisRequest) async throws -> Data,
         onStatus: @escaping @Sendable (String) -> Void,
         onFailure: @escaping @Sendable (String) -> Void,
         onWarning: @escaping @Sendable (String) -> Void) {
        self.endpoints = endpoints
        self.gate = gate
        self.synthesize = synthesize
        self.onStatus = onStatus
        self.onFailure = onFailure
        self.onWarning = onWarning
    }

    func start() {
        guard listeners.isEmpty else { return }
        for endpoint in endpoints {
            do {
                let parameters = NWParameters.tcp
                parameters.allowLocalEndpointReuse = true
                let listener = try NWListener(using: parameters, on: endpoint.port)
                if endpoint.isPrimary {
                    listener.service = NWListener.Service(type: Self.serviceType)
                }
                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        if endpoint.isPrimary { self?.onStatus("サーバーを開始しました。") }
                    case .waiting(let error), .failed(let error):
                        if endpoint.isPrimary {
                            self?.onFailure("サーバーを開始できませんでした: \(error.localizedDescription)")
                        } else {
                            self?.onWarning("ポート \(endpoint.port.rawValue) を開始できませんでした: \(error.localizedDescription)")
                        }
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    self?.handle(connection, defaults: endpoint.defaults, port: Int(endpoint.port.rawValue))
                }
                listener.start(queue: queue)
                listeners.append(listener)
            } catch {
                if endpoint.isPrimary {
                    onFailure("サーバーを開始できませんでした: \(error.localizedDescription)")
                } else {
                    onWarning("ポート \(endpoint.port.rawValue) を開始できませんでした: \(error.localizedDescription)")
                }
            }
        }
    }

    func stop() {
        for listener in listeners { listener.cancel() }
        listeners.removeAll()
        // `connections` is only touched on `queue` (handle, state handlers,
        // timeouts), so its teardown must run there too.
        queue.async { [self] in
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
        }
    }

    // MARK: - Connection handling

    private func handle(_ connection: NWConnection, defaults: ServerPortDefaults, port: Int) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.connections[id] = nil
            default:
                break
            }
        }
        connection.start(queue: queue)
        // A client that connects and never finishes its request must not
        // hold the connection (or a gate slot) forever.
        queue.asyncAfter(deadline: .now() + 180) { [weak self] in
            if self?.connections[id] != nil { connection.cancel() }
        }
        receive(connection, buffer: Data(), sentContinue: false, defaults: defaults, port: port)
    }

    private func receive(_ connection: NWConnection, buffer: Data, sentContinue: Bool, defaults: ServerPortDefaults, port: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch Self.parse(buffer) {
            case .request(let request):
                self.respond(connection, request: request, defaults: defaults, port: port)
                return
            case .invalid:
                self.send(connection, status: 400, contentType: "text/plain; charset=utf-8",
                          body: Data("bad request".utf8))
                return
            case .incomplete:
                break
            }
            if !sentContinue, Self.expectsContinue(buffer) {
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
                                completion: .idempotent)
                self.receive(connection, buffer: buffer, sentContinue: true, defaults: defaults, port: port)
                return
            }
            if error != nil || isComplete || buffer.count > Self.maxBodyBytes + 16_384 {
                self.send(connection, status: 400, contentType: "text/plain; charset=utf-8",
                          body: Data("bad request".utf8))
                return
            }
            self.receive(connection, buffer: buffer, sentContinue: sentContinue, defaults: defaults, port: port)
        }
    }

    private struct Request {
        let method: String
        let path: String
        let body: Data
    }

    private enum ParseResult {
        case incomplete
        case invalid
        case request(Request)
    }

    /// Parses one request once the headers and the full Content-Length body
    /// have arrived. A negative or oversized Content-Length is invalid, not
    /// merely incomplete.
    private static func parse(_ buffer: Data) -> ParseResult {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let range = buffer.range(of: separator) else {
            return buffer.count > 16_384 ? .invalid : .incomplete
        }
        let headerData = buffer.subdata(in: 0..<range.lowerBound)
        guard let header = String(data: headerData, encoding: .utf8) else { return .invalid }
        let lines = header.components(separatedBy: "\r\n")
        guard let first = lines.first else { return .invalid }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return .invalid }
        var contentLength = 0
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1)
            if pair.count == 2, pair[0].lowercased().trimmingCharacters(in: .whitespaces) == "content-length" {
                guard let value = Int(pair[1].trimmingCharacters(in: .whitespaces)),
                      value >= 0, value <= maxBodyBytes else { return .invalid }
                contentLength = value
            }
            if pair.count == 2, pair[0].lowercased().trimmingCharacters(in: .whitespaces) == "transfer-encoding",
               pair[1].lowercased().contains("chunked") {
                return .invalid
            }
        }
        let bodyStart = range.upperBound
        guard buffer.count - bodyStart >= contentLength else { return .incomplete }
        let body = buffer.subdata(in: bodyStart..<(bodyStart + contentLength))
        let path = String(parts[1]).split(separator: "?").first.map(String.init) ?? String(parts[1])
        return .request(Request(method: String(parts[0]), path: path, body: body))
    }

    private static func expectsContinue(_ buffer: Data) -> Bool {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let range = buffer.range(of: separator),
              let header = String(data: buffer.subdata(in: 0..<range.lowerBound), encoding: .utf8)
        else { return false }
        return header.lowercased().contains("expect: 100-continue")
    }

    private func respond(_ connection: NWConnection, request: Request, defaults: ServerPortDefaults, port: Int) {
        if request.method == "GET", request.path == "/health" {
            send(connection, status: 200, contentType: "text/plain; charset=utf-8", body: Data("ok\n".utf8))
            return
        }
        guard request.method == "POST", request.path == "/v1/audio/speech" || request.path == "/tts" else {
            send(connection, status: 404, contentType: "text/plain; charset=utf-8", body: Data("not found".utf8))
            return
        }
        let key = request.path == "/tts" ? "text" : "input"
        guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let text = object[key] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            send(connection, status: 400, contentType: "text/plain; charset=utf-8",
                 body: Data("missing text".utf8))
            return
        }
        // Optional override fields. Unknown extra keys (e.g. the "model" key
        // speech.cpp clients send) are ignored, as before.
        var seed: UInt32?
        if let rawSeed = object["seed"], !(rawSeed is NSNull) {
            var parsed: UInt32?
            if let number = rawSeed as? NSNumber {
                // JSON booleans arrive as NSNumber with objCType "c", and a
                // fractional number must not silently truncate to an int.
                if String(cString: number.objCType) != "c",
                   number.doubleValue.truncatingRemainder(dividingBy: 1) == 0 {
                    parsed = UInt32(exactly: number.int64Value)
                }
            } else if let string = rawSeed as? String {
                parsed = UInt32(string.trimmingCharacters(in: .whitespaces))
            }
            guard let parsed else {
                send(connection, status: 400, contentType: "text/plain; charset=utf-8",
                     body: Data("invalid seed".utf8))
                return
            }
            seed = parsed
        }
        var lang: String?
        if let rawLang = object["lang"] as? String {
            let value = rawLang.trimmingCharacters(in: .whitespaces).lowercased()
            guard value == "ja" || value == "en" else {
                send(connection, status: 400, contentType: "text/plain; charset=utf-8",
                     body: Data("invalid lang".utf8))
                return
            }
            lang = value
        }
        let voice = (object["voice"] as? String)?.trimmingCharacters(in: .whitespaces)
        let style = (object["style"] as? String)?.trimmingCharacters(in: .whitespaces)
        let synthesisRequest = ServerSynthesisRequest(
            text: text,
            voice: voice?.isEmpty == true ? nil : voice,
            seed: seed,
            style: style?.isEmpty == true ? nil : style,
            lang: lang,
            strictVoice: request.path == "/tts",
            portDefaults: defaults,
            port: port)
        onStatus("リクエストを受信しました。")
        let started = Date()
        Task { [weak self] in
            guard let self else { return }
            await self.gate.acquire()
            do {
                let wav = try await self.synthesizeWithTimeout(synthesisRequest)
                await self.gate.release()
                let seconds = Date().timeIntervalSince(started)
                self.onStatus(String(format: "音声を返しました（%.1f秒）。", seconds))
                self.send(connection, status: 200, contentType: "audio/wav", body: wav)
            } catch let error as ServerRequestError {
                await self.gate.release()
                self.onStatus("合成に失敗しました: \(error.localizedDescription)")
                self.send(connection, status: 400, contentType: "text/plain; charset=utf-8",
                          body: Data(error.localizedDescription.utf8))
            } catch {
                await self.gate.release()
                self.onStatus("合成に失敗しました: \(error.localizedDescription)")
                self.send(connection, status: 500, contentType: "text/plain; charset=utf-8",
                          body: Data(error.localizedDescription.utf8))
            }
        }
    }

    // MARK: - Synthesis with a time budget

    /// Runs one synthesis job with a hard time budget. The engines are
    /// serial actors shared with the UI: if a job ever stalls inside one
    /// (a stuck Core ML prediction, for instance), every later job would
    /// queue behind it and callers would wait forever with no response at
    /// all — the failure mode this guards against. On timeout the caller
    /// gets a 500, the underlying job is cancelled (the engines observe
    /// cancellation between stages, so a stall between stages unwinds),
    /// and while that job is still outstanding, later requests fail fast
    /// with `ServerEngineBusyError` instead of silently queueing. When
    /// the stuck job eventually finishes or unwinds, normal service
    /// resumes on its own; only a job stuck inside a single prediction
    /// needs an app restart, which the error message says.
    private func synthesizeWithTimeout(_ request: ServerSynthesisRequest) async throws -> Data {
        // The outstanding-job count lives in the shared gate, not here:
        // preset edits create a new SpeechServer around the same gate, and
        // a job stuck in the engine must keep blocking new work across
        // that restart just as the gate's serialization does.
        guard await gate.tryBeginJob() else { throw ServerEngineBusyError() }

        let synthesize = self.synthesize
        let gate = self.gate
        return try await withCheckedThrowingContinuation { continuation in
            let race = ResumeRace()
            let work = Task {
                let result: Result<Data, Error>
                do { result = .success(try await synthesize(request)) }
                catch { result = .failure(error) }
                await gate.endJob()
                race.run { continuation.resume(with: result) }
            }
            Task {
                try? await Task.sleep(for: .seconds(Self.synthesisTimeoutSeconds))
                race.run {
                    work.cancel()
                    continuation.resume(throwing: ServerSynthesisTimeoutError())
                }
            }
        }
    }

    private func send(_ connection: NWConnection, status: Int, contentType: String, body: Data) {
        let reason = [200: "OK", 400: "Bad Request", 404: "Not Found", 500: "Internal Server Error"][status] ?? "OK"
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Wi-Fi address

    /// The phone's IPv4 address on Wi-Fi (en0), for display in the UI.
    static func wifiAddress() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var result: String?
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard let address = interface.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  String(cString: interface.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(address, socklen_t(address.pointee.sa_len),
                        &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            result = String(cString: host)
        }
        return result
    }
}

/// Lets exactly one of two racing closures run (used to resume a
/// continuation from whichever of a job and its timeout finishes first).
private final class ResumeRace: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func run(_ action: () -> Void) {
        lock.lock()
        if claimed {
            lock.unlock()
            return
        }
        claimed = true
        lock.unlock()
        action()
    }
}

/// Serializes synthesis jobs: the engines are shared with the UI, and two
/// concurrent jobs would fight over the same model session. Owned by the
/// view model and passed to every SpeechServer instance, so a job started
/// before a preset-driven server restart still excludes jobs on the new
/// instance.
actor SynthesisGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Jobs currently inside the engines, including ones that already
    /// timed out for their caller. Kept here — rather than on a server
    /// instance — so the count survives the preset-driven server restarts
    /// that replace SpeechServer around this shared gate.
    private var outstandingJobs = 0

    /// Claims the single engine slot for a timed job. Returns false when
    /// an earlier job is still outstanding (possibly stuck), so the new
    /// caller can fail fast instead of queueing behind it silently.
    func tryBeginJob() -> Bool {
        guard outstandingJobs == 0 else { return false }
        outstandingJobs += 1
        return true
    }

    func endJob() {
        outstandingJobs = max(0, outstandingJobs - 1)
    }

    func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
