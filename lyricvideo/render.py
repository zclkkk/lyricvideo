"""Typeset bilingual lyrics and render the cover-to-player transition."""

import bisect
import math
import os
import re
import subprocess
from functools import lru_cache
from itertools import pairwise
from pathlib import Path

import cairo as C
import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont

from .scene import Artwork, H, W, ease, mask, mix, rounded, sat

FPS = 60
ASSETS = Path(__file__).with_name("assets")
cn = ASSETS / "HarmonyOS_SansSC_Bold.ttf"
cmed = ASSETS / "HarmonyOS_SansSC_Medium.ttf"
latin = ASSETS / "InterVariable.ttf"
CJK = re.compile(r"[㐀-鿿぀-ヿ가-힣]")


@lru_cache(64)
def font(path, size, weight):
    f = ImageFont.truetype(str(path), size)
    if path == latin:
        f.set_variation_by_axes([32, weight])
    return f


class Text:
    def __init__(self, lines, face, size, weight, leading=90):
        f = font(face, size, weight)
        self.width = math.ceil(max(f.getlength(s) for s in lines))
        self.height = size + leading * (len(lines) - 1)
        m = Image.new("L", (self.width + 44, self.height + 48))
        draw = ImageDraw.Draw(m)
        for k, s in enumerate(lines):
            draw.text(
                (18, 18 + size * (0.79 if face == latin else 0.86) + leading * k),
                s,
                font=f,
                fill=255,
                anchor="ls",
            )
        self.base = m
        self.masks = {0: mask(m)}

    def paint(self, c, x, y, z=1, lvl=0):
        if lvl not in self.masks:
            self.masks[lvl] = mask(
                self.base.filter(
                    ImageFilter.GaussianBlur([0, 0.6, 1.2, 2.0, 3.0, 4.3, 5.4][lvl])
                )
            )
        c.save()
        c.translate(x, y)
        c.scale(z, z)
        c.mask_surface(self.masks[lvl], -18, -18)
        c.restore()


def spacing(s):
    s = re.sub(r"([A-Za-z0-9])(?=[\u3400-\u9fff])", r"\1 ", s)
    return re.sub(r"([\u3400-\u9fff])(?=[A-Za-z0-9])", r"\1 ", s)


def make_caption(s):
    s = spacing(s)
    face = cn if CJK.search(s) else latin
    size = 78 if face == cn else 80
    width = 945
    for pt in range(size, size - 9, -1):
        if font(face, pt, 725).getlength(s) <= width:
            return Text([s], face, pt, 725)
    f = font(face, size, 725)
    # Balance ordinary two-line captions, respecting whole Latin words.
    breaks = [
        j
        for j in range(1, len(s))
        if not (
            s[j - 1].isascii()
            and s[j].isascii()
            and not (s[j - 1].isspace() or s[j].isspace())
        )
    ]
    candidates = []
    for j in breaks:
        a, b = s[:j].strip(), s[j:].strip()
        if a and b:
            aw, bw = f.getlength(a), f.getlength(b)
            if max(aw, bw) <= width:
                candidates.append((abs(aw - bw), a, b))
    if candidates:
        _, a, b = min(candidates)
        return Text([a, b], face, size, 725)
    # Arbitrarily long lines and unbroken identifiers still fit the lyric column.
    rows = []
    while s:
        lo, hi = 1, len(s)
        while lo < hi:
            mid = (lo + hi + 1) // 2
            if f.getlength(s[:mid]) <= width:
                lo = mid
            else:
                hi = mid - 1
        cut = lo
        if cut < len(s) and s[cut - 1].isascii() and s[cut].isascii():
            space = s.rfind(" ", 0, cut + 1)
            if space > 0:
                cut = space
        rows.append(s[:cut].strip())
        s = s[cut:].lstrip()
    return Text(rows, face, size, 725)


def cues(lines):
    by_time = {}
    for t, words in lines:
        group = by_time.setdefault(t, [])
        if words and words not in group:
            group.append(words)
    result = []
    for t, texts in sorted(by_time.items()):
        if result and result[-1][1] and t - result[-1][0] > 12:
            result.append((result[-1][0] + 5, ""))
        result.append((t, "  /  ".join(texts)))
    return result


def meter_bands(ffmpeg, audio):
    bands = []
    for hz in (130, 320, 760, 1750, 4000):
        filt = f"aformat=channel_layouts=mono,bandpass=f={hz}:t=o:w=1.2,aresample=12000"
        raw = subprocess.check_output(
            [
                ffmpeg,
                "-nostdin",
                "-v",
                "error",
                "-i",
                str(audio),
                "-map",
                "0:a:0",
                "-af",
                filt,
                "-f",
                "f32le",
                "-",
            ]
        )
        samples = np.frombuffer(raw, dtype="<f4")
        samples = np.pad(samples, (0, (-len(samples)) % 200))
        rms = np.sqrt(np.mean(samples.reshape(-1, 200) ** 2, axis=1))
        levels = np.minimum(1, (rms / max(np.percentile(rms, 97), 1e-8)) ** 0.78)
        last = 0.0
        for i, v in enumerate(levels):
            last += (0.42 if v > last else 0.13) * (v - last)
            levels[i] = last
        bands.append(levels)
    return bands


def frames(cover, lines, title, performer, duration, bars):
    artwork = Artwork(cover)
    track = Text(
        [title.replace("'", "’")], cn if CJK.search(title) else latin, 100, 735
    )
    artist = Text([performer], cmed if CJK.search(performer) else latin, 46, 500)
    items = cues(lines)
    times = [-10.0] + [t for t, words in items]
    words = [None] + [make_caption(words) if words else None for t, words in items]
    heights = [node.height if node else 48 for node in words]
    centers = [0.0]
    for a, b in pairwise(heights):
        centers.append(centers[-1] + (a + b) / 2 + 49)
    first = next(t for t, words in items if words)
    intro_end = min(7.74, first, duration * 0.55)
    intro_start = max(0, intro_end - 1.2)

    def scroll(t, delay):
        k = max(0, bisect.bisect_right(times, t + 0.11 - delay) - 1)
        if not k:
            return centers[0]
        tspan = (
            min(0.70, 0.85 * (times[k + 1] - times[k])) if k + 1 < len(times) else 0.7
        )
        u = sat((t - (times[k] - 0.11 + delay)) / tspan)
        return mix(centers[k - 1], centers[k], 1 - (1 - u) ** 4 * (1 + 4 * u))

    for i in range(math.ceil(duration * FPS)):
        t = i / FPS
        u = ease(intro_start, intro_end, t) if intro_end > 0 else 1.0
        im = C.ImageSurface(C.FORMAT_RGB24, W, H)
        c = C.Context(im)
        x = 167 * u
        y = 183 * u
        w = mix(W, 548, u)
        h = mix(H, 548, u)
        artwork.paint(c, t, u, x, y, w, h)
        inside = (0.76 + 0.24 * ease(0, 0.28, t)) * (1 - ease(0.025, 0.6, u))
        if inside:
            c.set_source_rgba(1, 1, 1, 0.99 * inside)
            track.paint(
                c,
                x + 133 * w / W,
                y + 804 * h / H,
                min(mix(0.91, 0.55, u), w * 0.88 / max(track.width, 1)),
            )
            c.set_source_rgba(0.98, 0.98, 1, 0.9 * inside)
            artist.paint(
                c,
                x + 135 * w / W,
                y + 930 * h / H,
                min(mix(0.93, 0.58, u), w * 0.88 / max(artist.width, 1)),
            )
        below = ease(0.44, 0.90, u)
        if below:
            c.set_source_rgba(1, 1, 1, 0.99 * below)
            track.paint(c, x, y + h + 39, min(0.56, 548 / max(1, track.width)))
            c.set_source_rgba(0.97, 0.97, 1, 0.78 * below)
            artist.paint(c, x + 2, y + h + 115, min(0.72, 490 / max(artist.width, 1)))
        vis = ease(0.85, 0.98, u)
        if vis:
            n = max(0, bisect.bisect_right(times, t) - 1)
            xx = 859 + 42 * (1 - vis)
            for k in range(max(0, n - 6), min(len(words), n + 7)):
                node = words[k]
                he = heights[k]
                mid = 497 + centers[k] - scroll(t, min(0.055, 0.013 * abs(k - n)))
                if mid + he / 2 < 64 or mid - he / 2 > 1004:
                    continue
                active = 1 if k == 0 else ease(times[k] - 0.09, times[k] + 0.17, t)
                if k + 1 < len(times):
                    active *= 1 - ease(times[k + 1] - 0.13, times[k + 1] + 0.23, t)
                if node is None:
                    if active > 0.001:
                        for j in range(3):
                            z = (1 + math.cos(t * 3.25 - j * 0.75)) * 0.5
                            c.arc(xx + 11 + j * 32, mid, 9 + 2 * z, 0, math.tau)
                            c.set_source_rgba(1, 1, 1, vis * active * (0.46 + 0.4 * z))
                            c.fill()
                    continue
                dist = abs(mid - 497)
                alpha = mix(max(0.26, 0.54 - 0.00036 * dist), 1, active) * vis
                if n == 0:
                    alpha *= 0.55 + 0.45 * ease(9.88, 10.19, t)
                scale = mix(0.966, 1, active)
                lvl = round(min(1, (1 - active) * (0.44 + dist / 1100)) * 6)
                g = C.LinearGradient(0, 0, 0, H)
                for yy, strength in (
                    (0, 0),
                    (76, 0),
                    (186, 0.4),
                    (310, 0.95),
                    (400, 1),
                    (650, 1),
                    (844, 0.82),
                    (956, 0.22),
                    (1002, 0),
                    (1080, 0),
                ):
                    g.add_color_stop_rgba(yy / H, 1, 1, 1, alpha * strength)
                c.set_source(g)
                node.paint(c, xx, mid - he * scale / 2, scale, lvl)
            for j, b in enumerate(bars):
                bh = 4 + 23 * b[min(i, len(b) - 1)]
                rounded(c, x + w - 36 + j * 7, y + h + 130 - bh / 2, 4, bh, 2)
                c.set_source_rgba(0.96, 0.96, 1, 0.68 * vis)
                c.fill()

        yield im


def render(ffmpeg, audio, cover, samples, lines, title, artist, output):
    duration = len(samples) / 16000
    bars = meter_bands(ffmpeg, audio)
    print(f"正在生成 1080p60 视频（{duration:.1f} 秒）…", flush=True)
    command = [
        ffmpeg,
        "-nostdin",
        "-v",
        "error",
        "-y",
        "-f",
        "rawvideo",
        "-pixel_format",
        "bgr0",
        "-s",
        "1920x1080",
        "-framerate",
        "60",
        "-i",
        "pipe:0",
        "-i",
        str(audio),
        "-map",
        "0:v",
        "-map",
        "1:a:0",
        "-vf",
        "scale=in_range=full:out_range=tv:out_color_matrix=bt709,format=yuv420p",
        "-c:v",
        "libx264",
        "-threads:v",
        str(min(8, os.cpu_count() or 1)),
        "-preset",
        "veryfast",
        "-crf",
        "17",
        "-x264-params",
        "aq-mode=3",
        "-colorspace",
        "bt709",
        "-color_trc",
        "bt709",
        "-color_primaries",
        "bt709",
        "-color_range",
        "tv",
        "-c:a",
        "aac",
        "-b:a",
        "320k",
        "-map_metadata",
        "-1",
        "-metadata",
        f"title={title}",
        "-metadata",
        f"artist={artist}",
        "-movflags",
        "+faststart",
        str(output),
    ]
    proc = subprocess.Popen(command, stdin=subprocess.PIPE)
    try:
        for i, image in enumerate(frames(cover, lines, title, artist, duration, bars)):
            proc.stdin.write(image.get_data())
            if i and i % (FPS * 20) == 0:
                print(f"  {i // FPS} / {duration:.0f} 秒", flush=True)
        proc.stdin.close()
        if proc.wait():
            raise RuntimeError("FFmpeg 编码失败。")
    finally:
        if proc.poll() is None:
            proc.kill()
        proc.wait()
        proc.stdin.close()
