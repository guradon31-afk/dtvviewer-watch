import Foundation

struct Channel: Codable, Identifiable, Hashable {
    // idはnetworkId*100000+serviceIdの組み合わせで、地上波等では2^31を超えるため、
    // watchOS(arm64_32ではIntが32bit)でオーバーフローする。Int64で持つ
    // (2026-11-17、CIのビルドエラー「integer literal overflows when stored into 'Int'」
    // で発覚)。
    let id: Int64
    let serviceId: Int64?
    let networkId: Int64?
    let name: String
    let type: String
}

struct NowPlayingProgram: Codable {
    let title: String
    let end: String
}

/// /api/captions/liveの1件分。tはサーバーが字幕を受信した時刻(UNIX秒)、
/// textが空なら字幕の消去を表す。
struct LiveCaption: Codable {
    let t: Double
    let text: String
}

struct LiveCaptionsResponse: Codable {
    let serverTime: Double
    let captions: [LiveCaption]

    enum CodingKeys: String, CodingKey {
        case serverTime = "server_time"
        case captions
    }
}

// MARK: - 番組表・録画予約(EDCB、tvappの /api/epg /api/reserves)
// チャンネルのIDは2^31を超えるので Int64(watchOSのIntは32bit)。

struct EPGResponse: Codable {
    let services: [EPGService]
}

struct EPGService: Codable, Identifiable, Hashable {
    let id: Int64
    let name: String
    let onid: Int
    let tsid: Int
    let sid: Int
    /// 検索結果では無い(番組表の時だけ入る)
    var events: [EPGEvent]?

    /// 再生画面に渡すチャンネル
    var channel: Channel {
        Channel(id: id, serviceId: Int64(sid), networkId: Int64(onid), name: name, type: "")
    }

    /// 今放送中の番組
    var onAir: EPGEvent? { (events ?? []).first { $0.isOnAir } }
}

struct EPGEvent: Codable, Identifiable, Hashable {
    let eid: Int
    let title: String
    let start: Int64?
    let duration: Int64?
    let genre: String?
    let reserveId: Int64?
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
        return s <= Date() && Date() < e
    }
    /// 「12/27(土) 21:00〜21:54」
    var timeText: String {
        guard let s = startDate else { return "" }
        let day = s.formatted(.dateTime.month(.defaultDigits).day().weekday(.short))
        let from = s.formatted(.dateTime.hour().minute())
        let to = endDate.map { "〜" + $0.formatted(.dateTime.hour().minute()) } ?? ""
        return "\(day) \(from)\(to)"
    }
}

struct EPGEventDetail: Codable {
    let reserveId: Int64?
    let text: String
    let extText: String

    enum CodingKeys: String, CodingKey {
        case text
        case reserveId = "reserve_id", extText = "ext_text"
    }
}

struct EPGSearchHit: Codable, Identifiable {
    let service: EPGService
    let event: EPGEvent
    var id: String { "\(service.id)-\(event.eid)" }
}

struct Reserve: Codable, Identifiable, Hashable {
    let reserveId: Int64
    let title: String
    let start: Int64?
    let duration: Int64
    let stationName: String
    /// 0=問題なし 1=一部だけ録画できる 2=チューナー不足で録画できない
    let overlapMode: Int
    var id: Int64 { reserveId }

    enum CodingKeys: String, CodingKey {
        case title, start, duration
        case reserveId = "reserve_id", stationName = "station_name", overlapMode = "overlap_mode"
    }
}
