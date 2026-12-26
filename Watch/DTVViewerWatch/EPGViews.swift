import SwiftUI

// 番組表・番組検索・録画予約(2026-12-27、ユーザー要望「watchOS版のdtviewerにも番組表と検索と予約機能」)。
// 画面が小さいので表ではなく、区分 → チャンネル → 番組 → 詳細 とたどるリストにしている。

/// 番組表の入口: 区分を選ぶ
struct EPGHomeView: View {
    var body: some View {
        List {
            NavigationLink("地上波") { EPGChannelListView(type: "GR", title: "地上波") }
            NavigationLink("BS") { EPGChannelListView(type: "BS", title: "BS") }
            NavigationLink("CS") { EPGChannelListView(type: "CS", title: "CS") }
        }
        .navigationTitle("番組表")
    }
}

/// 区分の中のチャンネル(今放送中の番組つき)
struct EPGChannelListView: View {
    let type: String
    let title: String
    @State private var services: [EPGService] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if isLoading && services.isEmpty {
                ProgressView()
            } else if let errorMessage, services.isEmpty {
                VStack {
                    Text(errorMessage).font(.caption2)
                    Button("再試行") { Task { await load() } }
                }
            } else {
                List(services) { service in
                    NavigationLink {
                        EPGProgramListView(service: service)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(service.name).font(.footnote)
                            if let now = service.onAir {
                                Text(now.title).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(title)
        .task { await load() }
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            services = try await APIClient.shared.getEPG(type: type)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// 1チャンネルの番組一覧(今から24時間)
struct EPGProgramListView: View {
    let service: EPGService

    var body: some View {
        List(service.events ?? []) { event in
            NavigationLink {
                EPGDetailView(service: service, event: event)
            } label: {
                EPGEventRow(event: event)
            }
        }
        .navigationTitle(service.name)
    }
}

/// 番組の1行(時刻・タイトル・予約の印)
struct EPGEventRow: View {
    let event: EPGEvent
    var subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 3) {
                if event.isOnAir {
                    Text("放送中").font(.system(size: 10).bold()).foregroundStyle(.red)
                }
                if event.reserveId != nil {
                    Image(systemName: "record.circle.fill").font(.system(size: 10)).foregroundStyle(.red)
                }
                Text(event.startDate?.formatted(.dateTime.hour().minute()) ?? "")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Text(event.title).font(.footnote).lineLimit(3)
            if let subtitle {
                Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

/// 番組の詳細: 予約/取消・(放送中なら)視聴
struct EPGDetailView: View {
    let service: EPGService
    let event: EPGEvent
    @State private var reserveId: Int64?
    @State private var detail: EPGEventDetail?
    @State private var working = false
    @State private var message: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text(event.title).font(.headline)
                Text(event.timeText).font(.caption2)
                Text(service.name).font(.caption2).foregroundStyle(.secondary)

                if event.isOnAir {
                    NavigationLink {
                        PlayerView(channel: service.channel)
                    } label: {
                        Label("視聴する", systemImage: "play.fill")
                    }
                }
                if let end = event.endDate, end > Date() {
                    if reserveId != nil {
                        Button(role: .destructive) { Task { await cancel() } } label: {
                            Label("予約取消", systemImage: "xmark.circle")
                        }
                        .disabled(working)
                    } else {
                        Button { Task { await reserve() } } label: {
                            Label("録画予約", systemImage: "record.circle")
                        }
                        .tint(.red)
                        .disabled(working)
                    }
                }
                if let message { Text(message).font(.caption2).foregroundStyle(.secondary) }

                if let detail {
                    if !detail.text.isEmpty { Text(detail.text).font(.caption2) }
                    if !detail.extText.isEmpty {
                        Text(detail.extText).font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView()
                }
            }
        }
        .navigationTitle("番組")
        .task {
            reserveId = event.reserveId
            if let d = try? await APIClient.shared.getEvent(service, event) {
                detail = d
                reserveId = d.reserveId
            }
        }
    }

    private func reserve() async {
        working = true
        defer { working = false }
        do {
            let r = try await APIClient.shared.addReserve(service, event)
            reserveId = r.reserveId
            message = r.overlapMode == 2 ? "予約しました(チューナー不足の可能性)"
                : r.overlapMode == 1 ? "予約しました(一部だけ録画の可能性)" : "予約しました"
        } catch {
            message = "予約できませんでした"
        }
    }

    private func cancel() async {
        guard let id = reserveId else { return }
        working = true
        defer { working = false }
        do {
            try await APIClient.shared.deleteReserve(id)
            reserveId = nil
            message = "予約を取り消しました"
        } catch {
            message = "取り消せませんでした"
        }
    }
}

/// 番組検索(番組名・番組内容、これから放送するもの)
struct EPGSearchView: View {
    @State private var query = ""
    @State private var results: [EPGSearchHit]?
    @State private var searching = false

    var body: some View {
        List {
            TextField("番組名など", text: $query)
                .onSubmit { Task { await search() } }
            if searching {
                ProgressView()
            } else if let results {
                if results.isEmpty {
                    Text("見つかりません").font(.caption2).foregroundStyle(.secondary)
                }
                ForEach(results) { hit in
                    NavigationLink {
                        EPGDetailView(service: hit.service, event: hit.event)
                    } label: {
                        EPGEventRow(event: hit.event,
                                    subtitle: "\(hit.event.startDate?.formatted(.dateTime.month(.defaultDigits).day()) ?? "") \(hit.service.name)")
                    }
                }
            }
        }
        .navigationTitle("番組検索")
    }

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        searching = true
        defer { searching = false }
        results = (try? await APIClient.shared.searchEPG(q)) ?? []
    }
}

/// 録画予約の一覧(左にスワイプで取消)
struct ReserveListView: View {
    @State private var reserves: [Reserve] = []
    @State private var isLoading = true

    var body: some View {
        Group {
            if isLoading && reserves.isEmpty {
                ProgressView()
            } else if reserves.isEmpty {
                Text("録画予約はありません").font(.caption2).foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(reserves) { r in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(r.title).font(.footnote).lineLimit(2)
                            if let start = r.start {
                                let s = Date(timeIntervalSince1970: TimeInterval(start))
                                Text("\(s.formatted(.dateTime.month(.defaultDigits).day().hour().minute())) \(r.stationName)")
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            if r.overlapMode == 2 {
                                Text("チューナー不足").font(.caption2).foregroundStyle(.red)
                            } else if r.overlapMode == 1 {
                                Text("一部だけ録画").font(.caption2).foregroundStyle(.orange)
                            }
                        }
                    }
                    .onDelete { offsets in
                        let targets = offsets.map { reserves[$0] }
                        Task {
                            for r in targets { try? await APIClient.shared.deleteReserve(r.reserveId) }
                            await load()
                        }
                    }
                }
            }
        }
        .navigationTitle("録画予約")
        .task { await load() }
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        if let r = try? await APIClient.shared.getReserves() { reserves = r }
    }
}
