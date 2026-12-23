import SwiftUI

/// EDCBの番組表(2026-12-24、ユーザー要望「edcbベースの番組表機能と予約機能」)。
/// 横にチャンネル、縦に時間を並べる。番組を押すと詳細が開き、予約・予約取消・視聴ができる。
struct EPGView: View {
    @EnvironmentObject private var playback: PlaybackManager
    @Binding var showPlayerSheet: Bool

    enum Kind: String, CaseIterable, Identifiable {
        case gr = "GR", bs = "BS", cs = "CS"
        var id: String { rawValue }
        var label: String {
            switch self {
            case .gr: return "地上波"
            case .bs: return "BS"
            case .cs: return "CS"
            }
        }
    }

    @State private var kind: Kind = .gr
    @State private var startDate = EPGView.defaultStart()
    @State private var epg: EPGResponse?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var selected: SelectedEvent?
    @State private var showReserves = false
    @State private var now = Date()
    @State private var query = ""
    @State private var searchResults: [EPGSearchHit]?
    @State private var searching = false

    /// 表示する時間の長さ
    private static let hours = 12
    /// 1分あたりの高さ
    private static let pointsPerMinute: CGFloat = 2.6
    private static let columnWidth: CGFloat = 132
    private static let rulerWidth: CGFloat = 34
    private static let headerHeight: CGFloat = 34

    struct SelectedEvent: Identifiable {
        let service: EPGService
        let event: EPGEvent
        var id: String { "\(service.id)-\(event.eid)" }
    }

    /// 今の時刻の1時間前(正時)
    static func defaultStart() -> Date {
        let cal = Calendar.current
        let hourAgo = Date().addingTimeInterval(-3600)
        return cal.date(bySetting: .minute, value: 0, of: hourAgo).map {
            cal.date(bySetting: .second, value: 0, of: $0) ?? $0
        } ?? hourAgo
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("区分", selection: $kind) {
                    ForEach(Kind.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 6)
                if !query.isEmpty, searchResults != nil || searching {
                    searchList
                } else {
                    content
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "番組を検索")
            .onSubmit(of: .search) { Task { await search() } }
            .onChange(of: query) { _, q in if q.isEmpty { searchResults = nil } }
            .onChange(of: kind) { _, _ in if !query.isEmpty { Task { await search() } } }
            .navigationTitle("番組表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button("今") { startDate = Self.defaultStart() }
                        ForEach(1..<8) { day in
                            Button(dayLabel(day)) { startDate = dayStart(day) }
                        }
                        Button("6時間前に戻る") { startDate = startDate.addingTimeInterval(-6 * 3600) }
                        Button("6時間先へ") { startDate = startDate.addingTimeInterval(6 * 3600) }
                    } label: {
                        Label(startLabel, systemImage: "calendar")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showReserves = true } label: { Label("予約一覧", systemImage: "record.circle") }
                }
            }
            .sheet(item: $selected) { sel in
                EPGEventSheet(service: sel.service, event: sel.event, showPlayerSheet: $showPlayerSheet) {
                    Task {
                        await load()
                        if searchResults != nil { await search() }
                    }
                }
                .environmentObject(playback)
            }
            .sheet(isPresented: $showReserves, onDismiss: { Task { await load() } }) {
                ReserveListView()
            }
        }
        .task(id: "\(kind.rawValue)-\(Int(startDate.timeIntervalSince1970))") { await load() }
        // 現在時刻の線を1分ごとに動かす
        .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { now = $0 }
    }

    @ViewBuilder
    private var content: some View {
        if let epg, !epg.services.isEmpty {
            grid(epg)
                .overlay(alignment: .top) { if isLoading { ProgressView().padding(6) } }
        } else if isLoading {
            ProgressView("読み込み中...").frame(maxHeight: .infinity)
        } else if let errorMessage {
            VStack(spacing: 12) {
                SimpleErrorView(errorMessage)
                Button("再読み込み") { Task { await load() } }
            }
            .frame(maxHeight: .infinity)
        } else {
            SimpleErrorView("番組情報がありません").frame(maxHeight: .infinity)
        }
    }

    private func grid(_ epg: EPGResponse) -> some View {
        let origin = Date(timeIntervalSince1970: TimeInterval(epg.start))
        let totalHeight = CGFloat(Self.hours * 60) * Self.pointsPerMinute
        return ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical]) {
                HStack(alignment: .top, spacing: 0) {
                    timeRuler(origin: origin, height: totalHeight)
                    ForEach(epg.services) { service in
                        VStack(spacing: 0) {
                            Text(service.name)
                                .font(.caption.bold()).lineLimit(1)
                                .frame(width: Self.columnWidth, height: Self.headerHeight)
                                .background(.bar)
                            column(service, origin: origin, height: totalHeight)
                        }
                        .overlay(alignment: .trailing) { Divider() }
                    }
                }
                .overlay(alignment: .topLeading) { nowLine(origin: origin, count: epg.services.count) }
            }
            .onAppear {
                // 現在時刻の少し上までスクロールしておく
                DispatchQueue.main.async { proxy.scrollTo("now-anchor", anchor: .top) }
            }
        }
    }

    private func timeRuler(origin: Date, height: CGFloat) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(width: Self.rulerWidth, height: Self.headerHeight)
            ZStack(alignment: .topLeading) {
                Color(.secondarySystemBackground)
                ForEach(0..<Self.hours, id: \.self) { h in
                    let date = origin.addingTimeInterval(TimeInterval(h * 3600))
                    Text(Calendar.current.component(.hour, from: date).description)
                        .font(.caption.bold())
                        .frame(width: Self.rulerWidth)
                        .offset(y: CGFloat(h * 60) * Self.pointsPerMinute + 2)
                        .id(isNowHour(date) ? "now-anchor" : "hour-\(h)")
                }
            }
            .frame(width: Self.rulerWidth, height: height)
        }
    }

    private func isNowHour(_ date: Date) -> Bool {
        let hourAgo = Date().addingTimeInterval(-1800)
        return abs(date.timeIntervalSince(hourAgo)) < 1800
    }

    private func column(_ service: EPGService, origin: Date, height: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Color(.systemBackground)
            ForEach(service.events) { event in
                if let s = event.startDate, let e = event.endDate {
                    let top = max(0, CGFloat(s.timeIntervalSince(origin) / 60) * Self.pointsPerMinute)
                    let bottom = min(height, CGFloat(e.timeIntervalSince(origin) / 60) * Self.pointsPerMinute)
                    if bottom > top {
                        eventCell(event, start: s, height: bottom - top)
                            .frame(width: Self.columnWidth - 2, height: bottom - top, alignment: .topLeading)
                            .clipped()  // 短い番組(1分のPRなど)の文字が下の番組にはみ出さないように
                            .offset(x: 1, y: top)
                            .onTapGesture { selected = SelectedEvent(service: service, event: event) }
                    }
                }
            }
        }
        .frame(width: Self.columnWidth, height: height)
        .clipped()
    }

    private func eventCell(_ event: EPGEvent, start: Date, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            if height >= 30 {
                HStack(spacing: 3) {
                    Text(start.formatted(.dateTime.hour().minute())).font(.caption2.bold())
                    if event.reserveId != nil {
                        Image(systemName: "record.circle.fill").font(.caption2).foregroundStyle(.red)
                    }
                }
                Text(event.title).font(.caption2).lineLimit(max(1, Int((height - 18) / 13)))
            } else if height >= 12 {
                // 数分の短い番組: 1行だけ
                Text("\(start.formatted(.dateTime.hour().minute())) \(event.title)")
                    .font(.system(size: 9)).lineLimit(1)
            }
            // さらに短いもの(1分のPRなど)は色の帯だけ。押せば詳細が出る
        }
        .padding(.horizontal, 3)
        .padding(.vertical, height >= 30 ? 3 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(cellColor(event), in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4)
            .stroke(event.reserveId != nil ? Color.red : Color.gray.opacity(0.3), lineWidth: event.reserveId != nil ? 1.5 : 0.5))
        .contentShape(Rectangle())
    }

    private func cellColor(_ event: EPGEvent) -> Color {
        if event.isOnAir { return Color.yellow.opacity(0.25) }
        switch event.genre {
        case "ニュース": return Color.blue.opacity(0.10)
        case "スポーツ": return Color.green.opacity(0.12)
        case "ドラマ": return Color.pink.opacity(0.10)
        case "アニメ": return Color.orange.opacity(0.12)
        case "映画": return Color.purple.opacity(0.10)
        case "バラエティ": return Color.teal.opacity(0.10)
        default: return Color.gray.opacity(0.06)
        }
    }

    @ViewBuilder
    private func nowLine(origin: Date, count: Int) -> some View {
        let minutes = now.timeIntervalSince(origin) / 60
        if minutes >= 0, minutes <= Double(Self.hours * 60) {
            Rectangle().fill(.red)
                .frame(width: Self.rulerWidth + CGFloat(count) * Self.columnWidth, height: 1.5)
                .offset(y: Self.headerHeight + CGFloat(minutes) * Self.pointsPerMinute)
                .allowsHitTesting(false)
        }
    }

    private var startLabel: String {
        startDate.formatted(.dateTime.month().day().weekday(.short).hour())
    }

    private func dayStart(_ offset: Int) -> Date {
        let cal = Calendar.current
        let day = cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: Date())) ?? Date()
        return cal.date(bySettingHour: 5, minute: 0, second: 0, of: day) ?? day  // 番組表は朝5時始まり
    }

    private func dayLabel(_ offset: Int) -> String {
        dayStart(offset).formatted(.dateTime.month().day().weekday(.short)) + " 朝から"
    }

    /// 検索結果(これから放送する番組、選んでいる区分の中から)
    @ViewBuilder
    private var searchList: some View {
        if searching && searchResults == nil {
            ProgressView("検索中...").frame(maxHeight: .infinity)
        } else if let results = searchResults, results.isEmpty {
            SimpleErrorView("「\(query)」に合う番組はありません").frame(maxHeight: .infinity)
        } else if let results = searchResults {
            List(results) { hit in
                Button {
                    selected = SelectedEvent(service: hit.service.asService, event: hit.event)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            if hit.event.isOnAir { Text("放送中").font(.caption2.bold()).foregroundStyle(.red) }
                            if hit.event.reserveId != nil {
                                Image(systemName: "record.circle.fill").font(.caption2).foregroundStyle(.red)
                            }
                            Text(hit.event.title).font(.subheadline).lineLimit(2)
                        }
                        if let s = hit.event.startDate, let e = hit.event.endDate {
                            Text("\(s.formatted(.dateTime.month().day().weekday(.short).hour().minute()))〜\(e.formatted(.dateTime.hour().minute()))  \(hit.service.name)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .foregroundStyle(.primary)
            }
            .listStyle(.plain)
        }
    }

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        searching = true
        defer { searching = false }
        searchResults = (try? await APIClient.shared.searchEPG(q, type: kind.rawValue)) ?? []
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            epg = try await APIClient.shared.getEPG(type: kind.rawValue,
                                                    start: Int(startDate.timeIntervalSince1970),
                                                    hours: Self.hours)
            errorMessage = nil
        } catch {
            if epg == nil { errorMessage = error.localizedDescription }
        }
    }
}

/// 番組の詳細: 説明・予約/取消・(放送中なら)視聴
struct EPGEventSheet: View {
    let service: EPGService
    let event: EPGEvent
    @Binding var showPlayerSheet: Bool
    let onChange: () -> Void

    @EnvironmentObject private var playback: PlaybackManager
    @Environment(\.dismiss) private var dismiss
    @State private var detail: EPGEventDetail?
    @State private var reserveId: Int?
    @State private var working = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(event.title).font(.headline)
                    if let s = event.startDate, let e = event.endDate {
                        Text("\(s.formatted(.dateTime.month().day().weekday(.short).hour().minute()))〜\(e.formatted(.dateTime.hour().minute()))")
                            .font(.subheadline)
                    }
                    Text(service.name).font(.subheadline).foregroundStyle(.secondary)
                    if let genre = event.genre { Text(genre).font(.caption).foregroundStyle(.secondary) }
                }
                Section {
                    if event.isOnAir {
                        Button {
                            playback.playLive(Channel(id: service.id, serviceId: service.sid, networkId: service.onid,
                                                      name: service.name, type: ""),
                                              nowTitle: event.title)
                            dismiss()
                            showPlayerSheet = true
                        } label: { Label("視聴する", systemImage: "play.tv") }
                    }
                    if let endDate = event.endDate, endDate > Date() {
                        if reserveId != nil {
                            Button(role: .destructive) { Task { await cancel() } } label: {
                                Label("予約を取り消す", systemImage: "xmark.circle")
                            }
                            .disabled(working)
                        } else {
                            Button { Task { await reserve() } } label: {
                                Label("録画予約する", systemImage: "record.circle")
                            }
                            .disabled(working)
                        }
                    }
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                }
                if let detail {
                    if !detail.text.isEmpty { Section("番組内容") { Text(detail.text).font(.callout) } }
                    if !detail.extText.isEmpty { Section("詳細") { Text(detail.extText).font(.callout) } }
                } else {
                    Section { ProgressView() }
                }
            }
            .navigationTitle("番組詳細")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("閉じる") { dismiss() } } }
        }
        .task {
            reserveId = event.reserveId
            detail = try? await APIClient.shared.getEvent(onid: service.onid, tsid: service.tsid,
                                                          sid: service.sid, eid: event.eid)
            if let detail { reserveId = detail.reserveId }
        }
    }

    private func reserve() async {
        working = true
        defer { working = false }
        do {
            let r = try await APIClient.shared.addReserve(onid: service.onid, tsid: service.tsid,
                                                          sid: service.sid, eid: event.eid)
            reserveId = r.reserveId
            message = r.overlapMode == 2 ? "予約しました(チューナーが足りず録画できない可能性があります)"
                : r.overlapMode == 1 ? "予約しました(一部だけ録画される可能性があります)" : "予約しました"
            onChange()
        } catch {
            message = "予約できませんでした: \(error.localizedDescription)"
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
            onChange()
        } catch {
            message = "取り消せませんでした: \(error.localizedDescription)"
        }
    }
}

/// 録画予約の一覧(左にスワイプで取消)
struct ReserveListView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var reserves: [Reserve] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if isLoading && reserves.isEmpty {
                    ProgressView()
                } else if let errorMessage, reserves.isEmpty {
                    SimpleErrorView(errorMessage)
                } else if reserves.isEmpty {
                    SimpleErrorView("録画予約はありません")
                } else {
                    List {
                        ForEach(reserves) { r in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(r.title).font(.subheadline.bold()).lineLimit(2)
                                if let start = r.start {
                                    let s = Date(timeIntervalSince1970: TimeInterval(start))
                                    let e = s.addingTimeInterval(TimeInterval(r.duration))
                                    Text("\(s.formatted(.dateTime.month().day().weekday(.short).hour().minute()))〜\(e.formatted(.dateTime.hour().minute()))  \(r.stationName)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if r.overlapMode == 2 {
                                    Label("チューナー不足で録画できません", systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption).foregroundStyle(.red)
                                } else if r.overlapMode == 1 {
                                    Label("一部だけ録画されます", systemImage: "exclamationmark.triangle")
                                        .font(.caption).foregroundStyle(.orange)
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
                    .refreshable { await load() }
                }
            }
            .navigationTitle("録画予約")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("閉じる") { dismiss() } } }
        }
        .task { await load() }
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            reserves = try await APIClient.shared.getReserves()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
