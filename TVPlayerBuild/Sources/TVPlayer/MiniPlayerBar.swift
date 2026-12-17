import SwiftUI

/// タブ画面の上に常駐するミニプレイヤー(Apple Musicのミニプレイヤーと同じ考え方)。
/// タップで全画面プレイヤーを開き直せる。再生中はタブを切り替えても・このバーを
/// 閉じても音声/映像の再生自体は止まらない(PlaybackManagerがタブやシートのライフ
/// サイクルと独立してAVPlayerを保持しているため)。
struct MiniPlayerBar: View {
    @EnvironmentObject private var playback: PlaybackManager
    @Binding var showPlayerSheet: Bool

    var body: some View {
        if let source = playback.source {
            Button {
                showPlayerSheet = true
            } label: {
                HStack {
                    Image(systemName: playback.audioOnlyPreference ? "speaker.wave.2" : "tv")
                        .foregroundStyle(.white)
                    Text(source.title)
                        .font(.subheadline).foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        playback.togglePlayPause()
                    } label: {
                        Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                    }
                    // 一時停止ボタンのすぐ隣に閉じるボタンがあると誤タップしやすいため、
                    // 間隔を空ける(2026-11-13、意図しない停止報告が続いたための予防策)。
                    Spacer().frame(width: 16)
                    Button {
                        playback.stop()
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 10)
                .background(Color.black.opacity(0.85))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 8)
            }
            .buttonStyle(.plain)
        }
    }
}
