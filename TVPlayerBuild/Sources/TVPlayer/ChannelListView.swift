import SwiftUI

struct ChannelListView: View {
    @EnvironmentObject private var playback: PlaybackManager
    @Binding var showPlayerSheet: Bool

    @State private var channels: [Channel] = []
    @State private var nowMap: [String: NowPlayingProgram] = [:]
    @State private var search = ""
    @State private var category: ChannelCategory = .all
    @State private var isLoading = true
    @State private var errorMessage: String?
    @Environment(\.scenePhase) private var scenePhase

    private var filtered: [Channel] {
        let byCategory: [Channel]
        if category == .baseball {
            // 野球だけは表示順もBASEBALL_CHANNEL_IDSの並びに固定する(Web版と同じ)。
            byCategory = Channel.baseballChannelIDs.compactMap { id in channels.first { $0.id == id } }
        } else {
            byCategory = channels.filter { category.matches($0) }
        }
        guard !search.isEmpty else { return byCategory }
        return byCategory.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("読み込み中...")
                } else if let errorMessage {
                    SimpleErrorView(errorMessage)
                } else {
                    VStack(spacing: 0) {
                        Picker("区分", selection: $category) {
                            ForEach(ChannelCategory.allCases) { c in
                                Text(c.rawValue).tag(c)
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal)
                        .padding(.bottom, 8)

                        channelList
                    }
                }
            }
            .navigationTitle("ライブ")
            .searchable(text: $search, prompt: "チャンネルを検索")
        }
        .task {
            await load()
            await autoRefreshNow()
        }
        // アプリに戻ってきた時も、放送中の番組を取り直す
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refreshNow() } }
        }
    }

    /// 放送中の番組情報を自動で更新し続ける(2026-12-24、ユーザー要望「放送中の番組情報更新する機能」)。
    /// 一番早く終わる番組の終了直後に取り直し、それ以外も最低1分おきに取り直す。
    private func autoRefreshNow() async {
        while !Task.isCancelled {
            let now = Int(Date().timeIntervalSince1970)
            let nextEnd = nowMap.values.compactMap(\.endTs).filter { $0 > now }.min()
            let wait = nextEnd.map { min(max($0 - now + 3, 5), 60) } ?? 60
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            await refreshNow()
        }
    }

    private func refreshNow() async {
        if let fresh = try? await APIClient.shared.getNow() { nowMap = fresh }
    }

    private var channelList: some View {
        Group {
            if filtered.isEmpty {
                SimpleErrorView("該当するチャンネルがありません")
            } else {
                List(filtered) { ch in
                    Button {
                        playback.playLive(ch, nowTitle: nowMap[String(ch.id)]?.title)
                        showPlayerSheet = true
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ch.name).font(.headline)
                            if let now = nowMap[String(ch.id)] {
                                Text("\(now.title)（〜\(now.end)）")
                                    .font(.caption).foregroundStyle(.secondary)
                                if let start = now.startTs, let end = now.endTs, end > start {
                                    // 番組の進み具合
                                    ProgressView(value: min(max(Date().timeIntervalSince1970 - Double(start), 0),
                                                            Double(end - start)),
                                                 total: Double(end - start))
                                        .tint(.secondary)
                                }
                                if let next = now.nextTitle, let at = now.nextStart {
                                    Text("次: \(at)〜 \(next)")
                                        .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                                }
                            } else {
                                Text(ch.type).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                }
                .refreshable { await load() }
            }
        }
    }

    private func load() async {
        // チャンネル一覧と放送中の番組を同時に取り、一覧が取れた時点ですぐ表示する
        async let nowTask = try? APIClient.shared.getNow()
        do {
            channels = try await APIClient.shared.getChannels()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
        if let now = await nowTask { nowMap = now }
    }
}

/// エラー・空表示の簡易ビュー。SwiftUI標準のContentUnavailableView(iOS17+)と名前が
/// 衝突しないよう別名にしている。
struct SimpleErrorView: View {
    let message: String
    init(_ message: String) { self.message = message }
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle).foregroundStyle(.secondary)
            Text(message).font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).padding(.horizontal)
        }
    }
}
