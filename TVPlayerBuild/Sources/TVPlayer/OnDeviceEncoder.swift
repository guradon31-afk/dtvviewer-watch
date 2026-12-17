import Foundation

#if canImport(FFmpegSupport)
import FFmpegSupport
#endif

/// さかのぼり保存・クリップ作成のエンコードを、CPU/QSV/Windows(NVENC)/Androidの
/// どの既存手段も使わずiPhone本体だけで行うためのラッパー(2026-11-25、ユーザー要望
/// 「さかのぼり保存の動画エンコードをiPhone本体に任せたい」への対応)。
///
/// サーバー側には`quality=\"ts_light\"`で軽量中間データ(インターレースを保ったまま横幅
/// だけ縮めたH.264のTS)を作ってもらうだけにして、インターレース解除・720p化・
/// 最終エンコードはここでffmpeg
/// (kewlbear/FFmpeg-iOS、内部でVideoToolboxのハードウェアH.264エンコーダーを使う)
/// に担わせる。フィルタチェーン(デインターレース+16:9補正)はサーバー側の
/// build_vf/build_scale_pad(tvapp/app.py)と同一ロジックを移植したもの。
enum OnDeviceEncoder {
    enum EncodeError: LocalizedError {
        case notAvailable
        case outputMissing

        var errorDescription: String? {
            switch self {
            case .notAvailable:
                return "このビルドにはffmpegが組み込まれていません(FFmpeg-iOSが無効なプラットフォームです)"
            case .outputMissing:
                return "iPhone本体でのエンコードに失敗しました(出力ファイルが生成されませんでした)"
            }
        }
    }

    /// 生のTS(MPEG-2)ファイルをH.264(VideoToolboxハードウェアエンコード)のmp4に変換する。
    /// ffmpeg本体の呼び出しは同期・ブロッキングのため、呼び出し側でバックグラウンドの
    /// Task(.detached等)に乗せること。内部状態を共有する可能性があるため、同時に
    /// 2つ以上を並行実行しないこと(呼び出し側のisRunningガードで単一実行を保証している)。
    ///
    /// onProgressには0.0〜1.0の実エンコード進捗(経過秒数/クリップ長)を定期的に渡す。
    /// 以前はエンコード中ずっと99%表示のまま動かず「止まっているように見える」不具合が
    /// あった(2026-11-27、ユーザー報告「99%表示になってからエンコードが始まってる
    /// ように見えます」への対応)。ffmpegの`-progress`オプションで一時ファイルに
    /// out_time=... を定期出力させ、別タスクで読み取ることで進捗を得る
    /// (ffmpeg()呼び出し自体はブロッキングのため、この方法以外に途中経過を知る術がない)。
    static func encode(
        inputURL: URL, seconds: Int, height: Int, deinterlace: String,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) throws -> URL {
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mp4")
        try? FileManager.default.removeItem(at: outputURL)

        let width: Int = {
            let w = height * 16 / 9
            return w % 2 == 0 ? w : w + 1
        }()

        let deint: String
        switch deinterlace {
        case "bwdif":
            // 地デジはTFF(Top Field First)がほぼ全てのため明示指定し、各フィールドから
            // 1フレーム生成してフレームレートを2倍にする(サーバー側build_vfと同一)。
            deint = "setfield=tff,bwdif=mode=1:parity=tff:deint=interlaced,"
        case "none":
            deint = ""
        default:
            deint = "yadif=mode=1:deint=interlaced,"
        }
        // 縮小はffmpeg既定のbicubic。速度優先でfast_bilinearにしていた時期は、細かい模様や
        // 輪郭が縮小時にギザギザになり、動くとチラついてノイズに見えた(2026-12-04、
        // ユーザー報告「のいずでてるー」。自宅LANの生TSでも出ていたためiPhone側が原因と
        // 判明。サーバーでの再現計測で最終SSIMがfast_bilinear 0.979、bicubic 0.982)。
        let vf = deint
            + "scale=iw*sar:ih,"
            + "scale=\(width):\(height):force_original_aspect_ratio=decrease,"
            + "pad=\(width):\(height):(ow-iw)/2:(oh-ih)/2,setsar=1"

        // 60pのままで30秒約8MBを目安にする(2026-11-28、1700kでは画質が下がりすぎた
        // ためユーザー指示で2000kに戻した)。VBRのため実サイズは映像の複雑さで前後する。
        let bitrate = height >= 1080 ? "10000k" : "2000k"
        let maxrate = height >= 1080 ? "13000k" : "2500k"

        let progressURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("progress")
        FileManager.default.createFile(atPath: progressURL.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: progressURL) }

        let args = [
            "ffmpeg", "-y",
            "-threads", "0",
            // ダウンロード元(APIClient.downloadJobFile)が便宜上".mp4"拡張子で保存するため、
            // 拡張子からの誤判定を避け生TS(MPEG-TS)として明示的に読み込む。
            "-f", "mpegts",
            "-i", inputURL.path,
            "-filter_threads", "4",
            "-t", String(seconds),
            "-map", "0:v:0", "-map", "0:a:0",
            "-vf", vf,
            // -prio_speed 1(画質より速度優先)も同じ理由で外している。
            "-c:v", "h264_videotoolbox", "-allow_sw", "0",
            "-b:v", bitrate, "-maxrate", maxrate, "-bufsize", maxrate,
            "-profile:v", "high",
            "-r", "60000/1001",
            "-c:a", "aac", "-b:a", "192k", "-ac", "2", "-ar", "48000",
            "-movflags", "+faststart",
            "-progress", progressURL.path, "-nostats",
            outputURL.path,
        ]

        #if canImport(FFmpegSupport)
        let totalSeconds = Double(seconds)
        let monitorTask = Task.detached(priority: .utility) {
            var lastReported = -1.0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let text = try? String(contentsOf: progressURL, encoding: .utf8),
                      let outTime = Self.parseLatestOutTimeSeconds(from: text)
                else { continue }
                let fraction = min(0.99, max(0.0, outTime / totalSeconds))
                if fraction != lastReported {
                    lastReported = fraction
                    onProgress(fraction)
                }
            }
        }
        defer { monitorTask.cancel() }
        // 戻り値の型・throws有無は現時点のFFmpeg-iOS README記載のサンプルからは
        // 確認できなかったため使わず、出力ファイルの有無・サイズで成否判定する。
        _ = ffmpeg(args)
        onProgress(1.0)
        #else
        throw EncodeError.notAvailable
        #endif

        guard FileManager.default.fileExists(atPath: outputURL.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: outputURL.path),
              let size = attrs[.size] as? Int, size > 0
        else {
            throw EncodeError.outputMissing
        }
        return outputURL
    }

    /// ffmpegの`-progress`出力(`out_time=HH:MM:SS.ssssss`を含むブロックが追記され
    /// 続ける)から、最後に書き込まれた経過時間(秒)を取り出す。見つからない・
    /// パース失敗時はnilを返す(呼び出し側でそのポーリングはスキップする)。
    private static func parseLatestOutTimeSeconds(from text: String) -> Double? {
        var result: Double?
        for line in text.split(separator: "\n") where line.hasPrefix("out_time=") {
            let value = line.dropFirst("out_time=".count)
            let parts = value.split(separator: ":")
            guard parts.count == 3,
                  let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2])
            else { continue }
            result = h * 3600 + m * 60 + s
        }
        return result
    }
}
