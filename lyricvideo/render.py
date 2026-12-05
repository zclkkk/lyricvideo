import bisect
import math
import os
import re
import subprocess
from functools import lru_cache
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont, ImageOps

W, H, FPS = 1920, 1080, 60
SIZE = (W, H)
FONT = Path(__file__).with_name("assets") / "NotoSansSC.ttf"
RESAMPLE = Image.Resampling.LANCZOS


def ease(x):
    x = max(0, min(1, x))
    return x * x * (3 - 2 * x)


@lru_cache(maxsize=48)
def font(size, weight):
    face = ImageFont.truetype(str(FONT), size)
    face.set_variation_by_axes([weight])
    return face


def wrap(text, face, width):
    # Preserve word boundaries for Latin text; allow breaks between CJK characters.
    units = re.findall(r"[A-Za-z0-9À-ɏ]+(?:['’\-][A-Za-z0-9À-ɏ]+)*|\s+|.", text)
    lines, current = [], ""
    for unit in units:
        if current.strip() and face.getlength(current + unit) > width:
            if unit in "，。！？、；：,.!?…）】”":
                current += unit
                continue
            lines.append(current.rstrip())
            current = ""
        for letter in unit if face.getlength(unit) > width else [unit]:
            if current and face.getlength(current + letter) > width:
                lines.append(current.rstrip())
                current = ""
            current = (current + letter) if current else letter.lstrip()
    return lines + ([current.rstrip()] if current.strip() else [])


@lru_cache(maxsize=192)
def lettering(lines, size, weight, blur=0):
    face = font(size, weight)
    pitch = round(size * 1.24)
    width = math.ceil(max(face.getlength(line) for line in lines))
    mask = Image.new("L", (max(1, width + 28), len(lines) * pitch + 28))
    draw = ImageDraw.Draw(mask)
    for i, line in enumerate(lines):
        draw.text((14, 14 + i * pitch + pitch // 2), line, font=face, fill=255, anchor="lm",
                  embedded_color=False)
    return mask.filter(ImageFilter.GaussianBlur(blur)) if blur else mask


def label(canvas, lines, x, y, size, weight, opacity=255, blur=0):
    mask = lettering(tuple(lines), size, weight, blur)
    if opacity < 255:
        mask = mask.point([round(i * opacity / 255) for i in range(256)])
    canvas.paste((255, 255, 255), (round(x) - 14, round(y) - 14), mask)


def titles(frame, title, artist, x, y, width, size):
    face = font(size, 740)
    while size > 26 and face.getlength(title) > width * 1.85:
        size -= 2
        face = font(size, 740)
    rows = wrap(title, face, width)
    label(frame, rows, x, y, size, 740)
    if artist.strip():
        label(frame, wrap(artist, font(round(size * .53), 500), width),
              x, y + len(rows) * round(size * 1.24) + 16, round(size * .53), 500, 205)


def artwork(cover, title, artist):
    with Image.open(cover) as im:
        art = ImageOps.exif_transpose(im).convert("RGBA")
    matte = Image.new("RGB", art.size, (43, 45, 54))
    matte.paste(art, mask=art.getchannel("A"))
    # A portrait keeps its full height; blend its left edge into a soft extension.
    intro = ImageOps.fit(matte, SIZE).filter(ImageFilter.GaussianBlur(65))
    panel_w = min(W, max(1, round(H * matte.width / matte.height)))
    panel = ImageOps.fit(matte, (panel_w, H), method=RESAMPLE)
    alpha = np.clip(np.arange(panel_w) / min(180, panel_w), 0, 1) if panel_w < W else np.ones(W)
    alpha = Image.fromarray(np.uint8(alpha[None, :] * 255)).resize(panel.size)
    intro.paste(panel, (W - panel_w, 0), alpha)
    shade = (0.78 * (1 - np.linspace(0, 1, 384)) ** 1.3)[None, :]
    shade = shade + 0.18 * np.linspace(0, 1, 216)[:, None] ** 2
    intro.paste((15, 16, 20), (0, 0), Image.fromarray(np.uint8(shade * 255)).resize(SIZE))
    titles(intro, title, artist, 132, 775, 1310, 86)

    # Enlarge the low-frequency colors of the actual cover for the playback page.
    palette = ImageOps.fit(matte, (144, 86)).filter(ImageFilter.GaussianBlur(15))
    palette = Image.blend(palette, Image.new("RGB", palette.size, (27, 28, 36)), .57)
    background = palette.resize((W + 120, H + 80), Image.Resampling.BICUBIC)
    card = ImageOps.fit(matte, (548, 548), method=RESAMPLE)
    rounded = Image.new("L", card.size)
    ImageDraw.Draw(rounded).rounded_rectangle((0, 0, 547, 547), radius=23, fill=255)
    shadow = Image.new("L", (640, 640))
    ImageDraw.Draw(shadow).rounded_rectangle((44, 49, 592, 597), radius=25, fill=85)
    shadow = shadow.filter(ImageFilter.GaussianBlur(20))
    return intro, background, card, rounded, shadow


def cues(lines):
    merged = {}
    for t, text in lines:
        if text:
            if text not in merged.setdefault(t, []):
                merged[t].append(text)
        else:
            merged.setdefault(t, [])
    result = []
    if min(merged) > 0:
        result.append((0.0, ""))
    for t, words in sorted(merged.items()):
        if result and result[-1][1] and t - result[-1][0] > 12:
            result.append((result[-1][0] + 5, ""))
        result.append((t, "  /  ".join(words)))
    return result


def envelope(samples):
    # Five frequency bands provide a small meter reacting to the original audio.
    hop = 320
    padded = np.pad(samples, (0, 1024))
    windows = np.lib.stride_tricks.sliding_window_view(padded, 1024)[::hop]
    pieces = []
    for i in range(0, len(windows), 1024):
        spectrum = np.abs(np.fft.rfft(windows[i:i+1024] * np.hanning(1024)))
        bands = [(3, 11), (11, 27), (27, 65), (65, 150), (150, 385)]
        pieces.append(np.stack([spectrum[:, a:b].mean(axis=1) for a, b in bands], axis=1))
    power = np.log1p(np.concatenate(pieces))
    return np.clip(power / np.maximum(.1, np.percentile(power, 95, axis=0)), 0, 1)


def render(ffmpeg, audio, cover, samples, lines, title, artist, output):
    intro, bg, card, rounded, shadow = artwork(cover, title, artist)
    timeline = cues(lines)
    times = [t for t, _ in timeline]
    rows = [wrap(text, font(68, 740), 940) if text else [] for _, text in timeline]
    heights = [max(1, len(row)) * 84 for row in rows]
    positions = [0]
    for height in heights[:-1]:
        positions.append(positions[-1] + height + 38)
    meter = envelope(samples)
    duration = len(samples) / 16000
    first = next(t for t, words in timeline if words)
    intro_end = min(7.74, first, duration * .55)
    transition = min(1.20, intro_end)
    # Compose shadow on the moving background separately to keep its transparency.
    static = Image.new("RGBA", (660, 910))
    static.paste(card, (46, 44), rounded)
    titles(static, title, artist, 46, 618, 548, 53)
    text_rows = wrap(title, font(53, 740), 548)
    meter_y = min(1035, 139 + 618 + len(text_rows) * 66 + 35)
    command = [ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f",
               "rawvideo", "-pixel_format", "rgb24", "-video_size", f"{W}x{H}",
               "-framerate", str(FPS), "-i", "-", "-i", str(audio), "-map", "0:v:0",
               "-map", "1:a:0", "-map_metadata", "-1", "-metadata", f"title={title}",
               "-metadata", f"artist={artist}", "-c:v", "libx264", "-preset", "veryfast",
               "-threads", str(min(8, os.cpu_count() or 1)), "-crf", "18", "-pix_fmt", "yuv420p",
               "-c:a", "aac", "-b:a", "320k", "-movflags", "+faststart", str(output)]
    print(f"正在生成 1080p60 视频（{duration:.1f} 秒）…", flush=True)
    process = subprocess.Popen(command, stdin=subprocess.PIPE)
    try:
        for n in range(math.ceil(duration * FPS)):
            t = n / FPS
            if t < intro_end - transition:
                frame = intro
            else:
                left = round(60 + 53 * math.sin(t * .083))
                top = round(40 + 35 * math.cos(t * .067))
                frame = bg.crop((left, top, left + W, top + H))
                frame.paste((0, 0, 0), (121, 144), shadow)
                frame.paste(static, (121, 139), static)
                draw = ImageDraw.Draw(frame)
                for bar, value in enumerate(meter[min(int(t * 50), len(meter) - 1)]):
                    h = 5 + round(19 * value)
                    x = 677 + bar * 7
                    draw.rounded_rectangle((x, meter_y - h // 2, x + 4, meter_y + h // 2),
                                           radius=2, fill=(211, 213, 216))
                active = max(0, bisect.bisect_right(times, t) - 1)
                prev = max(0, active - 1)
                interval = times[active+1] - times[active] if active+1 < len(times) else 1
                progress = ease((t - times[active]) / min(.42, interval))
                scroll = (1-progress) * positions[prev] + progress * positions[active]
                for idx in range(max(0, active-6), min(len(rows), active+7)):
                    y = 456 + positions[idx] - scroll
                    if y < -heights[idx] or y > H:
                        continue
                    distance = abs(idx - (prev + (active-prev) * progress))
                    opacity = round(245 * max(.11, 1 / (1 + 1.3 * distance)))
                    opacity = round(opacity * max(0, 1 - (abs(y-456) / 620) ** 2))
                    if rows[idx]:
                        blur = round(min(5, distance * 1.35))
                        size = 68 - round(min(4, distance * 1.75))
                        label(frame, rows[idx], 860, y, size, 740, opacity, blur)
                    else:
                        for dot in range(3):
                            x = 860 + 28 * dot
                            pulse = (.72 + .28 * math.sin(t * 3 - dot * .8)) * opacity / 255
                            under = frame.getpixel((x, max(0, min(H-1, round(y+42)))))
                            color = tuple(round(a + (255-a) * pulse) for a in under)
                            draw.ellipse((x, y+32, x+18, y+50), fill=color)
                if t < intro_end:
                    frame = Image.blend(intro, frame, ease((t-intro_end+transition)/transition))
            process.stdin.write(frame.tobytes())
            if n and n % (FPS * 20) == 0:
                print(f"  {t:.0f} / {duration:.0f} 秒", flush=True)
        process.stdin.close()
        if process.wait():
            raise RuntimeError("FFmpeg 编码失败。")
    finally:
        if process.poll() is None:
            process.kill()
        process.wait()
        process.stdin.close()
