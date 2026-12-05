import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import imageio_ffmpeg
import numpy as np

from .lyrics import fetch, read_lrc, serialize


def mono_audio(executable, audio):
    command = [executable, "-nostdin", "-v", "error", "-i", str(audio), "-map", "0:a:0",
               "-vn", "-ac", "1", "-ar", "16000", "-f", "f32le", "-"]
    result = subprocess.run(command, stdout=subprocess.PIPE, check=True)
    samples = np.frombuffer(result.stdout, dtype="<f4")
    if not len(samples):
        raise ValueError("录音里没有可读取的音频。")
    return samples


def sidecar(path, content):
    # Link a complete file, without replacing an LRC created during the run.
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temp:
        draft = Path(temp.name)
        temp.write(content.encode("utf-8"))
    try:
        try:
            os.link(draft, path)
        except FileExistsError:
            pass
        except OSError:
            # FAT/exFAT shares may not support hard links.
            try:
                with path.open("x", encoding="utf-8", newline="\n") as target:
                    target.write(content)
            except FileExistsError:
                pass
    finally:
        draft.unlink(missing_ok=True)


def run(args):
    from .render import render

    audio, cover = args.audio.resolve(), args.cover.resolve()
    if audio.suffix.lower() != ".wav" or not audio.is_file():
        raise ValueError(f"找不到 WAV 录音：{audio}")
    if not cover.is_file():
        raise ValueError(f"找不到封面：{cover}")
    default_lrc = audio.with_suffix(".lrc")
    output = audio.with_suffix(".mp4")
    local = args.lrc if args.lrc is not None else default_lrc
    for path in (cover, local):
        if output == path.resolve() or (output.exists() and path.exists() and output.samefile(path)):
            raise ValueError("输出 MP4 与输入文件重名。")
    ffmpeg = imageio_ffmpeg.get_ffmpeg_exe()
    samples = mono_audio(ffmpeg, audio)
    if args.lrc is not None or default_lrc.exists():
        print(f"使用本地歌词：{local}", flush=True)
        lyrics = read_lrc(local)
    else:
        from .align import align

        reference = fetch(args.title or audio.stem, args.source)
        lyrics = align(samples, reference)
        sidecar(default_lrc, serialize(lyrics, args.title or audio.stem, args.artist or ""))
        lyrics = read_lrc(default_lrc)
        print(f"对齐歌词：{default_lrc}", flush=True)
    title = args.title or lyrics.tags.get("ti") or audio.stem
    artist = args.artist if args.artist is not None else lyrics.tags.get("ar", "")
    duration = len(samples) / 16000
    lines = [(t, text) for t, text in lyrics.lines if t < duration]
    if not any(text for _, text in lines):
        raise ValueError("录音时长范围内没有带时间的歌词。")
    with tempfile.TemporaryDirectory(dir=output.parent, prefix=".lyricvideo-") as work:
        temp = Path(work) / "video.mp4"
        render(ffmpeg, audio, cover, samples, lines, title, artist, temp)
        os.replace(temp, output)
    print(f"已生成：{output}", flush=True)


def main():
    # Agents usually capture output through a pipe, including on Windows.
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure") and not stream.isatty():
            stream.reconfigure(encoding="utf-8", errors="backslashreplace")
    parser = argparse.ArgumentParser(description="将 WAV 和封面制作为 1080p 滚动歌词视频。",
                                     epilog="画面使用 HarmonyOS Sans 和 Inter 字体。")
    parser.add_argument("audio", type=Path, help="WAV 录音")
    parser.add_argument("cover", type=Path, help="PNG 或 JPEG 封面")
    parser.add_argument("--artist", help="视频上显示的演唱者")
    parser.add_argument("--title", help="视频上显示的歌名，也是默认的搜索词")
    parser.add_argument("--lrc", type=Path, help="已校时的 LRC（默认优先使用录音旁的同名文件）")
    parser.add_argument("--source", help="网易云歌曲链接或数字 ID（在线取词时使用）")
    args = parser.parse_args()
    try:
        run(args)
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        parser.exit(1, f"lyricvideo：{error}\n")
