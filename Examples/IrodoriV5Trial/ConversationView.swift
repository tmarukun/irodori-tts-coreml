import AVFoundation
import SwiftUI

#if os(macOS)
private let convCanvas = Color(nsColor: .windowBackgroundColor)
private let convPanel = Color.primary.opacity(0.055)
#else
private let convCanvas = Color(uiColor: .systemGroupedBackground)
private let convPanel = Color(uiColor: .secondarySystemGroupedBackground)
#endif
private let convIndigo = Color(red: 0.29, green: 0.26, blue: 0.66)

/// The conversation tab (Phase 3, Step 1): typed messages are answered
/// by the on-device LLM and spoken sentence by sentence in the
/// reference voice. The capsule bar follows the approved mock — mode
/// on the left, status in the center, a small mic button on the
/// right. In this step the mic button and the voice modes are inert
/// placeholders for Step 2 (ASR); only the text path works, and the
/// bar says so.
struct ConversationView: View {
    @ObservedObject var model: TrialViewModel
    @ObservedObject var controller: ConversationController
    var onOpenModels: () -> Void
    @State private var input = ""
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if controller.messages.isEmpty {
                            emptyState
                        }
                        ForEach(controller.messages) { message in
                            bubble(message).id(message.id)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
                .onChange(of: controller.messages) { _, messages in
                    guard let last = messages.last else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            if let notice = controller.notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            }
            if model.llmStore.selectedDownloadedInfo == nil {
                HStack(spacing: 10) {
                    Text("LLM モデルが未ダウンロードです。")
                        .font(.caption)
                    Spacer()
                    Button("モデルタブへ") { onOpenModels() }
                        .font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(convPanel)
            }
            inputRow
            capsuleBar
        }
        .background(convCanvas)
        .navigationTitle("")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    controller.clearConversation()
                } label: {
                    Label("会話を消去", systemImage: "trash")
                }
                .disabled(controller.messages.isEmpty || controller.phase != .idle)
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("端末内の LLM が返事をします。文章を書いて送ってください。")
                .font(.subheadline)
            Text("返事は参照音声の声で、文ごとに読み上げます。音声入力は次のステップで対応します。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(convPanel, in: RoundedRectangle(cornerRadius: 17))
    }

    private func bubble(_ message: ConversationController.Message) -> some View {
        HStack(alignment: .bottom, spacing: 0) {
            if message.role == .user { Spacer(minLength: 52) }
            Text(message.text.isEmpty ? "考え中…" : message.text)
                .font(.body)
                .foregroundStyle(message.role == .user ? .white : .primary)
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(
                    message.role == .user
                        ? (colorScheme == .dark
                            ? Color(red: 0.45, green: 0.42, blue: 0.95)
                            : convIndigo)
                        : convPanel,
                    in: RoundedRectangle(cornerRadius: 17))
            if message.role == .assistant { Spacer(minLength: 52) }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
    }

    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("メッセージを入力", text: $input, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .disabled(controller.phase != .idle)
            Button {
                let text = input
                input = ""
                controller.send(text)
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28))
            }
            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      || controller.phase != .idle)
            .accessibilityLabel("送信")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    /// The mock's single capsule bar. Left: input mode (voice modes
    /// arrive in Step 2; the only working mode now is text). Center:
    /// status, which doubles as the stop control while a reply is
    /// being made or spoken. Right: the mic button, present but inert
    /// until ASR lands.
    private var capsuleBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Image(systemName: "keyboard")
                Text("テキスト")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(minWidth: 62, alignment: .leading)
            Button {
                controller.stop()
            } label: {
                HStack(spacing: 6) {
                    Text(statusText)
                        .font(.subheadline.weight(.semibold))
                    if controller.phase != .idle {
                        Image(systemName: "stop.circle")
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(controller.phase == .idle)
            .accessibilityLabel(controller.phase == .idle ? "状態" : "停止")
            Image(systemName: "mic.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Color.secondary.opacity(0.45), in: Circle())
                .accessibilityLabel("音声入力は次のステップで対応します")
        }
        .padding(.horizontal, 14)
        .frame(height: 52)
        .background(convPanel, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.07)))
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var statusText: String {
        if model.llmStore.selectedDownloadedInfo == nil { return "モデル未DL" }
        switch controller.phase {
        case .idle: return "待機中"
        case .generating: return "生成中…"
        case .speaking: return "読み上げ中"
        }
    }
}

// MARK: - Controller

/// Runs one conversation: text in, LLM reply streamed into bubbles,
/// reply spoken sentence by sentence through the existing Irodori
/// engine (wired in by TrialViewModel, which owns the engine, the
/// selected reference voice and the server keepalive coordination).
@MainActor
final class ConversationController: ObservableObject {
    struct Message: Identifiable, Equatable {
        enum Role { case user, assistant }
        let id: UUID
        let role: Role
        var text: String

        init(id: UUID = UUID(), role: Role, text: String) {
            self.id = id
            self.role = role
            self.text = text
        }
    }

    enum Phase: Equatable { case idle, generating, speaking }

    @Published private(set) var messages: [Message] = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var notice: String?

    private let store: LLMModelStore
    private let engine: LlamaEngine
    private let systemPrompt: @MainActor () -> String
    private let speechAvailable: @MainActor () -> Bool
    private let synthesizeSpeech: (String) async throws -> URL
    private let onActivityChange: @MainActor (Bool) -> Void

    private var runID: UUID?
    private var generationTask: Task<Void, Never>?
    private var engineTask: Task<Void, Never>?
    private var speechTask: Task<Void, Never>?
    private var speechContinuation: AsyncStream<String>.Continuation?
    private var speechStreamEnded = false
    private var generationEnded = false
    private var playQueue: [URL] = []
    private var createdFiles: [URL] = []
    private var player: AVAudioPlayer?
    private let speechDelegate = ConversationSpeechDelegate()
    private var speechFailureReported = false

    init(store: LLMModelStore, engine: LlamaEngine,
         systemPrompt: @escaping @MainActor () -> String,
         speechAvailable: @escaping @MainActor () -> Bool,
         synthesizeSpeech: @escaping (String) async throws -> URL,
         onActivityChange: @escaping @MainActor (Bool) -> Void) {
        self.store = store
        self.engine = engine
        self.systemPrompt = systemPrompt
        self.speechAvailable = speechAvailable
        self.synthesizeSpeech = synthesizeSpeech
        self.onActivityChange = onActivityChange
        speechDelegate.onFinish = { [weak self] in
            Task { @MainActor in self?.playbackFinished() }
        }
    }

    // MARK: Sending

    func send(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, phase == .idle else { return }
        notice = nil
        guard let info = store.selectedDownloadedInfo else {
            notice = "LLM モデルが未ダウンロードです。モデルタブからダウンロードしてください。"
            return
        }
        let id = UUID()
        runID = id
        speechFailureReported = false
        generationEnded = false
        speechStreamEnded = false
        messages.append(Message(role: .user, text: text))
        let assistantID = UUID()
        messages.append(Message(id: assistantID, role: .assistant, text: ""))
        phase = .generating
        onActivityChange(true)
        startSpeechPipeline(runID: id)
        generationTask = Task { [weak self] in
            await self?.runGeneration(info: info, assistantID: assistantID, runID: id)
        }
    }

    func stop() {
        guard phase != .idle else { return }
        runID = nil
        generationTask?.cancel()
        generationTask = nil
        engineTask?.cancel()
        engineTask = nil
        speechContinuation?.finish()
        speechContinuation = nil
        speechTask?.cancel()
        speechTask = nil
        player?.stop()
        player = nil
        playQueue.removeAll()
        cleanupFiles()
        phase = .idle
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        onActivityChange(false)
    }

    func clearConversation() {
        guard phase == .idle else { return }
        messages.removeAll()
        notice = nil
    }

    // MARK: Generation

    /// Generation runs in its own task and streams pieces through an
    /// AsyncThrowingStream, which the loop below consumes in order.
    /// (Feeding the UI from per-token main-actor tasks would neither
    /// compile cleanly under @Sendable nor guarantee the last pieces
    /// land before the run wraps up.)
    private func runGeneration(info: LLMModelInfo, assistantID: UUID, runID id: UUID) async {
        // stop() may have landed before this task first ran; do not
        // start an engine task nobody owns anymore.
        guard runID == id else { return }
        var streamer = SentenceStreamer()
        var rawReply = ""
        let history = llmHistory()
        let fileURL = store.url(for: info)
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        let engine = self.engine
        engineTask = Task {
            do {
                if await engine.loadedModelID != info.id {
                    try await engine.load(info: info, fileURL: fileURL)
                }
                _ = try await engine.generate(
                    messages: history, format: info.promptFormat, maxTokens: 512
                ) { chunk in
                    continuation.yield(chunk)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        do {
            for try await chunk in stream {
                guard runID == id else { return }
                rawReply += chunk
                updateAssistant(id: assistantID, text: LlamaEngine.strippingThink(rawReply))
                for sentence in streamer.append(chunk) {
                    speechContinuation?.yield(sentence)
                }
            }
        } catch {
            guard runID == id else { return }
            if error is CancellationError || Task.isCancelled {
                // stop() already reset the state.
                return
            }
            if rawReply.isEmpty {
                messages.removeAll { $0.id == assistantID }
            }
            notice = error.localizedDescription
            // Drain like a normal end: sentences already synthesized
            // finish playing before the run closes.
            generationEnded = true
            if player != nil { phase = .speaking }
            speechContinuation?.finish()
            speechContinuation = nil
            checkRunDrained(id: id)
            return
        }
        guard runID == id else { return }
        if let rest = streamer.finish() {
            speechContinuation?.yield(rest)
        }
        if LlamaEngine.strippingThink(rawReply).isEmpty {
            messages.removeAll { $0.id == assistantID }
            if notice == nil { notice = "返事が生成されませんでした。もう一度送ってみてください。" }
        }
        generationEnded = true
        if player != nil { phase = .speaking }
        speechContinuation?.finish()
        speechContinuation = nil
        checkRunDrained(id: id)
    }

    private func updateAssistant(id: UUID, text: String) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[index].text = text
    }

    /// System prompt plus the bounded recent history (at most 12
    /// messages / 6000 characters, newest kept). The engine trims
    /// further by tokens as a backstop.
    private func llmHistory() -> [LLMChatMessage] {
        var result: [LLMChatMessage] = [.init(role: .system, content: systemPrompt())]
        var picked: [LLMChatMessage] = []
        var characters = 0
        for message in messages.reversed() {
            // The newest message (the one just sent) is always kept,
            // even if it alone exceeds the character budget; the
            // engine's token-level trim is the backstop.
            if !picked.isEmpty,
               picked.count >= 12 || characters + message.text.count > 6000 { break }
            if message.role == .assistant, message.text.isEmpty { continue }
            characters += message.text.count
            picked.append(LLMChatMessage(
                role: message.role == .user ? .user : .assistant, content: message.text))
        }
        result += picked.reversed()
        return result
    }

    // MARK: Speech pipeline

    private func startSpeechPipeline(runID id: UUID) {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        speechContinuation = continuation
        speechTask = Task { [weak self] in
            for await sentence in stream {
                guard let self, self.runID == id else { return }
                await self.synthesizeAndEnqueue(sentence, runID: id)
            }
            guard let self, self.runID == id else { return }
            self.speechStreamEnded = true
            self.checkRunDrained(id: id)
        }
    }

    private func synthesizeAndEnqueue(_ sentence: String, runID id: UUID) async {
        guard speechAvailable() else { return }
        do {
            let url = try await synthesizeSpeech(sentence)
            guard runID == id else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            createdFiles.append(url)
            playQueue.append(url)
            if player == nil { playNext() }
        } catch {
            guard runID == id, !Task.isCancelled else { return }
            if !speechFailureReported {
                speechFailureReported = true
                notice = "読み上げに失敗しました: \(error.localizedDescription)"
            }
        }
    }

    private func playNext() {
        guard !playQueue.isEmpty else {
            player = nil
            return
        }
        let url = playQueue.removeFirst()
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            #endif
            let audio = try AVAudioPlayer(contentsOf: url)
            audio.delegate = speechDelegate
            guard audio.play() else {
                playNext()
                return
            }
            player = audio
            // While generation is still running the status stays
            // "generating"; once it ended, playback is the status.
            if generationEnded { phase = .speaking }
        } catch {
            playNext()
        }
    }

    private func playbackFinished() {
        player = nil
        if !playQueue.isEmpty {
            playNext()
            return
        }
        if let id = runID { checkRunDrained(id: id) }
    }

    /// A run is over when generation ended, the sentence stream
    /// closed, its consumer drained, and playback went quiet.
    private func checkRunDrained(id: UUID) {
        guard runID == id, generationEnded, speechStreamEnded,
              player == nil, playQueue.isEmpty else { return }
        finishRun(id: id)
    }

    private func finishRun(id: UUID) {
        guard runID == id else { return }
        runID = nil
        generationTask = nil
        engineTask = nil
        speechTask?.cancel()
        speechTask = nil
        cleanupFiles()
        phase = .idle
        if notice == nil, !speechAvailable() {
            notice = "参照音声が未選択か、音声モデルが未配置のため、読み上げは行いませんでした。"
        }
        #if os(iOS)
        // Hand the audio session back; the keepalive (resumed by the
        // activity callback below) re-activates it when server mode
        // wants it.
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        onActivityChange(false)
    }

    private func cleanupFiles() {
        for url in createdFiles { try? FileManager.default.removeItem(at: url) }
        createdFiles.removeAll()
    }
}

/// AVAudioPlayer delegate trampoline for the conversation speech
/// queue (the player delegate is not actor-isolated, so it forwards
/// to a closure the controller installs).
private final class ConversationSpeechDelegate: NSObject, AVAudioPlayerDelegate {
    var onFinish: () -> Void = {}

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        onFinish()
    }
}

// MARK: - Sentence streaming

/// Splits the streamed reply into speakable sentences as tokens
/// arrive, so the first sentence can be synthesized while the rest
/// is still generating. A leading <think> block (the prompt asks for
/// none, but a stray one must never be spoken) is held back until it
/// closes, then dropped.
struct SentenceStreamer {
    private var pending = ""
    private var thinkResolved = false

    mutating func append(_ chunk: String) -> [String] {
        pending += chunk
        if !thinkResolved {
            let lead = pending.drop(while: { $0.isWhitespace })
            if lead.isEmpty { return [] }
            if lead.hasPrefix("<think>") {
                guard let end = pending.range(of: "</think>") else { return [] }
                pending = String(pending[end.upperBound...])
                thinkResolved = true
            } else if "<think>".hasPrefix(String(lead)) {
                return []
            } else {
                thinkResolved = true
            }
        }
        var sentences: [String] = []
        while let cut = sentenceCut(in: pending) {
            let sentence = String(pending[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            pending = String(pending[cut...])
            if !sentence.isEmpty { sentences.append(sentence) }
        }
        // Latency guard: a fragment that runs long without a sentence
        // end is flushed at its last comma so speech does not wait
        // for the whole reply.
        if pending.count >= 160, let comma = pending.lastIndex(of: "、") {
            let cut = pending.index(after: comma)
            let sentence = String(pending[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            pending = String(pending[cut...])
            if !sentence.isEmpty { sentences.append(sentence) }
        }
        return sentences
    }

    /// The remaining fragment once generation is over, if any. An
    /// unclosed think block is dropped entirely.
    mutating func finish() -> String? {
        defer { pending = "" }
        if !thinkResolved {
            let lead = pending.drop(while: { $0.isWhitespace })
            if lead.hasPrefix("<think>") || "<think>".hasPrefix(String(lead)) {
                return nil
            }
        }
        let trimmed = pending.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func sentenceCut(in text: String) -> String.Index? {
        for index in text.indices where "。！？!?\n".contains(text[index]) {
            return text.index(after: index)
        }
        return nil
    }
}
