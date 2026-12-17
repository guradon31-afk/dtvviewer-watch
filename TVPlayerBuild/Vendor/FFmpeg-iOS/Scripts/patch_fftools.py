#!/usr/bin/env python3
"""kewlbear/FFmpeg-iOS (v0.0.6-b20230416-173821)のfftools.zipから、
ffprobe.oを除去したBinaries/fftools.xcframeworkを再生成するスクリプト(2026-11-25)。

背景: 本家のlibfftools.aは1つのアーカイブにffmpeg.oとffprobe.oを両方含むが、
両者とも独自にcmdutils.c由来のprogram_name/program_birth_year/
show_help_defaultをstrongシンボルとして定義しているため、xtool(Linux上のld64.lld)
でリンクするとduplicate symbolエラーになる(静的ライブラリがforce loadされ、
両方の.oが取り込まれるため)。ffprobe()機能を使わないなら、ffprobe.oを
アーカイブから削除すれば衝突は解消する。

使い方:
    python3 patch_fftools.py
(カレントディレクトリに依存しない。llvm-ar/llvm-nmがPATHにあるSwiftツールチェーンを
前提とする。curlでzipを取得するためネットワーク接続が必要)
"""
import struct
import subprocess
import tempfile
import urllib.request
import zipfile
from pathlib import Path

RELEASE_URL = (
    "https://github.com/kewlbear/FFmpeg-iOS/releases/download/"
    "v0.0.6-b20230416-173821/fftools.zip"
)
HERE = Path(__file__).resolve().parent
DEST = HERE.parent / "Binaries" / "fftools.xcframework"


def repack_fat_without_ffprobe(data: bytes) -> bytes:
    magic, nfat = struct.unpack(">II", data[:8])
    if magic != 0xCAFEBABE:
        raise ValueError(f"unexpected fat magic: {magic:#x}")

    archs = []
    off = 8
    for _ in range(nfat):
        cputype, cpusubtype, offset, size, align = struct.unpack(">5I", data[off:off + 20])
        archs.append(dict(cputype=cputype, cpusubtype=cpusubtype, offset=offset, size=size, align=align))
        off += 20

    patched_slices = []
    with tempfile.TemporaryDirectory() as tmp:
        for i, a in enumerate(archs):
            thin_path = Path(tmp) / f"slice_{i}.a"
            thin_path.write_bytes(data[a["offset"]:a["offset"] + a["size"]])
            subprocess.run(["llvm-ar", "d", str(thin_path), "ffprobe.o"], check=True)
            patched_slices.append(thin_path.read_bytes())

    out = bytearray()
    out += struct.pack(">II", magic, nfat)
    header_len = 8 + 20 * nfat
    cur = header_len
    offsets = []
    for i, a in enumerate(archs):
        align_bytes = 1 << a["align"]
        cur = (cur + align_bytes - 1) // align_bytes * align_bytes
        offsets.append(cur)
        cur += len(patched_slices[i])

    for i, a in enumerate(archs):
        out += struct.pack(">5I", a["cputype"], a["cpusubtype"], offsets[i], len(patched_slices[i]), a["align"])

    for i, a in enumerate(archs):
        while len(out) < offsets[i]:
            out += b"\x00"
        out += patched_slices[i]

    return bytes(out)


def main() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        zip_path = Path(tmp) / "fftools.zip"
        print(f"downloading {RELEASE_URL} ...")
        urllib.request.urlretrieve(RELEASE_URL, zip_path)

        extract_dir = Path(tmp) / "extracted"
        with zipfile.ZipFile(zip_path) as z:
            z.extractall(extract_dir)

        xcframework_src = next(extract_dir.glob("**/fftools.xcframework"))

        if DEST.exists():
            import shutil
            shutil.rmtree(DEST)
        import shutil
        shutil.copytree(xcframework_src, DEST)

        for slice_dir in DEST.glob("ios-arm64*"):
            lib_path = slice_dir / "libfftools.a"
            if not lib_path.exists():
                continue
            print(f"patching {lib_path} ...")
            patched = repack_fat_without_ffprobe(lib_path.read_bytes())
            lib_path.write_bytes(patched)

        print(f"done: {DEST}")


if __name__ == "__main__":
    main()
