# Packages/IrodoriSpeechCpp の配置手順（ReazonSpeech 音声認識）

アプリ（Examples/IrodoriV5Trial）は、ローカル Swift パッケージ
`IrodoriSpeechCpp`（speech.cpp による ReazonSpeech NeMo v2 の日本語認識）を
`../Packages/IrodoriSpeechCpp` で参照しています。このフォルダは上流
リポジトリの複製物なので、このリポジトリには含めていません。
**配置が済むまでプロジェクトは解決できず、ビルドできません。**

## なぜこの場所なのか

- IrodoriSpeechCpp の Package.swift は、依存を
  `.package(name: "IrodoriTTS", path: "../..")` と宣言しています。
  リポジトリ直下の `Packages/` に置くと `../..` がこのリポジトリの
  ルートになり、ルートパッケージの名前も `IrodoriTTS` なので、
  依存はこのリポジトリ自身のパッケージに解決されます。
- 上流リポジトリ一式を丸ごと取り込む方法は使えません。上流の
  ルートパッケージも名前が `IrodoriTTS` で、ターゲット名
  `IrodoriTTS` / `IrodoriNative` がこのリポジトリと重複するため、
  SwiftPM がグラフを解決できません。
- ASR ソースが必要とするユーティリティ
  （`ModelFileTransfer`、`MemoryObservation`、`ProcessMemorySampler`）は、
  このリポジトリの `Sources/IrodoriTTS/ASRModelSupport.swift` に
  実装済みです（上流の IrodoriTTS にあったものの同等 API）。

## 配置手順

1. 上流リポジトリ `Corvelis/irodori-tts-iphone` の
   `Packages/IrodoriSpeechCpp/` フォルダを、このリポジトリの
   `Packages/IrodoriSpeechCpp/` にそのままコピーする。
   次が存在すること:
   - `Packages/IrodoriSpeechCpp/Package.swift`
   - `Packages/IrodoriSpeechCpp/Artifacts/SpeechCpp.xcframework.zip`
   - `Packages/IrodoriSpeechCpp/Sources/IrodoriSpeechNative/`（一式）
   - `Packages/IrodoriSpeechCpp/Sources/IrodoriSpeechCpp/`
2. コピー側の Swift ターゲットを ASR ソースだけに絞る。
   `Sources/IrodoriSpeechCpp/` から次の2ファイルを削除する:
   - `SpeechCppEngine.swift`
   - `SpeechCppModelBundle.swift`

   この2つは speech.cpp 版 TTS エンジンで、上流側 IrodoriTTS の
   API（`memory` 付きの `SynthesisResult` 等）に依存しており、
   このリポジトリの IrodoriTTS ではコンパイルできません。
   このリポジトリの TTS は Core ML 版の IrodoriTTSV5 なので、
   機能の欠落はありません。ネイティブ側
   （`Sources/IrodoriSpeechNative/`）は一式のままで問題ありません
   （ASR ブリッジだけがリンクされます）。
3. 認識に使うのは次の3ファイルです（残しておくこと）:
   - `SpeechRecognitionEngine.swift`
   - `ReazonSpeechModel.swift`
   - `RecognitionAudio.swift`
4. 配置したコピーで API の食い違いがないか確認する:
   ```
   grep -n "MemoryObservation\|ProcessMemorySampler\|ModelFileTransfer\|IrodoriError\|ModelBundle" Packages/IrodoriSpeechCpp/Sources/IrodoriSpeechCpp/*.swift
   ```
   ASR の3ファイルが使うのが、`ModelFileTransfer.download(from:bytes:sha256:to:progress:)`、
   `ModelBundle.checksum`、`IrodoriError.invalid`、`ProcessMemorySampler()` と
   `finish()`、`MemoryObservation.peakMiB` だけであること（これらは
   `Sources/IrodoriTTS/ASRModelSupport.swift` と既存の IrodoriTTS が提供）。
   それ以外のメンバーが出てきたら、使う側か ASRModelSupport 側の
   どちらを合わせるか決めてから進めること。また、コピー側の
   Package.swift が `sources:` でファイル一覧を明示している場合は、
   手順2で削除した2ファイルが一覧に残っていないことも確認する。

## 注意

- このパッケージは iOS 専用です（同梱の SpeechCpp.xcframework に
  macOS スライスがありません）。プロジェクト側ではプロダクト依存に
  `platformFilters = (ios, )` を付け、アプリのコードも
  `#if canImport(IrodoriSpeechCpp)` で囲ってあるので、macOS ビルドは
  ReazonSpeech なし（Whisper のみ）で通ります。
- ライセンスは上流の表記に従ってください（THIRD_PARTY_NOTICES.md 参照）。
