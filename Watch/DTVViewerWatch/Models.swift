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
