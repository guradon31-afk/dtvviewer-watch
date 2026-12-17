import SwiftUI

struct RecordingListView: View {
    @EnvironmentObject private var playback: PlaybackManager
    @Binding var showPlayerSheet: Bool

    @State private var recordings: [Recording] = []
    @State private var search = ""
    @State private var isLoading = true
    @State private var errorMessage: String?

    private var filtered: [Recording] {
        guard !search.isEmpty else { return recordings }
        return recordings.filter { $0.title.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("読み込み中...")
                } else if let errorMessage {
                    SimpleErrorView(errorMessage)
                } else {
                    List(filtered) { rec in
                        Button {
                            playback.playRecording(rec)
                            showPlayerSheet = true
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rec.title).font(.headline).lineLimit(2)
                                HStack {
                                    if let d = rec.startDate {
                                        Text(d.formatted(date: .abbreviated, time: .shortened))
                                    }
                                    Text("・\(String(format: "%.0f", rec.sizeMb))MB")
                                }
                                .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                    .refreshable { await load() }
                }
            }
            .navigationTitle("録画")
            .searchable(text: $search, prompt: "番組を検索")
        }
        .task { await load() }
    }

    private func load() async {
        do {
            recordings = try await APIClient.shared.getRecordings()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}
