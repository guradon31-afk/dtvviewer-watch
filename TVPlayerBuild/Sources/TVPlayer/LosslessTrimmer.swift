@preconcurrency import AVFoundation

/// 「さかのぼり保存」でエンコード済み(H.264/mp4)のクリップを、再エンコードせず
/// (無劣化)始点・終点で切り出すためのラッパー(2026-11-25、ユーザー要望
/// 「無劣化切り抜き機能実装して欲しい」への対応)。対象は既にH.264化されたファイルの
/// ため、地デジのMPEG-2デコードが絡むOnDeviceEncoder(ffmpeg)は不要で、
/// AVFoundation標準のpassthrough(サンプルを再エンコードせずそのまま書き出す
/// プリセット)で足りる。
enum LosslessTrimmer {
    enum TrimError: LocalizedError {
        case exportSessionUnavailable
        case exportFailed(String)

        var errorDescription: String? {
            switch self {
            case .exportSessionUnavailable:
                return "トリミング用の書き出しセッションを作成できませんでした"
            case .exportFailed(let message):
                return "トリミングに失敗しました: \(message)"
            }
        }
    }

    private struct UncheckedSendableBox<T>: @unchecked Sendable {
        let value: T
    }

    static func trim(inputURL: URL, start: Double, end: Double) async throws -> URL {
        let asset = AVURLAsset(url: inputURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw TrimError.exportSessionUnavailable
        }

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mp4")
        try? FileManager.default.removeItem(at: outputURL)

        let timescale: CMTimeScale = 600
        let duration = try await asset.load(.duration)
        let clampedEnd = min(end, duration.seconds)
        session.outputURL = outputURL
        session.outputFileType = .mp4
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: max(0, start), preferredTimescale: timescale),
            end: CMTime(seconds: clampedEnd, preferredTimescale: timescale)
        )

        // AVAssetExportSessionはNS_SWIFT_NONSENDABLEのため、exportAsynchronously(_:)の
        // @Sendableなコールバック内から直接参照するとSendable警告になる。完了ブロックは
        // 実質この一箇所でしか使わない単純な待ち合わせのため、@unchecked Sendableで
        // 包んで回避する。
        let box = UncheckedSendableBox(value: session)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            box.value.exportAsynchronously {
                switch box.value.status {
                case .completed:
                    continuation.resume()
                case .failed, .cancelled:
                    continuation.resume(throwing: TrimError.exportFailed(box.value.error?.localizedDescription ?? "不明なエラー"))
                default:
                    continuation.resume(throwing: TrimError.exportFailed("予期しない状態です"))
                }
            }
        }
        return outputURL
    }
}
