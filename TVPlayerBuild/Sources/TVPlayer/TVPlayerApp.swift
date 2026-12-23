import SwiftUI

// このファイルをxtoolが生成したプロジェクトの @main App構造体と置き換える。
//
// 【Info.plistに追加が必要なキー】(xtool new で生成されたInfo.plistに追記する)
//   UIBackgroundModes = ["audio"]
//     → バックグラウンド(ホーム画面に戻る・他アプリへ切替)でも音声再生を
//       OSに止めさせないための必須設定。これが無いと「アプリから離れても再生続ける」が
//       数十秒で切れる(iOSの通常のバックグラウンド実行時間制限に引っかかる)。
//   NSAppTransportSecurity → 不要(全てHTTPS、Tailscale Funnel経由なので例外設定は無し)。

@main
struct TVPlayerApp: App {
    @StateObject private var playback = PlaybackManager.shared
    @StateObject private var clips = ClipManager.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(playback)
                .environmentObject(clips)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var playback: PlaybackManager
    @State private var showPlayerSheet = false

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView {
                ChannelListView(showPlayerSheet: $showPlayerSheet)
                    .tabItem { Label("ライブ", systemImage: "tv") }
                EPGView(showPlayerSheet: $showPlayerSheet)
                    .tabItem { Label("番組表", systemImage: "calendar") }
                RecordingListView(showPlayerSheet: $showPlayerSheet)
                    .tabItem { Label("録画", systemImage: "list.bullet") }
                // 写真ライブラリの動画を無劣化(再エンコードなし)でトリミングする独立した
                // 機能(2026-11-25、ユーザー要望「再生したまま別枠で編集できるように」
                // への対応。さかのぼり保存の完了時に割り込む確認ダイアログ形式はやめ、
                // いつでも開ける編集タブにした)。
                VideoEditorView()
                    .tabItem { Label("動画編集", systemImage: "scissors") }
                SettingsView()
                    .tabItem { Label("設定", systemImage: "gear") }
            }

            if playback.source != nil && !showPlayerSheet {
                MiniPlayerBar(showPlayerSheet: $showPlayerSheet)
                    .padding(.bottom, 49) // タブバーの上に重ねる
            }
        }
        .sheet(isPresented: $showPlayerSheet) {
            PlayerSheetView()
                .environmentObject(playback)
                .environmentObject(ClipManager.shared)
        }
    }
}
