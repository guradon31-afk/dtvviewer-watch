import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var playback: PlaybackManager
    @State private var baseURL: String = APIClient.shared.baseURLString
    @State private var testResult: String?
    @State private var isTesting = false

    var body: some View {
        NavigationStack {
            Form {
                Section(
                    content: {
                        if let info = playback.audioSessionDebugInfo {
                            Text(info).font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("まだ再生していないため情報がありません(再生を始めると更新されます)").font(.caption).foregroundStyle(.secondary)
                        }
                    },
                    header: { Text("オーディオセッション診断") },
                    footer: {
                        Text("他アプリとの共存(mixWithOthers)が効いているか確認するための情報。mixWithOthers=trueになっているか確認してください。")
                    }
                )
                Section(
                    content: {
                        TextField("ベースURL", text: $baseURL)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        Button("保存") {
                            APIClient.shared.baseURLString = baseURL
                            testResult = "保存しました"
                        }
                        Button("接続テスト") {
                            Task { await testConnection() }
                        }
                        .disabled(isTesting)
                        if let testResult {
                            Text(testResult).font(.footnote).foregroundStyle(.secondary)
                        }
                    },
                    header: { Text("サーバー") },
                    footer: {
                        Text("既定はTailscale Funnel経由の公開URL。iPhone側にTailscaleアプリは不要で、普通のインターネット接続でそのまま再生できる。自宅LAN内で直接つなぎたい場合などはここで変更できる。")
                    }
                )
            }
            .navigationTitle("設定")
        }
    }

    private func testConnection() async {
        isTesting = true
        testResult = nil
        APIClient.shared.baseURLString = baseURL
        do {
            let channels = try await APIClient.shared.getChannels()
            testResult = "接続成功(チャンネル\(channels.count)件)"
        } catch {
            testResult = "接続失敗: \(error.localizedDescription)"
        }
        isTesting = false
    }
}
