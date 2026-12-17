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
