import Foundation

/// tvapp(docker-dtv-server)のREST APIクライアント。Watchアプリ単体でTailscale Funnelの
/// 公開HTTPSエンドポイントへ直接アクセスする(iPhone側のTVPlayerアプリと同じ考え方)。
final class APIClient: Sendable {
    static let shared = APIClient()

    /// FunnelのURLは認証なしでサーバーを操作できるため、ソースには書かずInfo.plistの
    /// TVAppBaseURLから読む(2026-12-17、リポジトリの公開に合わせて移した)。
    /// CI(GitHub Actions)ではSecretsのTVAPP_BASE_URLがビルド設定経由で埋め込まれる。
    private let primaryBaseURL: String = {
        let value = Bundle.main.object(forInfoDictionaryKey: "TVAppBaseURL") as? String ?? ""
        return value.hasPrefix("http") ? value : ""
    }()
    /// サーバーのTailscale tailnet内アドレス(固定IP)。Apple Watch(やペアのiPhone)で
    /// Tailscaleが有効だと、MagicDNSがFunnelの公開ホスト名を不安定な内部tailnet経路に
    /// 解決してしまい、公開経路(Funnel)に繋がらなくなることが確認された(2026-11-16、
    /// ユーザー報告「チャンネルすら開かなくなった」)。接続していようがいまいが動くよう、
    /// 公開URLが届かない時はこちらに自動で切り替える。
    private let fallbackBaseURL = "http://100.95.150.41:8080"

    enum APIError: LocalizedError {
        case badStatus(Int)
        case invalidURL

        var errorDescription: String? {
            switch self {
            case .badStatus(let code): return "サーバーエラー(\(code))"
            case .invalidURL: return "URLが不正です"
            }
        }
    }

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config)
    }()

    private let routeLock = NSLock()
    private nonisolated(unsafe) var _resolvedBaseURLString: String?
    private var resolvedBaseURLString: String? {
        get { routeLock.withLock { _resolvedBaseURLString } }
        set { routeLock.withLock { _resolvedBaseURLString = newValue } }
    }

    private func resolveBaseURLString() async -> String {
        if let resolved = resolvedBaseURLString { return resolved }
        // 公開URLと内部tailnet IPを同時に試す(片方が丸ごとタイムアウトする
        // MagicDNSの既知問題に、順番試しだと引きずられるため。iPhone側APIClientと
        // 同じ考え方、2026-11-17)。
        async let primaryReachable = canReach(primaryBaseURL)
        async let fallbackReachable = canReach(fallbackBaseURL)
        let (primaryOk, fallbackOk) = await (primaryReachable, fallbackReachable)
        if primaryOk {
            resolvedBaseURLString = primaryBaseURL
            return primaryBaseURL
        }
        if fallbackOk {
            resolvedBaseURLString = fallbackBaseURL
            return fallbackBaseURL
        }
        // どちらの疎通確認も時間内に間に合わなかった場合、公開URLはTailscale接続時に
        // 確実に・毎回失敗する一方、内部tailnet IPはただWireGuardの再接続が遅いだけの
        // ことが多く、実際のリクエストの長いタイムアウトなら間に合う可能性がある。
        resolvedBaseURLString = fallbackBaseURL
        return fallbackBaseURL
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

    private func isTransientNetworkError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet]
            .contains(urlError.code)
    }

    /// 回線を切り替えた直後など、一度疎通確認が取れてキャッシュ済みの経路
    /// (Funnel/フォールバック)がその後に死んでいても、resolveBaseURLString()は
    /// キャッシュを無条件に使い回すため、同じ死んだ経路に向けて毎回タイムアウトまで
    /// 待ち続けるだけで復帰しない不具合があった(2026-11-17、ユーザー報告「ネット回線
    /// 変えるだけでこれになる」)。通信が一時的なネットワークエラーで失敗したら、
    /// キャッシュを一旦捨てて疎通確認をやり直し、新しく見つかった経路で1回だけ
    /// リトライする(すべて冪等なGET/POSTのみなので、いつリトライしても安全)。
    private func performRequest(_ makeRequest: (URL) -> URLRequest) async throws -> (Data, HTTPURLResponse) {
        func attempt() async throws -> (Data, HTTPURLResponse, Error?) {
            let base = URL(string: await resolveBaseURLString())!
            do {
                let (data, resp) = try await session.data(for: makeRequest(base))
                guard let http = resp as? HTTPURLResponse else { throw APIError.invalidURL }
                return (data, http, nil)
            } catch {
                throw error
            }
        }
        do {
            let (data, http, _) = try await attempt()
            return (data, http)
        } catch {
            guard isTransientNetworkError(error) else { throw error }
            resetResolvedRoute()
            let (data, http, _) = try await attempt()
            return (data, http)
        }
    }

    func getChannels() async throws -> [Channel] {
        let (data, http) = try await performRequest { base in URLRequest(url: base.appendingPathComponent("/api/channels")) }
        guard (200..<300).contains(http.statusCode) else { throw APIError.badStatus(http.statusCode) }
        return try JSONDecoder().decode([Channel].self, from: data)
    }

    /// キーがserviceIdの文字列になっている、放送中番組タイトルの辞書を返す。
    func getNow() async throws -> [String: NowPlayingProgram] {
        let (data, http) = try await performRequest { base in URLRequest(url: base.appendingPathComponent("/api/now")) }
        guard (200..<300).contains(http.statusCode) else { throw APIError.badStatus(http.statusCode) }
        return try JSONDecoder().decode([String: NowPlayingProgram].self, from: data)
    }

    /// 選局中チャンネルの直近(約2分)の字幕。
    func getLiveCaptions() async throws -> LiveCaptionsResponse {
        let (data, http) = try await performRequest { base in URLRequest(url: base.appendingPathComponent("/api/captions/live")) }
        guard (200..<300).contains(http.statusCode) else { throw APIError.badStatus(http.statusCode) }
        return try JSONDecoder().decode(LiveCaptionsResponse.self, from: data)
    }

    private struct Ack: Decodable { let status: String }
    private struct HlsStartResponse: Decodable { let status: String; let playlist: String }

    func selectChannel(serviceId: Int64) async throws {
        let (_, http) = try await performRequest { base in
            var req = URLRequest(url: base.appendingPathComponent("/api/rewind/select/\(serviceId)"))
            req.httpMethod = "POST"
            return req
        }
        guard (200..<300).contains(http.statusCode) else { throw APIError.badStatus(http.statusCode) }
    }

    /// Watchは画面・電池・通信が厳しいので、既定の画質プリセットの中で最小の144pで配信する。
    /// audioOnly=trueの場合は映像を止めて音声だけ(電池・通信量をさらに節約)。
    func startLiveHls(audioOnly: Bool) async throws -> URL {
        let (data, http) = try await performRequest { base in
            var comps = URLComponents(url: base.appendingPathComponent("/api/rewind/hls/start"), resolvingAgainstBaseURL: false)!
            comps.queryItems = [
                URLQueryItem(name: "encoder", value: "ffmpeg"),
                URLQueryItem(name: "height", value: "144"),
                URLQueryItem(name: "audio_only", value: audioOnly ? "true" : "false"),
            ]
            var req = URLRequest(url: comps.url!)
            req.httpMethod = "POST"
            return req
        }
        guard (200..<300).contains(http.statusCode) else { throw APIError.badStatus(http.statusCode) }
        let decoded = try JSONDecoder().decode(HlsStartResponse.self, from: data)
        // playlistは"/api/rewind/hls/playlist.m3u8"のような絶対パスで返るため、
        // URL(string:relativeTo:)だとbaseURLの"/tv"部分を上書きしてしまう
        // (iPhone版TVPlayerのAPIClientと同じ既知の問題)。文字列結合で解決する。
        // 上の疎通確認/リトライで実際に繋がった経路をそのまま使う必要があるため、
        // resolveBaseURLString()を呼び直さず、確定したresolvedBaseURLStringを使う。
        let baseString = resolvedBaseURLString ?? primaryBaseURL
        return URL(string: baseString + decoded.playlist)!
    }

    // MARK: - 番組表・録画予約

    private func getJSON<T: Decodable>(_ path: String, query: [URLQueryItem] = [], method: String = "GET") async throws -> T {
        let (data, http) = try await performRequest { base in
            var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
            if !query.isEmpty { comps.queryItems = query }
            var req = URLRequest(url: comps.url!)
            req.httpMethod = method
            return req
        }
        guard (200..<300).contains(http.statusCode) else { throw APIError.badStatus(http.statusCode) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// 番組表(今から hours 時間分)。type は GR/BS/CS
    func getEPG(type: String, hours: Int = 24) async throws -> [EPGService] {
        let start = Int64(Date().timeIntervalSince1970) - 1800
        let r: EPGResponse = try await getJSON("/api/epg", query: [
            URLQueryItem(name: "type", value: type), URLQueryItem(name: "start", value: String(start)),
            URLQueryItem(name: "hours", value: String(hours)),
        ])
        return r.services
    }

    func searchEPG(_ q: String) async throws -> [EPGSearchHit] {
        try await getJSON("/api/epg/search", query: [URLQueryItem(name: "q", value: q)])
    }

    func getEvent(_ s: EPGService, _ e: EPGEvent) async throws -> EPGEventDetail {
        try await getJSON("/api/epg/event/\(s.onid)/\(s.tsid)/\(s.sid)/\(e.eid)")
    }

    func getReserves() async throws -> [Reserve] {
        try await getJSON("/api/reserves")
    }

    func addReserve(_ s: EPGService, _ e: EPGEvent) async throws -> Reserve {
        // 同じ番組を二重に予約しても既存の予約が返るだけなので、再試行しても安全
        try await getJSON("/api/reserves/\(s.onid)/\(s.tsid)/\(s.sid)/\(e.eid)", method: "POST")
    }

    func deleteReserve(_ id: Int64) async throws {
        let _: Ack = try await getJSON("/api/reserves/\(id)", method: "DELETE")
    }

    func stopLiveHls() async {
        _ = try? await performRequest { base in
            var req = URLRequest(url: base.appendingPathComponent("/api/rewind/hls/stop"))
            req.httpMethod = "POST"
            return req
        }
    }
}
