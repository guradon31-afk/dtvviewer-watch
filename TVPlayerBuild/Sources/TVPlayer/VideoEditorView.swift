import AVKit
@preconcurrency import PhotosUI
import SwiftUI

/// 写真ライブラリの動画を選んで、再生し続けながら(別枠の操作パネルで)開始点・
/// 終了点を指定し、無劣化(再エンコードなし)でトリミングして保存し直す独立した
/// 編集タブ(2026-11-25、ユーザー要望「無劣化切り抜き機能実装して欲しい」
/// 「再生したまま別枠で編集できるようにして欲しい(さかのぼり保存の確認みたいな
/// 割り込みではなく、いつでも開ける独立機能)」への対応)。
struct VideoEditorView: View {
    @State private var pickerItem: PhotosPickerItem?
    @State private var videoURL: URL?
    @State private var player = AVPlayer()

    @State private var currentSeconds: Double = 0
    @State private var duration: Double = 0
    @State private var isDraggingSeek = false
    @State private var dragSeekValue: Double = 0
    @State private var markStart: Double?
    @State private var markEnd: Double?
    @State private var timeObserver: Any?

    @State private var isLoading = false
    @State private var isSaving = false
    @State private var statusMessage: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                // 再生エリア。動画が選ばれていれば常に再生し続けられる(操作パネルを
                // いじっても止まらない)。
                VideoPlayer(player: player)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal)
                    .overlay {
                        if isLoading {
                            ProgressView().padding().background(.thinMaterial).clipShape(RoundedRectangle(cornerRadius: 8))
                        } else if videoURL == nil {
                            Text("下のボタンで編集する動画を選んでください")
                                .font(.subheadline).foregroundStyle(.white)
                        }
                    }

                PhotosPicker(selection: $pickerItem, matching: .videos) {
                    Label(pickerButtonTitle, systemImage: "photo.on.rectangle")
                }
                .buttonStyle(.bordered)
                .disabled(isLoading || isSaving)

                if videoURL != nil {
                    // 再生操作と無劣化トリミングの指定は別枠(Formセクション)にして、
                    // 上の再生エリアとは独立に操作できるようにする。
                    VStack(spacing: 4) {
                        Slider(
                            value: Binding(
                                get: { isDraggingSeek ? dragSeekValue : currentSeconds },
                                set: { dragSeekValue = $0 }
                            ),
                            in: 0...max(duration, 1),
                            onEditingChanged: { editing in
                                if editing {
                                    dragSeekValue = currentSeconds
                                    isDraggingSeek = true
                                } else {
                                    isDraggingSeek = false
                                    seek(to: dragSeekValue)
                                }
                            }
                        )
                        HStack {
                            Text(formatSeconds(isDraggingSeek ? dragSeekValue : currentSeconds))
                            Spacer()
                            Text(formatSeconds(duration))
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal)

                    HStack(spacing: 32) {
                        Button { seek(to: max(0, currentSeconds - 15)) } label: {
                            Image(systemName: "gobackward.15").font(.title)
                        }
                        Button { togglePlay() } label: {
                            Image(systemName: player.timeControlStatus == .playing ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 44))
                        }
                        Button { seek(to: min(duration, currentSeconds + 15)) } label: {
                            Image(systemName: "goforward.15").font(.title)
                        }
                    }

                    Form {
                        Section(content: {
                            HStack {
                                Button("ここを開始点に") { markStart = currentSeconds }
                                Spacer()
                                if let s = markStart { Text(formatSeconds(s)).foregroundStyle(.secondary) }
                            }
                            HStack {
                                Button("ここを終了点に") { markEnd = currentSeconds }
                                Spacer()
                                if let e = markEnd { Text(formatSeconds(e)).foregroundStyle(.secondary) }
                            }
                            if markStart != nil || markEnd != nil {
                                Button("マークをクリア", role: .destructive) {
                                    markStart = nil
                                    markEnd = nil
                                }
                            }
                            Button {
                                saveTrimmed()
                            } label: {
                                Label(markStart != nil && markEnd != nil ? "この範囲を無劣化で保存" : "そのまま写真に保存", systemImage: "square.and.arrow.down")
                            }
                            .disabled(isSaving || isInvalidRange)
                            if isSaving {
                                ProgressView()
                            }
                            if let statusMessage {
                                Text(statusMessage).font(.caption).foregroundStyle(.secondary)
                            }
                        }, header: { Text("無劣化トリミング") }, footer: {
                            Text("再生しながら開始点・終了点を指定すると、再エンコードせずその区間だけを画質劣化なしで写真アプリに保存します。指定しなければ全体をそのまま保存します。")
                        })
                    }
                }
                Spacer()
            }
            .padding(.top)
            .navigationTitle("動画編集")
            .onChange(of: pickerItem) { _, newItem in
                guard let newItem else { return }
                loadPickedVideo(newItem)
            }
            .onDisappear {
                // removeTimeObserverは同じトークンを2回渡すとAVPlayerが例外を投げて
                // アプリごと落ちる(2026-11-25、ユーザー報告「再生中に編集アプリ開くと
                // おちる」のクラッシュログで判明。タブ切り替えや再生画面シートの
                // 開閉でonDisappearが複数回呼ばれ、2回目に既に削除済みのトークンを
                // 渡していたのが原因)。削除後は必ずnilに戻し、二重削除を防ぐ。
                if let timeObserver {
                    player.removeTimeObserver(timeObserver)
                    self.timeObserver = nil
                }
                player.pause()
            }
        }
    }

    private var pickerButtonTitle: String {
        videoURL == nil ? "動画を選択" : "別の動画を選択"
    }

    private var isInvalidRange: Bool {
        if let s = markStart, let e = markEnd { return e <= s }
        return (markStart == nil) != (markEnd == nil)
    }

    private func loadPickedVideo(_ item: PhotosPickerItem) {
        isLoading = true
        statusMessage = nil
        Task {
            defer { isLoading = false }
            do {
                guard let loaded = try await item.loadTransferable(type: PickedVideoFile.self) else {
                    statusMessage = "動画を読み込めませんでした"
                    return
                }
                if let old = videoURL { try? FileManager.default.removeItem(at: old) }
                if let timeObserver {
                    player.removeTimeObserver(timeObserver)
                    self.timeObserver = nil
                }

                videoURL = loaded.url
                markStart = nil
                markEnd = nil
                currentSeconds = 0
                duration = try await AVURLAsset(url: loaded.url).load(.duration).seconds

                let newPlayerItem = AVPlayerItem(url: loaded.url)
                player.replaceCurrentItem(with: newPlayerItem)
                timeObserver = player.addPeriodicTimeObserver(
                    forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main
                ) { time in
                    MainActor.assumeIsolated {
                        currentSeconds = time.seconds
                    }
                }
                player.play()
            } catch {
                statusMessage = "エラー: \(error.localizedDescription)"
            }
        }
    }

    private func saveTrimmed() {
        guard let videoURL else { return }
        isSaving = true
        statusMessage = nil
        let start = markStart
        let end = markEnd
        Task {
            do {
                var finalURL = videoURL
                var shouldCleanUpFinal = false
                if let start, let end, end > start {
                    statusMessage = "無劣化トリミング中..."
                    finalURL = try await LosslessTrimmer.trim(inputURL: videoURL, start: start, end: end)
                    shouldCleanUpFinal = true
                }
                statusMessage = "写真に保存中..."
                if shouldCleanUpFinal {
                    try await ClipManager.shared.saveToPhotos(finalURL)
                } else {
                    // 元ファイルを削除されると再生中の動画が失われるため、コピーしてから保存する。
                    let copy = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString)
                        .appendingPathExtension(finalURL.pathExtension)
                    try FileManager.default.copyItem(at: finalURL, to: copy)
                    try await ClipManager.shared.saveToPhotos(copy)
                }
                statusMessage = "写真に保存しました"
            } catch {
                statusMessage = "エラー: \(error.localizedDescription)"
            }
            isSaving = false
        }
    }

    private func togglePlay() {
        if player.timeControlStatus == .playing {
            player.pause()
        } else {
            player.play()
        }
    }

    private func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func formatSeconds(_ s: Double) -> String {
        let total = Int(s)
        let h = total / 3600, m = (total % 3600) / 60, sec = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}

/// PhotosPickerItem.loadTransferable(type:)で、選択した動画の実体をアプリの
/// 一時フォルダにコピーして取り出すためのTransferable(PhotosPickerは実体への
/// 直接のURLではなく、この仕組み経由でしかファイルを受け取れない)。
private struct PickedVideoFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(ext)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return Self(url: copy)
        }
    }
}
