import SwiftUI
import AVKit

/// 小窓再生(PiP)中に再生が詰まると、PlaybackManagerの自動復帰処理(AVPlayerItemの
/// 作り直し)がPiPの内部状態を壊し、二度と再生が回復しない不具合があった
/// (2026-11-13、ユーザー報告「一度こうなったらずっとこれ」)。PiPの開始/終了を
/// PlaybackManagerへ伝え、PiP中は作り直しを行わないようにすることで対処する
/// (画質変更等は行わず、状態の伝達のみ)。
struct PiPPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.showsPlaybackControls = false
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }

    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
            Task { @MainActor in PlaybackManager.shared.isInPiP = true }
        }

        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
            Task { @MainActor in PlaybackManager.shared.isInPiP = false }
        }
    }
}
