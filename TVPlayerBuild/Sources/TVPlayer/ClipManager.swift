import Foundation
import Photos

/// さかのぼり保存・録画クリップ作成のジョブ進行管理と、完成した動画を写真アプリへ
/// 保存する処理をまとめたもの(2026-11-11、ユーザー要望「動画エンコードして写真アプリに
/// 保存する機能」への対応)。PlaybackManagerとは責務を分け、再生とは独立に動かせるようにする。
@MainActor
final class ClipManager: ObservableObject {
    static let shared = ClipManager()

    @Published var isRunning = false
    @Published var progress: Int = 0
    @Published var statusMessage: String?

    /// さかのぼり保存・クリップ作成で使うエンコーダー。ライブ視聴用(PlaybackManager.encoder)
    /// とは独立していて、"qsv"/"ffmpeg"(ローカル)に加えて"nvenc"/"android"(リモートの
    /// エンコードサーバー)も選べる。保存はジョブ型でリアルタイム性を要求しないため、
    /// リモート機にアップロードしてエンコードさせることができる(2026-11-11、ユーザー要望
    /// 「エンコードにエンコードサーバー使えるようにして」への対応。Web版の
    /// remote-encoderセレクトと同じ使い分け)。
    @Published var encoder: String {
        didSet { UserDefaults.standard.set(encoder, forKey: "tvplayer.clipEncoder") }
    }

    private let api = APIClient.shared

    private init() {
        // 既定はCPU(ffmpeg)。ライブ視聴・録画再生のHLS配信は既にQSV(Intel Quick Sync
        // ハードウェアエンコーダー)を使っており、同時に複数QSVセッションが走ると
        // ハードウェアの同時実行数制限に引っかかり映像がフリーズする不具合があった
        // (2026-11-13、ユーザー報告「遡り保存テストしたら動画フリーズした」。ログで
        // ライブHLS配信と保存ジョブの両方が同時にh264_qsvを使おうとしているのを確認)。
        // 視聴中のライブ配信を優先して保護するため、保存系の既定はCPUにしておく。
        encoder = UserDefaults.standard.string(forKey: "tvplayer.clipEncoder") ?? "ffmpeg"
    }

    func saveRewindClip(seconds: Int, quality: String, deinterlace: String) {
        if encoder == "iphone" {
            runOnDeviceJob(label: "さかのぼり保存", deinterlace: deinterlace, seconds: seconds) { sourceQuality in
                try await self.api.startRewindClip(seconds: seconds, quality: sourceQuality, encoder: "ts", deinterlace: deinterlace)
            }
            return
        }
        runJob(label: "さかのぼり保存") {
            try await self.api.startRewindClip(seconds: seconds, quality: quality, encoder: self.encoder, deinterlace: deinterlace)
        }
    }

    func saveRecordingClip(filename: String, start: Double, duration: Int, quality: String, deinterlace: String) {
        if encoder == "iphone" {
            runOnDeviceJob(label: "クリップ作成", deinterlace: deinterlace, seconds: duration) { sourceQuality in
                try await self.api.startRecordingClip(
                    filename: filename, start: start, duration: duration,
                    quality: sourceQuality, encoder: "ts", deinterlace: deinterlace
                )
            }
            return
        }
        runJob(label: "クリップ作成") {
            try await self.api.startRecordingClip(
                filename: filename, start: start, duration: duration,
                quality: quality, encoder: self.encoder, deinterlace: deinterlace
            )
        }
    }

    /// ライブ視聴中の画質に関わらず、常に1280x720でフレームを静止画として写真に保存する
    /// (2026-11-12、ユーザー要望「1280×720でフレームスクショする機能が欲しい」への対応)。
    /// ジョブ型のクリップ保存と違い、サーバー側は1回のffmpeg呼び出しで即座に完了するため、
    /// 進捗ポーリングは不要で、結果を待つだけでよい。
    func saveLiveSnapshot() {
        guard !isRunning else { return }
        isRunning = true
        statusMessage = "フレームを取得しています..."
        Task {
            do {
                let data = try await api.liveSnapshot()
                try await saveImageToPhotos(data)
                statusMessage = "フレームを写真に保存しました"
            } catch {
                statusMessage = "エラー: \(error.localizedDescription)"
            }
            isRunning = false
        }
    }

    func saveRecordingSnapshot(filename: String, start: Double) {
        guard !isRunning else { return }
        isRunning = true
        statusMessage = "フレームを取得しています..."
        Task {
            do {
                let data = try await api.recordingSnapshot(filename: filename, start: start)
                try await saveImageToPhotos(data)
                statusMessage = "フレームを写真に保存しました"
            } catch {
                statusMessage = "エラー: \(error.localizedDescription)"
            }
            isRunning = false
        }
    }

    private func saveImageToPhotos(_ data: Data) async throws {
        let authStatus = await requestPhotoLibraryAddAccess()
        guard authStatus == .authorized || authStatus == .limited else {
            throw PhotoSaveError.accessDenied
        }
        try await performPhotoLibraryChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
        }
    }

    private func runJob(label: String, start: @escaping () async throws -> String) {
        guard !isRunning else { return }
        isRunning = true
        progress = 0
        statusMessage = "\(label)を開始しています..."
        Task {
            do {
                let jobId = try await start()
                try await pollUntilDone(jobId: jobId, label: label)
            } catch {
                statusMessage = "エラー: \(error.localizedDescription)"
            }
            isRunning = false
        }
    }

    /// エンコーダーに"iphone"が選ばれた時の処理(2026-11-25)。サーバーには元データの
    /// 用意だけを依頼し、インターレース解除・720p化・最終エンコードは
    /// OnDeviceEncoder(アプリ内ffmpeg、VideoToolbox HWエンコーダー)で行う。
    /// 元データは回線で切り替える(2026-12-01)。自宅LANなら生TS(quality="ts"、
    /// 60秒で約105MBだがLANなら数秒で落とせ、圧縮が1回で済むので画質が落ちない)。
    /// 外出先なら軽量中間データ(quality="ts_light"、再圧縮した約49MB)。外出先で生TSだと
    /// 落とすのに時間がかかりすぎ(2026-11-29「元データ小さくしてみてよ」)、一方で
    /// 中間データは圧縮が2回重なりノイズが出る(同日「ノイズ入ってる」)ため。
    /// startにはサーバーへ依頼するqualityを渡す。
    /// 進捗配分: 0〜20%=サーバー側の元データ作成(中間データなら60秒分で約14秒)、
    /// 20〜45%=ダウンロード、45〜95%=実際のエンコード(OnDeviceEncoderのonProgressで
    /// 経過秒数から算出)、95〜100%=写真保存。
    /// 以前はエンコード中ずっと99%で止まって見えていた(2026-11-27、ユーザー報告
    /// 「99%表示になってからエンコードが始まってるように見えます」で判明)。
    private func runOnDeviceJob(
        label: String, deinterlace: String, seconds: Int,
        start: @escaping (_ sourceQuality: String) async throws -> String
    ) {
        guard !isRunning else { return }
        isRunning = true
        progress = 0
        statusMessage = "\(label)を開始しています..."
        Task {
            do {
                let onHomeLAN = await api.isUsingHomeLAN()
                let jobId = try await start(onHomeLAN ? "ts" : "ts_light")
                statusMessage = onHomeLAN ? "元データを準備中..." : "サーバーで元データを軽量化中..."
                let rawURL = try await waitAndDownloadRawClip(jobId: jobId)
                statusMessage = "iPhone本体でエンコード中..."
                let encodedURL = try await Task.detached(priority: .userInitiated) {
                    try OnDeviceEncoder.encode(inputURL: rawURL, seconds: seconds, height: 720, deinterlace: deinterlace) { fraction in
                        let pct = 45 + Int(fraction * 50)
                        Task { @MainActor in ClipManager.shared.progress = pct }
                    }
                }.value
                try? FileManager.default.removeItem(at: rawURL)
                statusMessage = "写真に保存中..."
                try await saveToPhotos(encodedURL)
                progress = 100
                statusMessage = "\(label)を写真に保存しました"
            } catch {
                statusMessage = "エラー: \(error.localizedDescription)"
            }
            isRunning = false
        }
    }

    private func waitAndDownloadRawClip(jobId: String) async throws -> URL {
        while true {
            try await Task.sleep(nanoseconds: 300_000_000)
            let status = try await api.jobStatus(id: jobId)
            progress = status.progress / 5
            switch status.status {
            case "done":
                statusMessage = "元データをダウンロード中..."
                return try await api.downloadJobFile(id: jobId) { received, total in
                    let receivedMB = Double(received) / 1_000_000
                    let pct: Int
                    let message: String
                    if total > 0 {
                        pct = 20 + Int(Double(received) / Double(total) * 25)
                        message = String(format: "元データをダウンロード中... %.0f / %.0f MB", receivedMB, Double(total) / 1_000_000)
                    } else {
                        pct = 20
                        message = String(format: "元データをダウンロード中... %.0f MB", receivedMB)
                    }
                    Task { @MainActor in
                        ClipManager.shared.progress = pct
                        ClipManager.shared.statusMessage = message
                    }
                }
            case "error":
                throw OnDeviceJobError.serverError(status.error ?? "不明なエラー")
            default:
                continue
            }
        }
    }

    enum OnDeviceJobError: LocalizedError {
        case serverError(String)
        var errorDescription: String? {
            switch self {
            case .serverError(let message): return message
            }
        }
    }

    private func pollUntilDone(jobId: String, label: String) async throws {
        while true {
            try await Task.sleep(nanoseconds: 700_000_000)
            let status = try await api.jobStatus(id: jobId)
            progress = status.progress
            switch status.status {
            case "done":
                statusMessage = "ダウンロード中..."
                let fileURL = try await api.downloadJobFile(id: jobId)
                try await saveToPhotos(fileURL)
                statusMessage = "\(label)を写真に保存しました"
                return
            case "error":
                statusMessage = "エラー: \(status.error ?? "不明なエラー")"
                return
            default:
                continue
            }
        }
    }

    /// VideoEditorView(独立した動画編集タブ)からも呼べるようinternalにしている。
    func saveToPhotos(_ fileURL: URL) async throws {
        let authStatus = await requestPhotoLibraryAddAccess()
        guard authStatus == .authorized || authStatus == .limited else {
            throw PhotoSaveError.accessDenied
        }
        try await performPhotoLibraryChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: fileURL, options: nil)
        }
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// PHPhotoLibrary.performChanges(_:)のasync版は、Photos内部のキュー
    /// (com.apple.PHPhotoLibrary.transaction.high)でcontinuationを再開するが、
    /// Swift 6の厳格な並行性チェック下では@MainActorなこのクラスから呼ぶと
    /// dispatch_assert_queue_fail→swift_task_checkIsolatedSwiftでEXC_BREAKPOINT
    /// (SIGTRAP)がかかり、ジョブ完了・写真保存直前/直後に毎回アプリが強制終了して
    /// いた(2026-11-17、ユーザー報告「さかのぼり保存すると落ちる」。実機クラッシュログの
    /// faultingThreadがまさにそのキューで止まっていたことから特定)。コンパイラが
    /// actor隔離チェックを差し込まない、昔ながらのcompletionHandler版+手動continuationに
    /// 切り替えることで回避する。
    private func performPhotoLibraryChanges(_ changeBlock: @escaping () -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges(changeBlock) { _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func requestPhotoLibraryAddAccess() async -> PHAuthorizationStatus {
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
    }

    enum PhotoSaveError: LocalizedError {
        case accessDenied
        var errorDescription: String? {
            "写真アプリへのアクセスが許可されていません(設定アプリから許可してください)"
        }
    }
}
