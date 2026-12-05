"""Build the native one-file executable and place its companion skill beside it."""
import os
import platform
import zipfile
from pathlib import Path

import imageio_ffmpeg
import PyInstaller.__main__

ROOT = Path(__file__).resolve().parent


def main():
    os.chdir(ROOT)
    system = platform.system().lower()
    if system not in {"windows", "linux"} or platform.machine().lower() not in {"amd64", "x86_64"}:
        raise SystemExit("Build this release on x86-64 Linux or Windows.")
    ffmpeg = Path(imageio_ffmpeg.get_ffmpeg_exe())
    PyInstaller.__main__.run([
        "--noconfirm", "--clean", "--onefile", "--noupx", "--name", "lyricvideo",
        "--collect-data", "lyricvideo", "--collect-data", "pypinyin",
        "--add-binary", f"{ffmpeg}:imageio_ffmpeg/binaries",
        "--copy-metadata", "imageio-ffmpeg", "--copy-metadata", "onnxruntime",
        "--exclude-module", "tkinter", "run.py",
    ])
    exe = "lyricvideo.exe" if system == "windows" else "lyricvideo"
    archive = ROOT / "dist" / f"lyricvideo-{system}-x86_64.zip"
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED, compresslevel=1) as bundle:
        bundle.write(ROOT / "dist" / exe, exe)
        bundle.write(ROOT / "SKILL.md", "SKILL.md")
    print(archive)


if __name__ == "__main__":
    main()
