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

/// The conversation tab (Phase 3): typed or spoken messages are
/// answered by the on-device LLM and spoken sentence by sentence in
/// the reference voice. The capsule bar follows the approved mock —
/// mode on the left (tap to cycle テキスト / 長押し / 連続）, status
/// in the center (tap to stop a reply, or to start/stop a continuous
/// session), a small mic button on the right (press-and-hold in
/// push-to-talk mode). Voice input runs through the ASR engines
/// (ReazonSpeech or Whisper, chosen in the model tab).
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
                modelBanner("LLM モデルが未ダウンロードです。")
            }
            if controller.inputMode != .text, !model.asrStore.conversationEngineReady {
                modelBanner("音声認識モデル（\(model.asrStore.conversationEngine.displayName)）が未ダウンロードです。")
            }
            if controller.inputMode == .text {
                inputRow
            } else {
                voiceHint
            }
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

    private func modelBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Text(text)
                .font(.caption)
            Spacer()
            Button("モデルタブへ") { onOpenModels() }
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(convPanel)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("端末内の LLM が返事をします。文章を書くか、声で話しかけてください。")
                .font(.subheadline)
            Text("返事は参照音声の声で、文ごとに読み上げます。左下のボタンで入力方法（テキスト／長押し／連続会話）を切り替えます。")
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

    private var voiceHint: some View {
        Text(controller.inputMode == .pushToTalk
             ? "右のマイクボタンを押している間、話してください。離すと送信します。"
             : "真ん中をタップすると連続会話が始まります。話し終わると自動で返事をします。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 8)
    }

    /// The mock's single capsule bar. Left: input mode, tap to cycle.
    /// Center: status — a waveform while listening, otherwise text;
    /// it stops a running reply, and in continuous mode it starts and
    /// stops the session. Right: the mic button (press-and-hold for
    /// push-to-talk, tap to toggle in continuous mode, tap to leave
    /// text mode otherwise).
    private var capsuleBar: some View {
        HStack(spacing: 10) {
            Button {
                controller.cycleInputMode()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: modeIcon)
                    Text(modeLabel)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(minWidth: 62, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(controller.phase != .idle || controller.isListening || controller.continuousSession)
            .accessibilityLabel("入力モード: \(modeLabel)。タップで切り替え")
            Button {
                if controller.phase != .idle {
                    controller.stop()
                } else if controller.inputMode == .continuous {
                    controller.toggleContinuousSession()
                }
            } label: {
                HStack(spacing: 6) {
                    if controller.isListening {
                        waveform
                    } else {
                        Text(statusText)
                            .font(.subheadline.weight(.semibold))
                    }
                    if controller.phase != .idle {
                        Image(systemName: "stop.circle")
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(controller.phase == .idle && controller.inputMode != .continuous)
            .accessibilityLabel(controller.phase == .idle ? "状態" : "停止")
            micButton
        }
        .padding(.horizontal, 14)
        .frame(height: 52)
        .background(convPanel, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.07)))
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var micButton: some View {
        let active = controller.isListening || controller.continuousSession
        let circle = Image(systemName: "mic.fill")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(active ? Color.red : Color.secondary.opacity(0.45), in: Circle())
        return Group {
            if controller.inputMode == .pushToTalk {
                // A DragGesture with zero distance reports the press
                // and the release exactly; a long-press gesture's
                // `pressing` callback fires false when the minimum
                // duration is *reached*, not when the finger lifts,
                // which would end every recording after ~50 ms.
                circle
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in controller.micPressBegan() }
                            .onEnded { _ in controller.micPressEnded() }
                    )
                    .accessibilityLabel("マイク。押している間だけ聞き取ります")
            } else {
                Button {
                    if controller.inputMode == .continuous {
                        controller.toggleContinuousSession()
                    } else {
                        controller.setInputMode(.pushToTalk)
                    }
                } label: { circle }
                .buttonStyle(.plain)
                .accessibilityLabel(controller.inputMode == .continuous
                                     ? "連続会話の開始と停止" : "音声入力に切り替え")
            }
        }
    }

    /// Five bars whose heights follow the input level — the mock's
    /// "waveform while listening" for the capsule bar's center.
    private var waveform: some View {
        HStack(spacing: 3) {
            ForEach(0..<5, id: \.self) { index in
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.red)
                    .frame(width: 4, height: barHeight(index))
            }
        }
        .animation(.easeOut(duration: 0.12), value: controller.level)
        .accessibilityLabel("聞き取り中")
    }

    private func barHeight(_ index: Int) -> CGFloat {
        let factors: [CGFloat] = [0.5, 0.9, 1.0, 0.7, 0.85]
        return 5 + CGFloat(controller.level) * 20 * factors[index]
    }

    private var modeIcon: String {
        switch controller.inputMode {
        case .text: return "keyboard"
        case .pushToTalk: return "hand.tap"
        case .continuous: return "waveform"
        }
    }

    private var modeLabel: String {
        switch controller.inputMode {
        case .text: return "テキスト"
        case .pushToTalk: return "長押し"
        case .continuous: return "連続"
        }
    }

    private var statusText: String {
        if model.llmStore.selectedDownloadedInfo == nil { return "モデル未DL" }
        switch controller.phase {
        case .idle:
            if controller.continuousSession { return "聞き取り中…" }
            return controller.inputMode == .continuous ? "タップで開始" : "待機中"
        case .listening: return "聞き取り中…"
        case .recognizing: return "認識中…"
        case .generating: return "生成中…"
        case .speaking: return "読み上げ中"
        }
    }
}

// MARK: - Controller

/// Runs one conversation: text or voice in, LLM reply streamed into
/// bubbles, reply spoken sentence by sentence through the existing
/// Irodori engine (wired in by TrialViewModel, which owns the engine,
/// the selected reference voice and the server keepalive
/// coordination). Voice input goes through the ASR engines via the
/// `transcribeVoice` closure.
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

    enum Phase: Equatable { case idle, listening, recognizing, generating, speaking }

    enum InputMode: String, CaseIterable {
        case text
        case pushToTalk
        case continuous
    }

    @Published private(set) var messages: [Message] = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var notice: String?
    @Published private(set) var inputMode: InputMode
    /// True while the microphone is capturing (either voice mode).
    @Published private(set) var isListening = false
    /// True between the start and the explicit end of a continuous
    /// conversation session (the recorder pauses during each reply).
    @Published private(set) var continuousSession = false
    /// Microphone input level 0...1, for the waveform.
    @Published private(set) var level: Float = 0

    private let store: LLMModelStore
    private let engine: LlamaEngine
    private let systemPrompt: @MainActor () -> String
    private let speechAvailable: @MainActor () -> Bool
    private let synthesizeSpeech: (String) async throws -> URL
    private let onActivityChange: @MainActor (Bool) -> Void
    /// Transcribes one recorded utterance (WAV file) with the ASR
    /// engine selected in the model tab.
    private let transcribeVoice: (URL) async throws -> String
    /// Whether the selected ASR engine's model is downloaded.
    private let voiceAvailable: @MainActor () -> Bool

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

    private let recorder = MicRecorder()
    private var pendingSegments: [[Float]] = []
    private var pressToken: UUID?
    private var voiceRunToken: UUID?
    private var permissionRequestInFlight = false
    private var activityReported = false

    init(store: LLMModelStore, engine: LlamaEngine,
         systemPrompt: @escaping @MainActor () -> String,
         speechAvailable: @escaping @MainActor () -> Bool,
         synthesizeSpeech: @escaping (String) async throws -> URL,
         onActivityChange: @escaping @MainActor (Bool) -> Void,
         transcribeVoice: @escaping (URL) async throws -> String,
         voiceAvailable: @escaping @MainActor () -> Bool) {
        self.store = store
        self.engine = engine
        self.systemPrompt = systemPrompt
        self.speechAvailable = speechAvailable
        self.synthesizeSpeech = synthesizeSpeech
        self.onActivityChange = onActivityChange
        self.transcribeVoice = transcribeVoice
        self.voiceAvailable = voiceAvailable
        inputMode = InputMode(
            rawValue: UserDefaults.standard.string(forKey: "conversationInputMode") ?? "") ?? .text
        speechDelegate.onFinish = { [weak self] in
            Task { @MainActor in self?.playbackFinished() }
        }
        recorder.onLevel = { [weak self] value in
            Task { @MainActor in self?.level = value }
        }
        recorder.onSegment = { [weak self] samples in
            Task { @MainActor in self?.segmentArrived(samples) }
        }
        recorder.onInterruption = { [weak self] in
            Task { @MainActor in self?.captureInterrupted() }
        }
    }

    /// The recorder stopped itself (route change / interruption):
    /// mirror that in the UI state so nothing waits on a dead mic.
    private func captureInterrupted() {
        guard isListening || continuousSession else { return }
        continuousSession = false
        pendingSegments.removeAll()
        voiceRunToken = nil
        isListening = false
        level = 0
        if phase == .listening { phase = .idle }
        notice = "録音が中断されました。"
        updateActivity()
    }

    // MARK: Input mode

    func setInputMode(_ mode: InputMode) {
        guard phase == .idle, !isListening, !continuousSession else { return }
        inputMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "conversationInputMode")
    }

    func cycleInputMode() {
        let all = InputMode.allCases
        guard let index = all.firstIndex(of: inputMode) else { return }
        setInputMode(all[(index + 1) % all.count])
    }

    // MARK: Sending

    func send(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, phase == .idle else { return }
        notice = nil
        guard let info = store.selectedDownloadedInfo else {
            notice = "LLM モデルが未ダウンロードです。モデルタブからダウンロードしてください。"
            // A voice turn that ends here must not strand a
            // continuous session with its microphone closed.
            continueVoiceQueue()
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
        updateActivity()
        startSpeechPipeline(runID: id)
        generationTask = Task { [weak self] in
            await self?.runGeneration(info: info, assistantID: assistantID, runID: id)
        }
    }

    func stop() {
        guard phase != .idle || isListening || continuousSession else { return }
        runID = nil
        pressToken = nil
        voiceRunToken = nil
        continuousSession = false
        pendingSegments.removeAll()
        recorder.cancel()
        isListening = false
        level = 0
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
        updateActivity()
    }

    func clearConversation() {
        guard phase == .idle else { return }
        messages.removeAll()
        notice = nil
    }

    // MARK: Voice input

    /// Push-to-talk: the press starts the recorder; the release
    /// stops it and sends the utterance through ASR into `send`.
    func micPressBegan() {
        guard inputMode == .pushToTalk, phase == .idle, !isListening, pressToken == nil else { return }
        notice = nil
        guard voiceAvailable() else {
            notice = "音声認識モデルが未ダウンロードです。モデルタブからダウンロードしてください。"
            return
        }
        #if os(iOS) || os(macOS)
        switch AVAudioApplication.shared.recordPermission {
        case .undetermined:
            // The permission alert cancels the press gesture, so a
            // recording started from its callback would run with no
            // finger holding the button. Ask now; the next press
            // records.
            guard !permissionRequestInFlight else { return }
            permissionRequestInFlight = true
            Task { [weak self] in
                _ = await MicRecorder.requestPermission()
                guard let self else { return }
                self.permissionRequestInFlight = false
                self.notice = "マイクの許可が終わりました。もう一度ボタンを押して話してください。"
            }
            return
        case .denied:
            notice = MicRecorderError.permissionDenied.localizedDescription
            return
        default:
            break
        }
        #endif
        let token = UUID()
        pressToken = token
        Task { [weak self] in
            guard let self, self.pressToken == token else { return }
            guard await MicRecorder.requestPermission() else {
                if self.pressToken == token {
                    self.pressToken = nil
                    self.notice = MicRecorderError.permissionDenied.localizedDescription
                }
                return
            }
            guard self.pressToken == token, self.phase == .idle else { return }
            self.beginListening(continuous: false)
        }
    }

    func micPressEnded() {
        pressToken = nil
        guard isListening, inputMode == .pushToTalk else { return }
        let samples = recorder.stop()
        isListening = false
        level = 0
        // Listening is over; recognition (or the too-short notice)
        // takes it from idle.
        phase = .idle
        updateActivity()
        recognize(samples: samples)
    }

    /// Continuous mode: one tap starts the session, the next tap (or
    /// stop) ends it. The recorder runs between replies; each
    /// finished utterance is recognized and answered in turn.
    func toggleContinuousSession() {
        if continuousSession {
            stop()
            return
        }
        guard inputMode == .continuous, phase == .idle, !isListening else { return }
        notice = nil
        guard voiceAvailable() else {
            notice = "音声認識モデルが未ダウンロードです。モデルタブからダウンロードしてください。"
            return
        }
        continuousSession = true
        updateActivity()
        Task { [weak self] in
            guard let self, self.continuousSession else { return }
            guard await MicRecorder.requestPermission() else {
                self.continuousSession = false
                self.notice = MicRecorderError.permissionDenied.localizedDescription
                self.updateActivity()
                return
            }
            guard self.continuousSession, self.phase == .idle else { return }
            self.beginListening(continuous: true)
        }
    }

    private func beginListening(continuous: Bool) {
        do {
            try recorder.start(continuous: continuous)
            isListening = true
            phase = .listening
        } catch {
            notice = error.localizedDescription
            if continuous { continuousSession = false }
        }
        updateActivity()
    }

    /// A finished utterance from the continuous recorder. Capture
    /// pauses while it is processed (and while the reply plays), so
    /// the app never records its own voice.
    private func segmentArrived(_ samples: [Float]) {
        // A segment delivered just after stop() must not restart a
        // recognition the user already cancelled.
        guard continuousSession else { return }
        pendingSegments.append(samples)
        if isListening {
            recorder.cancel()
            isListening = false
            level = 0
        }
        processNextSegment()
    }

    private func processNextSegment() {
        guard phase == .idle || phase == .listening, !pendingSegments.isEmpty else { return }
        if isListening {
            recorder.cancel()
            isListening = false
            level = 0
        }
        phase = .idle
        let samples = pendingSegments.removeFirst()
        recognize(samples: samples)
    }

    /// Runs ASR over one utterance and, on success, sends the text
    /// as a normal conversation message.
    private func recognize(samples: [Float]) {
        guard Double(samples.count) / WAVWriter.sampleRate >= 0.3 else {
            notice = "声が短すぎました。もう少し長く話してください。"
            continueVoiceQueue()
            return
        }
        phase = .recognizing
        updateActivity()
        // A run token, not just the phase: stop() followed quickly
        // by a new press must not let the stale result send itself.
        let token = UUID()
        voiceRunToken = token
        Task { [weak self] in
            guard let self else { return }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("irodori-utterance-\(UUID().uuidString).wav")
            do {
                try WAVWriter.write(samples: samples, to: url)
                let text = try await self.transcribeVoice(url)
                try? FileManager.default.removeItem(at: url)
                guard self.voiceRunToken == token else { return }
                self.phase = .idle
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.notice = ASREngineError.emptyResult.localizedDescription
                    self.continueVoiceQueue()
                } else {
                    self.send(text)
                }
            } catch {
                try? FileManager.default.removeItem(at: url)
                guard self.voiceRunToken == token else { return }
                self.phase = .idle
                self.notice = error.localizedDescription
                self.continueVoiceQueue()
            }
        }
    }

    /// After a voice utterance that did not become a turn (too short,
    /// unrecognized, ASR error): work through any queued segments, or
    /// resume listening inside a continuous session.
    private func continueVoiceQueue() {
        if !pendingSegments.isEmpty {
            processNextSegment()
        } else if continuousSession, phase == .idle, !isListening {
            beginListening(continuous: true)
        }
        updateActivity()
    }

    /// The keepalive suspension is driven by the aggregate of
    /// everything that owns the audio session — a turn, a recording,
    /// or an open continuous session — so it is reported only on
    /// transitions.
    private func updateActivity() {
        let active = phase != .idle || isListening || continuousSession
        guard active != activityReported else { return }
        activityReported = active
        onActivityChange(active)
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
        // In a continuous session the conversation goes on: queued
        // utterances first, then the microphone reopens.
        continueVoiceQueue()
        updateActivity()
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
