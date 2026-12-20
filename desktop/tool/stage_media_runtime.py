"""Stage pinned Windows x64 FFmpeg binaries and notices."""

import argparse
import hashlib
from pathlib import Path
import shutil
import zipfile

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_ASSETS = ROOT / "runtime-assets/media-windows"
FFMPEG_ROOT = "ffmpeg-n8.1.3-41-ga8029b6528-win64-lgpl-shared-8.1"
FFMPEG_TAG = "autobuild-2026-11-27-12-42"
ARTIFACTS = {
    "ffmpeg-lgpl-win64.zip": (
        f"https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/{FFMPEG_TAG}/{FFMPEG_ROOT}.zip",
        "bb63313643f91add6ab97f546c216b07378476f4953f983c9e1c8875f4ff9558",
    ),
    "ffmpeg-source.tar.gz": (
        "https://codeload.github.com/FFmpeg/FFmpeg/tar.gz/a8029b6528",
        "dd372aee4aba2c788c08657de1b4145ca7c48e03ca066236606b8743bc9d9a3a",
    ),
}
FFMPEG_BINARIES = (
    "ffmpeg.exe", "ffprobe.exe", "avcodec-62.dll", "avdevice-62.dll", "avfilter-11.dll",
    "avformat-62.dll", "avutil-60.dll", "swresample-6.dll", "swscale-9.dll",
)


def stage(assets, bundle):
    for name, (_, expected) in ARTIFACTS.items():
        with (assets / name).open("rb") as source:
            found = hashlib.file_digest(source, "sha256").hexdigest()
        if found != expected:
            raise ValueError(f"{name} does not match the pinned SHA-256.")

    media = bundle / "media"
    ffmpeg = media / "ffmpeg"
    ffmpeg_notices = bundle / "third-party-notices/ffmpeg"
    for directory in (ffmpeg, ffmpeg_notices):
        directory.mkdir(parents=True, exist_ok=True)

    with zipfile.ZipFile(assets / "ffmpeg-lgpl-win64.zip") as archive:
        for name in FFMPEG_BINARIES:
            copy_member(archive, f"{FFMPEG_ROOT}/bin/{name}", ffmpeg / name)
        copy_member(archive, f"{FFMPEG_ROOT}/LICENSE.txt", ffmpeg_notices / "LICENSE.txt")
    shutil.copyfile(assets / "ffmpeg-source.tar.gz", ffmpeg_notices / "ffmpeg-source.tar.gz")
    (ffmpeg_notices / "Sources.txt").write_text(
        "FFmpeg LGPL v3, shared Windows x64 executables and libraries.\n"
        f"Binary distribution and build scripts: https://github.com/FFmpeg-Builds/FFmpeg-Builds/tree/{FFMPEG_TAG}\n"
        f"Binary release: {ARTIFACTS['ffmpeg-lgpl-win64.zip'][0]}\n"
        "Corresponding FFmpeg revision: https://github.com/FFmpeg/FFmpeg/tree/a8029b6528\n",
        encoding="utf-8",
    )
    print(f"Staged pinned FFmpeg media runtime in {bundle}.")


def copy_member(archive, member, destination):
    with archive.open(member) as source, destination.open("wb") as target:
        shutil.copyfileobj(source, target)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--assets", type=Path, default=DEFAULT_ASSETS)
    parser.add_argument("--bundle", type=Path)
    parser.add_argument("--list-artifacts", action="store_true")
    args = parser.parse_args()
    if args.list_artifacts:
        for name, (url, digest) in ARTIFACTS.items():
            print(f"{name} {digest} {url}")
    else:
        if args.bundle is None:
            parser.error("--bundle is required unless listing artifacts")
        stage(args.assets, args.bundle)
