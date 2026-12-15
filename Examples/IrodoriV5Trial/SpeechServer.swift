import Foundation
import Network

/// Minimal HTTP text-to-speech server for the local network.
///
/// The server listens on several ports at once. Port 50022 keeps its
/// original meaning (Japanese synthesis with the settings selected in the
/// UI) so existing clients — the Atom gadget among them — keep working
/// unchanged. Port 50024 defaults to English (Kokoro). Ports from 50025 up
/// are user-registered presets (see ServerPreset). One request per
/// connection; synthesis is serialized through a gate shared by all ports
/// so the engines never run two jobs at once. Connections are tracked so
/// stop() tears everything down, and any connection left open for over two
/// minutes is cancelled.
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
                    self?.handle(connection, defaults: endpoint.defaults)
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

    private func handle(_ connection: NWConnection, defaults: ServerPortDefaults) {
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
        queue.asyncAfter(deadline: .now() + 120) { [weak self] in
            if self?.connections[id] != nil { connection.cancel() }
        }
        receive(connection, buffer: Data(), sentContinue: false, defaults: defaults)
    }

    private func receive(_ connection: NWConnection, buffer: Data, sentContinue: Bool, defaults: ServerPortDefaults) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch Self.parse(buffer) {
            case .request(let request):
                self.respond(connection, request: request, defaults: defaults)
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
                self.receive(connection, buffer: buffer, sentContinue: true, defaults: defaults)
                return
            }
            if error != nil || isComplete || buffer.count > Self.maxBodyBytes + 16_384 {
                self.send(connection, status: 400, contentType: "text/plain; charset=utf-8",
                          body: Data("bad request".utf8))
                return
            }
            self.receive(connection, buffer: buffer, sentContinue: sentContinue, defaults: defaults)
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

    private func respond(_ connection: NWConnection, request: Request, defaults: ServerPortDefaults) {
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
            portDefaults: defaults)
        onStatus("リクエストを受信しました。")
        let started = Date()
        Task { [weak self] in
            guard let self else { return }
            await self.gate.acquire()
            do {
                let wav = try await self.synthesize(synthesisRequest)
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

/// Serializes synthesis jobs: the engines are shared with the UI, and two
/// concurrent jobs would fight over the same model session. Owned by the
/// view model and passed to every SpeechServer instance, so a job started
/// before a preset-driven server restart still excludes jobs on the new
/// instance.
actor SynthesisGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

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
