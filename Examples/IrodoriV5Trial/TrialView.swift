import IrodoriTTSV5
import Combine
import SwiftUI
import UniformTypeIdentifiers

private let indigo = Color(red: 0.29, green: 0.26, blue: 0.66)
private let lightIndigo = Color(red: 0.69, green: 0.69, blue: 1.0)
#if os(macOS)
private let canvas = Color(nsColor: .windowBackgroundColor)
private let panel = Color.primary.opacity(0.055)
private let editor = Color(nsColor: .textBackgroundColor)
#else
private let canvas = Color(uiColor: .systemGroupedBackground)
private let panel = Color(uiColor: .secondarySystemGroupedBackground)
private let editor = Color(uiColor: .tertiarySystemFill)
#endif

struct TrialView: View {
    private enum Page { case conversation, translation, server, models }

    @StateObject var model: TrialViewModel
    @State private var page = Page.conversation
    @State private var importing = false
    @State private var building = false
    @State private var pendingDeletion: IrodoriV5Reference?
    @State private var showingDeletion = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(model: TrialViewModel) {
        _model = StateObject(wrappedValue: model)
    }

    var body: some View {
        TabView(selection: $page) {
            NavigationStack {
                ConversationView(model: model, controller: model.conversation) {
                    page = .models
                }
            }
            .tabItem { Label("会話", systemImage: "message") }
            .tag(Page.conversation)
            NavigationStack {
                TranslationView(model: model, controller: model.translation) {
                    page = .models
                }
            }
            .tabItem { Label("翻訳", systemImage: "character.bubble") }
            .tag(Page.translation)
            NavigationStack { server }
                .tabItem { Label("サーバー", systemImage: "antenna.radiowaves.left.and.right") }
                .tag(Page.server)
            NavigationStack {
                ModelStorageView(model: model, importingReference: $importing,
                                 buildingReference: $building) { item in
                    pendingDeletion = item
                    showingDeletion = true
                }
            }
            .tabItem { Label("モデル", systemImage: "internaldrive") }
            .tag(Page.models)
        }
        .tint(colorScheme == .dark ? lightIndigo : indigo)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: false) { result in
            switch result {
            case let .success(urls):
                if let url = urls.first { model.importReference(url) }
            case let .failure(error):
                if (error as NSError).code != NSUserCancelledError {
                    model.alert = .init(text: error.localizedDescription)
                }
            }
        }
        .sheet(isPresented: $building, onDismiss: model.clearCandidate) {
            ReferenceBuilder(model: model, initialStyle: model.style, initialSeed: model.seed)
        }
        .alert(item: Binding(get: { building ? nil : model.alert }, set: { model.alert = $0 })) { message in
            trialAlert(message)
        }
        .confirmationDialog("参照音声を削除しますか？", isPresented: $showingDeletion, titleVisibility: .visible,
                            presenting: pendingDeletion) { item in
            Button("削除", role: .destructive) { model.delete(item) }
        } message: { item in
            Text(item.title)
        }
        .onReceive(ticker) { _ in
            if model.ready { model.refreshDisplay() } else { model.refreshModels() }
        }
        .onChange(of: scenePhase) { _, phase in
            model.scenePhaseChanged(phase)
        }
        .onChange(of: page) { old, _ in
            // One microphone, one set of engines: a session never
            // keeps running on a tab the user has left (it would
            // record the other tab's spoken output, and both tabs
            // would fight over the shared ASR service).
            if old == .conversation { model.conversation.stop() }
            if old == .translation { model.translation.stop() }
        }
    }

    private var server: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                section {
                    Toggle(isOn: Binding(get: { model.serverRunning }, set: { _ in model.toggleServer() })) {
                        Label("サーバーモード", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .disabled(!model.ready && !model.serverRunning)
                    if model.serverRunning {
                        Text("待ち受け中　\(model.serverAddress)")
                            .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        Text(model.serverPortSummary)
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        if let stateText = model.serverStateText {
                            Text(stateText).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $model.keepaliveEnabled) {
                        Label("バックグラウンドでも維持（無音再生）", systemImage: "moon.zzz")
                    }
                    .font(.subheadline)
                    Text("オンの間は無音の音声を再生し続けて、アプリを閉じてもサーバーが応答できるようにします。電池を消費し、iOSの判断で止まることもあります。")
                        .font(.caption).foregroundStyle(.secondary)
                    if let serverStatus = model.serverStatus {
                        Text(serverStatus).font(.caption).foregroundStyle(.secondary)
                    }
                }
                presetSection
                historySection
            }
            .padding(.horizontal, 16)
            #if os(macOS)
            .padding(.top, 12)
            .frame(maxWidth: 740)
            #endif
            .padding(.bottom, 24)
        }
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .background(canvas)
        .navigationTitle("サーバー")
    }

    private var presetSection: some View {
        section {
            HStack {
                Text("ポートプリセット").font(.headline)
                Spacer()
                Button { model.addPreset() } label: { Label("追加", systemImage: "plus") }
                    .buttonStyle(.borderless)
            }
            Text("ポートごとに声とseedを固定できます。変更は数秒後に自動で反映されます。")
                .font(.caption).foregroundStyle(.secondary)
            if let note = model.presetNote {
                Text(note).font(.caption).foregroundStyle(.orange)
            }
            ForEach($model.presets) { $preset in
                presetEditor($preset)
            }
        }
    }

    private var historySection: some View {
        section {
            HStack {
                Text("合成履歴").font(.headline)
                Spacer()
                if !model.serverHistory.entries.isEmpty {
                    Button(role: .destructive) { model.serverHistory.clear() } label: {
                        Label("すべて消去", systemImage: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Text("サーバー経由の合成リクエストです（新しい順、最大\(ServerSynthesisHistory.limit)件、アプリを閉じると消えます）。")
                .font(.caption).foregroundStyle(.secondary)
            if model.serverHistory.entries.isEmpty {
                Text("まだ履歴がありません。").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(model.serverHistory.entries) { entry in
                    historyRow(entry)
                }
            }
        }
    }

    private func historyRow(_ entry: ServerSynthesisHistory.Entry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(entry.date, format: .dateTime.hour().minute().second())
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Text("ポート \(String(entry.port))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Text(entry.lang == "en" ? "英語" : "日本語")
                    .font(.caption).foregroundStyle(.secondary)
                if !entry.voiceName.isEmpty {
                    Text(entry.voiceName)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                switch entry.outcome {
                case .success(let duration):
                    if let duration {
                        Text(String(format: "成功（%.1f秒）", duration))
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("成功").font(.caption).foregroundStyle(.secondary)
                    }
                case .failure:
                    Text("失敗").font(.caption.weight(.semibold)).foregroundStyle(.red)
                }
            }
            Text(entry.text).font(.subheadline).lineLimit(2)
            if case .failure(let message) = entry.outcome {
                Text(message).font(.caption).foregroundStyle(.red).lineLimit(3)
            }
        }
        .padding(10)
        .background(editor, in: RoundedRectangle(cornerRadius: 12))
    }

    private func presetEditor(_ preset: Binding<ServerPreset>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("ポート").font(.subheadline.weight(.semibold))
                TextField("50025", value: preset.port, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                    .frame(maxWidth: 90)
                Picker("言語", selection: preset.lang) {
                    Text("日本語").tag("ja")
                    Text("英語").tag("en")
                }
                .pickerStyle(.segmented)
                Button(role: .destructive) { model.removePreset(preset.wrappedValue) } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("プリセットを削除")
            }
            if preset.wrappedValue.lang == "en" {
                Picker("英語の声", selection: preset.englishVoice) {
                    Text("画面の選択").tag("")
                    ForEach(KokoroEngine.uiVoices, id: \.self) { voice in Text(voice).tag(voice) }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Picker("参照音声", selection: preset.referenceName) {
                    Text("画面の選択").tag("")
                    ForEach(model.references) { item in Text(item.title).tag(item.title) }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Text("seed").font(.subheadline.weight(.semibold))
                    TextField("画面のseed", text: preset.seed)
                        .textFieldStyle(.roundedBorder)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                }
                TextField("話し方の指定（任意）", text: preset.style)
                    .textFieldStyle(.roundedBorder)
            }
        }
        .padding(10)
        .background(editor, in: RoundedRectangle(cornerRadius: 12))
    }

}

@MainActor
private struct ReferenceBuilder: View {
    @ObservedObject var model: TrialViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = TrialViewModel.defaultReference
    @State private var style: String
    @State private var seed: String
    @State private var title = "生成した参照音声"

    init(model: TrialViewModel, initialStyle: String, initialSeed: String) {
        self.model = model
        _style = State(initialValue: initialStyle)
        _seed = State(initialValue: initialSeed)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TrialTagEditor(title: "参照で読む文章", text: $text, background: editor)
                    TextField("参照の話し方（任意）", text: $style, axis: .vertical).lineLimit(1...3)
                    SeedField(seed: $seed)
                } footer: {
                    Text("参照なしで候補を生成します。話し方の指示とseedを変えながら試聴できます。")
                }
                .disabled(model.busy)
                Button { model.createCandidate(text: text, style: style, seed: seed) } label: {
                    Label("候補を生成", systemImage: "waveform")
                }
                .disabled(model.busy)
                if let activity = model.activity { HStack { ProgressView(); Text(activity) } }
                if let clip = model.candidate {
                    Section("試聴と保存") {
                        TextField("参照音声の名前", text: $title)
                        AudioActions(clip: clip, model: model, useTitle: "この参照音声を使う") {
                            model.saveAsReference(clip, title: title) { dismiss() }
                        }
                    }
                    MetricsCard(metrics: clip.result.metrics)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            #endif
            .navigationTitle("参照音声を作る")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() }.disabled(model.busy) } }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 560)
        #endif
        .interactiveDismissDisabled(model.busy)
        .alert(item: $model.alert, content: trialAlert)
        .onChange(of: text) { _, _ in model.clearCandidate() }
        .onChange(of: style) { _, _ in model.clearCandidate() }
        .onChange(of: seed) { _, _ in model.clearCandidate() }
    }
}

private struct SeedField: View {
    @Binding var seed: String

    var body: some View {
        HStack {
            Text("seed").font(.subheadline.weight(.semibold))
            TextField("0〜4294967295", text: $seed)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
                .monospacedDigit()
                .accessibilityLabel("seed")
            Button { seed = String(UInt32.random(in: 0...UInt32.max)) } label: { Image(systemName: "dice") }
                .buttonStyle(.borderless).accessibilityLabel("ランダムなseedに変更")
        }
    }
}

@MainActor
private struct AudioActions: View {
    let clip: TrialViewModel.Clip
    @ObservedObject var model: TrialViewModel
    let useTitle: String
    let use: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Button { model.play(clip.url) } label: {
                    Label(model.playing == clip.url ? "停止" : "再生", systemImage: model.playing == clip.url ? "stop.fill" : "play.fill")
                }
                ShareLink(item: clip.url) { Label("WAV", systemImage: "square.and.arrow.up") }
                Spacer()
                // Format via String(): interpolating a UInt32 seed above
                // Int32.max into a localized string can render it
                // sign-extended to 64 bits (observed on iOS 27 with seed
                // 4,025,220,221 shown as 18,446,744,073,439,804,541).
                Text("seed \(String(clip.result.seed))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Button(action: use) { Label(useTitle, systemImage: "plus.circle") }.font(.subheadline)
        }
        .buttonStyle(.borderless)
        .disabled(model.busy)
    }
}

private struct MetricsCard: View {
    let metrics: IrodoriV5Metrics
    var preload = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        section {
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(preload ? "事前ロード時の合成 RTF" : "合成 RTF").font(.caption.weight(.semibold))
                    Text(metrics.rtf, format: .number.precision(.fractionLength(4)))
                        .font(.system(.title, design: .rounded, weight: .heavy)).monospacedDigit()
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text("計測中ピーク RAM").font(.caption.weight(.semibold))
                    Text(memoryLabel(metrics.memory.peakBytes)).font(.title2.weight(.bold)).monospacedDigit()
                }
            }
            .foregroundStyle(colorScheme == .dark ? lightIndigo : indigo)
            Text(String(format: "合成 %.0f ms  ·  音声 %.2f 秒", metrics.synthesisMS, metrics.audioSeconds))
                .font(.subheadline.monospacedDigit())
            Text("合成前 \(memoryLabel(metrics.memory.startBytes))  ·  完了時 \(memoryLabel(metrics.memory.endBytes))")
                .font(.footnote).foregroundStyle(.secondary)
            DisclosureGroup("処理の内訳") {
                VStack(alignment: .leading, spacing: 6) {
                    if metrics.loadMS >= 1 {
                        metric("ロード込みの処理時間", metrics.elapsedMS)
                        Text(String(format: "ロード込み RTF %.4f", metrics.totalRTF)).monospacedDigit()
                    }
                    metric("追加のモデルロード", metrics.loadMS)
                    metric("参照音声の準備", metrics.referenceMS)
                    metric("本文・話し方・長さ予測", metrics.textMS + metrics.styleMS + metrics.durationMS)
                    metric("DiT 4ステップ", metrics.ditMS)
                    if let units = metrics.ditComputeUnits {
                        Text("DiT の実行設定　\(units)").font(.footnote).foregroundStyle(.secondary)
                    }
                    metric("音声デコード", metrics.decoderMS)
                    Text("\(metrics.segments) 区間  ·  最長 \(metrics.longestTextTokens) トークン")
                        .monospacedDigit()
                    Text("RAMはアプリプロセスの計測値。ピークは20 ms間隔で記録。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.top, 8)
            }
            .font(.subheadline)
        }
    }

    private func metric(_ name: String, _ value: Double) -> some View {
        HStack {
            Text(name)
            Spacer()
            Text(String(format: "%.0f ms", value)).monospacedDigit()
        }
    }
}

private func trialAlert(_ message: TrialViewModel.AlertMessage) -> Alert {
    Alert(title: Text("Irodori"), message: Text(message.text), dismissButton: .default(Text("閉じる")))
}

private func section(@ViewBuilder content: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: 12, content: content)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(panel, in: RoundedRectangle(cornerRadius: 17))
}

private func memoryLabel(_ bytes: UInt64?) -> String {
    guard let bytes else { return "―" }
    let mib = Double(bytes) / 1_048_576
    return mib >= 1024 ? String(format: "%.2f GiB", mib / 1024) : String(format: "%.0f MiB", mib)
}
