import SwiftUI
import AVKit

enum ChannelCategory: String, CaseIterable, Identifiable {
    case terrestrial = "地上波"
    case bs = "BS"
    case cs = "CS"
    case baseball = "野球"

    var id: String { rawValue }
}

// 「野球」フィルタ用の局一覧。tvapp(Web版)のBASEBALL_CHANNEL_IDSと同じ内容・
// 同じ並び順にそろえてある(2026-11-16、ユーザー指示「野球のとこのチャンネル
// 一覧はtvplayerのチャンネルと合わせてくれ」)。idはMirakurunのサービスID
// (networkId*100000+serviceIdの組み合わせ)。表示順もこの並びに固定。
private let baseballChannelIds: [Int64] = [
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

struct ContentView: View {
    @State private var channels: [Channel] = []
    @State private var nowTitles: [String: NowPlayingProgram] = [:]
    @State private var isLoading = false
    @State private var errorMessage: String?

    private func channels(for category: ChannelCategory) -> [Channel] {
        switch category {
        case .terrestrial: return channels.filter { $0.type == "GR" }
        case .bs: return channels.filter { $0.type == "BS" }
        case .cs: return channels.filter { $0.type == "CS" }
        case .baseball:
            let byId = Dictionary(uniqueKeysWithValues: channels.map { ($0.id, $0) })
            return baseballChannelIds.compactMap { byId[$0] }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading && channels.isEmpty {
                    ProgressView("読み込み中...")
                } else if let errorMessage {
                    VStack(spacing: 8) {
                        Text("エラー").font(.headline)
                        Text(errorMessage).font(.caption).multilineTextAlignment(.center)
                        Button("再試行") { Task { await load() } }
                    }
                    .padding()
                } else {
                    List {
                        Section {
                            ForEach(ChannelCategory.allCases) { category in
                                NavigationLink(category.rawValue) {
                                    ChannelCategoryListView(
                                        title: category.rawValue,
                                        channels: channels(for: category),
                                        nowTitles: nowTitles,
                                        onReloadNow: { await reloadNow() }
                                    )
                                }
                            }
                        }
                        Section {
                            NavigationLink { EPGHomeView() } label: { Label("番組表", systemImage: "calendar") }
                            NavigationLink { EPGSearchView() } label: { Label("番組検索", systemImage: "magnifyingglass") }
                            NavigationLink { ReserveListView() } label: { Label("録画予約", systemImage: "record.circle") }
                        }
                    }
                }
            }
            .navigationTitle("DTVViewer")
        }
        .task { await load() }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        do {
            channels = try await APIClient.shared.getChannels()
            nowTitles = (try? await APIClient.shared.getNow()) ?? [:]
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func reloadNow() async {
        nowTitles = (try? await APIClient.shared.getNow()) ?? [:]
    }
}

struct ChannelCategoryListView: View {
    let title: String
    let channels: [Channel]
    let nowTitles: [String: NowPlayingProgram]
    let onReloadNow: () async -> Void
    @StateObject private var playback = PlaybackManager.shared
    @State private var isReloading = false

    var body: some View {
        List(channels) { channel in
            NavigationLink {
                PlayerView(channel: channel)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(channel.name)
                    // /api/nowのキーはserviceIdではなくid(networkId*100000+serviceId)
                    // だった。serviceIdで引いていたため常に不一致で何も表示されなかった
                    // (2026-11-16、ユーザー報告「でないぞ」で発覚)。
                    if let now = nowTitles[String(channel.id)] {
                        Text(now.title)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .navigationTitle(title)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    guard !isReloading else { return }
                    isReloading = true
                    Task {
                        await onReloadNow()
                        isReloading = false
                    }
                } label: {
                    if isReloading {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(isReloading)
            }
            if playback.currentChannelName != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        playback.stop()
                    } label: {
                        Image(systemName: "stop.circle")
                    }
                }
            }
        }
    }
}

struct PlayerView: View {
    let channel: Channel
    @StateObject private var playback = PlaybackManager.shared

    var body: some View {
        Group {
            if playback.isLoading {
                ProgressView("接続中...")
            } else if let errorMessage = playback.errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red).multilineTextAlignment(.center).padding()
            } else if playback.captionsEnabled {
                // 字幕は映像に重ねず、映像の下の帯に出す(2026-12-17、ユーザー要望
                // 「動画と被らないように表示して」)。字幕が無い時も帯の高さを保ち、
                // 字幕の出入りで映像の位置が動かないようにする。
                VStack(spacing: 4) {
                    VideoPlayer(player: playback.player)
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    Text(playback.captionText)
                        .font(.system(size: 13))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, minHeight: 50, alignment: .top)
                }
            } else {
                VideoPlayer(player: playback.player)
                    .ignoresSafeArea(edges: .bottom)
            }
        }
        .navigationTitle(channel.name)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    playback.captionsEnabled.toggle()
                } label: {
                    Image(systemName: playback.captionsEnabled ? "captions.bubble.fill" : "captions.bubble")
                }
            }
        }
        .onAppear {
            // バックグラウンド再生を有効にしている以上、画面を離れただけで止めると
            // 矛盾する。別チャンネルを開いた時だけ作り直す。
            guard playback.currentChannelName != channel.name else { return }
            playback.play(channel)
        }
    }
}
