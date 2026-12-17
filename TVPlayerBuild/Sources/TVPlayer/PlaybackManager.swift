import Foundation
import AVFoundation
import MediaPlayer
import Combine
import Network

/// 現在再生中の対象(ライブ or 録画)。
enum PlaybackSource: Equatable {
    case live(Channel)
    case recording(Recording)

    var title: String {
        switch self {
        case .live(let ch): return ch.name
        case .recording(let rec): return rec.title
        }
    }
}

/// アプリ全体で1つだけ持つ再生管理。AVPlayerそのものと、ライブ/録画どちらの場合も
/// サーバー側のHLSエンジンを起動・停止する責務を持つ。

/// 重要: /api/rewind/hls/start や /api/recordings/hls/start は、パラメータ(画質・
/// audio_onlyなど)を変えて呼び直しても、返ってくるプレイリストの相対パス自体は常に
/// 同じ("/api/rewind/hls/playlist.m3u8" 等)。そのためAVPlayerItemのURLを差し替える
/// 必要は無く、同じURLを指したまま裏でffmpegを作り直せば、AVPlayerは数秒の再バッファ
/// だけで新しい内容を再生し続ける。これを利用して、バックグラウンド遷移時の
/// 「映像を止めて音声のみに切り替える」を、プレイヤー側のアイテム差し替え無しで実現する。
@MainActor
final class PlaybackManager: ObservableObject {
    static let shared = PlaybackManager()

    @Published private(set) var source: PlaybackSource?
    @Published var isPlaying = false
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var bufferedSeconds: Double = 0
    /// ライブ視聴中の現在放送中番組タイトル。定期的に/api/nowを再取得して更新する
    /// (チャンネル選択直後の値のまま固定されていて、視聴中に番組が変わっても表示が
    /// 更新されない不具合があった。2026-11-11、ユーザー報告で判明)。
    @Published private(set) var currentProgramTitle: String?

    /// ユーザーが明示的に選んだ「音声のみモード」(データ量節約・画面を見ない時用)。
    /// UserDefaultsに保存し、次回起動時も維持する。
    @Published var audioOnlyPreference: Bool {
        didSet {
            UserDefaults.standard.set(audioOnlyPreference, forKey: "tvplayer.audioOnlyPreference")
            scheduleRestart()
        }
    }

    @Published var qualityHeight: QualityHeight {
        didSet {
            UserDefaults.standard.set(qualityHeight.rawValue, forKey: "tvplayer.qualityHeight")
            scheduleRestart()
        }
    }

    /// Web版と同じ"qsv"(Intel GPU)/"ffmpeg"(CPU)の二択。
    @Published var encoder: String {
        didSet {
            UserDefaults.standard.set(encoder, forKey: "tvplayer.encoder")
            scheduleRestart()
        }
    }

    /// Web版と同じ"yadif"/"bwdif"/"none"の三択。
    @Published var deinterlace: String {
        didSet {
            UserDefaults.standard.set(deinterlace, forKey: "tvplayer.deinterlace")
            scheduleRestart()
        }
    }

    /// バイリンガル放送の主音声/副音声切替。
    @Published var audioTrack: String {
        didSet {
            UserDefaults.standard.set(audioTrack, forKey: "tvplayer.audioTrack")
            scheduleRestart()
        }
    }

    private var restartDebounceTask: Task<Void, Never>?

    /// 画質・エンコーダー・IL解除・音声トラック・音声のみモードのどれかを変更するたびに
    /// 即座にストリームを作り直していたため、設定をいくつか続けて変更すると(例:
    /// 144p→360pと素早く切り替える等)その都度作り直しが走り、再生が何度も途切れる
    /// 不具合があった(2026-11-13、ユーザー報告「なんかやたら再生が止まる」で発覚、
    /// サーバーログで短時間に複数回の作り直しを確認)。設定変更から0.5秒操作が無ければ
    /// 1回だけ作り直す、という形でデバウンスする。
    private func scheduleRestart() {
        guard source != nil else { return }
        restartDebounceTask?.cancel()
        restartDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            await restartCurrentStream()
        }
    }

    let player = AVPlayer()

    private let api = APIClient.shared
    private var statusTimer: Timer?
    private var nowPollTimer: Timer?
    private var currentlyRunningAudioOnly = false
    private var currentPlaylistURL: URL?
    private var stallObserverToken: NSObjectProtocol?
    private var lastStallRecoveryAt: Date?

    /// 録画再生時、「今サーバーに作ってもらっているHLSの先頭が、元ファイルの何秒目相当か」。
    /// 画質変更・音声のみ切替・バックグラウンド遷移で作り直す際、この値+経過時間を
    /// 新しいstartとして渡すことで再生位置を保つ(Web版の「作り直し方式シーク」と同じ考え方)。
    private var recordingBaseStart: Double = 0

    /// 録画の総尺(シークバー表示用)。取得できるまで/失敗時は0(=シークバー非表示)。
    @Published private(set) var recordingDuration: Double = 0
    /// シークバーの表示用現在位置。currentPlaybackSeconds()を0.5秒おきに反映するだけで、
    /// シーク計算の正本はcurrentPlaybackSeconds()のまま(録画の±15秒シークと同じ考え方)。
    @Published var playbackPositionSeconds: Double = 0
    private var positionTimer: Timer?

    private let pathMonitor = NWPathMonitor()
    private var lastNetworkInterfaceNames: Set<String> = []
    private var lastNetworkRestartAt: Date?

    private init() {
        audioOnlyPreference = UserDefaults.standard.bool(forKey: "tvplayer.audioOnlyPreference")
        let savedHeight = UserDefaults.standard.integer(forKey: "tvplayer.qualityHeight")
        qualityHeight = QualityHeight(rawValue: savedHeight) ?? .p360
        encoder = UserDefaults.standard.string(forKey: "tvplayer.encoder") ?? "qsv"
        deinterlace = UserDefaults.standard.string(forKey: "tvplayer.deinterlace") ?? "yadif"
        audioTrack = UserDefaults.standard.string(forKey: "tvplayer.audioTrack") ?? "main"

        configureRemoteCommandCenter()
        observeAppLifecycle()
        observeAudioInterruptions()
        observeNetworkPathChanges()
    }

    /// AVPlayerは、通信経路(Wi-Fi⇄モバイル通信の切替、Tailscale接続/切断による経路追加・
    /// 削除など)が起きた際、既存のHTTP接続が実質使えなくなっていても
    /// AVPlayerItemPlaybackStalled等の通知を一切出さずに、新しいセグメントの取得自体を
    /// 静かに止めてしまうことがある(2026-11-15、ユーザー報告「はいフリーズしました」。
    /// サーバーログで、それまで200 OKで届いていたseg_*.tsへのGETが、Tailscale経由の
    /// 別IP(100.113.143.52)からのアクセスが現れた(=経路が変化した)タイミングできっぱり
    /// 止まっていることを確認。一方status/nowの定期ポーリングはAVPlayerと無関係の
    /// Timerで動いているため止まっていなかった=アプリ全体のハングではなく、AVPlayerの
    /// セグメント取得ループだけが経路変化で止まったと判断)。NWPathMonitorで使用可能な
    /// ネットワークインターフェースの変化を検知し、再生中であれば設定変更時と同じ
    /// 仕組み(restartCurrentStream)でストリームを作り直し、新しい経路上に新しいHTTP
    /// 接続を張らせて復帰させる。
    private func observeNetworkPathChanges() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            // availableInterfacesにはWiFi/セルラー回線だけでなく、Tailscale等のVPN(utun)や
            // awdl0のような一時的なインターフェースも含まれており、これらが数十秒おきに
            // 出入りするたびにここが誤発火し、実際には回線が切り替わっていないのに
            // 再生の作り直しを繰り返してしまっていた(2026-11-20、ユーザー報告
            // 「ネットこの速度なのにtvplayerのiPhoneでの再生安定しない」で発覚。サーバー
            // ログでselect/hls-startが20〜90秒おきにほぼ1時間ノンストップで続いており、
            // その間にTailscale経由IPが一瞬挟まっていたことから特定)。実際のWiFi⇄モバイル
            // 切替だけを拾うよう、wifi/cellular以外の種別は無視する。
            let names = Set(
                path.availableInterfaces
                    .filter { $0.type == .wifi || $0.type == .cellular }
                    .map { $0.name }
            )
            Task { @MainActor in
                guard let self else { return }
                defer { self.lastNetworkInterfaceNames = names }
                guard !self.lastNetworkInterfaceNames.isEmpty, self.lastNetworkInterfaceNames != names else { return }
                guard self.source != nil else { return }
                if let last = self.lastNetworkRestartAt, Date().timeIntervalSince(last) < 15 { return }
                self.lastNetworkRestartAt = Date()
                await self.restartCurrentStream()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "tvplayer.pathmonitor"))
    }

    // MARK: - オーディオセッション / バックグラウンド再生

    /// アプリ起動時(init)に即座にオーディオセッションをアクティブ化していたため、
    /// 何も再生していない状態でアプリを開いただけで他アプリの再生を中断してしまう
    /// 不具合があった(2026-11-11、ユーザー報告「アプリ開いたら他アプリの動画再生
    /// 中断するよ」で発覚)。Appleのガイドライン通り、実際に再生を始める直前
    /// (startPlayback)でだけアクティブ化し、stop()で非アクティブに戻すようにする。
    private func configureAudioSession() {
        // .playbackカテゴリ + UIBackgroundModes=audio (Info.plist) の組み合わせにより、
        // アプリをバックグラウンドへ回しても(ホーム画面に戻る・他アプリに切り替える等)、
        // 音声の再生だけはOSに止められずに継続する。これがAndroid版(DtvViewer)の
        // 「アプリから離れても再生が続く」に対するiOS側の正しい実現方法で、WKWebView越しの
        // <video>再生ではこれが安定して効かない(2026-11-09、Web版でのiOS調査で判明済み)。
        // .mixWithOthers: 他アプリ・ブラウザの別タブなどが音声を鳴らし始めても、
        // このアプリの再生を中断させず同時に鳴らし続ける(2026-11-11、ユーザー要望
        // 「再生を共存するようにできない？」への対応)。
        // 真因判明(2026-11-13、設定画面に追加した診断表示で発覚): .allowBluetoothHFPは
        // 録音(ハンズフリー通話用マイク入力)向けのオプションで、.playAndRecordカテゴリ
        // でのみ有効。録音をしない.playbackカテゴリと組み合わせるとsetCategoryが
        // Error Domain=NSOSStatusErrorDomain Code=-50(不正なパラメータ)で失敗し、
        // 設定全体(mixWithOthers含む)が一切反映されないまま、古い排他的な設定のまま
        // 動き続けていた。これが「共存できない」問題の真の原因で、.moviePlayback→
        // .defaultのモード変更は的外れな修正だった。
        let session = AVAudioSession.sharedInstance()
        // setCategoryとsetActiveを1つのdoブロックにまとめていたため、実際はsetCategoryが
        // 成功して(mixWithOthersも反映されて)いても、後続のsetActiveだけが何らかの理由で
        // 失敗した場合に、両方失敗したかのようなエラー表示になっていた可能性がある
        // (2026-11-13、ユーザーが「共存はできてる」と報告する一方で診断欄は-50エラーの
        // ままだったことから推測)。どちらの呼び出しが失敗したかを区別して記録する。
        var categoryErrorText: String?
        do {
            try session.setCategory(.playback, mode: .default, options: [.allowAirPlay, .mixWithOthers])
        } catch {
            categoryErrorText = "\(error)"
        }
        var activeErrorText: String?
        do {
            try session.setActive(true)
        } catch {
            activeErrorText = "\(error)"
        }
        // setCategoryが(エラーの有無に関わらず)実際に何を適用したかを読み戻して確認する。
        // Xcodeのコンソールを見られない配布方法(LiveContainer/SideStore)でも設定画面から
        // 実際の状態を確認できるようにする(2026-11-13、「共存できない」問題の原因が
        // print()では追えなかったため)。
        let actual = "category=\(session.category.rawValue) mode=\(session.mode.rawValue) "
            + "mixWithOthers=\(session.categoryOptions.contains(.mixWithOthers))"
        if categoryErrorText == nil && activeErrorText == nil {
            audioSessionDebugInfo = actual
        } else {
            audioSessionDebugInfo = "setCategoryエラー: \(categoryErrorText ?? "なし") / "
                + "setActiveエラー: \(activeErrorText ?? "なし") / 実際の状態: \(actual)"
        }
    }

    /// 設定画面で表示するための、直近のオーディオセッション設定結果(2026-11-13追加)。
    @Published private(set) var audioSessionDebugInfo: String?

    /// Xcodeのコンソールが無いサイドロード環境でも原因を特定できるよう、見張り役が
    /// 見ている内部状態をそのまま文字列化して表示する(2026-11-16、ユーザー報告
    /// 「いっぷんぐらいだけど治らん」でも音・画面とも止まったまま、かつ診断の手がかりが
    /// 無く堂々巡りになったため追加)。
    @Published private(set) var playbackDiagnosticInfo: String = ""

    private func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 他のアプリ・ブラウザの別タブなどが音声を再生し始めると、iOSはこのアプリの
    /// オーディオセッションを「中断(interruption)」する。中断が始まるとAVPlayerは自動で
    /// 一時停止するが、中断が終わった後に自分から再生を再開しないと「他の動画を再生したら
    /// 止まったまま戻ってこない」状態になる不具合があった(2026-11-11、ユーザー報告
    /// 「ブラウザで他の動画再生とかすると止められる」で発覚。中断終了の監視自体を
    /// 全くしていなかったのが原因)。.shouldResumeが立っている場合は自動で再生を再開する。
    private func observeAudioInterruptions() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            // userInfo([AnyHashable: Any])自体はSendableではないため、MainActorへ
            // 渡すTaskへそのままキャプチャさせると並行性チェックに引っかかる。
            // 必要な値(UInt)をここで先に取り出しておくことで、Sendableな値だけを渡す。
            guard let info = notification.userInfo,
                  let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
            let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self else { return }
                switch type {
                case .began:
                    self.isPlaying = false
                case .ended:
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                    guard options.contains(.shouldResume), self.source != nil else { return }
                    try? AVAudioSession.sharedInstance().setActive(true)
                    self.player.play()
                    self.isPlaying = true
                @unknown default:
                    break
                }
            }
        }
    }

    // サイドロード環境(LiveContainer/SideStore)では、実際には前面でアクティブに視聴して
    // いる最中でも、OSのdidEnterBackground/willEnterForeground通知が誤って(しかも
    // 3秒以上の間隔で)発火することがあり、その度に映像あり⇔音声のみでffmpegを作り直して
    // 再生が止まりまくる不具合があった(2026-11-11、ユーザー報告「普通に止まる」、
    // サーバーログで実際に前面視聴中にaudio_only=trueが送られる瞬間とユーザーの
    // 「とまった」報告のタイミングが一致することを確認。デバウンスでは防げなかった)。
    // この通知自体が信頼できないため、バックグラウンド遷移による自動切替は廃止し、
    // 「音声のみモード」はユーザーが手動トグルした時だけ有効にする。小窓再生(PiP)は
    // この自動切替とは別の仕組み(AVPlayerViewController)で動くため影響を受けない。
    private func observeAppLifecycle() {}

    private var effectiveAudioOnly: Bool { audioOnlyPreference }

    // MARK: - 再生操作

    func playLive(_ channel: Channel, nowTitle: String? = nil) {
        isLoading = true
        errorMessage = nil
        source = .live(channel)
        currentProgramTitle = nowTitle
        currentlyRunningAudioOnly = effectiveAudioOnly
        Task {
            do {
                try await api.selectChannel(serviceId: channel.id)
                let resp = try await api.startLiveHls(
                    encoder: encoder, height: qualityHeight.rawValue, deinterlace: deinterlace,
                    audioTrack: audioTrack, audioOnly: currentlyRunningAudioOnly
                )
                await startPlayback(playlistPath: resp.playlist, title: channel.name, subtitle: nowTitle)
                startStatusPolling()
                startNowPolling(for: channel)
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }

    func playRecording(_ recording: Recording, start: Double = 0) {
        isLoading = true
        errorMessage = nil
        source = .recording(recording)
        recordingBaseStart = start
        playbackPositionSeconds = start
        currentlyRunningAudioOnly = effectiveAudioOnly
        startPositionTimer()
        Task {
            do {
                let resp = try await api.startRecordingHls(
                    filename: recording.filename, start: start,
                    encoder: encoder, height: qualityHeight.rawValue, deinterlace: deinterlace,
                    audioTrack: audioTrack, audioOnly: currentlyRunningAudioOnly
                )
                await startPlayback(playlistPath: resp.playlist, title: recording.title, subtitle: nil)
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
        // 総尺はシークバーの表示専用で、再生開始自体を待たせたくないため別タスクで並行取得する。
        Task {
            if let d = try? await api.getRecordingDuration(filename: recording.filename) {
                recordingDuration = d.duration
            } else {
                recordingDuration = 0
            }
        }
    }

    /// 録画再生中の±シーク。Web版と同じ「新しい開始位置でHLSを作り直す」方式のため、
    /// 数秒の再バッファが発生する(ライブのような巻き戻しバッファは録画再生では不要)。
    func seekRecording(bySeconds delta: Double) {
        guard case .recording(let rec) = source else { return }
        let newStart = max(0, currentPlaybackSeconds() + delta)
        playRecording(rec, start: newStart)
    }

    /// シークバーのドラッグ操作用。絶対位置(秒)を指定して作り直す。
    func seekRecording(toSeconds target: Double) {
        guard case .recording(let rec) = source else { return }
        let upperBound = recordingDuration > 0 ? recordingDuration : .greatestFiniteMagnitude
        let clamped = min(max(0, target), upperBound)
        playRecording(rec, start: clamped)
    }

    private func startPositionTimer() {
        positionTimer?.invalidate()
        positionTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, case .recording = self.source else { return }
                self.playbackPositionSeconds = self.currentPlaybackSeconds()
            }
        }
    }

    /// 現在再生中のファイル内での推定秒数(録画再生時のみ意味を持つ)。
    /// 以前はrecordingBaseStart+経過時間(壁時計)で推定していたが、一時停止中も時間が
    /// 進み続けて位置がずれる、作り直し(restartCurrentStream)のネットワーク待ち時間まで
    /// 再生時間として数えてしまいずれが蓄積する、という不具合があった(2026-11-15、
    /// コードレビューで検出)。AVPlayerItem自身の再生位置(player.currentTime())は、
    /// 一時停止中は進まず、HLSストリーム開始までの待ち時間も含まないため、これを
    /// そのまま使う方が正確。
    func currentPlaybackSeconds() -> Double {
        guard case .recording = source else { return recordingBaseStart }
        let elapsed = player.currentTime().seconds
        guard elapsed.isFinite, elapsed >= 0 else { return recordingBaseStart }
        return recordingBaseStart + elapsed
    }

    func togglePlayPause() {
        if player.rate == 0 {
            player.play()
            isPlaying = true
        } else {
            player.pause()
            isPlaying = false
        }
        updateNowPlayingPlaybackState()
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        statusTimer?.invalidate()
        statusTimer = nil
        nowPollTimer?.invalidate()
        nowPollTimer = nil
        if let token = stallObserverToken { NotificationCenter.default.removeObserver(token) }
        stallObserverToken = nil
        currentPlaylistURL = nil
        currentProgramTitle = nil
        positionTimer?.invalidate()
        positionTimer = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        lastWatchdogPlayheadSeconds = nil
        playbackStartedAt = nil
        hasEverAdvanced = false
        recordingDuration = 0
        playbackPositionSeconds = 0
        api.resetResolvedRoute()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        deactivateAudioSession()
        let wasRecording = source
        source = nil
        Task {
            switch wasRecording {
            case .live: await api.stopLiveHls()
            case .recording: await api.stopRecordingHls()
            case .none: break
            }
        }
    }

    /// 画質変更・音声のみモード切替・バックグラウンド遷移時に、同じ内容(チャンネル or
    /// 録画の現在位置)のまま新しいパラメータでHLSを作り直す。プレイリストのURLは
    /// 変わらないため、プレイヤー側のアイテム差し替えは不要(数秒の再バッファのみ)。
    /// 画質・エンコーダー等の設定変更のたびに、サーバー側でストリームを作り直した後、
    /// 同じプレイリストURLを指したままのAVPlayerItemが自動で新しい内容に追従して
    /// くれることをずっと前提にしてきたが、これが一連の謎の停止・フリーズ・
    /// スピナー多発の根本原因だった可能性が高い(2026-11-13、ユーザー指摘「再生してる
    /// プレーヤーに問題があると思う」)。サーバー側の作り直しは、ffmpegプロセスを
    /// 新規に起動し直すためセグメント番号がseg_00000から仕切り直しになる=
    /// URLは同じでも中身は不連続な別ストリームになる。AVPlayerに「同じライブ配信の
    /// 続き」だと誤解させたまま放置せず、サーバー側の作り直しが終わるたびに
    /// AVPlayerItem自体も明示的に作り直し、新しいストリームとして素直に読み込ませる。
    private func restartCurrentStream(heightOverride: Int? = nil, forceEvenInPiP: Bool = false) async {
        guard let src = source else { return }
        // PiP中はAVPlayerItemを差し替えられない(差し替えるとPiPの内部状態が壊れて
        // 復帰不能になる、2026-11-13の既知不具合)。しかし、アイテムだけ差し替えずに
        // サーバー側のHLS作り直しだけ実行すると、サーバーは新しいストリーム
        // (seg_00000から仕切り直し)を配信しているのに、クライアントは古いアイテムの
        // ままそれを読もうとして、今度はズレたまま復帰できなくなる(2026-11-15、
        // コードレビューで検出)。どちらも成立しないため、通常はPiP中の設定変更の
        // 反映自体をPiP終了まで見送る。ただし詰まりが長時間(forceEvenInPiP)続く
        // 場合だけは例外とする(下のconsecutiveStallCountの説明を参照)。
        guard !isInPiP || forceEvenInPiP else { return }
        errorMessage = nil
        currentlyRunningAudioOnly = effectiveAudioOnly
        let height = heightOverride ?? qualityHeight.rawValue
        do {
            switch src {
            case .live(let channel):
                // サーバーが再起動されるなどして「どのチャンネルが選択されているか」の
                // 状態が失われていると、startLiveHlsだけ呼んでも正しく復帰できない
                // (2026-11-16、ユーザー報告「一瞬画像表示してとまった」で発覚)。
                // 毎回選び直しても無害なので、念のため先に呼んでおく。
                try await api.selectChannel(serviceId: channel.id)
                _ = try await api.startLiveHls(
                    encoder: encoder, height: height, deinterlace: deinterlace,
                    audioTrack: audioTrack, audioOnly: currentlyRunningAudioOnly
                )
            case .recording(let rec):
                let resumeAt = currentPlaybackSeconds()
                recordingBaseStart = resumeAt
                playbackPositionSeconds = resumeAt
                _ = try await api.startRecordingHls(
                    filename: rec.filename, start: resumeAt,
                    encoder: encoder, height: height, deinterlace: deinterlace,
                    audioTrack: audioTrack, audioOnly: currentlyRunningAudioOnly
                )
            }
            if let url = currentPlaylistURL {
                let newItem = makeObservedItem(url: url)
                player.replaceCurrentItem(with: newItem)
                player.play()
                isPlaying = true
                lastWatchdogPlayheadSeconds = nil
                playbackStartedAt = Date()
                hasEverAdvanced = false
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // PiP突入時に画質を自動で下げる機能(enterPiPMode/exitPiPMode)を試したが、切替の
    // たびにストリームを作り直すため、PiPに入る瞬間に確実に数秒止まるという逆効果に
    // なったため削除した(2026-11-13、PiPPlayerView.swift参照)。

    private var itemStatusObservation: NSKeyValueObservation?

    private func startPlayback(playlistPath: String, title: String, subtitle: String?) async {
        guard let url = api.resolvedURL(forPlaylistPath: playlistPath) else { return }
        configureAudioSession()
        currentPlaylistURL = url
        let item = makeObservedItem(url: url)
        player.replaceCurrentItem(with: item)
        player.play()
        isPlaying = true
        playbackStartedAt = Date()
        hasEverAdvanced = false
        startPlaybackWatchdog()
        updateNowPlayingInfo(title: title, subtitle: subtitle)
    }

    /// AVPlayerItemを作り、失敗監視・スタール監視を仕込んだ上で返す。チャンネル切替時
    /// (startPlayback)とスタール復帰時(handleStall)の両方で使う共通処理。
    private func makeObservedItem(url: URL) -> AVPlayerItem {
        let item = AVPlayerItem(url: url)
        // automaticallyWaitsToMinimizeStalling=false、preferredForwardBufferDuration=4と
        // 2回に渡ってAVPlayerのバッファリング内部設定を調整したが、どちらも改善が
        // 確認できないばかりか、その都度「フリーズして進まない」「resource unavailable
        // で完全に失敗する」という新しい不具合を発生させた(2026-11-13)。サーバー側は
        // 終始健全(セグメント配信に一切の欠落・エラー無し)だったことをログで確認済み
        // のため、原因はAVPlayer内部の挙動のはずだが、これ以上の個別設定の調整は
        // 悪化させるリスクの方が大きいと判断し、既定値のまま触らないことにする。
        // AVPlayerItemの読み込み失敗(ネットワーク・コーデック非対応等)を監視せずに
        // player.play()だけ呼んでいたため、実際には失敗していても画面が真っ黒・無音の
        // まま何のエラーも出ない不具合があった(2026-11-11、実機テストで発覚)。
        // .statusのKVO監視でエラーを拾い、errorMessageに反映する。
        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            guard observedItem.status == .failed else { return }
            let message = observedItem.error?.localizedDescription ?? "不明なエラー"
            Task { @MainActor in
                self?.errorMessage = "再生エラー: \(message)"
                self?.isPlaying = false
            }
        }
        if let token = stallObserverToken { NotificationCenter.default.removeObserver(token) }
        stallObserverToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleStall() }
        }
        return item
    }

    /// PiP(小窓再生)中かどうか。PiPPlayerViewのAVPlayerViewControllerDelegateから
    /// 伝えられる。
    var isInPiP = false

    /// AVPlayerItemPlaybackStalled検知のたびにアイテムを丸ごと作り直していたが、
    /// 詰まり→作り直し(=ゼロからバッファし直すので必ず数秒の読み込みが発生)→また詰まる
    /// …という連鎖を起こし、かえって「読み込みだらけ」になる不具合があった
    /// (2026-11-13、ユーザー指摘「さっき作り直し作ろうとして読み込みだらけになったの
    /// 忘れたのか」)。作り直しは設定変更時(restartCurrentStream、ユーザー操作が
    /// 起点で頻度が低い)だけに限定し、自動検知のスタール回復は再生再開を試みるだけの
    /// 軽い処理に留める。
    private var watchdogTimer: Timer?
    private var lastWatchdogPlayheadSeconds: Double?
    /// 直近で「進んでいない」と判定され続けた回数(3秒間隔)。進捗が確認できたら0に戻す。
    /// PiP中にこれが一定回数を超えたら、PiPが壊れるリスクを承知で強制的に完全な
    /// 作り直しを行う(下のエスカレーション処理を参照)。
    private var consecutiveStallCount = 0

    // startPlayback()・restartCurrentStream()でAVPlayerItemを新しく差し替えた直後は、
    // ライブHLSのマニフェスト取得・初回セグメントのバッファリングで数秒〜十数秒の
    // 「正常な」読み込み時間が必ず発生するが、見張り役はこれを「詰まり」として
    // 数えてしまい、まだ本当は正常に起動中なだけのタイミングで5回連続と判定して
    // 強制再作成(restartCurrentStream)を呼んでしまい、それがまた新しい読み込み時間を
    // 生んでまた詰まり判定…という自己増殖ループに陥っていた(2026-11-20、ユーザー報告
    // 「また止まりまくってるよ」。サーバーログでは、クライアントが数十秒おきに
    // select→hls/startを繰り返す一方、同じパラメータのため実際にはffmpegは
    // 再起動されておらずセグメント配信も200 OKで途切れていなかったことを確認。
    // つまりサーバー側は終始健全で、クライアント側の見張り役の誤検知が自ら詰まりを
    // 作り出していた)。Watch版で同じ構造の不具合を修正済み(起動直後は一度でも
    // 進捗が確認できるまで詰まり判定を完全にスキップする)のと同じ仕組みを導入する。
    private var playbackStartedAt: Date?
    private var hasEverAdvanced = false
    private let startupGraceSec: TimeInterval = 20

    /// AVPlayerItemPlaybackStalled通知は、詰まりの間ずっと繰り返し発火するとは限らず、
    /// 1回だけ発火してそれ以降は何も通知されないことがある。そのためhandleStall()が
    /// 通知頼りの1回きりの回復(play()+live edgeへのシーク)で終わってしまい、実際には
    /// まだ詰まっているのに次の回復の機会が無く、AVPlayer自身の内部リトライに任せる
    /// しかなくなって復帰までに数十秒かかる、という不具合が確認された(2026-11-15、
    /// ユーザー報告。PiP中はrestartCurrentStreamによる完全な作り直しができないため、
    /// この軽い回復だけが頼りになる場面で特に遅かった)。再生位置(currentTime)が
    /// rate>0(再生中のつもり)にもかかわらず進んでいない状態を定期的に能動チェックし、
    /// 通知の有無に関わらず繰り返しhandleStall()を試みることで、回復までの時間を
    /// 短縮する。
    private func startPlaybackWatchdog() {
        watchdogTimer?.invalidate()
        lastWatchdogPlayheadSeconds = nil
        consecutiveStallCount = 0
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in
                // player.rate>0を条件にしていたが、詰まるとAVPlayerが自分でrateを0に
                // 戻してしまうことがあり、その場合ここが毎回スキップされて見張り役が
                // 一切機能しなくなっていた(2026-11-16、ユーザー報告「なおらん」で発覚。
                // 24秒待っても強制再接続が発動していなかった)。再生する意図があるか
                // どうかは、AVPlayer自身のrateではなく、こちらが管理しているisPlaying
                // (再生ボタン操作でのみ変わる)で判断する。
                // 以前はcurrent.isFinite(有効な再生位置が取れている)を前提に、それより
                // 前で早期returnしていたため、currentTimeがNaNを返す状態(詰まりの一因)
                // になると診断表示の更新自体も止まり、「診断が何も出ない」という手がかり
                // すら得られなくなっていた(2026-11-16、ユーザー報告「なんもでてない」で
                // 発覚)。診断表示だけは何があっても必ず更新し、NaNだった場合自体も
                // 詰まりの兆候として扱う。
                guard let self, self.source != nil, self.isPlaying else { return }
                let currentRaw = self.player.currentTime().seconds
                let current = currentRaw.isFinite ? currentRaw : (self.lastWatchdogPlayheadSeconds ?? 0)
                let rateIsZero = self.player.rate == 0
                let notAdvancing = !currentRaw.isFinite
                    || (self.lastWatchdogPlayheadSeconds.map { abs(current - $0) < 0.3 } ?? false)
                if !rateIsZero && !notAdvancing {
                    self.hasEverAdvanced = true
                }
                let withinStartupGrace = !self.hasEverAdvanced
                    && self.playbackStartedAt.map { Date().timeIntervalSince($0) < self.startupGraceSec } ?? false
                self.playbackDiagnosticInfo = String(
                    format: "rate=%.2f pos=%@ 進捗無し連続=%d isPlaying=%@ PiP=%@ status=%d 起動猶予=%@",
                    self.player.rate, currentRaw.isFinite ? String(format: "%.1fs", currentRaw) : "NaN",
                    self.consecutiveStallCount,
                    self.isPlaying ? "YES" : "NO", self.isInPiP ? "YES" : "NO",
                    self.player.currentItem?.status.rawValue ?? -1,
                    withinStartupGrace ? "YES" : "NO"
                )
                guard !withinStartupGrace else {
                    self.lastWatchdogPlayheadSeconds = current
                    return
                }
                if rateIsZero || notAdvancing {
                    self.consecutiveStallCount += 1
                    self.handleStall()
                    // PiP中は作り直しができず、軽い回復(play()+live edgeへのシーク)
                    // だけが頼りになるが、それだけでは全く直らないまま詰まり続ける
                    // ケースが確認された(2026-11-16、ユーザー報告「まさに今止まった」
                    // 「いまとまってそのまま復旧してない」)。3秒間隔で約15秒(5回)
                    // 進捗が無ければ、PiPの見た目が壊れるリスクより「音も映像も
                    // ずっと止まったまま」の方が悪いと判断し、強制的に完全な
                    // 作り直しに切り替える。
                    if self.consecutiveStallCount >= 5 {
                        self.consecutiveStallCount = 0
                        Task { await self.restartCurrentStream(forceEvenInPiP: true) }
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
        if let last = lastStallRecoveryAt, now.timeIntervalSince(last) < 5 { return }
        lastStallRecoveryAt = now
        player.play()
        isPlaying = true
        // ライブ視聴は、詰まりがサーバー側のHLSスライディングウィンドウ幅を超えると、
        // プレイヤーが読みに行こうとしていたセグメントが既にサーバー側で削除済みに
        // なり、play()だけでは復帰できず無音・無映像のまま固まったままになる不具合が
        // 確認された(2026-11-15、ユーザー報告「アプリ版まだ止まるね」「生放送も」。
        // サーバーログでseg_XXXXX.tsへの404が連発し、ユーザーが手動でチャンネルを
        // 再選択するまで復帰していなかった)。ライブは常に「今」を見る用途のため、
        // 再生位置をプレイリストが示す最新(live edge)まで進めることで、既に消えた
        // 古いセグメントへの要求を避ける。録画再生は固定の過去位置を見ている最中の
        // 可能性があるため対象外とする。
        if case .live = source, let item = player.currentItem,
           let range = item.seekableTimeRanges.last?.timeRangeValue, range.duration.seconds > 0 {
            let liveEdge = CMTimeSubtract(range.end, CMTime(seconds: 1, preferredTimescale: 600))
            player.seek(to: liveEdge, toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
        }
    }

    // MARK: - 現在放送中番組タイトルの定期更新

    private func startNowPolling(for channel: Channel) {
        nowPollTimer?.invalidate()
        // 再生開始直後は呼び出し元(playLive)から渡されたnowTitleが古い/未取得の場合があり、
        // 初回のタイマー発火(30秒後)まで番組タイトルが出ないままだった(2026-11-11、
        // ユーザー報告「番組タイトルでない」で発覚)。すぐに1回取得しておく。
        Task { await refreshNowTitle(for: channel) }
        nowPollTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, case .live(let ch) = self.source else { return }
                await self.refreshNowTitle(for: ch)
            }
        }
    }

    private func refreshNowTitle(for channel: Channel) async {
        guard let nowMap = try? await api.getNow() else { return }
        let title = nowMap[String(channel.id)]?.title
        if title != currentProgramTitle {
            currentProgramTitle = title
            updateNowPlayingInfo(title: channel.name, subtitle: title)
        }
    }

    // MARK: - ロック画面 / コントロールセンター連携

    private func configureRemoteCommandCenter() {
        // MPRemoteCommandCenterのハンドラはMainActor分離されたクロージャではないため、
        // この(@MainActor付きの)クラスのメンバーへ同期的にアクセスすると、Swift 6の
        // 厳格な並行性チェックに引っかかる。Task{ @MainActor in ... }でホップして呼ぶ。
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.player.play(); self?.isPlaying = true; self?.updateNowPlayingPlaybackState()
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.player.pause(); self?.isPlaying = false; self?.updateNowPlayingPlaybackState()
            }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.seekRecording(bySeconds: -15) }
            return .success
        }
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.seekRecording(bySeconds: 15) }
            return .success
        }
        // ライブ視聴では「15秒戻る/進む」は意味を持たない(録画再生専用)ため無効化する。
        center.skipBackwardCommand.isEnabled = false
        center.skipForwardCommand.isEnabled = false
        $source
            .map { src -> Bool in
                if case .recording = src { return true }
                return false
            }
            .sink { isRecording in
                center.skipBackwardCommand.isEnabled = isRecording
                center.skipForwardCommand.isEnabled = isRecording
            }
            .store(in: &cancellables)
    }

    private var cancellables = Set<AnyCancellable>()

    // 検証用フラグ: MPNowPlayingInfoCenterへの登録(ロック画面のNow Playing表示)が
    // 本当に「他アプリとの共存できない」問題の原因かどうかを切り分けるため、
    // 一時的にOFFにできるようにしている(2026-11-13)。falseにすると
    // ロック画面・コントロールセンターの曲名表示/再生ボタンは出なくなるが、
    // Now Playingアプリとしての登録自体を行わないため、他アプリの音声を
    // 止めてしまう可能性のある挙動も発生しなくなるはず。
    private let enableNowPlayingInfo = true

    private func updateNowPlayingInfo(title: String, subtitle: String?) {
        guard enableNowPlayingInfo else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyIsLiveStream: isLiveSource(),
        ]
        if let subtitle { info[MPMediaItemPropertyArtist] = subtitle }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func updateNowPlayingPlaybackState() {
        guard enableNowPlayingInfo else { return }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func isLiveSource() -> Bool {
        if case .live = source { return true }
        return false
    }

    // MARK: - ライブ視聴中のバッファ秒数表示(Web版のバッファ表示と同じ目的)

    private func startStatusPolling() {
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, case .live = self.source else { return }
                if let status = try? await self.api.rewindStatus() {
                    self.bufferedSeconds = status.bufferedSeconds
                }
            }
        }
    }
}
