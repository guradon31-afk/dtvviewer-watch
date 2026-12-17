import Foundation
import AVFoundation
import MediaPlayer

@MainActor
final class PlaybackManager: ObservableObject {
    static let shared = PlaybackManager()

    @Published var isLoading = false
    @Published var isPlaying = false
    @Published var errorMessage: String?
    @Published var currentChannelName: String?

    let player = AVPlayer()
    private let api = APIClient.shared
    private var currentChannel: Channel?

    // iPhone版TVPlayerと同じ詰まり検知の仕組み(2026-11-16、ユーザー報告の一連の
    // フリーズ対応)。Watch版にはPiPが無いので、長時間詰まったら素直に作り直す
    // (play()を呼び直すだけで済む)。
    private var watchdogTimer: Timer?
    private var lastWatchdogPlayheadSeconds: Double?
    private var consecutiveStallCount = 0
    private var lastStallRecoveryAt: Date?

    // チャンネル選択→サーバー側エンコードジョブ起動→初回セグメント取得という、
    // ライブHLS起動直後の通常の待ち時間をconsecutiveStallCountが「詰まり」として
    // 数えてしまい、作り直しが頻発する不具合が確認された。再生開始から一度も
    // 進行が確認できていない間は、detectを完全にスキップする(起動に時間が
    // かかっているだけで、回復を試みるべき「詰まり」ではない)。
    private var playbackStartedAt: Date?
    private var hasEverAdvanced = false
    private let startupGraceSec: TimeInterval = 20

    private init() {
        configureRemoteCommandCenter()
    }

    func play(_ channel: Channel) {
        isLoading = true
        errorMessage = nil
        currentChannel = channel
        currentChannelName = channel.name
        Task {
            do {
                await configureAudioSession()
                try await api.selectChannel(serviceId: channel.id)
                let url = try await api.startLiveHls(audioOnly: false)
                let item = AVPlayerItem(url: url)
                player.replaceCurrentItem(with: item)
                player.play()
                isPlaying = true
                playbackStartedAt = Date()
                hasEverAdvanced = false
                startPlaybackWatchdog()
                updateNowPlayingInfo()
                restartCaptionPolling()
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }

    // MARK: - 字幕(2026-12-17、ユーザー要望「字幕表示機能つけて 動画と被らないように
    // 表示して 再生重くなったらはずすかも」)

    /// 映像の下の帯に表示する、今映っている場面の字幕。
    @Published private(set) var captionText = ""

    /// 字幕のオン/オフ。重くなったら画面のボタンで切れるようにし、オフの間は
    /// サーバーへ字幕を取りに行かない。
    @Published var captionsEnabled = UserDefaults.standard.object(forKey: "dtvviewer.captionsEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(captionsEnabled, forKey: "dtvviewer.captionsEnabled")
            restartCaptionPolling()
        }
    }

    private var captionTask: Task<Void, Never>?
    private var captions: [LiveCaption] = []
    /// サーバーの時計 - Watchの時計。再生位置の実時刻が取れない時の推定に使う。
    private var serverClockOffset: Double = 0

    /// 字幕はサーバーが受信した時刻付きで届く。HLSの再生は実際の放送より遅れるため、
    /// 再生中の映像の実時刻(HLSの#EXT-X-PROGRAM-DATE-TIME、サーバーの時計)以前で
    /// 最後の字幕を表示する。
    private func restartCaptionPolling() {
        captionTask?.cancel()
        captionTask = nil
        captions = []
        captionText = ""
        guard captionsEnabled, currentChannel != nil else { return }
        captionTask = Task { [weak self] in
            var lastFetch = Date.distantPast
            while !Task.isCancelled {
                guard let self else { return }
                if Date().timeIntervalSince(lastFetch) >= 2 {
                    lastFetch = Date()
                    if let response = try? await self.api.getLiveCaptions(), !Task.isCancelled {
                        self.serverClockOffset = response.serverTime - Date().timeIntervalSince1970
                        self.captions = response.captions
                    }
                }
                self.updateCaptionText()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func updateCaptionText() {
        let playingAt: Double
        if let date = player.currentItem?.currentDate() {
            playingAt = date.timeIntervalSince1970
        } else {
            // 実時刻が取れない時は、HLSのおおよその遅れ(数秒)を引いた現在時刻で代用する。
            playingAt = Date().timeIntervalSince1970 + serverClockOffset - 8
        }
        let text = captions.last(where: { $0.t <= playingAt })?.text ?? ""
        if text != captionText {
            captionText = text
        }
    }

    /// AVPlayerItemPlaybackStalled通知は詰まりの間ずっと繰り返し発火するとは限らない上、
    /// 詰まるとAVPlayerが自分でrateを0に戻してしまうことがあるため、isPlaying(再生ボタン
    /// 操作でのみ変わる、こちらが管理する意図)を基準に定期チェックする。一定時間
    /// 進捗が無ければ、軽い回復(play()+live edgeへのシーク)を試み、それでも長時間
    /// 直らなければ丸ごと作り直す。
    private func startPlaybackWatchdog() {
        watchdogTimer?.invalidate()
        lastWatchdogPlayheadSeconds = nil
        consecutiveStallCount = 0
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isPlaying else { return }
                let currentRaw = self.player.currentTime().seconds
                let current = currentRaw.isFinite ? currentRaw : (self.lastWatchdogPlayheadSeconds ?? 0)
                let rateIsZero = self.player.rate == 0
                // iPhone版と同じ理由で、currentTimeがNaNを返す状態自体も詰まりの兆候として
                // 扱う(以前はcurrent.isFiniteの前提で早期returnしており、詰まり検知が
                // 全く働かなくなるケースがあった。2026-11-16)。
                let notAdvancing = !currentRaw.isFinite
                    || (self.lastWatchdogPlayheadSeconds.map { abs(current - $0) < 0.3 } ?? false)
                if !rateIsZero && !notAdvancing {
                    self.hasEverAdvanced = true
                }
                let withinStartupGrace = !self.hasEverAdvanced
                    && self.playbackStartedAt.map { Date().timeIntervalSince($0) < self.startupGraceSec } ?? false
                guard !withinStartupGrace else {
                    self.lastWatchdogPlayheadSeconds = current
                    return
                }
                if rateIsZero || notAdvancing {
                    self.consecutiveStallCount += 1
                    self.handleStall()
                    if self.consecutiveStallCount >= 5, let channel = self.currentChannel {
                        self.consecutiveStallCount = 0
                        self.play(channel)
                    }
                } else {
                    self.consecutiveStallCount = 0
                }
                self.lastWatchdogPlayheadSeconds = current
            }
        }
    }

    private func handleStall() {
        let now = Date()
        if let last = lastStallRecoveryAt, now.timeIntervalSince(last) < 3 { return }
        lastStallRecoveryAt = now
        player.play()
        isPlaying = true
        if let item = player.currentItem,
           let range = item.seekableTimeRanges.last?.timeRangeValue, range.duration.seconds > 0 {
            let liveEdge = CMTimeSubtract(range.end, CMTime(seconds: 1, preferredTimescale: 600))
            player.seek(to: liveEdge, toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
        }
    }

    func togglePlayPause() {
        if player.rate == 0 {
            player.play()
            isPlaying = true
        } else {
            player.pause()
            isPlaying = false
        }
        updateNowPlayingInfo()
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        currentChannelName = nil
        currentChannel = nil
        restartCaptionPolling()
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        lastWatchdogPlayheadSeconds = nil
        consecutiveStallCount = 0
        playbackStartedAt = nil
        hasEverAdvanced = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false)
        api.resetResolvedRoute()
        Task { await api.stopLiveHls() }
    }

    /// オーディオセッションを開始する。失敗しても再生自体は止めない
    /// (「session activation failed」で再生できなくなる不具合の対策、2026-12-18)。
    private func configureAudioSession() async {
        let session = AVAudioSession.sharedInstance()
        // watchOSの長時間再生の音声は、非同期の activate で開始する必要がある
        // (画面を閉じても止まらない。出力先はBluetoothイヤホン)。
        do {
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
            if try await session.activate(options: []) { return }
        } catch {
            print("[audio] longFormAudio activate failed: \(error)")
        }
        // イヤホンが無い・選ばれなかった時は、本体スピーカー向けで開始する
        do {
            try session.setCategory(.playback, mode: .moviePlayback, policy: .default)
            try session.setActive(true)
        } catch {
            print("[audio] default activate failed: \(error)")
        }
    }

    private func updateNowPlayingInfo() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentChannelName ?? "DTVViewer",
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Now Playing(ロック画面・コントロールセンター相当)からの再生/一時停止操作を
    /// 受け付けられるようにする。バックグラウンド再生中に画面上の再生ボタンが
    /// 反応しない、という不具合を避けるため。
    private func configureRemoteCommandCenter() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.player.play()
            self.isPlaying = true
            self.updateNowPlayingInfo()
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.player.pause()
            self.isPlaying = false
            self.updateNowPlayingInfo()
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.togglePlayPause()
            return .success
        }
    }
}
