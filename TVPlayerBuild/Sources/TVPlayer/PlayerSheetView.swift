import SwiftUI
import AVKit

struct PlayerSheetView: View {
    @EnvironmentObject private var playback: PlaybackManager
    @EnvironmentObject private var clips: ClipManager
    @Environment(\.dismiss) private var dismiss

    @State private var rewindSeconds = 30
    @State private var clipMarkStart: Double?
    @State private var clipMarkEnd: Double?
    @State private var isDraggingSeek = false
    @State private var dragSeekValue: Double = 0

    private var isRecording: Bool {
        if case .recording = playback.source { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                PiPPlayerView(player: playback.player)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal)

                if let title = playback.source?.title {
                    Text(title).font(.headline).padding(.horizontal)
                }

                if case .live = playback.source {
                    if let program = playback.currentProgramTitle {
                        Text(program).font(.subheadline).foregroundStyle(.secondary).padding(.horizontal)
                    }
                    // 旧「バッファXX秒」表示は、HLS再生とは別系統のring_buffer
                    // (さかのぼり保存用)の蓄積量を表示していたため、実際のHLS再生が
                    // resource unavailable等で完全に失敗していても「健全」な数字を
                    // 表示し続け、ユーザーを混乱させていた(2026-11-13、ログで確認)。
                    // 誤解を招くだけなので削除する。
                }

                if isRecording {
                    VStack(spacing: 4) {
                        Slider(
                            value: Binding(
                                get: { isDraggingSeek ? dragSeekValue : playback.playbackPositionSeconds },
                                set: { dragSeekValue = $0 }
                            ),
                            in: 0...max(playback.recordingDuration, playback.playbackPositionSeconds, 1),
                            onEditingChanged: { editing in
                                if editing {
                                    dragSeekValue = playback.playbackPositionSeconds
                                    isDraggingSeek = true
                                } else {
                                    isDraggingSeek = false
                                    playback.seekRecording(toSeconds: dragSeekValue)
                                }
                            }
                        )
                        HStack {
                            Text(formatSeconds(isDraggingSeek ? dragSeekValue : playback.playbackPositionSeconds))
                            Spacer()
                            if playback.recordingDuration > 0 {
                                Text(formatSeconds(playback.recordingDuration))
                            }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal)

                    HStack(spacing: 32) {
                        Button { playback.seekRecording(bySeconds: -15) } label: {
                            Image(systemName: "gobackward.15").font(.title)
                        }
                        Button { playback.togglePlayPause() } label: {
                            Image(systemName: playback.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 44))
                        }
                        Button { playback.seekRecording(bySeconds: 15) } label: {
                            Image(systemName: "goforward.15").font(.title)
                        }
                    }
                } else {
                    Button { playback.togglePlayPause() } label: {
                        Image(systemName: playback.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 44))
                    }
                }

                if let errorMessage = playback.errorMessage {
                    Text(errorMessage).font(.footnote).foregroundStyle(.red).padding(.horizontal)
                }
                if !playback.playbackDiagnosticInfo.isEmpty {
                    Text(playback.playbackDiagnosticInfo)
                        .font(.caption2).foregroundStyle(.secondary).padding(.horizontal)
                }

                Form {
                    Section(content: {
                        Picker("画質", selection: $playback.qualityHeight) {
                            ForEach(QualityHeight.allCases) { q in
                                Text(q.label).tag(q)
                            }
                        }
                        .pickerStyle(.segmented)
                    }, header: { Text("画質") })

                    Section(content: {
                        Picker("エンコーダー", selection: $playback.encoder) {
                            Text("QSV(GPU)").tag("qsv")
                            Text("CPU").tag("ffmpeg")
                        }
                        Picker("IL解除", selection: $playback.deinterlace) {
                            Text("YADIF").tag("yadif")
                            Text("BWDIF").tag("bwdif")
                            Text("なし").tag("none")
                        }
                        Picker("音声トラック", selection: $playback.audioTrack) {
                            Text("主音声").tag("main")
                            Text("副音声").tag("sub")
                        }
                    }, header: { Text("エンコード設定") })

                    Section(content: {
                        Toggle("音声のみモード", isOn: $playback.audioOnlyPreference)
                    }, footer: {
                        Text("映像を止めて音声だけ再生する。データ量を抑えたい時や、画面を見ずに聞きたい時に。")
                    })

                    if playback.source != nil {
                        Section(content: {
                            Button {
                                switch playback.source {
                                case .live:
                                    clips.saveLiveSnapshot()
                                case .recording(let rec):
                                    clips.saveRecordingSnapshot(filename: rec.filename, start: playback.currentPlaybackSeconds())
                                case .none:
                                    break
                                }
                            } label: {
                                Label("フレームスクショ(1280×720)", systemImage: "camera")
                            }
                            .disabled(clips.isRunning)
                            clipProgressView
                        }, footer: {
                            Text("今映っているフレームを1280×720で写真アプリに保存します(視聴中の画質に関わらず)。")
                        })
                    }

                    if case .live = playback.source {
                        Section(content: {
                            Picker("保存用エンコーダー", selection: $clips.encoder) {
                                Text("QSV(GPU)").tag("qsv")
                                Text("CPU").tag("ffmpeg")
                                Text("Windows(NVENC)").tag("nvenc")
                                Text("Android").tag("android")
                                Text("iPhone本体").tag("iphone")
                            }
                            Picker("秒数", selection: $rewindSeconds) {
                                Text("15秒").tag(15)
                                Text("30秒").tag(30)
                                Text("45秒").tag(45)
                                Text("60秒").tag(60)
                            }
                            .pickerStyle(.segmented)
                            Button {
                                clips.saveRewindClip(seconds: rewindSeconds, quality: "720p", deinterlace: playback.deinterlace)
                            } label: {
                                Label("さかのぼり保存", systemImage: "record.circle")
                            }
                            .disabled(clips.isRunning)
                            clipProgressView
                        }, header: { Text("さかのぼり保存") }, footer: {
                            Text("今から指定秒数分過去に遡って写真アプリに保存します。保存用エンコーダーでエンコードサーバー(Windows/Android)も選べます。")
                        })
                    }

                    if isRecording {
                        Section(content: {
                            Picker("保存用エンコーダー", selection: $clips.encoder) {
                                Text("QSV(GPU)").tag("qsv")
                                Text("CPU").tag("ffmpeg")
                                Text("Windows(NVENC)").tag("nvenc")
                                Text("Android").tag("android")
                                Text("iPhone本体").tag("iphone")
                            }
                            HStack {
                                Button("ここを開始点に") { clipMarkStart = playback.currentPlaybackSeconds() }
                                Spacer()
                                if let s = clipMarkStart { Text(formatSeconds(s)).foregroundStyle(.secondary) }
                            }
                            HStack {
                                Button("ここを終了点に") { clipMarkEnd = playback.currentPlaybackSeconds() }
                                Spacer()
                                if let e = clipMarkEnd { Text(formatSeconds(e)).foregroundStyle(.secondary) }
                            }
                            Button {
                                guard case .recording(let rec) = playback.source,
                                      let s = clipMarkStart, let e = clipMarkEnd, e > s else { return }
                                clips.saveRecordingClip(
                                    filename: rec.filename, start: s, duration: Int(e - s),
                                    quality: "720p", deinterlace: playback.deinterlace
                                )
                            } label: {
                                Label("クリップを写真に保存", systemImage: "scissors")
                            }
                            .disabled(clips.isRunning || clipMarkStart == nil || clipMarkEnd == nil || (clipMarkEnd ?? 0) <= (clipMarkStart ?? 0))
                            clipProgressView
                        }, header: { Text("クリップ作成") }, footer: {
                            Text("再生中に開始点・終了点を設定し、その区間を写真アプリに保存します。")
                        })
                    }
                }
            }
            .padding(.top)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") { dismiss() }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .destructive) {
                        playback.stop()
                        dismiss()
                    } label: {
                        Text("停止")
                    }
                }
            }
            .overlay {
                if playback.isLoading {
                    ProgressView("再生準備中...")
                        .padding().background(.thinMaterial).clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    @ViewBuilder
    private var clipProgressView: some View {
        if clips.isRunning {
            HStack {
                ProgressView(value: Double(clips.progress), total: 100)
                Text("\(clips.progress)%").font(.caption).foregroundStyle(.secondary)
            }
        }
        if let message = clips.statusMessage {
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func formatSeconds(_ s: Double) -> String {
        let total = Int(s)
        let h = total / 3600, m = (total % 3600) / 60, sec = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}
