import Foundation
import LlamaSwift

// MARK: - Model registry

/// How a registered model's chat prompt is assembled. Each model names
/// the format its own chat template expects; generation never guesses
/// from the file name.
enum LLMPromptFormat: Equatable {
    /// LiquidAI LFM3. The model's chat template defaults
    /// `enable_thinking` to true, and llama.cpp's C API cannot pass
    /// template variables, so the prompt is built by hand to match the
    /// template's output with thinking off: BOS token, <|im_start|>
    /// blocks, and an empty <think></think> block in front of every
    /// assistant turn (the template renders past turns that way when
    /// thinking is not preserved, and ends the generation prompt with
    /// the same empty block).
    case lfm3
}

/// One downloadable on-device LLM. Models are individual GGUF files,
/// fetched in-app exactly like the TTS model packs: Application
/// Support storage, per-model download/delete, disk probe at launch.
struct LLMModelInfo: Identifiable, Equatable {
    let id: String
    let displayName: String
    let detail: String
    let fileName: String
    let downloadURL: URL
    /// Exact size of the published file. A download counts as complete
    /// only when the file on disk has exactly this many bytes, which is
    /// also the restore-on-launch test (an interrupted download leaves
    /// a shorter file and is reported as not downloaded).
    let sizeBytes: Int64
    /// Context window created for this model. Conversation history is
    /// bounded well below this; the window is headroom, not a target.
    let contextTokens: Int32
    let promptFormat: LLMPromptFormat
}

/// The registered models. Adding a model later (the spec names
/// Qwen3-1.7B as the quality option) is one entry here plus, if its
/// template differs, one more LLMPromptFormat case; nothing else in
/// the app hard-codes a model.
enum LLMModelRegistry {
    static let all: [LLMModelInfo] = [
        LLMModelInfo(
            id: "lfm3-1.7b-qad-q4_0",
            displayName: "LFM3-1.7B（QAD Q4_0）",
            detail: "LiquidAI の 1.7B モデル。会話の既定です。Thinking はオフで使います。",
            fileName: "LFM3-1.7B-QAD-Q4_0.gguf",
            downloadURL: URL(string: "https://huggingface.co/LiquidAI/LFM3-1.7B-GGUF/resolve/main/LFM3-1.7B-QAD-Q4_0.gguf")!,
            sizeBytes: 1_049_615_680,
            contextTokens: 4096,
            promptFormat: .lfm3),
    ]

    static func info(id: String) -> LLMModelInfo? { all.first { $0.id == id } }
}

// MARK: - Download store

/// Byte-count progress for one LLM download, shaped like the TTS
/// store's progress so the model tab renders both the same way.
struct LLMDownloadProgress: Equatable {
    let receivedBytes: UInt64
    let totalBytes: UInt64
    var fraction: Double { totalBytes == 0 ? 0 : Double(receivedBytes) / Double(totalBytes) }
}

/// Owns the LLM files on disk and their downloads, mirroring the
/// Kokoro engine's arrangement: state is in-memory, so a launch-time
/// probe (`init`) re-derives it from what is actually on disk, and
/// nothing is ever downloaded implicitly.
@MainActor
final class LLMModelStore: ObservableObject {
    enum State: Equatable {
        case notDownloaded
        case downloading
        case ready
        case failed(String)
    }

    @Published private(set) var states: [String: State] = [:]
    /// Progress per model id, present only while that model downloads.
    @Published private(set) var progress: [String: LLMDownloadProgress] = [:]
    /// The model conversations use. Persisted; falls back to the first
    /// downloaded model when the saved choice is gone.
    @Published private(set) var selectedModelID: String?

    let directory: URL
    private var sessions: [String: LLMDownloadSession] = [:]
    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var cancelled: Set<String> = []

    init(directory: URL) {
        self.directory = directory
        for info in LLMModelRegistry.all {
            states[info.id] = isCompleteOnDisk(info) ? .ready : .notDownloaded
        }
        let saved = UserDefaults.standard.string(forKey: "llmSelectedModelID")
        selectedModelID = downloadedInfos.first { $0.id == saved }?.id
            ?? downloadedInfos.first?.id
    }

    func state(for info: LLMModelInfo) -> State { states[info.id] ?? .notDownloaded }

    func url(for info: LLMModelInfo) -> URL { directory.appendingPathComponent(info.fileName) }

    var downloadedInfos: [LLMModelInfo] {
        LLMModelRegistry.all.filter { state(for: $0) == .ready }
    }

    /// The selected model when its file is present; nil when no LLM
    /// has been downloaded yet.
    var selectedDownloadedInfo: LLMModelInfo? {
        downloadedInfos.first { $0.id == selectedModelID } ?? downloadedInfos.first
    }

    func select(_ info: LLMModelInfo) {
        guard state(for: info) == .ready else { return }
        selectedModelID = info.id
        UserDefaults.standard.set(info.id, forKey: "llmSelectedModelID")
    }

    private func isCompleteOnDisk(_ info: LLMModelInfo) -> Bool {
        let url = url(for: info)
        guard let size = try? FileManager.default
            .attributesOfItem(atPath: url.path)[.size] as? NSNumber else { return false }
        return size.int64Value == info.sizeBytes
    }

    func download(_ info: LLMModelInfo) {
        guard state(for: info) != .downloading, state(for: info) != .ready else { return }
        cancelled.remove(info.id)
        states[info.id] = .downloading
        progress[info.id] = LLMDownloadProgress(
            receivedBytes: 0, totalBytes: UInt64(info.sizeBytes))
        let session = LLMDownloadSession(destination: url(for: info), expectedBytes: info.sizeBytes)
        session.progressHandler = { [weak self] received, _ in
            Task { @MainActor in
                guard let self, self.state(for: info) == .downloading else { return }
                self.progress[info.id] = LLMDownloadProgress(
                    receivedBytes: UInt64(max(0, received)),
                    totalBytes: UInt64(info.sizeBytes))
            }
        }
        session.completionHandler = { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.sessions[info.id] = nil
                self.tasks[info.id] = nil
                self.progress[info.id] = nil
                switch result {
                case .success:
                    self.states[info.id] = .ready
                    if self.selectedModelID == nil { self.select(info) }
                case .failure(let error):
                    if self.cancelled.contains(info.id) {
                        self.cancelled.remove(info.id)
                        self.states[info.id] = .notDownloaded
                    } else {
                        self.states[info.id] = .failed(error.localizedDescription)
                    }
                }
            }
        }
        sessions[info.id] = session
        let task = session.urlSession.downloadTask(with: info.downloadURL)
        tasks[info.id] = task
        task.resume()
    }

    func cancelDownload(_ info: LLMModelInfo) {
        guard state(for: info) == .downloading else { return }
        cancelled.insert(info.id)
        tasks[info.id]?.cancel()
    }

    /// Removes the file. The caller unloads the model from the engine
    /// first when it is the loaded one.
    func delete(_ info: LLMModelInfo) {
        cancelDownload(info)
        try? FileManager.default.removeItem(at: url(for: info))
        states[info.id] = .notDownloaded
        progress[info.id] = nil
        if selectedModelID == info.id {
            selectedModelID = downloadedInfos.first?.id
            if let selectedModelID {
                UserDefaults.standard.set(selectedModelID, forKey: "llmSelectedModelID")
            } else {
                UserDefaults.standard.removeObject(forKey: "llmSelectedModelID")
            }
        }
    }
}

/// One in-flight LLM download. The delegate moves the finished file
/// into place synchronously (the system deletes the temporary file as
/// soon as the callback returns) and verifies its size, so a truncated
/// or substituted file never reaches the engine.
private final class LLMDownloadSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private(set) var urlSession: URLSession!
    private let destination: URL
    private let expectedBytes: Int64
    var progressHandler: @Sendable (Int64, Int64) -> Void = { _, _ in }
    var completionHandler: @Sendable (Result<Void, Error>) -> Void = { _ in }
    private var finished = false
    private let lock = NSLock()

    init(destination: URL, expectedBytes: Int64) {
        self.destination = destination
        self.expectedBytes = expectedBytes
        super.init()
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForResource = 60 * 60
        // URLSession retains its delegate; the store retains this
        // object until the download finishes, and finish() invalidates
        // the session, which releases the delegate.
        urlSession = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        finished = true
        completionHandler(result)
        urlSession.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        progressHandler(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            let files = FileManager.default
            try files.createDirectory(at: destination.deletingLastPathComponent(),
                                      withIntermediateDirectories: true)
            if files.fileExists(atPath: destination.path) {
                try files.removeItem(at: destination)
            }
            try files.moveItem(at: location, to: destination)
            let size = try files.attributesOfItem(atPath: destination.path)[.size] as? NSNumber
            guard size?.int64Value == expectedBytes else {
                try? files.removeItem(at: destination)
                throw LLMStoreError.sizeMismatch(expected: expectedBytes, actual: size?.int64Value ?? -1)
            }
            // A gigabyte of model weights is not user data; keep it
            // out of iCloud backups like the TTS packs are.
            var placed = destination
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? placed.setResourceValues(values)
            finish(.success(()))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }
}

enum LLMStoreError: Error, LocalizedError {
    case sizeMismatch(expected: Int64, actual: Int64)

    var errorDescription: String? {
        switch self {
        case let .sizeMismatch(expected, actual):
            return "ダウンロードしたファイルのサイズが一致しませんでした（予期 \(expected) バイト、実際 \(actual) バイト）。削除してやり直してください。"
        }
    }
}

// MARK: - Engine

struct LLMChatMessage: Sendable {
    enum Role: Sendable { case system, user, assistant }
    let role: Role
    let content: String
}

enum LlamaEngineError: Error, LocalizedError {
    case notLoaded
    case loadFailed(String)
    case promptTooLong
    case decodeFailed

    var errorDescription: String? {
        switch self {
        case .notLoaded: return "LLM モデルが読み込まれていません。"
        case .loadFailed(let detail): return "LLM モデルを読み込めませんでした: \(detail)"
        case .promptTooLong: return "会話が長くなりすぎました。新しい会話を始めてください。"
        case .decodeFailed: return "LLM の推論に失敗しました。"
        }
    }
}

/// Serialized llama.cpp inference for one loaded GGUF model.
///
/// Every turn re-tokenizes the whole (bounded) conversation and
/// decodes from an empty memory: at a 4K window this costs a fraction
/// of a second of prompt processing and removes an entire class of
/// KV-cache bookkeeping bugs. Prompt-cache reuse across turns is a
/// later optimization, not a Step 1 requirement.
actor LlamaEngine {
    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private var vocab: OpaquePointer?
    private var batch: OpaquePointer?
    private(set) var loadedModelID: String?
    private var contextTokens: Int32 = 0
    private var backendReady = false
    /// Bytes of partially decoded UTF-8 carried between tokens.
    private var pendingPieces: [CChar] = []

    func load(info: LLMModelInfo, fileURL: URL) throws {
        if loadedModelID == info.id, model != nil { return }
        unload()
        if !backendReady {
            llama_backend_init()
            backendReady = true
        }
        var modelParams = llama_model_default_params()
        #if targetEnvironment(simulator)
        // The upstream XCFramework ships no simulator slice, so this
        // path is never expected to link; keep the guard for parity
        // with upstream's example anyway.
        modelParams.n_gpu_layers = 0
        #endif
        guard let loadedModel = llama_model_load_from_file(fileURL.path, modelParams) else {
            throw LlamaEngineError.loadFailed("ファイルを開けませんでした（\(info.fileName)）")
        }
        var ctxParams = llama_context_default_params()
        ctxParams.n_ctx = UInt32(info.contextTokens)
        // The whole prompt goes in as one batch; the default n_batch
        // (2048) is smaller than the window and would reject long
        // conversations outright.
        ctxParams.n_batch = UInt32(info.contextTokens)
        let threads = Int32(max(1, min(8, ProcessInfo.processInfo.processorCount - 2)))
        ctxParams.n_threads = threads
        ctxParams.n_threads_batch = threads
        guard let ctx = llama_init_from_model(loadedModel, ctxParams) else {
            llama_model_free(loadedModel)
            throw LlamaEngineError.loadFailed("推論コンテキストを作成できませんでした")
        }
        guard let createdBatch = llama_batch_ext_init(ctx) else {
            llama_free(ctx)
            llama_model_free(loadedModel)
            throw LlamaEngineError.loadFailed("推論バッチを作成できませんでした")
        }
        model = loadedModel
        context = ctx
        vocab = llama_model_get_vocab(loadedModel)
        batch = createdBatch
        loadedModelID = info.id
        contextTokens = info.contextTokens
    }

    func unload() {
        if let batch { llama_batch_ext_free(batch) }
        batch = nil
        if let context { llama_free(context) }
        context = nil
        if let model { llama_model_free(model) }
        model = nil
        vocab = nil
        loadedModelID = nil
        contextTokens = 0
        pendingPieces.removeAll()
    }

    /// Unloads only when the given model is the loaded one (model-tab
    /// deletion path).
    func unload(modelID: String) {
        if loadedModelID == modelID { unload() }
    }

    /// Generates one assistant reply, streaming text pieces to
    /// `onToken` as they decode. Returns the full reply text.
    func generate(messages: [LLMChatMessage], format: LLMPromptFormat,
                  maxTokens: Int = 512,
                  onToken: @escaping @Sendable (String) -> Void) async throws -> String {
        guard let context, let vocab, let batch else { throw LlamaEngineError.notLoaded }

        // Trim from the front (everything after the system message)
        // until the prompt fits the window with room to reply, and so
        // the history starts with a user turn. Messages are dropped
        // one at a time, not in assumed user/assistant pairs: a failed
        // turn can leave two user messages in a row, and the caller's
        // own cap can leave an assistant message first.
        var trimmed = messages
        var tokens = tokenize(Self.prompt(for: trimmed, format: format))
        while trimmed.count > 2,
              tokens.count + 64 > Int(contextTokens) || trimmed[1].role != .user {
            trimmed.remove(at: 1)
            tokens = tokenize(Self.prompt(for: trimmed, format: format))
        }
        guard tokens.count + 64 <= Int(contextTokens) else {
            throw LlamaEngineError.promptTooLong
        }
        // Never generate past the end of the window.
        let budget = min(maxTokens, Int(contextTokens) - tokens.count)

        var samplerParams = llama_sampler_chain_default_params()
        samplerParams.no_perf = true
        guard let sampler = llama_sampler_chain_init(samplerParams) else {
            throw LlamaEngineError.decodeFailed
        }
        defer { llama_sampler_free(sampler) }
        // LiquidAI's recommended sampling for LFM3 (temperature 0.1 in
        // the model card is tuned for benchmark-style answers; 0.3
        // keeps short spoken replies from collapsing to one phrasing).
        llama_sampler_chain_add(sampler, llama_sampler_init_penalties(
            llama_vocab_n_tokens(vocab), 64, 1.1, 0.0, 0.0))
        llama_sampler_chain_add(sampler, llama_sampler_init_top_k(50))
        llama_sampler_chain_add(sampler, llama_sampler_init_temp(0.3))
        llama_sampler_chain_add(sampler, llama_sampler_init_dist(UInt32.random(in: 0...UInt32.max)))

        llama_memory_clear(llama_get_memory(context), true)
        llama_batch_ext_clear(batch)
        for (index, token) in tokens.enumerated() {
            let entry = llama_batch_ext_add_token(batch, 0, token)
            guard entry >= 0 else { throw LlamaEngineError.decodeFailed }
            var pos = llama_pos(index)
            llama_batch_ext_set_pos(batch, entry, &pos)
            llama_batch_ext_set_output_logits(batch, entry, index == tokens.count - 1)
        }
        guard llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else {
            throw LlamaEngineError.decodeFailed
        }

        pendingPieces.removeAll()
        var produced = ""
        var position = tokens.count
        var generated = 0
        while generated < budget {
            if Task.isCancelled { break }
            // llama_sampler_sample also accepts the token (its header
            // shows the accept inside the equivalent manual steps);
            // accepting again would double-count the repetition
            // penalty window.
            let next = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, next) { break }
            pendingPieces.append(contentsOf: tokenToPiece(next))
            if let chunk = takeValidUTF8() {
                produced += chunk
                onToken(chunk)
            }
            llama_batch_ext_clear(batch)
            let entry = llama_batch_ext_add_token(batch, 0, next)
            guard entry >= 0 else { throw LlamaEngineError.decodeFailed }
            var pos = llama_pos(position)
            llama_batch_ext_set_pos(batch, entry, &pos)
            llama_batch_ext_set_output_logits(batch, entry, true)
            guard llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else {
                throw LlamaEngineError.decodeFailed
            }
            position += 1
            generated += 1
        }
        if !pendingPieces.isEmpty {
            let tail = String(cString: pendingPieces + [0])
            pendingPieces.removeAll()
            if !tail.isEmpty {
                produced += tail
                onToken(tail)
            }
        }
        return produced
    }

    // MARK: Prompt construction

    static func prompt(for messages: [LLMChatMessage], format: LLMPromptFormat) -> String {
        switch format {
        case .lfm3: return lfm3Prompt(messages)
        }
    }

    /// Byte-for-byte what LFM3's chat template emits for text-only
    /// messages with enable_thinking=false and no tools: BOS, then
    /// <|im_start|> blocks; past assistant turns carry an empty think
    /// block, and the generation prompt ends with one.
    private static func lfm3Prompt(_ messages: [LLMChatMessage]) -> String {
        var prompt = "<|startoftext|>"
        for message in messages {
            switch message.role {
            case .system:
                if !message.content.isEmpty {
                    prompt += "<|im_start|>system\n\(message.content)<|im_end|>\n"
                }
            case .user:
                prompt += "<|im_start|>user\n\(message.content)<|im_end|>\n"
            case .assistant:
                prompt += "<|im_start|>assistant\n<think></think>\(strippingThink(message.content))<|im_end|>\n"
            }
        }
        prompt += "<|im_start|>assistant\n<think></think>"
        return prompt
    }

    /// The displayable part of a reply: everything after the last
    /// </think>. While a think block is still open (streaming), the
    /// displayable part is empty. Used for bubbles, speech and the
    /// history fed back to the model, so a stray think block from the
    /// model can never leak into any of them.
    static func strippingThink(_ text: String) -> String {
        if let range = text.range(of: "</think>", options: .backwards) {
            return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lead = text.drop(while: { $0.isWhitespace })
        return lead.hasPrefix("<think>") ? "" : text
    }

    // MARK: Token helpers

    private func tokenize(_ text: String) -> [llama_token] {
        guard let vocab else { return [] }
        let utf8Count = text.utf8.count
        let capacity = utf8Count + 16
        let buffer = UnsafeMutablePointer<llama_token>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        // parse_special so the chat markers in the hand-built prompt
        // (<|startoftext|>, <|im_start|>, <|im_end|>) become the special
        // tokens the template intends; add_special off because the
        // prompt already starts with the BOS token's text.
        let count = llama_tokenize(vocab, text, Int32(utf8Count), buffer,
                                    Int32(capacity), false, true)
        guard count > 0 else { return [] }
        return (0..<Int(count)).map { buffer[$0] }
    }

    /// The raw bytes of one token's piece (no NUL terminator). Follows
    /// upstream's two-pass sizing for pieces longer than the scratch
    /// buffer.
    private func tokenToPiece(_ token: llama_token) -> [CChar] {
        guard let vocab else { return [] }
        let scratch = UnsafeMutablePointer<CChar>.allocate(capacity: 32)
        scratch.initialize(repeating: 0, count: 32)
        defer { scratch.deallocate() }
        let written = llama_token_to_piece(vocab, token, scratch, 32, 0, false)
        if written >= 0 {
            return Array(UnsafeBufferPointer(start: scratch, count: Int(written)))
        }
        let needed = Int(-written)
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: needed)
        buffer.initialize(repeating: 0, count: needed)
        defer { buffer.deallocate() }
        let retry = llama_token_to_piece(vocab, token, buffer, Int32(needed), 0, false)
        guard retry >= 0 else { return [] }
        return Array(UnsafeBufferPointer(start: buffer, count: Int(retry)))
    }

    /// Emits the longest decodable prefix of the pending piece bytes,
    /// holding back an incomplete trailing UTF-8 sequence for the next
    /// token (the same approach as upstream's Swift example).
    private func takeValidUTF8() -> String? {
        guard !pendingPieces.isEmpty else { return nil }
        if let string = String(validatingUTF8: pendingPieces + [0]) {
            pendingPieces.removeAll()
            return string
        }
        for cut in (0..<pendingPieces.count).reversed() where cut > 0 {
            if let string = String(validatingUTF8: Array(pendingPieces.prefix(cut)) + [0]) {
                pendingPieces.removeFirst(cut)
                return string
            }
        }
        if pendingPieces.count > 16 {
            // Bytes that can never complete a sequence; drop one and
            // continue rather than stalling the stream.
            pendingPieces.removeFirst()
        }
        return nil
    }
}
