import IrodoriTTSV5
import SwiftUI

struct ModelStorageView: View {
    private enum Removal {
        case installed(IrodoriV5ModelVariant)
        case partial(IrodoriV5ModelVariant)
    }

    @ObservedObject var model: TrialViewModel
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
                }
            }
        } message: { item in
            switch item {
            case let .installed(variant): Text("\(variant.label) のダウンロード版を端末から削除します。")
            case let .partial(variant): Text("\(variant.label) のダウンロード途中のファイルを削除します。")
            }
        }
        .onAppear { model.refreshModels() }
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
