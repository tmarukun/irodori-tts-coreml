import AVFoundation
import SwiftUI

#if os(macOS)
private let trCanvas = Color(nsColor: .windowBackgroundColor)
private let trPanel = Color.primary.opacity(0.055)
#else
private let trCanvas = Color(uiColor: .systemGroupedBackground)
private let trPanel = Color(uiColor: .secondarySystemGroupedBackground)
#endif

/// The translation tab (Phase 3): microphone (or typed) input is
/// transcribed by WhisperKit, translated by the on-device LLM, and
/// spoken — Japanese by Irodori in the reference voice, English by
/// Kokoro. Three modes: 日→英 fixed, 英→日 fixed, and ミックス, where
/// each utterance's language is detected and the direction follows
/// it. The capsule bar matches the conversation tab's.
struct TranslationView: View {
    @ObservedObject var model: TrialViewModel
    @ObservedObject var controller: TranslationController
    var onOpenModels: () -> Void
    @State private var input = ""
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            Picker("翻訳モード", selection: modeBinding) {
                ForEach(TranslationController.Mode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 4)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if controller.cards.isEmpty {
                            emptyState
                        }
                        ForEach(controller.cards) { card in
                            cardView(card).id(card.id)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
                .onChange(of: controller.cards) { _, cards in
                    guard let last = cards.last else { return }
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
            if model.asrStore.whisperState != .ready {
                modelBanner("Whisper モデルが未ダウンロードです。")
            }
            if controller.inputMode == .text {
                inputRow
            } else {
                voiceHint
            }
            capsuleBar
        }
        .background(trCanvas)
        .navigationTitle("")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    controller.clearCards()
                } label: {
                    Label("履歴を消去", systemImage: "trash")
                }
                .disabled(controller.cards.isEmpty || controller.phase != .idle)
            }
        }
    }

    private var modeBinding: Binding<TranslationController.Mode> {
        Binding(get: { controller.mode },
                set: { controller.setMode($0) })
    }

    private func modelBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Text(text).font(.caption)
            Spacer()
            Button("モデルタブへ") { onOpenModels() }
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(trPanel)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("話すと、その場で翻訳して読み上げます。")
                .font(.subheadline)
            Text("ミックスでは、発話ごとに日本語と英語を自動で見分けて、逆向きに訳します。翻訳は端末内の LLM が行います。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(trPanel, in: RoundedRectangle(cornerRadius: 17))
    }

    private func cardView(_ card: TranslationController.Card) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(card.sourceLanguage == "ja" ? "日本語 → 英語" : "英語 → 日本語")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color(red: 0.29, green: 0.26, blue: 0.66), in: Capsule())
                Spacer()
                if !card.audioURLs.isEmpty {
                    Button {
                        controller.replay(card.audioURLs)
                    } label: {
                        Image(systemName: "speaker.wave.2")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("訳文をもう一度読み上げる")
                }
            }
            Text(card.sourceText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(card.translatedText.isEmpty ? "翻訳中…" : card.translatedText)
                .font(.body)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(trPanel, in: RoundedRectangle(cornerRadius: 17))
    }

    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(controller.mode == .enToJa ? "Type English text" : "翻訳する文を入力", text: $input, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .disabled(controller.phase != .idle)
            Button {
                let text = input
                input = ""
                controller.sendText(text)
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28))
            }
            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      || controller.phase != .idle)
            .accessibilityLabel("翻訳")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private var voiceHint: some View {
        Text(controller.inputMode == .pushToTalk
             ? "右のマイクボタンを押している間、話してください。離すと翻訳します。"
             : "真ん中をタップすると連続翻訳が始まります。話し終わると自動で訳します。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 8)
    }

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
        .background(trPanel, in: Capsule())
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
                // See ConversationView: a long-press gesture reports
                // the press ending when its minimum duration is
                // reached, so push-to-talk uses a zero-distance drag.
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
                                     ? "連続翻訳の開始と停止" : "音声入力に切り替え")
            }
        }
    }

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
        case .translating: return "翻訳中…"
        case .speaking: return "読み上げ中"
        }
    }
}

// MARK: - Controller

/// Runs the translation pipeline: Whisper transcription (language
/// fixed by the mode, or detected in mix mode), one LLM turn with a
/// translation-only system prompt, then speech in the target
/// language — Irodori for Japanese, Kokoro for English. All engine
/// access goes through closures wired by TrialViewModel, like the
/// conversation controller.
@MainActor
final class TranslationController: ObservableObject {
    struct Card: Identifiable, Equatable {
        let id: UUID = UUID()
        /// "ja" or "en": the language the user spoke/wrote.
        let sourceLanguage: String
        let sourceText: String
        var translatedText: String
        /// The spoken translation's audio files (one per sentence
        /// for Japanese), for replay.
        var audioURLs: [URL] = []
    }

    enum Mode: String, CaseIterable, Identifiable {
        case jaToEn
        case enToJa
        case mixed

        var id: String { rawValue }

        var label: String {
            switch self {
            case .jaToEn: return "日→英"
            case .enToJa: return "英→日"
            case .mixed: return "ミックス"
            }
        }

        /// The transcription language this mode forces; nil in mix
        /// mode, where Whisper detects it per utterance.
        var forcedLanguage: String? {
            switch self {
            case .jaToEn: return "ja"
            case .enToJa: return "en"
            case .mixed: return nil
            }
        }
    }

    enum Phase: Equatable { case idle, listening, recognizing, translating, speaking }
    typealias InputMode = ConversationController.InputMode

    @Published private(set) var cards: [Card] = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var notice: String?
    @Published private(set) var mode: Mode
    @Published private(set) var inputMode: InputMode
    @Published private(set) var isListening = false
    @Published private(set) var continuousSession = false
    @Published private(set) var level: Float = 0

    private let store: LLMModelStore
    private let engine: LlamaEngine
    /// Whisper transcription of one utterance; nil language = detect.
    private let transcribe: (URL, String?) async throws -> (text: String, language: String)
    private let whisperAvailable: @MainActor () -> Bool
    /// Japanese speech (Irodori, reference voice) → WAV file.
    private let synthesizeJapanese: (String) async throws -> URL
    /// English speech (Kokoro) → WAV file.
    private let synthesizeEnglish: (String) async throws -> URL
    private let japaneseSpeechAvailable: @MainActor () -> Bool
    private let onActivityChange: @MainActor (Bool) -> Void

    private let recorder = MicRecorder()
    private let player = AudioClipPlayer()
    private var exchangeTask: Task<Void, Never>?
    private var pendingSegments: [[Float]] = []
    private var pressToken: UUID?
    private var runToken: UUID?
    private var permissionRequestInFlight = false
    private var activityReported = false
    private var createdFiles: [URL] = []

    init(store: LLMModelStore, engine: LlamaEngine,
         transcribe: @escaping (URL, String?) async throws -> (text: String, language: String),
         whisperAvailable: @escaping @MainActor () -> Bool,
         synthesizeJapanese: @escaping (String) async throws -> URL,
         synthesizeEnglish: @escaping (String) async throws -> URL,
         japaneseSpeechAvailable: @escaping @MainActor () -> Bool,
         onActivityChange: @escaping @MainActor (Bool) -> Void) {
        self.store = store
        self.engine = engine
        self.transcribe = transcribe
        self.whisperAvailable = whisperAvailable
        self.synthesizeJapanese = synthesizeJapanese
        self.synthesizeEnglish = synthesizeEnglish
        self.japaneseSpeechAvailable = japaneseSpeechAvailable
        self.onActivityChange = onActivityChange
        mode = Mode(rawValue: UserDefaults.standard.string(forKey: "translationMode") ?? "") ?? .mixed
        inputMode = InputMode(
            rawValue: UserDefaults.standard.string(forKey: "translationInputMode") ?? "") ?? .pushToTalk
        recorder.onLevel = { [weak self] value in
            Task { @MainActor in self?.level = value }
        }
        recorder.onSegment = { [weak self] samples in
            Task { @MainActor in self?.segmentArrived(samples) }
        }
        recorder.onInterruption = { [weak self] in
            Task { @MainActor in self?.captureInterrupted() }
        }
        player.onDrained = { [weak self] in
            self?.playbackDrained()
        }
    }

    /// The recorder stopped itself (route change / interruption):
    /// mirror that in the UI state so nothing waits on a dead mic.
    private func captureInterrupted() {
        guard isListening || continuousSession else { return }
        continuousSession = false
        pendingSegments.removeAll()
        runToken = nil
        isListening = false
        level = 0
        if phase == .listening { phase = .idle }
        notice = "録音が中断されました。"
        updateActivity()
    }

    // MARK: Mode and input mode

    func setMode(_ newMode: Mode) {
        guard phase == .idle, !isListening, !continuousSession else { return }
        mode = newMode
        UserDefaults.standard.set(newMode.rawValue, forKey: "translationMode")
    }

    func setInputMode(_ newMode: InputMode) {
        guard phase == .idle, !isListening, !continuousSession else { return }
        inputMode = newMode
        UserDefaults.standard.set(newMode.rawValue, forKey: "translationInputMode")
    }

    func cycleInputMode() {
        let all = InputMode.allCases
        guard let index = all.firstIndex(of: inputMode) else { return }
        setInputMode(all[(index + 1) % all.count])
    }

    // MARK: Text input

    func sendText(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, phase == .idle else { return }
        // Typed text has no audio to detect a language from: fixed
        // modes imply it, and in mix mode Japanese characters decide.
        let source = mode.forcedLanguage ?? (Self.looksJapanese(text) ? "ja" : "en")
        startExchange(sourceText: text, sourceLanguage: source)
    }

    private static func looksJapanese(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x3040...0x30FF).contains(scalar.value) || (0x4E00...0x9FFF).contains(scalar.value)
        }
    }

    // MARK: Voice input

    func micPressBegan() {
        guard inputMode == .pushToTalk, phase == .idle, !isListening, pressToken == nil else { return }
        notice = nil
        guard whisperAvailable() else {
            notice = "Whisper モデルが未ダウンロードです。モデルタブからダウンロードしてください。"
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
        phase = .idle
        updateActivity()
        recognize(samples: samples)
    }

    func toggleContinuousSession() {
        if continuousSession {
            stop()
            return
        }
        guard inputMode == .continuous, phase == .idle, !isListening else { return }
        notice = nil
        guard whisperAvailable() else {
            notice = "Whisper モデルが未ダウンロードです。モデルタブからダウンロードしてください。"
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
        recognize(samples: pendingSegments.removeFirst())
    }

    private func recognize(samples: [Float]) {
        guard Double(samples.count) / WAVWriter.sampleRate >= 0.3 else {
            notice = "声が短すぎました。もう少し長く話してください。"
            continueVoiceQueue()
            return
        }
        phase = .recognizing
        updateActivity()
        let token = UUID()
        runToken = token
        let forced = mode.forcedLanguage
        Task { [weak self] in
            guard let self else { return }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("irodori-translate-\(UUID().uuidString).wav")
            do {
                try WAVWriter.write(samples: samples, to: url)
                let result = try await self.transcribe(url, forced)
                try? FileManager.default.removeItem(at: url)
                guard self.runToken == token, self.phase == .recognizing else { return }
                guard let language = ASRService.normalizedLanguage(result.language) else {
                    self.phase = .idle
                    self.notice = ASREngineError.unsupportedLanguage(result.language).localizedDescription
                    self.continueVoiceQueue()
                    return
                }
                self.phase = .idle
                self.startExchange(sourceText: result.text, sourceLanguage: language)
            } catch {
                try? FileManager.default.removeItem(at: url)
                guard self.runToken == token, self.phase == .recognizing else { return }
                self.phase = .idle
                self.notice = error.localizedDescription
                self.continueVoiceQueue()
            }
        }
    }

    private func continueVoiceQueue() {
        if !pendingSegments.isEmpty {
            processNextSegment()
        } else if continuousSession, phase == .idle, !isListening {
            beginListening(continuous: true)
        }
        updateActivity()
    }

    // MARK: Exchange pipeline

    /// One translation: LLM turn, card, then speech in the target
    /// language. Runs to completion (or `stop()`) before the next
    /// utterance is accepted.
    private func startExchange(sourceText: String, sourceLanguage: String) {
        notice = nil
        guard let info = store.selectedDownloadedInfo else {
            notice = "LLM モデルが未ダウンロードです。モデルタブからダウンロードしてください。"
            continueVoiceQueue()
            return
        }
        let target = sourceLanguage == "ja" ? "en" : "ja"
        let card = Card(sourceLanguage: sourceLanguage, sourceText: sourceText, translatedText: "")
        cards.append(card)
        if cards.count > 50 { cards.removeFirst(cards.count - 50) }
        phase = .translating
        updateActivity()
        let token = UUID()
        runToken = token
        exchangeTask = Task { [weak self] in
            guard let self else { return }
            do {
                if await self.engine.loadedModelID != info.id {
                    try await self.engine.load(info: info, fileURL: self.store.url(for: info))
                }
                guard self.runToken == token else { return }
                let raw = try await self.engine.generate(
                    messages: [
                        .init(role: .system, content: Self.translationPrompt(from: sourceLanguage)),
                        .init(role: .user, content: sourceText),
                    ],
                    format: info.promptFormat, maxTokens: 768) { _ in }
                guard self.runToken == token else { return }
                let translated = Self.cleanedTranslation(raw)
                guard !translated.isEmpty else {
                    self.removeCard(card.id)
                    self.phase = .idle
                    self.notice = "翻訳できませんでした。もう一度試してください。"
                    self.continueVoiceQueue()
                    return
                }
                self.updateCard(card.id, translated: translated)
                await self.speakTranslation(translated, language: target, cardID: card.id, token: token)
            } catch {
                guard self.runToken == token else { return }
                self.removeCard(card.id)
                self.phase = .idle
                self.notice = error.localizedDescription
                self.continueVoiceQueue()
            }
        }
    }

    private static func translationPrompt(from source: String) -> String {
        source == "ja"
            ? "あなたは日本語から英語への翻訳者です。与えられた日本語の文を、自然な英語に翻訳してください。訳文だけを出力し、説明や引用符は付けないでください。"
            : "あなたは英語から日本語への翻訳者です。与えられた英語の文を、自然な日本語に翻訳してください。訳文だけを出力し、説明や引用符は付けないでください。"
    }

    /// The reply with any think block removed and one pair of
    /// wrapping quotes stripped (small models like to add them
    /// despite the prompt).
    private static func cleanedTranslation(_ raw: String) -> String {
        var text = LlamaEngine.strippingThink(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for pair in [("「", "」"), ("\"", "\""), ("“", "”")] {
            if text.hasPrefix(pair.0), text.hasSuffix(pair.1), text.count > pair.0.count + pair.1.count {
                text = String(text.dropFirst(pair.0.count).dropLast(pair.1.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return text
    }

    /// Synthesizes the translation and plays it. Japanese goes
    /// sentence by sentence through Irodori (skipped silently when
    /// no reference voice is ready — the card still shows the text);
    /// English is one Kokoro call.
    private func speakTranslation(_ text: String, language: String,
                                  cardID: UUID, token: UUID) async {
        guard runToken == token else { return }
        var files: [URL] = []
        if language == "en" {
            if let url = try? await synthesizeEnglish(text) { files = [url] }
        } else if japaneseSpeechAvailable() {
            var streamer = SentenceStreamer()
            var sentences = streamer.append(text)
            if let rest = streamer.finish() { sentences.append(rest) }
            for sentence in sentences {
                guard runToken == token else { return }
                if let url = try? await synthesizeJapanese(sentence) { files.append(url) }
            }
        }
        guard runToken == token else {
            for url in files { try? FileManager.default.removeItem(at: url) }
            return
        }
        guard !files.isEmpty else {
            phase = .idle
            continueVoiceQueue()
            return
        }
        createdFiles += files
        setCardAudio(cardID, urls: files)
        phase = .speaking
        player.enqueue(contentsOf: files)
    }

    private func playbackDrained() {
        guard phase == .speaking else { return }
        phase = .idle
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        continueVoiceQueue()
        updateActivity()
    }

    func replay(_ urls: [URL]) {
        // Not while the microphone is live: the app would record its
        // own replay in a continuous session.
        guard phase == .idle, !isListening, !continuousSession, !urls.isEmpty else { return }
        phase = .speaking
        updateActivity()
        player.enqueue(contentsOf: urls)
    }

    // MARK: Stop and clear

    func stop() {
        guard phase != .idle || isListening || continuousSession else { return }
        runToken = nil
        exchangeTask?.cancel()
        exchangeTask = nil
        pressToken = nil
        continuousSession = false
        pendingSegments.removeAll()
        recorder.cancel()
        isListening = false
        level = 0
        player.stop()
        phase = .idle
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        updateActivity()
    }

    func clearCards() {
        guard phase == .idle else { return }
        for url in createdFiles { try? FileManager.default.removeItem(at: url) }
        createdFiles.removeAll()
        cards.removeAll()
        notice = nil
    }

    // MARK: Cards

    private func updateCard(_ id: UUID, translated: String) {
        guard let index = cards.firstIndex(where: { $0.id == id }) else { return }
        cards[index].translatedText = translated
    }

    private func setCardAudio(_ id: UUID, urls: [URL]) {
        guard let index = cards.firstIndex(where: { $0.id == id }) else { return }
        cards[index].audioURLs = urls
    }

    private func removeCard(_ id: UUID) {
        cards.removeAll { $0.id == id }
    }

    /// Same aggregate rule as the conversation tab: the keepalive
    /// stays suspended while anything here owns the audio session.
    private func updateActivity() {
        let active = phase != .idle || isListening || continuousSession
        guard active != activityReported else { return }
        activityReported = active
        onActivityChange(active)
    }
}
