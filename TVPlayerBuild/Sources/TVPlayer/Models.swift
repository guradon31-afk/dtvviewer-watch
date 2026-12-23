import Foundation

struct Channel: Codable, Identifiable, Hashable {
    let id: Int
    let serviceId: Int?
    let networkId: Int?
    let name: String
    let type: String
}

/// チャンネル区分(地上波/BS/CS/野球)。地上波/BS/CSはMirakurunのtype
/// (GR/BS/CS)そのまま、野球だけはtvapp/templates/index.htmlの
/// BASEBALL_CHANNEL_IDSと同じ固定リストで判定する(2026-11-25、ユーザー要望
/// 「チャンネル区分 地上波 bs cs 野球で分けて欲しい 野球チャンネルはtvplayerの
/// やつと合わせて」への対応。「tvplayerのやつ」はWeb版tvappのこと)。
enum ChannelCategory: String, CaseIterable, Identifiable {
    case all = "すべて"
    case terrestrial = "地上波"
    case bs = "BS"
    case cs = "CS"
    case baseball = "野球"

    var id: String { rawValue }

    func matches(_ channel: Channel) -> Bool {
        switch self {
        case .all: return true
        case .terrestrial: return channel.type == "GR"
        case .bs: return channel.type == "BS"
        case .cs: return channel.type == "CS"
        case .baseball: return Channel.baseballChannelIDs.contains(channel.id)
        }
    }
}

extension Channel {
    /// 「野球」フィルタ用の局一覧。表示順もこの並びに固定(ユーザー指定)。
    /// idはMirakurunのサービスID(networkId+serviceIdの組み合わせ)。
    /// tvapp/templates/index.htmlのBASEBALL_CHANNEL_IDSと同一に保つこと。
    static let baseballChannelIDs: [Int] = [
        3273601024, // NHK総合1・東京
        3237524632, 3237524633, // tvk1.2
        3273801040, // 日テレ
        3274101064, // テレビ朝日
        3273901048, // TBS
        3274201072, // テレ東
        3274001056, // フジテレビ
        3239123608, 3239123610, // 東京MX1.2
        400101, 400102, // NHK BS101/102
        400141, // BS日テレ
        400151, // BS朝日
        400161, // BS-TBS
        400171, // BSテレ東
        400181, // BSフジ
        400200, // BS10(ch200のみ)
        400242, 400243, 400244, // Jスポーツ1/2/3
        700250, // スカイA
        700254, // ガオラ
        700257, // 日テレジータス
        600299, // テレ朝チャンネル2
        600296, // TBSチャンネル1
        700297, // TBSチャンネル2
        700307, // フジテレビONE
        700308, // フジテレビTWO
        600349, // 日テレNEWS24
    ]
}

struct NowPlayingProgram: Codable {
    let title: String
    let end: String
    /// 番組の開始・終了(UNIX秒)と次の番組。古いサーバーでは無いので省略可能
    var startTs: Int?
    var endTs: Int?
    var nextTitle: String?
    var nextStart: String?

    enum CodingKeys: String, CodingKey {
        case title, end
        case startTs = "start_ts", endTs = "end_ts", nextTitle = "next_title", nextStart = "next_start"
    }
}

// MARK: - 番組表・録画予約(EDCB)

struct EPGResponse: Codable {
    let start: Int
    let end: Int
    let services: [EPGService]
}

struct EPGService: Codable, Identifiable, Hashable {
    let id: Int
    let name: String
    let onid: Int
    let tsid: Int
    let sid: Int
    let events: [EPGEvent]
}

struct EPGEvent: Codable, Identifiable, Hashable {
    let eid: Int
    let title: String
    let start: Int?
    let duration: Int?
    let genre: String?
    let reserveId: Int?
    var id: Int { eid }

    enum CodingKeys: String, CodingKey {
        case eid, title, start, duration, genre
        case reserveId = "reserve_id"
    }

    var startDate: Date? { start.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
    var endDate: Date? {
        guard let start, let duration else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(start + duration))
    }
    var isOnAir: Bool {
        guard let s = startDate, let e = endDate else { return false }
        let now = Date()
        return s <= now && now < e
    }
}

/// 番組検索の1件
struct EPGSearchHit: Codable, Identifiable {
    struct Service: Codable {
        let id: Int
        let name: String
        let type: String
        let onid: Int
        let tsid: Int
        let sid: Int
        var asService: EPGService {
            EPGService(id: id, name: name, onid: onid, tsid: tsid, sid: sid, events: [])
        }
    }
    let service: Service
    let event: EPGEvent
    var id: String { "\(service.id)-\(event.eid)" }
}

struct EPGEventDetail: Codable {
    let eid: Int
    let title: String
    let start: Int?
    let duration: Int?
    let genre: String?
    let reserveId: Int?
    let onid: Int
    let tsid: Int
    let sid: Int
    let channelId: Int
    let text: String
    let extText: String

    enum CodingKeys: String, CodingKey {
        case eid, title, start, duration, genre, onid, tsid, sid, text
        case reserveId = "reserve_id", channelId = "channel_id", extText = "ext_text"
    }
}

struct Reserve: Codable, Identifiable, Hashable {
    let reserveId: Int
    let title: String
    let start: Int?
    let duration: Int
    let stationName: String
    let onid: Int
    let tsid: Int
    let sid: Int
    let eid: Int
    let channelId: Int
    /// 0=問題なし 1=一部だけ録画できる 2=チューナー不足で録画できない
    let overlapMode: Int
    var id: Int { reserveId }

    enum CodingKeys: String, CodingKey {
        case title, start, duration, onid, tsid, sid, eid
        case reserveId = "reserve_id", stationName = "station_name", channelId = "channel_id",
             overlapMode = "overlap_mode"
    }
}

struct Recording: Codable, Identifiable, Hashable {
    let filename: String
    let datetime: String
    let title: String
    let channelId: Int
    let sizeMb: Double
    let migrated: Bool

    var id: String { filename }

    enum CodingKeys: String, CodingKey {
        case filename, datetime, title
        case channelId = "channel_id"
        case sizeMb = "size_mb"
        case migrated
    }

    var startDate: Date? {
        // サーバー(Python)のdatetime.isoformat()はタイムゾーン無しのローカル時刻文字列
        // ("2026-11-08T12:50:00")を返すため、ISO8601DateFormatterの既定(UTC前提)では
        // パースに失敗する。DateFormatterでローカル時刻として明示的に解釈する。
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        f.timeZone = TimeZone.current
        return f.date(from: datetime)
    }
}

struct HlsStartResponse: Codable {
    let status: String
    let playlist: String
}

struct RewindStatus: Codable {
    let serviceId: Int?
    let bufferedSeconds: Double

    enum CodingKeys: String, CodingKey {
        case serviceId = "service_id"
        case bufferedSeconds = "buffered_seconds"
    }
}

/// 画質プリセット。既存のWeb版tvplayer・DtvViewer Androidアプリと同じ刻み。
enum QualityHeight: Int, CaseIterable, Identifiable {
    case p144 = 144, p240 = 240, p360 = 360, p480 = 480, p720 = 720
    var id: Int { rawValue }
    var label: String { "\(rawValue)p" }
}
