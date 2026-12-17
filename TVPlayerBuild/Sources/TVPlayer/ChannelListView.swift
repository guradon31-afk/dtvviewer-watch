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
        .task { await load() }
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
        do {
            channels = try await APIClient.shared.getChannels()
            nowMap = try await APIClient.shared.getNow()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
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
