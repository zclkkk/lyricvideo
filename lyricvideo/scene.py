"""Cover artwork, animated color field and Cairo drawing primitives."""

import math
import random
from functools import lru_cache

import cairo as C
import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageOps, ImageStat

W, H = 1920, 1080


def sat(x):
    return min(1, max(0, x))


def ease(a, b, t):
    v = sat((t - a) / (b - a))
    return v * v * v * (v * (v * 6 - 15) + 10)


def mix(a, b, x):
    return a + (b - a) * x


def surf(img):
    return C.ImageSurface.create_for_data(
        bytearray(img.convert("RGBA").tobytes("raw", "BGRa")),
        C.FORMAT_ARGB32,
        *img.size,
    )


def mask(im):
    stride = C.ImageSurface.format_stride_for_width(C.FORMAT_A8, im.width)
    return C.ImageSurface.create_for_data(
        bytearray(im.tobytes("raw", "L", stride)), C.FORMAT_A8, *im.size, stride
    )


def rounded(c, x, y, w, h, r):
    c.new_sub_path()
    if r < 0.002:
        c.rectangle(x, y, w, h)
        return
    for cx, cy, a in (
        (x + w - r, y + r, -90),
        (x + w - r, y + h - r, 0),
        (x + r, y + h - r, 90),
        (x + r, y + r, 180),
    ):
        c.arc(cx, cy, r, math.radians(a), math.radians(a + 90))
    c.close_path()


def place(c, img, x, y, w, h):
    c.save()
    c.translate(x, y)
    c.scale(w / img.get_width(), h / img.get_height())
    c.set_source_surface(img)
    p = c.get_source()
    p.set_filter(C.FILTER_BILINEAR)
    p.set_extend(C.EXTEND_PAD)
    c.rectangle(0, 0, img.get_width(), img.get_height())
    c.fill()
    c.restore()


def portrait_plate(image):
    # Keep the top square of the portrait anchored on the right throughout the move.
    side = image.width
    square = image.crop((0, 0, side, side))
    extension_width = max(1, round(side * 16 / 9) - side)
    strip = square.crop((0, 0, min(175, side), side)).transpose(
        Image.Transpose.FLIP_LEFT_RIGHT
    )
    spread = strip.resize((extension_width, side), Image.Resampling.BICUBIC).filter(
        ImageFilter.GaussianBlur(65)
    )
    edge = (
        square.crop((0, 0, min(130, side), side))
        .resize((1, side))
        .filter(ImageFilter.GaussianBlur(42))
    )
    weight = (
        0.35
        + 0.4 * np.arange(extension_width, dtype="f")[None, :, None] / extension_width
    )
    extension = np.asarray(edge) * (1 - weight) + np.asarray(spread) * weight
    pixels = np.asarray(square, dtype=np.float32)
    seam = min(112, extension_width)
    for i in range(seam):
        f = (i + 1) / seam
        col = pixels[:, : 1 + round(52 * (1 - f)), :].mean(axis=1)
        strip = Image.fromarray(np.uint8(np.rint(col))[:, None, :]).filter(
            ImageFilter.GaussianBlur(22 * (1 - f))
        )
        blend = f * f * (3 - 2 * f)
        extension[:, extension_width - seam + i, :] = (1 - blend) * extension[
            :, extension_width - seam + i, :
        ] + blend * np.asarray(strip)[:, 0, :]
    wide = Image.new("RGB", (side + extension_width, side))
    wide.paste(Image.fromarray(extension.clip(0, 255).astype("uint8")))
    wide.paste(square, (extension_width, 0))
    return wide


def background_frames(image, portrait):
    def avg(x, y):
        ix = int(x * image.width)
        iy = int(y * image.height)
        return np.asarray(
            ImageStat.Stat(
                image.crop(
                    (
                        max(0, ix - 13),
                        max(0, iy - 13),
                        min(image.width, ix + 13),
                        min(image.height, iy + 13),
                    )
                )
            ).mean
        )

    if portrait:
        palette = np.array(
            [
                avg(0.71, 0.46) * 0.60 + [4, 5, 10],
                avg(0.81, 0.05) * 0.72 + [8, -2, -6],
                avg(0.62, 0.23) * 0.55 + [2, 3, 12],
                avg(0.46, 0.47) * 0.42 + [4, 6, 8],
                avg(0.70, 0.45) * 0.42 + [5, 5, 6],
                avg(0.22, 0.17) * 0.70 + [11, 10, 6],
                avg(0.40, 0.24) * 0.38 + [0, 0, 5],
            ]
        ).clip(0, 255)
    else:
        palette = np.array(
            [
                avg(0.17, 0.68) * 0.55 + [-5, -1, 9],
                avg(0.98, 0.80) * 0.61 + [2, -6, 0],
                avg(0.65, 0.23) * 0.55 + [-6, -4, 2],
                avg(0.61, 0.45) * 0.40 + [-2, 0, 1],
                avg(0.61, 0.45) * 0.53 + [-1, 0, 8],
                avg(0.65, 0.23) * 0.64 + [-3, -2, 5],
                avg(0.17, 0.68) * 0.34 + [-4, 0, 7],
            ]
        ).clip(0, 255)
    Y, X = np.mgrid[0:144, 0:256].astype(np.float32)
    X = (X + 0.5) / 256
    Y = (Y + 0.5) / 144

    @lru_cache(4)
    def bg(k):
        p = k * 0.021
        s = math.sin
        co = math.cos
        ax = [
            0.13 + 0.23 * s(p * 0.72),
            0.32 + 0.34 * s(p * 0.93 + 0.2),
            0.96 + 0.19 * co(p * 0.68),
            0.56 + 0.25 * s(p * 0.75 + 2),
            0.88 + 0.20 * s(p * 0.76 - 1),
            -0.14 + 0.22 * co(p * 0.82),
            0.48 + 0.22 * co(p * 0.8 + 1),
        ]
        ay = [
            0.79 + 0.24 * co(p * 0.8),
            -0.06 + 0.25 * co(p * 0.73),
            0.08 + 0.23 * s(p * 0.86),
            0.90 + 0.22 * co(p * 0.89),
            0.65 + 0.25 * co(p * 0.75 + 1),
            0.32 + 0.22 * s(p * 0.64),
            0.33 + 0.2 * s(p * 0.8 + 1),
        ]
        u = (
            X
            + 0.13 * np.sin(6 * Y + 2 * X + p * 0.88)
            + 0.09 * np.cos(4 * X - 3 * Y + p * 0.8)
        )
        v = (
            Y
            + 0.18 * np.sin(5 * X - 2 * Y - p * 0.7)
            + 0.07 * np.cos(8 * X + 2 * Y + 0.4 * p)
        )
        total = np.full(X.shape, 0.06, np.float32)
        rgb = np.zeros((*X.shape, 3), np.float32) + [1.5, 1.9, 3.3]
        for j, (kx, ky, gain) in enumerate(
            zip(
                [4, 5, 4, 4, 5, 6, 6],
                [2.5, 3.1, 2.5, 3, 2.5, 2.5, 3.5],
                [1.2, 1.55, 1.1, 1.7, 1.6, 1.1, 1.4],
            )
        ):
            w = np.exp(-2.5 * (kx * (u - ax[j]) ** 2 + ky * (v - ay[j]) ** 2)) * gain
            total += w
            rgb += w[:, :, None] * palette[j]
        rgb *= ((1.05 - 0.19 * X - 0.085 * Y) / total)[:, :, None]
        return Image.fromarray(np.uint8(np.rint(rgb).clip(0, 255)))

    return bg


class Artwork:
    def __init__(self, cover):
        with Image.open(cover) as source:
            pixels = ImageOps.exif_transpose(source).convert("RGBA")
        image = Image.new("RGB", pixels.size, (43, 45, 54))
        image.paste(pixels, mask=pixels.getchannel("A"))
        image.thumbnail((2048, 3072), Image.Resampling.LANCZOS)
        self.portrait = image.height > image.width
        self.side = image.width
        self.plate = surf(portrait_plate(image) if self.portrait else image)
        self.bg = background_frames(image, self.portrait)
        rng = random.Random(1204)
        noise = Image.new("RGBA", (160, 160))
        noise.putdata(
            [
                (255, 255, 255, rng.choice((0, 0, 1, 2, 3)))
                if rng.random() < 0.5
                else (0, 0, 0, rng.randrange(5))
                for _ in range(160**2)
            ]
        )
        self.dust = C.SurfacePattern(surf(noise))
        self.dust.set_extend(C.EXTEND_REPEAT)
        m = Image.new("L", (700, 700))
        ImageDraw.Draw(m).rounded_rectangle((80, 72, 620, 612), radius=24, fill=124)
        self.shadow = mask(m.filter(ImageFilter.GaussianBlur(29)))

    def paint(self, c, t, u, x, y, w, h):
        r = 22 * u
        if u > 0:
            k = int(t * 4)
            place(
                c, surf(Image.blend(self.bg(k), self.bg(k + 1), t * 4 - k)), 0, 0, W, H
            )
            c.set_source(self.dust)
            c.paint()
        if u > 0.12:
            c.save()
            c.translate(x - 80, y - 58)
            c.scale(w / 548, h / 548)
            c.set_source_rgba(0.024, 0.037, 0.09, 0.57 * ease(0.12, 0.88, u))
            c.mask_surface(self.shadow)
            c.restore()
        c.save()
        rounded(c, x, y, w, h, r)
        c.clip()

        if self.portrait:
            z = (h / self.side) * (1.0015 + 0.0025 * (math.sin(t * 0.068) + 1) * 0.5)
            ww, hh = self.plate.get_width() * z, self.plate.get_height() * z
            place(c, self.plate, x + w - ww, y - (hh - h) * 0.12, ww, hh)
            if u < 1:
                g = C.LinearGradient(x, 0, x + w, 0)
                for stop, power in [
                    (0, 0.83),
                    (0.27, 0.74),
                    (0.42, 0.57),
                    (0.55, 0.24),
                    (0.66, 0.02),
                    (1, 0),
                ]:
                    g.add_color_stop_rgba(stop, 0.042, 0.052, 0.071, power * (1 - u))
                c.set_source(g)
                c.paint()
        else:
            iw, ih = self.plate.get_width(), self.plate.get_height()
            z = max(w / iw, h / ih) * (
                1.004 + 0.006 * (1 + math.sin(t * 0.067 - 0.92)) * 0.5
            )
            ww, hh = iw * z, ih * z
            place(
                c,
                self.plate,
                x + (w - ww) * (0.57 + 0.009 * math.sin(t * 0.051)),
                y + (h - hh) * (0.18 + 0.014 * math.sin(t * 0.052)),
                ww,
                hh,
            )
            if u < 1:
                g = C.LinearGradient(0, H * 0.36, 0, H)
                g.add_color_stop_rgba(0, 0.04, 0.065, 0.13, 0)
                g.add_color_stop_rgba(1, 0.018, 0.04, 0.09, 0.86 * (1 - u))
                side = C.LinearGradient(x, 0, x + w, 0)
                for pos, alpha in [(0, 1), (0.35, 0.92), (0.69, 0.13), (1, 0.1)]:
                    side.add_color_stop_rgba(pos, 0, 0, 0, alpha)
                c.set_source(g)
                c.mask(side)
        c.restore()
        if u > 0.05:
            rounded(c, x + 0.7, y + 0.7, w - 1.4, h - 1.4, r)
            c.set_line_width(1.15)
            c.set_source_rgba(0.94, 0.96, 1, 0.14 * u)
            c.stroke()
