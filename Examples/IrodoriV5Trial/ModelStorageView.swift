import IrodoriTTSV5
import SwiftUI

struct ModelStorageView: View {
    private enum Removal {
        case installed(IrodoriV5ModelVariant)
        case partial(IrodoriV5ModelVariant)
        case llm(LLMModelInfo)
        case reazonASR
        case whisperASR
    }

    @ObservedObject var model: TrialViewModel
    /// Reference-voice import/build/delete live in the root view (the
    /// file importer, the builder sheet and the delete confirmation
    /// are installed there); this tab only raises the requests.
    @Binding var importingReference: Bool
    @Binding var buildingReference: Bool
    var requestDeleteReference: (IrodoriV5Reference) -> Void
    @State private var removal: Removal?
    @State private var confirming = false
    @State private var englishTestText = KokoroEngine.testText

    var body: some View {
        List {
            Section {
                LabeledContent("端末の空き容量", value: formatBytes(model.freeBytes))
                if let message = model.storageMessage {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
            ForEach(IrodoriV5ModelVariant.allCases, id: \.self) { variant in
                Section(variant == .int8 ? "INT8 · 推奨" : "FP16") {
                    variantRow(variant)
                }
            }
            Section("英語モデル（Kokoro）") {
                switch model.kokoroEngine.state {
                case .notDownloaded:
                    Text("未ダウンロード（約224 MB）。ポート \(SpeechServer.englishPort.rawValue) の英語合成に使います。")
                        .font(.caption).foregroundStyle(.secondary)
                    Button { model.kokoroEngine.download() } label: {
                        Label("英語モデルをダウンロード", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.bordered)
                case .downloading:
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(model.kokoroEngine.isRestoring ? "保存済みのモデルを読み込み中…" : "ダウンロード中…").font(.subheadline)
                        Spacer()
                        Button("中止") { model.kokoroEngine.cancelDownload() }.buttonStyle(.bordered)
                    }
                case .ready:
                    Text("利用できます。").font(.caption).foregroundStyle(.secondary)
                    if model.kokoroEngine.isWarmingUp {
                        Text("初回合成の準備中…").font(.caption).foregroundStyle(.secondary)
                    }
                    if let warmupError = model.kokoroEngine.warmupError {
                        Text("初回合成の準備でエラーがありました: \(warmupError)")
                            .font(.caption).foregroundStyle(.orange)
                    }
                case .failed(let message):
                    Text("読み込みに失敗しました: \(message)").font(.caption).foregroundStyle(.red)
                    Button { model.kokoroEngine.download() } label: {
                        Label("再試行", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                }
                Picker("英語の声", selection: $model.englishVoice) {
                    ForEach(KokoroEngine.uiVoices, id: \.self) { voice in Text(voice).tag(voice) }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    TextField("English test text", text: $englishTestText)
                        .textFieldStyle(.roundedBorder)
                    Button("テスト再生") { model.testEnglish(text: englishTestText) }
                        .buttonStyle(.bordered)
                        .disabled(!model.kokoroEngine.isReady || model.busy)
                }
            }
            Section("端末内 LLM") {
                ForEach(LLMModelRegistry.all) { info in
                    llmRow(info)
                }
            }
            Section {
                reazonRow
                whisperRow
                Picker("会話タブの音声認識", selection: Binding(
                    get: { model.asrStore.conversationEngine },
                    set: { model.asrStore.conversationEngine = $0 })) {
                    ForEach(ConversationASREngine.allCases) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            } header: {
                Text("音声認識（ASR）")
            } footer: {
                Text("ReazonSpeech は日本語専用で会話タブ向き、Whisper は日英両対応で翻訳タブ（言語の自動判定を含む）に使います。2つの認識エンジンは同時に読み込まず、使う方だけを読み込みます。")
            }
            Section {
                TextEditor(text: $model.personalityPrompt)
                    .frame(minHeight: 96)
                Button("デフォルトに戻す") { model.resetPersonalityPrompt() }
            } header: {
                Text("会話の性格")
            } footer: {
                Text("会話タブの相手の性格（システムプロンプト）です。変更は次の返事から反映されます。")
            }
            Section {
                Button { importingReference = true } label: { Label("ファイルから追加", systemImage: "folder.badge.plus") }
                Button { buildingReference = true } label: { Label("seedと指示から作る", systemImage: "waveform.badge.plus") }
            } header: {
                Text("参照音声")
            } footer: {
                Text("WAV、M4A、MP3 などを登録できます。30秒を超える音声は先頭30秒を使います。")
            }
            .disabled(!model.ready || model.busy)
            Section {
                Text("利用許可のある録音を使ってください。他の人の声を再現するには、本人の明示的な同意が必要です。")
                    .font(.subheadline)
                Text("無断のなりすましや、人を欺いたり誤情報を広めたりするための利用は禁止です。")
                    .font(.subheadline)
            }
            Section("登録済み") {
                Button { model.select(nil) } label: {
                    HStack {
                        Text("参照音声なし").foregroundStyle(.primary)
                        Spacer()
                        if model.selectedReference == nil { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
                ForEach(model.references) { item in
                    HStack(spacing: 12) {
                        Button { model.select(item) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.title).foregroundStyle(.primary)
                                Text(referenceDetails(item)).font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if model.selectedReference?.id == item.id { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        Button { model.previewReference(item) } label: {
                            Image(systemName: "play.circle").font(.title2)
                        }
                        .accessibilityLabel("参照音声を試聴")
                        #if os(macOS)
                        Button(role: .destructive) { requestDeleteReference(item) } label: { Image(systemName: "trash") }
                        .accessibilityLabel("参照音声を削除")
                        #endif
                    }
                    .buttonStyle(.borderless)
                    .swipeActions {
                        Button(role: .destructive) { requestDeleteReference(item) } label: {
                            Label("削除", systemImage: "trash")
                        }
                    }
                }
            }
            .disabled(model.busy)
            if model.activity != nil || model.status != nil {
                Section { statusLine }
            }
            Section {
                LicenseButton()
            }
        }
        .navigationTitle("モデル")
        .confirmationDialog("モデルを削除しますか？", isPresented: $confirming,
                            titleVisibility: .visible, presenting: removal) { item in
            Button("削除", role: .destructive) {
                switch item {
                case let .installed(variant): model.removeDownloaded(variant)
                case let .partial(variant): model.discardPartial(variant)
                case let .llm(info): model.deleteLLMModel(info)
                case .reazonASR: model.deleteReazonASR()
                case .whisperASR: model.deleteWhisperASR()
                }
            }
        } message: { item in
            switch item {
            case let .installed(variant): Text("\(variant.label) のダウンロード版を端末から削除します。")
            case let .partial(variant): Text("\(variant.label) のダウンロード途中のファイルを削除します。")
            case let .llm(info): Text("\(info.displayName) を端末から削除します。")
            case .reazonASR: Text("ReazonSpeech モデルを端末から削除します。")
            case .whisperASR: Text("Whisper モデルを端末から削除します。")
            }
        }
        .onAppear { model.refreshModels() }
    }

    @ViewBuilder
    private func llmRow(_ info: LLMModelInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(info.displayName).font(.subheadline.weight(.semibold))
            Text(info.detail).font(.caption).foregroundStyle(.secondary)
            switch model.llmStore.state(for: info) {
            case .notDownloaded:
                Text("未ダウンロード（\(formatBytes(UInt64(info.sizeBytes)))）。会話タブで使います。")
                    .font(.caption).foregroundStyle(.secondary)
                Button { model.llmStore.download(info) } label: {
                    Label("ダウンロード", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.bordered)
            case .downloading:
                if let progress = model.llmStore.progress[info.id] {
                    ProgressView(value: progress.fraction) {
                        Text("ダウンロード中…")
                    } currentValueLabel: {
                        Text("\(formatBytes(progress.receivedBytes)) / \(formatBytes(progress.totalBytes))")
                            .monospacedDigit()
                    }
                } else {
                    ProgressView("ダウンロード中…")
                }
                Button("中止") { model.llmStore.cancelDownload(info) }.buttonStyle(.bordered)
            case .ready:
                if model.llmStore.selectedModelID == info.id {
                    Label("使用中", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                } else {
                    Button { model.llmStore.select(info) } label: {
                        Label("このモデルを使う", systemImage: "checkmark.circle")
                    }
                }
                Button(role: .destructive) { confirm(.llm(info)) } label: {
                    Label("モデルを削除", systemImage: "trash")
                }
                .disabled(model.conversation.phase != .idle || model.translation.phase != .idle)
            case .failed(let message):
                Text("失敗しました: \(message)").font(.caption).foregroundStyle(.red)
                Button { model.llmStore.download(info) } label: {
                    Label("再試行", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var reazonRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("ReazonSpeech（日本語）").font(.subheadline.weight(.semibold))
            Text("NeMo v2 の Q4_K 版を speech.cpp で実行します。会話タブの日本語認識に使います。")
                .font(.caption).foregroundStyle(.secondary)
            switch model.asrStore.reazonState {
            case .notDownloaded:
                Text("未ダウンロード（約357 MB）。")
                    .font(.caption).foregroundStyle(.secondary)
                Button { model.asrStore.downloadReazon() } label: {
                    Label("ダウンロード", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.bordered)
            case .downloading:
                if let progress = model.asrStore.reazonProgress {
                    ProgressView(value: progress.fraction) {
                        Text("ダウンロード中…")
                    } currentValueLabel: {
                        Text("\(formatBytes(progress.receivedBytes)) / \(formatBytes(progress.totalBytes))")
                            .monospacedDigit()
                    }
                } else {
                    ProgressView("ダウンロード中…")
                }
                Button("中止") { model.asrStore.cancelReazonDownload() }.buttonStyle(.bordered)
            case .ready:
                Label("利用できます", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                Button(role: .destructive) { confirm(.reazonASR) } label: {
                    Label("モデルを削除", systemImage: "trash")
                }
                .disabled(model.conversation.phase != .idle || model.translation.phase != .idle)
            case .failed(let message):
                Text("失敗しました: \(message)").font(.caption).foregroundStyle(.red)
                Button { model.asrStore.downloadReazon() } label: {
                    Label("再試行", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var whisperRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Whisper large-v3-turbo（日英）").font(.subheadline.weight(.semibold))
            Text("圧縮版（約626 MB）を WhisperKit で実行します。翻訳タブと、言語の自動判定（ミックス）に使います。")
                .font(.caption).foregroundStyle(.secondary)
            switch model.asrStore.whisperState {
            case .notDownloaded:
                Text("未ダウンロード（約626 MB）。")
                    .font(.caption).foregroundStyle(.secondary)
                Button { model.asrStore.downloadWhisper() } label: {
                    Label("ダウンロード", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.bordered)
            case .downloading:
                if let fraction = model.asrStore.whisperProgress {
                    ProgressView(value: fraction) {
                        Text("ダウンロード中…")
                    } currentValueLabel: {
                        Text("\(Int(fraction * 100))%").monospacedDigit()
                    }
                } else {
                    ProgressView("ダウンロード中…")
                }
                Button("中止") { model.asrStore.cancelWhisperDownload() }.buttonStyle(.bordered)
            case .ready:
                Label("利用できます", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                if let summary = model.asrStore.whisperComputeSummary {
                    Text("読み込み方式: \(summary)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button(role: .destructive) { confirm(.whisperASR) } label: {
                    Label("モデルを削除", systemImage: "trash")
                }
                .disabled(model.conversation.phase != .idle || model.translation.phase != .idle)
            case .failed(let message):
                Text("失敗しました: \(message)").font(.caption).foregroundStyle(.red)
                Button { model.asrStore.downloadWhisper() } label: {
                    Label("再試行", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 4)
    }

    private func referenceDetails(_ item: IrodoriV5Reference) -> String {
        let seconds = String(format: "%.1f秒", item.seconds)
        return item.seed.map { "\(seconds) · seed \(String($0))" } ?? seconds
    }

    /// The trial status line, shown here because reference building
    /// and preview report through the view model's activity/status.
    @ViewBuilder private var statusLine: some View {
        if let started = model.preloadStarted, let activity = model.activity {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(activity)
                    Text(started, style: .timer).monospacedDigit().fixedSize()
                    Spacer(minLength: 0)
                    Button("中止") { model.stopPreload() }.buttonStyle(.bordered)
                }
                Text("最初の区間を使って準備します。初回は数十秒かかることがあります。")
                    .font(.caption).foregroundStyle(.secondary)
            }.font(.subheadline)
        } else if let activity = model.activity {
            HStack(spacing: 10) { ProgressView(); Text(activity) }.font(.subheadline)
                .accessibilityElement(children: .combine)
        } else if let status = model.status {
            Text(status).font(.footnote).foregroundStyle(.secondary)
        } else if !model.ready {
            #if os(iOS)
            Text("ファイルアプリの「このiPhone内」→「Irodori V5」に、Models-INT8 または Models フォルダを配置してください。")
                .font(.footnote).foregroundStyle(.secondary)
            #else
            Text("アプリと同じ場所に Models-INT8 または Models フォルダを配置してください。")
                .font(.footnote).foregroundStyle(.secondary)
            #endif
        }
    }

    @ViewBuilder
    private func variantRow(_ variant: IrodoriV5ModelVariant) -> some View {
        #if os(iOS)
        if model.manualFormats.contains(variant) {
            Text("ファイルでの場所：このiPhone内 → Irodori V5 → \(variant.localFolder)")
                .font(.footnote).foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        #endif
        if model.downloading == variant {
            VStack(alignment: .leading, spacing: 8) {
                if let progress = model.downloadProgress {
                    ProgressView(value: progress.fraction) {
                        Text(progress.receivedBytes == progress.totalBytes ? "ファイルを検証中…" : "ダウンロード中…")
                    } currentValueLabel: {
                        Text("\(formatBytes(progress.receivedBytes)) / \(formatBytes(progress.totalBytes))")
                            .monospacedDigit()
                    }
                } else {
                    ProgressView("配布情報を確認中…")
                }
                Button("中止") { model.cancelDownload() }.buttonStyle(.borderless)
            }
            .padding(.vertical, 4)
        } else if let copy = model.downloaded[variant] {
            LabeledContent("ダウンロード済み",
                           value: "\(formatBytes(IrodoriV5ModelBundle.installedBytes(at: copy.directory))) · \(copy.bundleVersion)")
            if model.activeModel?.format != variant {
                Button { model.chooseModel(variant) } label: { Label("このモデルを使う", systemImage: "checkmark.circle") }
                    .disabled(model.busy)
            } else {
                Label("使用中", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
            Button(role: .destructive) { confirm(.installed(variant)) } label: {
                Label("ダウンロード版を削除", systemImage: "trash")
            }
            .disabled(model.busy)
        } else {
            if model.manualFormats.contains(variant) {
                Label("手動配置済み", systemImage: "folder").foregroundStyle(.secondary)
                if model.activeModel?.format != variant {
                    Button("手動配置モデルを使う") { model.chooseModel(variant) }.disabled(model.busy)
                }
            }
            let partial = model.partial[variant] ?? 0
            Button { model.downloadModel(variant) } label: {
                Label(partial > 0 ? "ダウンロードを再開" : "Hugging Faceからダウンロード",
                      systemImage: "arrow.down.circle")
            }
            .disabled(model.busy)
            Text(variant == .int8 ? "約1.46 GiB" : "約2.23 GiB")
                .font(.footnote).foregroundStyle(.secondary)
            if partial > 0 {
                Button(role: .destructive) { confirm(.partial(variant)) } label: {
                    Label("一時ファイルを削除（\(formatBytes(partial))）", systemImage: "trash")
                }
                .disabled(model.busy)
            }
        }
    }

    private func confirm(_ item: Removal) {
        removal = item
        confirming = true
    }

    private func formatBytes(_ value: UInt64?) -> String {
        guard let value else { return "計測中" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }
}
