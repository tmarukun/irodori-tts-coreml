import IrodoriTTSV5
import AVFoundation
import Combine
import Network
import SwiftUI

struct SynthesisHistory {
    struct Summary {
        let count: Int
        let belowTarget: Int
        let median: Double
        let p95: Double

        init?(_ values: [Double]) {
            guard !values.isEmpty else { return nil }
            let sorted = values.sorted()
            count = sorted.count
            belowTarget = sorted.prefix { $0 < 0.05 }.count
            median = (sorted[(count - 1) / 2] + sorted[count / 2]) / 2
            p95 = sorted[(95 * count - 1) / 100] // nearest rank
        }
    }

    private var recent: [(rtf: Double, total: Double)] = []
    var synthesis: Summary? { Summary(recent.map(\.rtf)) }
    var includingLoad: Summary? { Summary(recent.map(\.total)) }

    mutating func record(rtf: Double, total: Double) {
        guard rtf.isFinite, total.isFinite else { return }
        if recent.count == 50 { recent.removeFirst() }
        recent.append((rtf, total))
    }
}

@MainActor
final class TrialViewModel: ObservableObject {
    struct Installation: Equatable {
        let url: URL
        let format: IrodoriV5ModelVariant
        let downloaded: Bool

        var label: String { format.label }

        static func manual(in directory: URL) -> [Installation] {
            IrodoriV5ModelVariant.allCases.compactMap { expected in
                let url = directory.appendingPathComponent(expected.localFolder, isDirectory: true)
                guard let format = try? IrodoriV5ModelBundle.variant(at: url),
                      expected == .fp16 || format == .int8 else { return nil }
                return Installation(url: url, format: format, downloaded: false)
            }
        }
    }

    struct Clip {
        let result: IrodoriV5Result
        let url: URL
        let style: String
    }

    struct Preview {
        let label: String
        let seed: UInt32
        let url: URL
    }

    struct AlertMessage: Identifiable {
        let id = UUID()
        let text: String
    }

    static let defaultText = "今日はいい天気なので、近くの公園まで散歩に行きましょう。"
    static let defaultReference = "窓を開けると、気持ちのいい風が吹いてきました。"
    @Published var text = TrialViewModel.defaultText
    @Published var style = ""
    @Published var seed = "11"
    @Published private(set) var references: [IrodoriV5Reference] = []
    @Published private(set) var selectedReference: IrodoriV5Reference?
    @Published private(set) var currentClip: Clip?
    @Published private(set) var previousClip: Preview?
    @Published private(set) var candidate: Clip?
    @Published private(set) var metrics: IrodoriV5Metrics?
    @Published private(set) var measuringPreload = false
    @Published private(set) var history = SynthesisHistory()
    @Published private(set) var ready = false
    @Published private(set) var installations = [Installation]()
    @Published private(set) var activeModel: Installation?
    @Published private(set) var warmed = false
    @Published private(set) var preloadStarted: Date?
    private var preloadTask: Task<Void, Never>?
    private var preloadID: UUID?
    private var stageStarted = ContinuousClock.now
    #if os(iOS)
    private var previousIdleSetting = false
    #endif
    @Published private(set) var activity: String?
    @Published private(set) var status: String?
    @Published private(set) var currentBytes = IrodoriV5Memory.current()
    @Published private(set) var modelBytes: UInt64?
    @Published private(set) var freeBytes: UInt64?
    @Published private(set) var downloaded = [IrodoriV5ModelVariant: IrodoriV5InstalledModel]()
    @Published private(set) var partial = [IrodoriV5ModelVariant: UInt64]()
    @Published private(set) var manualFormats = Set<IrodoriV5ModelVariant>()
    @Published private(set) var downloading: IrodoriV5ModelVariant?
    @Published private(set) var downloadProgress: IrodoriV5DownloadProgress?
    @Published private(set) var storageMessage: String?
    @Published private(set) var playing: URL?
    @Published var alert: AlertMessage?
    @Published private(set) var serverRunning = false
    @Published private(set) var serverStatus: String?
    @Published var presets: [ServerPreset] = [] {
        didSet { persistPresets() }
    }
    /// English voice used when neither the request nor the port preset
    /// names one (Kokoro voice pack name, e.g. "af_heart").
    @Published var englishVoice: String = "af_heart" {
        didSet { UserDefaults.standard.set(englishVoice, forKey: "kokoroEnglishVoice") }
    }
    /// Whether the silent-audio keepalive runs while server mode is on.
    @Published var keepaliveEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(keepaliveEnabled, forKey: "serverKeepalive")
            applyKeepalive()
        }
    }
    @Published private(set) var inBackground = false
    @Published private(set) var presetNote: String?
    let kokoroEngine = KokoroEngine()
    /// Log of LAN synthesis requests, shown in the server tab.
    let serverHistory = ServerSynthesisHistory()
    /// On-device LLM model files (Phase 3) and its inference engine.
    /// The store probes the disk at init, so downloaded models are
    /// restored on launch exactly like the TTS packs.
    let llmStore: LLMModelStore
    let llamaEngine = LlamaEngine()
    /// Speech-recognition model files (Phase 3 Step 2+) and the
    /// exclusive ASR service that owns both recognition engines.
    let asrStore: ASRModelStore
    let asrService = ASRService()
    /// The conversation tab's controller. Created at the end of init:
    /// it needs closures back into this view model.
    private(set) var conversation: ConversationController!
    /// The translation tab's controller, created alongside the
    /// conversation controller.
    private(set) var translation: TranslationController!
    /// The personality (system) prompt for conversations. Edited in
    /// the model tab, persisted, and read fresh for every turn.
    @Published var personalityPrompt: String = TrialViewModel.defaultPersonalityPrompt {
        didSet { UserDefaults.standard.set(personalityPrompt, forKey: "llmPersonalityPrompt") }
    }
    /// The default personality: a gentle spoken partner who answers
    /// in short sentences. Deliberately carries no name and no
    /// personal information.
    static let defaultPersonalityPrompt =
        "あなたは、やさしくて穏やかな話し相手です。返事は音声で読み上げられるので、一文を短く区切り、簡潔に話してください。長い説明や箇条書きは避け、自然な話し言葉で、会話のキャッチボールを大切にしてください。難しい言葉や記号は使わないでください。"
    /// True while a conversation turn is generating or speaking. The
    /// server keepalive is suspended for that span: conversation
    /// playback takes the audio session with a non-mixing category,
    /// and the silent loop must not fight it (Phase 3 coordination).
    private var conversationActive = false
    /// Same, for the translation tab (listening, translating or
    /// speaking). Either feature suspends the keepalive.
    private var translationActive = false
    private var voiceFeatureActive: Bool { conversationActive || translationActive }
    private var cancellables: Set<AnyCancellable> = []
    private let synthesisGate = SynthesisGate()
    private var presetRestartPending = false
    private var speechServer: SpeechServer?
    private var appliedPresets: [ServerPreset] = []
    private var presetsEditedAt: Date?
    #if os(iOS)
    private var serverIdleSetting = false
    private let keepalive = ServerKeepalive()
    #endif

    private let documents: URL
    private let store: IrodoriV5ModelStore
    private let modelSource: IrodoriV5ModelSource
    private var downloadTask: Task<Void, Never>?
    private var downloadID: UUID?
    var models: URL { activeModel?.url ?? documents.appendingPathComponent("Models") }
    private let library: IrodoriV5ReferenceLibrary
    private var engine: IrodoriV5Engine
    private let clipDirectory: URL
    private var player: AVAudioPlayer?

    init(documents: URL, support: URL, cache: URL, modelSource: IrodoriV5ModelSource = .preview) {
        self.documents = documents
        self.modelSource = modelSource
        store = IrodoriV5ModelStore(directory: support.appendingPathComponent("IrodoriVoiceLab/Downloads"))
        llmStore = LLMModelStore(directory: support.appendingPathComponent("IrodoriVoiceLab/LLM"))
        asrStore = ASRModelStore(support: support)
        clipDirectory = cache.appendingPathComponent("IrodoriVoiceLab")
        library = IrodoriV5ReferenceLibrary(root: support.appendingPathComponent("IrodoriVoiceLab/References"))
        engine = IrodoriV5Engine(modelDirectory: documents.appendingPathComponent("Models"), referenceLibrary: library)
        if let data = UserDefaults.standard.data(forKey: "serverPresets"),
           let saved = try? JSONDecoder().decode([ServerPreset].self, from: data) {
            presets = saved
        }
        appliedPresets = presets
        refreshPresetNote()
        if let savedVoice = UserDefaults.standard.string(forKey: "kokoroEnglishVoice"),
           KokoroEngine.isKnownVoice(savedVoice) {
            englishVoice = savedVoice
        }
        if UserDefaults.standard.object(forKey: "serverKeepalive") != nil {
            keepaliveEnabled = UserDefaults.standard.bool(forKey: "serverKeepalive")
        }
        // The view observes only this view model, so forward the English
        // engine's changes or its section would never refresh.
        kokoroEngine.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        serverHistory.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        llmStore.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        asrStore.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // Surface the Whisper compute route the service settled on
        // (ANE / GPU / CPU fallback) in the model tab.
        let asrStoreRef = asrStore
        Task {
            await asrService.setComputeSummaryHandler { summary in
                Task { @MainActor in asrStoreRef.whisperComputeSummary = summary }
            }
        }
        refreshModels()
        // The Japanese models above are re-detected from disk on every
        // launch; do the same for the English models, whose engine state
        // is otherwise in-memory only and would report "not downloaded"
        // after every restart despite the files still being on disk.
        Task { await kokoroEngine.restoreIfDownloaded() }
        reloadReferences()
        let selected = UserDefaults.standard.string(forKey: "trialReferenceID")
        selectedReference = references.first { $0.id.uuidString == selected }
        if let savedPrompt = UserDefaults.standard.string(forKey: "llmPersonalityPrompt") {
            personalityPrompt = savedPrompt
        }
        conversation = ConversationController(
            store: llmStore,
            engine: llamaEngine,
            systemPrompt: { [weak self] in
                self?.personalityPrompt ?? TrialViewModel.defaultPersonalityPrompt
            },
            speechAvailable: { [weak self] in
                guard let self else { return false }
                return self.ready && self.selectedReference != nil
            },
            synthesizeSpeech: { [weak self] sentence in
                guard let self else {
                    throw IrodoriV5Error.input("読み上げを準備できませんでした。")
                }
                return try await self.synthesizeConversationSentence(sentence)
            },
            onActivityChange: { [weak self] active in
                self?.conversationActivityChanged(active)
            },
            transcribeVoice: { [weak self] url in
                guard let self else { throw ASREngineError.reazonNotDownloaded }
                return try await self.asrService.transcribeJapanese(
                    file: url,
                    engine: self.asrStore.conversationEngine,
                    reazonFile: self.asrStore.reazonState == .ready ? self.asrStore.reazonFileURL : nil,
                    whisperFolder: self.asrStore.whisperState == .ready ? self.asrStore.whisperFolder : nil,
                    whisperBase: self.asrStore.whisperBase)
            },
            voiceAvailable: { [weak self] in
                self?.asrStore.conversationEngineReady ?? false
            })
        conversation.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        translation = TranslationController(
            store: llmStore,
            engine: llamaEngine,
            transcribe: { [weak self] url, language in
                guard let self,
                      self.asrStore.whisperState == .ready,
                      let folder = self.asrStore.whisperFolder
                else { throw ASREngineError.whisperNotDownloaded }
                return try await self.asrService.transcribeBilingual(
                    file: url, whisperFolder: folder,
                    whisperBase: self.asrStore.whisperBase, language: language)
            },
            whisperAvailable: { [weak self] in
                self?.asrStore.whisperState == .ready
            },
            synthesizeJapanese: { [weak self] sentence in
                guard let self else {
                    throw IrodoriV5Error.input("読み上げを準備できませんでした。")
                }
                return try await self.synthesizeConversationSentence(sentence)
            },
            synthesizeEnglish: { [weak self] text in
                guard let self else { throw KokoroEngineError.notDownloaded }
                return try await self.synthesizeEnglishToFile(text)
            },
            japaneseSpeechAvailable: { [weak self] in
                guard let self else { return false }
                return self.ready && self.selectedReference != nil
            },
            onActivityChange: { [weak self] active in
                self?.translationActivityChanged(active)
            })
        translation.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    var busy: Bool { activity != nil }

    func clearHistory() { history = SynthesisHistory() }

    private func resetEngine() {
        clearHistory()
        metrics = nil
        warmed = false
        // Release the previous session and its cached plans, keeping saved audio available.
        engine = IrodoriV5Engine(modelDirectory: models, referenceLibrary: library)
    }

    func chooseModel(_ format: IrodoriV5ModelVariant) {
        guard !busy, installations.contains(where: { $0.format == format }) else { return }
        UserDefaults.standard.set(format.rawValue, forKey: "trialWeightFormat")
        refreshModels()
    }

    func refreshModels() {
        guard !busy else { return }
        let variants = IrodoriV5ModelVariant.allCases
        let managed = variants.compactMap { store.installed($0) }
        downloaded = Dictionary(uniqueKeysWithValues: managed.map { ($0.variant, $0) })
        partial = Dictionary(uniqueKeysWithValues: variants.map { ($0, store.partialBytes(for: $0)) })
        let manual = Installation.manual(in: documents)
        manualFormats = Set(manual.map(\.format))
        let choices = variants.compactMap { variant in
            if let copy = downloaded[variant] {
                return Installation(url: copy.directory, format: variant, downloaded: true)
            }
            return manual.first { $0.format == variant }
        }
        if choices != installations { installations = choices }
        let preferred = UserDefaults.standard.string(forKey: "trialWeightFormat")
        let next = choices.first { $0.format.rawValue == preferred } ?? choices.first
        if next != activeModel {
            stopPlayback()
            clearCandidate()
            if let clip = currentClip, let label = activeModel?.label {
                if let previousClip { try? FileManager.default.removeItem(at: previousClip.url) }
                // The previous take only needs its WAV for playback, not an
                // in-memory copy of its samples or the model that made it.
                previousClip = Preview(label: label, seed: clip.result.seed, url: clip.url)
            }
            currentClip = nil
            status = nil
            activeModel = next
            resetEngine()
            #if os(iOS)
            for choice in choices {
                var folder = choice.url
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? folder.setResourceValues(values)
            }
            #endif
        }
        ready = next != nil
        modelBytes = ready ? IrodoriV5ModelBundle.installedBytes(at: models) : nil
        let key: Set<URLResourceKey> = [.volumeAvailableCapacityKey]
        let available = (try? store.directory.resourceValues(forKeys: key).volumeAvailableCapacity)
            ?? (try? documents.resourceValues(forKeys: key).volumeAvailableCapacity)
        freeBytes = available.map { UInt64(max(0, $0)) }
        refreshDisplay()
    }

    func downloadModel(_ variant: IrodoriV5ModelVariant) {
        guard !busy, downloaded[variant] == nil else { return }
        downloading = variant
        downloadProgress = nil
        storageMessage = nil
        let operation = UUID()
        downloadID = operation
        downloadTask = run("\(variant.label) をダウンロード中…") { [self] in
            defer {
                self.downloading = nil
                self.downloadID = nil
                self.downloadProgress = nil
                self.downloadTask = nil
            }
            do {
                let target = try await self.store.install(variant, from: self.modelSource) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.downloadID == operation,
                              progress.receivedBytes >= (self.downloadProgress?.receivedBytes ?? 0) else { return }
                        self.downloadProgress = progress
                    }
                }
                UserDefaults.standard.set(target.variant.rawValue, forKey: "trialWeightFormat")
                self.storageMessage = "\(variant.label) を取得しました。合成に使えます。"
            } catch is CancellationError {
                self.storageMessage = "ダウンロードを中止しました。完了済みのファイルは再開時に再利用できます。"
            } catch let error as URLError where error.code == .cancelled {
                self.storageMessage = "ダウンロードを中止しました。"
            } catch {
                self.storageMessage = error.localizedDescription
            }
        }
    }

    func cancelDownload() { downloadTask?.cancel() }

    func removeDownloaded(_ variant: IrodoriV5ModelVariant) {
        guard let copy = downloaded[variant] else { return }
        _ = run("\(variant.label) を削除中…") {
            if self.activeModel?.url == copy.directory { await self.engine.unload() }
            try await self.store.remove(variant)
            self.storageMessage = "\(variant.label) のダウンロード版を削除しました。"
        }
    }

    func discardPartial(_ variant: IrodoriV5ModelVariant) {
        _ = run("一時ファイルを削除中…") {
            try await self.store.discardPartial(variant)
            self.storageMessage = "\(variant.label) の一時ファイルを削除しました。"
        }
    }

    func refreshDisplay() {
        if serverRunning { cachedWiFiAddress = SpeechServer.wifiAddress() }
        applyPresetsIfSettled()
        #if os(iOS)
        // UI clip playback changes the audio session category; keep the
        // silent loop mixed and playing while the server is up. While a
        // conversation or translation turn owns the audio session, the
        // loop stays suspended instead (see applyVoiceFeatureActivity).
        if serverRunning, keepaliveEnabled, !voiceFeatureActive { keepalive.maintain() }
        #endif
        if preloadID != nil, stageStarted.duration(to: .now) >= .seconds(60) {
            stopPreload(timedOut: true)
        }
        currentBytes = IrodoriV5Memory.current()
        if player?.isPlaying == false { playing = nil }
    }

    func preload() {
        guard ready, !busy else { return }
        let request: IrodoriV5Request
        do {
            request = try makeRequest(text: text.isEmpty ? Self.defaultText : text, style: style,
                                      seed: seed, reference: selectedReference)
        } catch {
            alert = AlertMessage(text: error.localizedDescription)
            return
        }
        stopPlayback()
        status = nil
        warmed = false
        let id = UUID()
        preloadID = id
        preloadStarted = Date()
        #if os(iOS)
        previousIdleSetting = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        #endif
        showPreloadStage(.preparing, id: id)
        let update: @Sendable (IrodoriV5PreloadStage) -> Void = { [weak self] stage in
            Task { @MainActor in self?.showPreloadStage(stage, id: id) }
        }
        preloadTask = Task(priority: .userInitiated) { [weak self, engine] in
            let result: Result<IrodoriV5Metrics, Error>
            do { result = .success(try await engine.preloadFirstSegment(request, progress: update)) }
            catch { result = .failure(error) }
            guard let self, self.preloadID == id else { return }
            self.finishPreload()
            switch result {
            case .success(let value):
                self.metrics = value
                self.measuringPreload = true
                self.warmed = true
                self.status = String(format: "事前ロード完了（%.1f秒）。別の文章もそのまま合成できます。", value.elapsedMS / 1000)
            case .failure(let error):
                self.alert = AlertMessage(text: error.localizedDescription)
            }
            self.refreshModels()
        }
    }

    private func showPreloadStage(_ stage: IrodoriV5PreloadStage, id: UUID) {
        guard id == preloadID else { return }
        stageStarted = .now
        switch stage {
        case .preparing: activity = "モデルを確認中"
        case .reference: activity = "参照音声を解析中"
        case .style: activity = "話し方を解析中"
        case .text: activity = "本文を解析中"
        case .generation: activity = "音声生成モデルを準備中"
        case .decoder(let index): activity = "波形復元を準備中（\(index + 1)/4）"
        }
    }

    private func finishPreload() {
        preloadID = nil
        preloadTask = nil
        preloadStarted = nil
        activity = nil
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = previousIdleSetting
        #endif
    }

    func stopPreload(timedOut: Bool = false) {
        guard preloadID != nil else { return }
        let stage = activity ?? "事前ロード"
        preloadTask?.cancel()
        finishPreload()
        // Keep the session on normal cancellation so an in-flight Core ML load
        // can be reused. Only abandon the actor when a stage stops responding.
        if timedOut {
            engine = IrodoriV5Engine(modelDirectory: models, referenceLibrary: library)
        }
        status = timedOut
            ? "「\(stage)」で60秒間進まなかったため事前ロードを中止しました。空き容量を確認して再試行してください。"
            : "事前ロードを中止しました。"
    }

    func synthesize() {
        run("音声を合成中…") {
            let request = try self.makeRequest(text: self.text, style: self.style, seed: self.seed, reference: self.selectedReference)
            let result = try await self.engine.synthesize(request)
            let clip = try await self.saveClip(result, style: request.style, previous: self.currentClip?.url)
            self.currentClip = clip
            self.measuringPreload = false
            self.metrics = result.metrics
            self.play(clip.url)
            self.history.record(rtf: result.metrics.rtf, total: result.metrics.totalRTF)
        }
    }

    // MARK: - Conversation (Phase 3)

    /// Conversation turns, translation work and the server
    /// keepalive time-share the audio session: while either voice
    /// feature is active the silent loop is suspended, and when the
    /// last one ends the loop resumes if server mode is still on.
    private func conversationActivityChanged(_ active: Bool) {
        conversationActive = active
        applyVoiceFeatureActivity()
    }

    private func translationActivityChanged(_ active: Bool) {
        translationActive = active
        applyVoiceFeatureActivity()
    }

    private func applyVoiceFeatureActivity() {
        #if os(iOS)
        if voiceFeatureActive {
            keepalive.suspend()
        } else {
            keepalive.resume()
            if serverRunning, keepaliveEnabled { keepalive.maintain() }
        }
        #endif
    }

    /// Synthesizes one reply sentence in the selected reference voice
    /// and returns the WAV file for the conversation controller to
    /// play and clean up. Uses the same request builder as the trial
    /// synthesis, so the voice, style and seed match the app settings.
    private func synthesizeConversationSentence(_ sentence: String) async throws -> URL {
        let request = try makeRequest(text: sentence, style: style, seed: seed,
                                      reference: selectedReference)
        let result = try await engine.synthesize(request)
        let folder = clipDirectory.appendingPathComponent("Conversation", isDirectory: true)
        return try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("sentence-\(UUID().uuidString.prefix(6)).wav")
            try result.writeWAV(to: url)
            return url
        }.value
    }

    /// Synthesizes one English text with Kokoro and returns the WAV
    /// file (the translation tab's English speech and its replay).
    private func synthesizeEnglishToFile(_ text: String) async throws -> URL {
        let data = try await kokoroEngine.synthesize(text: text, voice: englishVoice)
        let folder = clipDirectory.appendingPathComponent("Translation", isDirectory: true)
        return try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("english-\(UUID().uuidString.prefix(6)).wav")
            try data.write(to: url, options: .atomic)
            return url
        }.value
    }

    /// Deletes a downloaded LLM model: unloads it from the engine
    /// first when it is the loaded one, then removes the file.
    func deleteLLMModel(_ info: LLMModelInfo) {
        Task {
            await llamaEngine.unload(modelID: info.id)
            llmStore.delete(info)
        }
    }

    /// Deletes an ASR model: releases whichever engine the ASR
    /// service currently holds first, so no engine keeps a deleted
    /// file mapped, then removes the files.
    func deleteReazonASR() {
        Task {
            await asrService.releaseAll()
            asrStore.deleteReazon()
        }
    }

    func deleteWhisperASR() {
        Task {
            await asrService.releaseAll()
            asrStore.deleteWhisper()
        }
    }

    func resetPersonalityPrompt() {
        personalityPrompt = Self.defaultPersonalityPrompt
    }

    // MARK: - Server mode

    private var serverToken: UUID?
    private var cachedWiFiAddress: String?

    var serverAddress: String {
        "\(cachedWiFiAddress ?? "アドレス不明"):\(SpeechServer.port.rawValue)"
    }

    /// All ports the running server listens on, for display.
    var serverPortSummary: String {
        var parts = ["\(SpeechServer.port.rawValue) 日本語", "\(SpeechServer.englishPort.rawValue) 英語"]
        for preset in validPresets {
            parts.append("\(preset.port) \(preset.lang == "en" ? "英語" : "日本語")プリセット")
        }
        return parts.joined(separator: "　")
    }

    /// Honest one-line state: the keepalive is best-effort, so background
    /// operation is reported as such, never as a guarantee.
    var serverStateText: String? {
        guard serverRunning else { return nil }
        if inBackground {
            #if os(iOS)
            if keepaliveEnabled, keepalive.isPlaying {
                return "バックグラウンドで待ち受け中です（無音再生で維持しています）。"
            }
            #endif
            return "バックグラウンドでは止まっている可能性があります。開くと再開します。"
        }
        return "このアプリを開いている間、待ち受けます。"
    }

    func toggleServer() {
        if serverRunning { stopServer() } else { startServer() }
    }

    /// The presets that can actually be listened on: a preset whose port
    /// collides with a built-in port or an earlier preset is skipped (and
    /// reported via `presetNote`, refreshed whenever presets are saved).
    private var validPresets: [ServerPreset] {
        var used: Set<Int> = [Int(SpeechServer.port.rawValue), Int(SpeechServer.englishPort.rawValue)]
        var valid: [ServerPreset] = []
        for preset in presets {
            guard (1...65535).contains(preset.port), !used.contains(preset.port) else { continue }
            used.insert(preset.port)
            valid.append(preset)
        }
        return valid
    }

    private func refreshPresetNote() {
        let valid = Set(validPresets.map(\.id))
        let skipped = presets.filter { !valid.contains($0.id) }.map(\.port)
        presetNote = skipped.isEmpty ? nil
            : "ポート \(skipped.map(String.init).joined(separator: ", ")) は重複しているため使われていません。"
    }

    private func serverEndpoints() -> [SpeechServer.Endpoint] {
        var endpoints = [
            SpeechServer.Endpoint(port: SpeechServer.port, defaults: .none, isPrimary: true),
            SpeechServer.Endpoint(port: SpeechServer.englishPort,
                                  defaults: ServerPortDefaults(lang: "en"), isPrimary: false),
        ]
        for preset in validPresets {
            guard let port = NWEndpoint.Port(rawValue: UInt16(preset.port)) else { continue }
            endpoints.append(SpeechServer.Endpoint(port: port, defaults: preset.portDefaults, isPrimary: false))
        }
        return endpoints
    }

    func startServer() {
        guard ready, speechServer == nil else { return }
        let token = UUID()
        serverToken = token
        cachedWiFiAddress = SpeechServer.wifiAddress()
        presetRestartPending = false
        let server = SpeechServer(endpoints: serverEndpoints(), gate: synthesisGate, synthesize: { [weak self] request in
            guard let self else { throw IrodoriV5Error.input("サーバーが停止しました。") }
            return try await self.synthesizeForServer(request)
        }, onStatus: { [weak self] message in
            Task { @MainActor in
                guard let self, self.serverToken == token else { return }
                self.serverStatus = message
            }
        }, onFailure: { [weak self] message in
            Task { @MainActor in
                guard let self, self.serverToken == token else { return }
                self.handleServerFailure(message)
            }
        }, onWarning: { [weak self] message in
            Task { @MainActor in
                guard let self, self.serverToken == token else { return }
                self.serverStatus = message
            }
        })
        speechServer = server
        serverRunning = true
        serverStatus = nil
        appliedPresets = presets
        #if os(iOS)
        serverIdleSetting = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        applyKeepalive()
        #endif
        server.start()
    }

    func stopServer() {
        presetRestartPending = false
        guard serverRunning || speechServer != nil else { return }
        speechServer?.stop()
        speechServer = nil
        serverToken = nil
        serverRunning = false
        serverStatus = nil
        #if os(iOS)
        keepalive.stop()
        UIApplication.shared.isIdleTimerDisabled = serverIdleSetting
        #endif
    }

    private func handleServerFailure(_ message: String) {
        speechServer?.stop()
        speechServer = nil
        serverToken = nil
        serverRunning = false
        serverStatus = message
        #if os(iOS)
        keepalive.stop()
        UIApplication.shared.isIdleTimerDisabled = serverIdleSetting
        #endif
    }

    private func applyKeepalive() {
        #if os(iOS)
        if serverRunning, keepaliveEnabled, !voiceFeatureActive {
            keepalive.start()
        } else {
            keepalive.stop()
        }
        #endif
    }

    /// Called from the view on scene-phase changes. The server no longer
    /// stops when the app leaves the foreground (that is what the keepalive
    /// is for); only the honest state flag changes.
    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            inBackground = false
            refreshModels()
        case .background:
            inBackground = true
        default:
            break
        }
    }

    // MARK: - Port presets

    private func persistPresets() {
        presetsEditedAt = Date()
        refreshPresetNote()
        if let data = try? JSONEncoder().encode(presets) {
            UserDefaults.standard.set(data, forKey: "serverPresets")
        }
    }

    func addPreset() {
        let used = Set(presets.map(\.port))
        var port = 50025
        while used.contains(port) { port += 1 }
        presets.append(ServerPreset(port: port))
    }

    func removePreset(_ preset: ServerPreset) {
        presets.removeAll { $0.id == preset.id }
    }

    /// Applies edited presets to the running server once editing has been
    /// quiet for two seconds (called from the one-second UI ticker).
    private func applyPresetsIfSettled() {
        guard serverRunning, presets != appliedPresets,
              let editedAt = presetsEditedAt,
              Date().timeIntervalSince(editedAt) > 2 else { return }
        appliedPresets = presets
        // Go through the normal stop path so the idle timer and the
        // keepalive are restored consistently, then restart after a short
        // delay: NWListener cancellation is asynchronous, and rebinding
        // 50022 immediately can fail while the old socket is still bound.
        stopServer()
        presetRestartPending = true
        let snapshot = presets
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, self.presetRestartPending, !self.serverRunning,
                  self.presets == snapshot else { return }
            self.presetRestartPending = false
            self.startServer()
            if self.serverRunning { self.serverStatus = "プリセットを反映しました。" }
        }
    }

    // MARK: - Server synthesis

    /// Resolves one LAN request and synthesizes it. Resolution order:
    /// request field, then the port's preset, then the UI selection.
    /// Every request that reaches this funnel is recorded in
    /// `serverHistory`, with the resolved voice on success and the error
    /// message on failure.
    private func synthesizeForServer(_ request: ServerSynthesisRequest) async throws -> Data {
        let lang = request.lang ?? request.portDefaults.lang ?? "ja"
        // Best-known voice label, used when resolution itself fails
        // (unknown name, busy engine); replaced by the resolved name
        // once resolution succeeds.
        var voiceName = request.voice
            ?? (lang == "en" ? request.portDefaults.englishVoice : request.portDefaults.referenceName)
            ?? ""
        do {
            guard !busy else {
                throw IrodoriV5Error.input("アプリ側で処理中です。少し待ってから再送してください。")
            }
            if lang == "en" {
                let voice = try resolveEnglishVoice(request)
                voiceName = voice
                let data = try await kokoroEngine.synthesize(text: request.text, voice: voice)
                serverHistory.record(port: request.port, lang: lang, voiceName: voiceName,
                                     text: request.text,
                                     outcome: serverOutcome(of: data))
                return data
            }
            let reference = try resolveReference(request)
            voiceName = reference?.title ?? "（参照音声なし）"
            let resolvedSeed = request.seed ?? request.portDefaults.seed
                ?? UInt32(self.seed.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 11
            let resolvedStyle = request.style ?? request.portDefaults.style ?? self.style
            let irodoriRequest = IrodoriV5Request(
                text: request.text, style: resolvedStyle, seed: resolvedSeed,
                referenceURL: reference.map { library.url(for: $0) })
            let result = try await engine.synthesize(irodoriRequest)
            let folder = clipDirectory
            let data = try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appendingPathComponent("server-\(UUID().uuidString.prefix(6)).wav")
                defer { try? FileManager.default.removeItem(at: url) }
                try result.writeWAV(to: url)
                return try Data(contentsOf: url)
            }.value
            serverHistory.record(port: request.port, lang: lang, voiceName: voiceName,
                                 text: request.text,
                                 outcome: serverOutcome(of: data))
            return data
        } catch {
            serverHistory.record(port: request.port, lang: lang, voiceName: voiceName,
                                 text: request.text,
                                 outcome: .failure(message: Self.serverHistoryErrorMessage(for: error)))
            throw error
        }
    }

    /// The history outcome for a job that produced audio. The only
    /// canceller of a server job is the server's own time budget: when
    /// it fired, the caller already received a timeout error, so the
    /// entry must not claim a success the caller never saw.
    private func serverOutcome(of data: Data) -> ServerSynthesisHistory.Entry.Outcome {
        Task.isCancelled
            ? .failure(message: Self.serverTimeoutHistoryMessage)
            : .success(durationSeconds: WAVDuration.seconds(of: data))
    }

    private static let serverTimeoutHistoryMessage =
        "サーバー側の制限時間（\(Int(SpeechServer.synthesisTimeoutSeconds))秒）を超えたため中断されました"

    private static func serverHistoryErrorMessage(for error: Error) -> String {
        Task.isCancelled ? serverTimeoutHistoryMessage : error.localizedDescription
    }

    /// Finds a reference voice by title (exact match first, then
    /// case-insensitive, so a lowercase "canon" from a speech.cpp-style
    /// client still finds the "Canon" reference).
    private func findReference(named name: String) -> IrodoriV5Reference? {
        references.first { $0.title == name }
            ?? references.first { $0.title.lowercased() == name.lowercased() }
    }

    private func resolveReference(_ request: ServerSynthesisRequest) throws -> IrodoriV5Reference? {
        let name = request.voice ?? request.portDefaults.referenceName
        guard let name, !name.isEmpty else { return selectedReference }
        if let found = findReference(named: name) { return found }
        if request.voice != nil, request.strictVoice {
            throw ServerRequestError.unknownVoice(name)
        }
        // Tolerant path (and preset typos): fall back to the UI selection.
        return selectedReference
    }

    private func resolveEnglishVoice(_ request: ServerSynthesisRequest) throws -> String {
        let name = request.voice ?? request.portDefaults.englishVoice
        guard let name, !name.isEmpty else { return englishVoice }
        if KokoroEngine.isKnownVoice(name) { return name }
        if request.voice != nil, request.strictVoice {
            throw ServerRequestError.unknownVoice(name)
        }
        return englishVoice
    }

    /// UI test for the English engine: synthesizes a line with the selected
    /// English voice and plays it.
    func testEnglish(text: String) {
        run("英語音声を合成中…") {
            let data = try await self.kokoroEngine.synthesize(text: text, voice: self.englishVoice)
            let folder = self.clipDirectory
            let url = try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent("english-test.wav")
                try data.write(to: file, options: .atomic)
                return file
            }.value
            self.play(url)
        }
    }

    func importReference(_ url: URL) {
        run("参照音声を登録中…") {
            let (item, clipped) = try await self.engine.importReference(from: url)
            self.reloadReferences()
            self.select(item)
            self.status = clipped ? "先頭30秒を参照音声として登録しました。" : "参照音声を登録しました。"
        }
    }

    func createCandidate(text: String, style: String, seed: String) {
        run("参照音声の候補を生成中…") {
            let request = try self.makeRequest(text: text, style: style, seed: seed, reference: nil)
            let result = try await self.engine.synthesize(request)
            self.candidate = try await self.saveClip(result, style: request.style, previous: self.candidate?.url)
        }
    }

    func saveAsReference(_ clip: Clip, title: String, onSaved: @escaping @MainActor () -> Void = {}) {
        run("参照音声を登録中…") {
            let limit = IrodoriV5Audio.referenceLimitSeconds * IrodoriV5Audio.sampleRate
            let samples = Array(clip.result.samples.prefix(limit))
            let item = try await self.engine.saveReference(samples: samples, title: title, origin: .generated,
                                                           seed: clip.result.seed, style: clip.style)
            self.reloadReferences()
            self.select(item)
            self.status = samples.count < clip.result.samples.count
                ? "生成した音声の先頭30秒を参照に設定しました。"
                : "生成した音声を参照に設定しました。"
            onSaved()
        }
    }

    func select(_ item: IrodoriV5Reference?) {
        selectedReference = item
        UserDefaults.standard.set(item?.id.uuidString, forKey: "trialReferenceID")
    }

    func delete(_ item: IrodoriV5Reference) {
        run("参照音声を削除中…") {
            try await self.engine.removeReference(item)
            if self.selectedReference?.id == item.id { self.select(nil) }
            self.reloadReferences()
        }
    }

    func previewReference(_ item: IrodoriV5Reference) { play(library.url(for: item)) }

    func play(_ url: URL) {
        if playing == url {
            stopPlayback()
            return
        }
        stopPlayback()
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            #endif
            let audio = try AVAudioPlayer(contentsOf: url)
            guard audio.play() else { throw IrodoriV5Error.input("音声を再生できませんでした。") }
            player = audio
            playing = url
        } catch { alert = AlertMessage(text: error.localizedDescription) }
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playing = nil
    }

    func clearCandidate() {
        guard let candidate else { return }
        if playing == candidate.url { stopPlayback() }
        try? FileManager.default.removeItem(at: candidate.url)
        self.candidate = nil
    }

    private func reloadReferences() {
        do { references = try library.list() }
        catch { alert = AlertMessage(text: error.localizedDescription) }
    }

    private func makeRequest(text: String, style: String, seed: String, reference: IrodoriV5Reference?) throws -> IrodoriV5Request {
        guard let value = UInt32(seed.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw IrodoriV5Error.input("seed は0〜4294967295の整数で指定してください。")
        }
        return IrodoriV5Request(text: text, style: style, seed: value, referenceURL: reference.map { library.url(for: $0) })
    }

    private func saveClip(_ result: IrodoriV5Result, style: String, previous: URL?) async throws -> Clip {
        let folder = clipDirectory
        let url = try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let new = folder.appendingPathComponent("Irodori-\(String(result.seed))-\(UUID().uuidString.prefix(6)).wav")
            try result.writeWAV(to: new)
            return new
        }.value
        if let previous {
            if playing == previous { stopPlayback() }
            try? FileManager.default.removeItem(at: previous)
        }
        return Clip(result: result, url: url, style: style)
    }

    @discardableResult
    private func run(_ activity: String, _ action: @escaping @MainActor () async throws -> Void) -> Task<Void, Never>? {
        guard !busy else { return nil }
        self.activity = activity
        status = nil
        stopPlayback()
        return Task {
            defer {
                self.activity = nil
                self.refreshModels()
            }
            do { try await action() }
            catch { self.alert = AlertMessage(text: error.localizedDescription) }
        }
    }
}
