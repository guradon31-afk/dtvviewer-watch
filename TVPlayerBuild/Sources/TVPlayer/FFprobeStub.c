// FFmpeg-iOS-Support(Vendor/FFmpeg-iOS)のHook.mはHookFFmpeg/HookFFprobeの両方を
// 1つの翻訳単位(Hook.o)に含んでおり、HookFFprobeの中でextern宣言されている
// FFprobe_mainをリンカが未解決シンボルとして要求する(2026-11-25)。
// 本来のFFprobe_main実体は本家libfftools.aのffprobe.oにあったが、ffprobe.oは
// ffmpeg.oと共にprogram_name等のグローバルシンボルを重複定義しており(Vendor/
// FFmpeg-iOS/Scripts/patch_fftools.py参照)、xtoolのリンカ(ld64.lld)でduplicate
// symbolエラーになるため取り除いている。このアプリはffprobe()機能を一切呼ばない
// (ffmpeg()のみ使用)ため、リンクを通すためだけの最小スタブを用意する。
int FFprobe_main(int argc, char **argv) {
    return 1;
}
