import Foundation

/// tvapp(docker-dtv-server)のREST APIクライアント。
/// 既定のベースURLはTailscale Funnelの公開HTTPSエンドポイントであり、iPhone側にTailscale本体を
/// インストール・接続しなくても、普通のインターネット経由でそのまま再生できる
/// (「Tailscaleなしで再生できるように」という要望への対応。Funnelは`tailscale serve`で
/// 公開設定済みの通常の公開HTTPSリバースプロキシであり、クライアント側にVPN接続は不要)。
/// ただし同じLAN内にいる場合などに備え、設定画面でベースURLを変更できるようにしている。
// 保持しているプロパティは全てlet(URLSession2つ)かUserDefaults経由の計算プロパティのみで、
// インスタンス固有の可変状態を持たない(baseURLStringの読み書きはUserDefaults自体が
// スレッドセーフなため)。そのためSendableへの適合を明示できる
// (Swift 6の厳格な並行性チェックでは、クラスは明示しない限り自動でSendableにならない)。
final class APIClient: Sendable {
    static let shared = APIClient()

    private let defaultsKey = "tvplayer.baseURL"
    /// FunnelのURLは認証なしでサーバーを操作できるため、ソースには書かずInfo.plistの
    /// TVAppBaseURLから読む(2026-12-17、ビルド用リポジトリの公開に合わせて移した)。
    /// CI(GitHub Actions)ではSecretsのTVAPP_BASE_URLがビルド設定経由で埋め込まれる。
    private let defaultBaseURL: String = {
        let value = Bundle.main.object(forInfoDictionaryKey: "TVAppBaseURL") as? String ?? ""
        return value.hasPrefix("http") ? value : ""
    }()
    /// サーバーのTailscale tailnet内アドレス(固定IP)。iPhone側でTailscaleが有効だと、
    /// MagicDNSがFunnelの公開ホスト名を不安定な内部tailnet経路に解決してしまい、
    /// 公開経路(Funnel)に繋がらなくなることが確認された(2026-11-16、ユーザー報告
    /// 「チャンネルすら開かなくなった」。実際、この内部アドレスへのHTTPS(443番)接続は
    /// タイムアウトする一方、tvapp自体がLISTENしているHTTP 8080番は正常に届く)。
    /// 「接続していようがいまいが見れるように」という要望(2026-11-15)に応えるため、
    /// 公開URLが届かない時はこちらに自動で切り替える。
    private let fallbackBaseURL = "http://100.95.150.41:8080"
    /// サーバーの自宅LAN内アドレス(固定IP)。自宅Wi-Fiに繋いでいる時でも、既定では
    /// パブリックURL(Tailscale Funnel経由)をそのまま使っており、同じLAN内にいるのに
    /// わざわざインターネット(Funnelのリレー)を経由して往復していた。この遠回りが
    /// レイテンシ・ジッターを生み、PiP(小窓再生)中の詰まり検知が誤作動して
    /// 再接続を繰り返す原因になっていた可能性が高い(2026-11-23、ユーザー報告
    /// 「小窓再生で止まりまくってる」。サーバーログ上はセグメント配信が終始健全で、
    /// クライアントが20〜40秒おきに自発的にチャンネル選択→HLS作り直しを繰り返して
    /// いたことを確認。ユーザーは自宅Wi-Fi接続中だった)。LANに直接届く経路があれば
    /// 最優先でそちらを使う。
    private let lanBaseURL = "http://192.168.0.130:8080"

    var baseURLString: String {
        get { UserDefaults.standard.string(forKey: defaultsKey) ?? defaultBaseURL }
        set {
            UserDefaults.standard.set(newValue, forKey: defaultsKey)
            resolvedBaseURLString = nil
        }
    }

    private var baseURL: URL {
        URL(string: baseURLString) ?? URL(string: defaultBaseURL) ?? URL(string: fallbackBaseURL)!
    }

    /// 実際に疎通確認が取れたベースURL。一度解決したら次回以降はそれを使い回す
    /// (毎回疎通確認すると通常時のレイテンシが増えるため)。stop()相当のタイミングで
    /// リセットすれば、次の再生開始時に経路状況を再評価できる。
    /// クラス全体をSendableにしている(可変の保持状態を持たない設計)ため、この唯一の
    /// 可変プロパティだけはロックで保護する。
    private let routeLock = NSLock()
    private nonisolated(unsafe) var _resolvedBaseURLString: String?
    private var resolvedBaseURLString: String? {
        get { routeLock.withLock { _resolvedBaseURLString } }
        set { routeLock.withLock { _resolvedBaseURLString = newValue } }
    }

    /// Funnelの公開URLが届かない場合に、既知のtailnet内部アドレスへフォールバックする。
    /// どちらも試す前にキャッシュがあればそれを使う。
    private func resolveBaseURLString() async -> String {
        if let resolved = resolvedBaseURLString { return resolved }
        // 以前は「公開URLを試す→ダメならフォールバックを試す」と順番に行っていたが、
        // 片方が丸ごとタイムアウトする(Tailscale接続時、MagicDNSが公開ホスト名を
        // 不安定な内部tailnet経路に解決してしまい、443番への接続が必ずタイムアウト
        // する既知の問題)と、フォールバックの疎通確認に使える時間が削られ、WireGuard
        // のハンドシェイクがコールドスタートから間に合わないことがあった
        // (2026-11-17、ユーザー報告「iPhone側もtailscale繋げてると見れなくなる」)。
        // 両方同時に試して、速い方・繋がった方を使う。
        // 3つを同時に試し、結果が出た順に判断する。以前は3つ全部の結果を待っていたため、
        // 外出先では届かない自宅LANの確認がタイムアウト(8秒)するまで毎回待たされ、
        // チャンネル一覧の表示が遅かった(2026-12-24、ユーザー要望「ライブのチャンネル表示の
        // 速度もう少し速く」)。LANが通ればすぐLAN、公開URLが通ったらLANを最大0.8秒だけ待つ。
        enum Route { case lan, primary, fallback }
        let lan = lanBaseURL, primary = baseURLString, fallback = fallbackBaseURL
        let chosen: Route? = await withTaskGroup(of: (Route, Bool).self) { group in
            if primary != lan { group.addTask { (.lan, await self.canReach(lan)) } }
            group.addTask { (.primary, await self.canReach(primary)) }
            if primary != fallback { group.addTask { (.fallback, await self.canReach(fallback)) } }
            var primaryOk = false, fallbackOk = false, lanDone = primary == lan
            var primaryDeadline: Date?
            while let (route, ok) = await group.next() {
                switch route {
                case .lan:
                    lanDone = true
                    if ok { group.cancelAll(); return .lan }
                case .primary: primaryOk = ok
                case .fallback: fallbackOk = ok
                }
                if primaryOk {
                    if lanDone { group.cancelAll(); return .primary }
                    // LANの結果を少しだけ待つ(自宅ならすぐ返ってくる)
                    if primaryDeadline == nil {
                        primaryDeadline = Date().addingTimeInterval(0.8)
                        group.addTask {
                            try? await Task.sleep(for: .milliseconds(800))
                            return (.primary, true)
                        }
                    } else if let d = primaryDeadline, Date() >= d {
                        group.cancelAll(); return .primary
                    }
                }
            }
            if primaryOk { return .primary }
            if fallbackOk { return .fallback }
            return nil
        }
        switch chosen {
        case .lan:
            resolvedBaseURLString = lan
            return lan
        case .primary:
            resolvedBaseURLString = primary
            return primary
        case .fallback:
            resolvedBaseURLString = fallback
            return fallback
        case nil:
            break
        }
        // どちらの疎通確認も時間内に成功と判定できなかった場合、実際のリクエストは
        // もっと長いタイムアウトを使うため、まだ間に合う可能性があるほうに賭ける。
        // 公開URL(baseURLString)がTailscale接続時に内部経路へ誤解決されるケースは
        // 確実に・毎回失敗する一方、フォールバック(tailnet内部IP)がこの短い疎通確認
        // 内に間に合わなかったケースは大抵ただ遅いだけで、長いタイムアウトなら
        // 実際には繋がることが多い。公開URLに賭けて固定的に失敗し続けるより、
        // フォールバックに賭ける方が復帰できる見込みが高い。
        let guess = baseURLString != fallbackBaseURL ? fallbackBaseURL : baseURLString
        resolvedBaseURLString = guess
        return guess
    }

    /// 今の通信が自宅LAN経由かどうか。判定は経路解決のキャッシュを使うので即座に返る
    /// (キャッシュは新しい再生を始めるたびにリセットされる)。
    func isUsingHomeLAN() async -> Bool {
        await resolveBaseURLString() == lanBaseURL
    }

    private func canReach(_ base: String) async -> Bool {
        guard let url = URL(string: base)?.appendingPathComponent("api/channels") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        do {
            let (_, resp) = try await session.data(for: req)
            return (resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
        } catch {
            return false
        }
    }

    /// 新しい再生を始める時に呼び、経路状況の判定をやり直させる。
    func resetResolvedRoute() {
        resolvedBaseURLString = nil
    }

    enum APIError: LocalizedError {
        case badStatus(Int, String)
        case invalidURL

        var errorDescription: String? {
            switch self {
            case .badStatus(let code, let detail): return "サーバーエラー(\(code)): \(detail)"
            case .invalidURL: return "URLが不正です"
            }
        }
    }

    // Tailscale FunnelはIPv6経由だと1秒未満で繋がるが、IPv6非対応の外出先Wi-Fi等で
    // IPv4経路に落ちると、DERPリレー経由になり6秒以上かかることが実測で確認された
    // (2026-11-12、ユーザー報告「外のwifiだとできない」で判明)。回線状況が悪いと
    // 30秒でも足りずタイムアウトするため、タイムアウトを伸ばし、タイムアウト/接続断
    // などの一時的なネットワークエラーは自動で1回だけリトライするようにする。
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    /// HLS開始系(/api/*/hls/start)はffmpegの解析待ちでサーバー側が最大25秒かかる上、
    /// 遅いIPv4 Funnel経路が重なる可能性もあるため、このメソッド専用にさらに長めの
    /// タイムアウトを使う。
    private let longSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 70
        return URLSession(configuration: config)
    }()

    private func isTransientNetworkError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet]
            .contains(urlError.code)
    }

    private func buildRequest(base: URL, path: String, method: String, query: [String: String]) throws -> URLRequest {
        guard var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw APIError.invalidURL
        }
        if !query.isEmpty {
            comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = comps.url else { throw APIError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = method
        return req
    }

    private func request<T: Decodable>(
        _ path: String, method: String = "GET", query: [String: String] = [:], long: Bool = false,
        idempotent: Bool = true
    ) async throws -> T {
        let resolvedBase = URL(string: await resolveBaseURLString()) ?? baseURL
        let req = try buildRequest(base: resolvedBase, path: path, method: method, query: query)
        let activeSession = long ? longSession : session
        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await activeSession.data(for: req)
        } catch {
            guard isTransientNetworkError(error) else { throw error }
            // 回線を切り替えた直後など、一度疎通確認が取れてキャッシュ済みの経路
            // (Funnel/フォールバック)がその後に死んでいても、resolveBaseURLString()は
            // キャッシュを無条件に使い回すため、同じ死んだ経路に向けて毎回45秒待って
            // タイムアウトし続けるだけで復帰しない不具合があった(2026-11-17、ユーザー
            // 報告「ネット回線変えるだけでこれになる」)。失敗した経路のキャッシュは
            // 一旦捨て、次回の呼び出しで疎通確認からやり直させる。
            resetResolvedRoute()
            // クリップ/さかのぼり保存のジョブ作成系は呼ぶたびに新しいジョブを起動する
            // (冪等ではない)ため、タイムアウトでレスポンスが届かなかっただけでも
            // 自動リトライすると、サーバー側では最初の呼び出しが実際には成功していて、
            // 二重にエンコードジョブが走ってしまう(2026-11-15、コードレビューで検出。
            // QSV等のハードウェアエンコーダーを同時に使うと映像がフリーズする既知の
            // 不具合とも衝突しうる)。冪等なエンドポイント(呼び出し元がidempotent:
            // falseを明示しない全て)だけ、新しく疎通確認し直した経路で自動リトライする。
            guard idempotent else { throw error }
            let freshBase = URL(string: await resolveBaseURLString()) ?? baseURL
            let retryReq = try buildRequest(base: freshBase, path: path, method: method, query: query)
            (data, resp) = try await activeSession.data(for: retryReq)
        }
        guard let http = resp as? HTTPURLResponse else { throw APIError.invalidURL }
        guard (200..<300).contains(http.statusCode) else {
            let detail = (try? JSONDecoder().decode([String: String].self, from: data))?["detail"]
                ?? String(data: data, encoding: .utf8) ?? ""
            throw APIError.badStatus(http.statusCode, detail)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - チャンネル・EPG

    func getChannels() async throws -> [Channel] {
        try await request("/api/channels")
    }

    func getNow() async throws -> [String: NowPlayingProgram] {
        try await request("/api/now")
    }

    // MARK: - 番組表・録画予約(EDCB)

    /// 番組表。type は GR/BS/CS、start は UNIX秒(省略時はサーバーが今の1時間前にする)
    func getEPG(type: String, start: Int? = nil, hours: Int = 12) async throws -> EPGResponse {
        var query = ["type": type, "hours": String(hours)]
        if let start { query["start"] = String(start) }
        return try await request("/api/epg", query: query, long: true)
    }

    func searchEPG(_ q: String, type: String? = nil) async throws -> [EPGSearchHit] {
        var query = ["q": q]
        if let type { query["type"] = type }
        return try await request("/api/epg/search", query: query, long: true)
    }

    func getEvent(onid: Int, tsid: Int, sid: Int, eid: Int) async throws -> EPGEventDetail {
        try await request("/api/epg/event/\(onid)/\(tsid)/\(sid)/\(eid)")
    }

    func getReserves() async throws -> [Reserve] {
        try await request("/api/reserves")
    }

    func addReserve(onid: Int, tsid: Int, sid: Int, eid: Int) async throws -> Reserve {
        // 同じ番組を二重に予約しても、サーバー側が既存の予約を返すだけなので再試行してよい
        try await request("/api/reserves/\(onid)/\(tsid)/\(sid)/\(eid)", method: "POST")
    }

    func deleteReserve(_ reserveId: Int) async throws {
        struct Ack: Decodable { let status: String }
        let _: Ack = try await request("/api/reserves/\(reserveId)", method: "DELETE")
    }

    // MARK: - 録画一覧

    func getRecordings() async throws -> [Recording] {
        try await request("/api/recordings")
    }

    // MARK: - ライブ視聴(HLS)

    func selectChannel(serviceId: Int) async throws {
        struct Ack: Decodable { let status: String }
        let _: Ack = try await request("/api/rewind/select/\(serviceId)", method: "POST")
    }

    func startLiveHls(
        encoder: String = "qsv", height: Int, deinterlace: String = "yadif",
        audioTrack: String = "main", audioOnly: Bool
    ) async throws -> HlsStartResponse {
        try await request(
            "/api/rewind/hls/start", method: "POST",
            query: [
                "encoder": encoder, "height": String(height), "deinterlace": deinterlace,
                "audio_track": audioTrack, "audio_only": audioOnly ? "true" : "false",
            ],
            long: true
        )
    }

    func stopLiveHls() async {
        struct Ack: Decodable { let status: String }
        let _: Ack? = try? await request("/api/rewind/hls/stop", method: "POST")
    }

    func rewindStatus() async throws -> RewindStatus {
        try await request("/api/rewind/status")
    }

    // MARK: - 録画再生(HLS)

    func startRecordingHls(
        filename: String, start: Double, encoder: String = "qsv", height: Int,
        deinterlace: String = "yadif", audioTrack: String = "main", audioOnly: Bool
    ) async throws -> HlsStartResponse {
        try await request(
            "/api/recordings/hls/start", method: "POST",
            query: [
                "filename": filename, "start": String(start), "encoder": encoder,
                "height": String(height), "deinterlace": deinterlace,
                "audio_track": audioTrack, "audio_only": audioOnly ? "true" : "false",
            ],
            long: true
        )
    }

    func stopRecordingHls() async {
        struct Ack: Decodable { let status: String }
        let _: Ack? = try? await request("/api/recordings/hls/stop", method: "POST")
    }

    struct RecordingDuration: Decodable { let duration: Double; let estimated: Bool }

    /// シークバーの総尺表示用。Web版と同じエンドポイントを使う。
    func getRecordingDuration(filename: String) async throws -> RecordingDuration {
        try await request("/api/recordings/duration/\(filename)")
    }

    /// /api/*/hls/start が返すplaylistは"/"始まりのパス("/api/rewind/hls/playlist.m3u8"等)。
    /// URL(string:relativeTo:)で解決すると、RFC3986の規則で"/"始まりの参照はベースURLの
    /// パス部分(baseURLStringの"/tv")を丸ごと上書きしてしまい、Funnelの"/tv"配下では
    /// なくルート直下(別サービス)に当たって404になる不具合があった(2026-11-11、実機で
    /// 発覚)。baseURLStringの末尾に単純に文字列結合することで、必ず"/tv"配下を指すようにする。
    func resolvedURL(forPlaylistPath path: String) -> URL? {
        // この時点では直前のHLS開始系リクエストでresolveBaseURLString()が既に
        // 呼ばれているはずなので、そのキャッシュ済みの実際に繋がる経路を使う
        // (Tailscaleの経路問題でFunnelが届かない時は、ここもフォールバック先を
        // 指すようにする)。
        let effectiveBase = resolvedBaseURLString ?? baseURLString
        let base = effectiveBase.hasSuffix("/") ? String(effectiveBase.dropLast()) : effectiveBase
        return URL(string: base + path)
    }

    // MARK: - さかのぼり保存・クリップ作成(ジョブ型)

    struct JobStartResponse: Decodable { let job_id: String }
    struct JobStatus: Decodable { let status: String; let progress: Int; let error: String? }

    /// 生放送を指定秒数分過去に遡って保存する(Web版の「さかのぼり保存」と同じ)。
    /// ライブHLS(live_hls)とは別の既存の仕組み(ring_buffer)を使っており、
    /// selectChannelを呼んだ時点から裏で継続的にバッファされているため、
    /// ライブHLSを起動していなくても/api/rewind/selectさえ呼んでいれば動く。
    func startRewindClip(
        seconds: Int, quality: String = "720p", encoder: String = "qsv", deinterlace: String = "yadif"
    ) async throws -> String {
        let resp: JobStartResponse = try await request(
            "/api/rewind/clip",
            query: ["seconds": String(seconds), "quality": quality, "encoder": encoder, "deinterlace": deinterlace],
            idempotent: false
        )
        return resp.job_id
    }

    /// 録画ファイルの指定区間をクリップとして切り出す(Web版の「クリップ作成」と同じ)。
    func startRecordingClip(
        filename: String, start: Double, duration: Int,
        quality: String = "720p", encoder: String = "ffmpeg", deinterlace: String = "yadif"
    ) async throws -> String {
        let resp: JobStartResponse = try await request(
            "/api/recordings/clip/\(filename)",
            query: [
                "start": String(start), "duration": String(duration),
                "quality": quality, "encoder": encoder, "deinterlace": deinterlace,
            ],
            idempotent: false
        )
        return resp.job_id
    }

    func jobStatus(id: String) async throws -> JobStatus {
        try await request("/api/job/\(id)")
    }

    /// 完成したジョブのファイルをダウンロードし、ローカルの一時ファイルに保存してそのURLを返す。
    /// サーバー側はダウンロードが終わると元ファイルを削除する一回限りの仕組みなので、
    /// 失敗時にリトライはできない前提で呼び出し側はエラーを素直に表示する。
    /// ジョブ成果物のダウンロード専用セッション。iPhone本体エンコード用の生TSは60秒で
    /// 約105MBあり、通常のsession(全体60秒で打ち切り)では外出先の回線だと落とし切れず
    /// 失敗していた(2026-11-29、ユーザー報告「iPhoneでのエンコードが15で止まった」)。
    /// 通信が流れている間は打ち切らないよう、全体のタイムアウトを長く取る。
    private let downloadSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 30 * 60
        return URLSession(configuration: config)
    }()

    /// onProgressには(受信済みバイト数, 総バイト数)を渡す。総バイト数が不明な時は-1。
    func downloadJobFile(
        id: String, onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> URL {
        guard let url = resolvedURL(forPlaylistPath: "/api/job/\(id)/file") else { throw APIError.invalidURL }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mp4")
        try? FileManager.default.removeItem(at: destination)

        // async版のdownload(from:)では受信途中の進捗を取れないため、completionHandler版の
        // downloadTaskを使い、task.progressをKVOで監視する。
        let observationBox = ProgressObservationBox()
        let resp: URLResponse = try await withCheckedThrowingContinuation { continuation in
            let task = downloadSession.downloadTask(with: url) { tempURL, resp, error in
                observationBox.observation?.invalidate()
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let tempURL, let resp else {
                    continuation.resume(throwing: APIError.badStatus(-1, "ダウンロードに失敗しました"))
                    return
                }
                // tempURLはこのハンドラを抜けると消されるため、ここで移動しておく。
                do {
                    try FileManager.default.moveItem(at: tempURL, to: destination)
                    continuation.resume(returning: resp)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            if let onProgress {
                observationBox.observation = task.progress.observe(\.completedUnitCount) { progress, _ in
                    onProgress(progress.completedUnitCount, progress.totalUnitCount)
                }
            }
            task.resume()
        }
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: destination)
            throw APIError.badStatus((resp as? HTTPURLResponse)?.statusCode ?? -1, "ダウンロードに失敗しました")
        }
        return destination
    }

    private final class ProgressObservationBox: @unchecked Sendable {
        var observation: NSKeyValueObservation?
    }

    // MARK: - フレームスクショ

    private func fetchRawData(_ path: String, query: [String: String] = [:]) async throws -> Data {
        let resolvedBase = URL(string: await resolveBaseURLString()) ?? baseURL
        guard var comps = URLComponents(url: resolvedBase.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw APIError.invalidURL
        }
        comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = comps.url else { throw APIError.invalidURL }
        let (data, resp) = try await session.data(from: url)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError.badStatus((resp as? HTTPURLResponse)?.statusCode ?? -1, "スナップショットの取得に失敗しました")
        }
        return data
    }

    /// ライブ視聴中の画質(qualityHeight)に関わらず、常に指定解像度(既定1280x720)で
    /// 現在のフレームをJPEGとして取得する。
    func liveSnapshot(width: Int = 1280, height: Int = 720) async throws -> Data {
        try await fetchRawData("/api/rewind/snapshot", query: ["width": String(width), "height": String(height)])
    }

    func recordingSnapshot(filename: String, start: Double, width: Int = 1280, height: Int = 720) async throws -> Data {
        try await fetchRawData(
            "/api/recordings/snapshot/\(filename)",
            query: ["start": String(start), "width": String(width), "height": String(height)]
        )
    }
}
