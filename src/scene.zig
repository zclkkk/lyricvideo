const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

extern fn lv_decode_image_rgba(data: [*]const u8, len: usize, out_w: *c_int, out_h: *c_int) ?[*]u8;
extern fn lv_free_image(pixels: [*]u8) void;

pub const W: u32 = 1920;
pub const H: u32 = 1080;
pub const BG_W: usize = 256;
pub const BG_H: usize = 144;

pub inline fn sat(x: f32) f32 {
    return std.math.clamp(x, 0.0, 1.0);
}

pub inline fn ease(a: f32, b: f32, t: f32) f32 {
    if (b <= a) return if (t >= b) 1.0 else 0.0;
    const v = sat((t - a) / (b - a));
    return v * v * v * (v * (v * 6.0 - 15.0) + 10.0);
}

pub inline fn mix(a: f32, b: f32, x: f32) f32 {
    return a + (b - a) * x;
}

pub const RgbImage = struct {
    w: u32,
    h: u32,
    /// Interleaved RGB `u8` (`w * h * 3`)
    pixels: []u8,

    pub fn deinit(self: *RgbImage, gpa: Allocator) void {
        gpa.free(self.pixels);
    }
};

/// Parses JPEG APP1 EXIF Orientation tag (1..8) if present; returns 1 otherwise.
fn parseJpegExifOrientation(data: []const u8) u8 {
    if (data.len < 12 or data[0] != 0xFF or data[1] != 0xD8) return 1;
    var pos: usize = 2;
    while (pos + 4 <= data.len and data[pos] == 0xFF) {
        const marker = data[pos + 1];
        if (marker == 0xDA or marker == 0xD9) break;
        if (marker == 0xFF) {
            pos += 1;
            continue;
        }
        const seg_len = std.mem.readInt(u16, data[pos + 2 ..][0..2], .big);
        if (seg_len < 2 or pos + 2 + seg_len > data.len) break;
        if (marker == 0xE1 and seg_len >= 14) {
            const payload = data[pos + 4 .. pos + 2 + seg_len];
            if (std.mem.startsWith(u8, payload, "Exif\x00\x00")) {
                const tiff = payload[6..];
                if (tiff.len >= 8) {
                    const le = if (tiff[0] == 'I' and tiff[1] == 'I')
                        true
                    else if (tiff[0] == 'M' and tiff[1] == 'M')
                        false
                    else
                        return 1;
                    const r16 = struct {
                        fn call(b: []const u8, o: usize, is_le: bool) u16 {
                            return if (is_le) std.mem.readInt(u16, b[o..][0..2], .little) else std.mem.readInt(u16, b[o..][0..2], .big);
                        }
                    }.call;
                    const r32 = struct {
                        fn call(b: []const u8, o: usize, is_le: bool) u32 {
                            return if (is_le) std.mem.readInt(u32, b[o..][0..4], .little) else std.mem.readInt(u32, b[o..][0..4], .big);
                        }
                    }.call;
                    const ifd_off: usize = r32(tiff, 4, le);
                    if (ifd_off + 2 <= tiff.len) {
                        const count: usize = r16(tiff, ifd_off, le);
                        for (0..count) |e| {
                            const eo = ifd_off + 2 + e * 12;
                            if (eo + 12 > tiff.len) break;
                            const tag = r16(tiff, eo, le);
                            if (tag == 0x0112) {
                                const val = r16(tiff, eo + 8, le);
                                if (val >= 1 and val <= 8) return @intCast(val);
                                return 1;
                            }
                        }
                    }
                }
            }
        }
        pos += 2 + seg_len;
    }
    return 1;
}

fn applyOrientationRgb(gpa: Allocator, img: RgbImage, orient: u8) !RgbImage {
    if (orient <= 1 or orient > 8) return img;
    const swap_wh = orient >= 5;
    const nw = if (swap_wh) img.h else img.w;
    const nh = if (swap_wh) img.w else img.h;
    const out = try gpa.alloc(u8, @as(usize, nw) * @as(usize, nh) * 3);

    for (0..nh) |ny| {
        for (0..nw) |nx| {
            var sx: usize = nx;
            var sy: usize = ny;
            switch (orient) {
                2 => {
                    sx = img.w - 1 - nx;
                    sy = ny;
                },
                3 => {
                    sx = img.w - 1 - nx;
                    sy = img.h - 1 - ny;
                },
                4 => {
                    sx = nx;
                    sy = img.h - 1 - ny;
                },
                5 => {
                    sx = ny;
                    sy = nx;
                },
                6 => {
                    sx = ny;
                    sy = img.h - 1 - nx;
                },
                7 => {
                    sx = img.w - 1 - ny;
                    sy = img.h - 1 - nx;
                },
                8 => {
                    sx = img.w - 1 - ny;
                    sy = nx;
                },
                else => {},
            }
            const s_off = (sy * @as(usize, img.w) + sx) * 3;
            const d_off = (ny * @as(usize, nw) + nx) * 3;
            @memcpy(out[d_off .. d_off + 3], img.pixels[s_off .. s_off + 3]);
        }
    }
    gpa.free(img.pixels);
    return .{ .w = nw, .h = nh, .pixels = out };
}

fn resizeRgbBilinear(gpa: Allocator, src: RgbImage, dst_w: u32, dst_h: u32) !RgbImage {
    const out = try gpa.alloc(u8, @as(usize, dst_w) * @as(usize, dst_h) * 3);
    const scale_x = @as(f32, @floatFromInt(src.w)) / @as(f32, @floatFromInt(dst_w));
    const scale_y = @as(f32, @floatFromInt(src.h)) / @as(f32, @floatFromInt(dst_h));
    const max_sx: i32 = @as(i32, @intCast(src.w)) - 1;
    const max_sy: i32 = @as(i32, @intCast(src.h)) - 1;

    for (0..dst_h) |dy| {
        const fy = (@as(f32, @floatFromInt(dy)) + 0.5) * scale_y - 0.5;
        const iy0: i32 = @intFromFloat(@floor(fy));
        const ty = fy - @floor(fy);
        const sy0: usize = @intCast(std.math.clamp(iy0, 0, max_sy));
        const sy1: usize = @intCast(std.math.clamp(iy0 + 1, 0, max_sy));

        for (0..dst_w) |dx| {
            const fx = (@as(f32, @floatFromInt(dx)) + 0.5) * scale_x - 0.5;
            const ix0: i32 = @intFromFloat(@floor(fx));
            const tx = fx - @floor(fx);
            const sx0: usize = @intCast(std.math.clamp(ix0, 0, max_sx));
            const sx1: usize = @intCast(std.math.clamp(ix0 + 1, 0, max_sx));

            const p00 = (sy0 * @as(usize, src.w) + sx0) * 3;
            const p10 = (sy0 * @as(usize, src.w) + sx1) * 3;
            const p01 = (sy1 * @as(usize, src.w) + sx0) * 3;
            const p11 = (sy1 * @as(usize, src.w) + sx1) * 3;
            const d_off = (dy * @as(usize, dst_w) + dx) * 3;

            inline for (0..3) |c| {
                const v0 = mix(@floatFromInt(src.pixels[p00 + c]), @floatFromInt(src.pixels[p10 + c]), tx);
                const v1 = mix(@floatFromInt(src.pixels[p01 + c]), @floatFromInt(src.pixels[p11 + c]), tx);
                out[d_off + c] = @intFromFloat(std.math.clamp(@round(mix(v0, v1, ty)), 0.0, 255.0));
            }
        }
    }
    return .{ .w = dst_w, .h = dst_h, .pixels = out };
}

/// Fast 3-pass sliding box approximation of large-sigma 2D Gaussian blur on float RGB `(w, h, 3)`.
fn blurFloatRgb3Pass(gpa: Allocator, data: []f32, w: usize, h: usize, sigma: f32) !void {
    if (sigma < 0.5 or w == 0 or h == 0) return;
    const tmp = try gpa.alloc(f32, w * h * 3);
    defer gpa.free(tmp);

    const w_ideal = @sqrt((12.0 * sigma * sigma) / 3.0 + 1.0);
    var rad: isize = @intFromFloat(@floor((w_ideal - 1.0) * 0.5));
    if (rad < 1) rad = 1;
    const inv_k: f32 = 1.0 / @as(f32, @floatFromInt(2 * rad + 1));

    const wi: isize = @intCast(w);
    const hi: isize = @intCast(h);

    for (0..3) |_| {
        // Horizontal sliding window
        for (0..h) |y| {
            const row = y * w * 3;
            var acc = [3]f32{ 0, 0, 0 };
            var k: isize = -rad;
            while (k <= rad) : (k += 1) {
                const sx: usize = @intCast(std.math.clamp(k, 0, wi - 1));
                inline for (0..3) |c| acc[c] += data[row + sx * 3 + c];
            }
            for (0..w) |x| {
                inline for (0..3) |c| tmp[row + x * 3 + c] = acc[c] * inv_k;
                const x_rem: usize = @intCast(std.math.clamp(@as(isize, @intCast(x)) - rad, 0, wi - 1));
                const x_add: usize = @intCast(std.math.clamp(@as(isize, @intCast(x)) + rad + 1, 0, wi - 1));
                inline for (0..3) |c| acc[c] += data[row + x_add * 3 + c] - data[row + x_rem * 3 + c];
            }
        }
        // Vertical sliding window
        for (0..w) |x| {
            var acc = [3]f32{ 0, 0, 0 };
            var k: isize = -rad;
            while (k <= rad) : (k += 1) {
                const sy: usize = @intCast(std.math.clamp(k, 0, hi - 1));
                inline for (0..3) |c| acc[c] += tmp[(sy * w + x) * 3 + c];
            }
            for (0..h) |y| {
                inline for (0..3) |c| data[(y * w + x) * 3 + c] = acc[c] * inv_k;
                const y_rem: usize = @intCast(std.math.clamp(@as(isize, @intCast(y)) - rad, 0, hi - 1));
                const y_add: usize = @intCast(std.math.clamp(@as(isize, @intCast(y)) + rad + 1, 0, hi - 1));
                inline for (0..3) |c| acc[c] += tmp[(y_add * w + x) * 3 + c] - tmp[(y_rem * w + x) * 3 + c];
            }
        }
    }
}

/// Builds the wide left-extended seamless plate for portrait covers (`scene.py:portrait_plate`).
fn buildPortraitPlate(gpa: Allocator, image: RgbImage) !RgbImage {
    const side: usize = image.w;
    const ext_w: usize = @max(@as(usize, 1), @as(usize, @intFromFloat(@round(@as(f32, @floatFromInt(side)) * 16.0 / 9.0))) - side);
    const strip_w: usize = @min(@as(usize, 175), side);

    // 1. Flipped left strip resized to (ext_w, side), Gaussian blurred with sigma=65
    var flip_strip = try gpa.alloc(u8, strip_w * side * 3);
    defer gpa.free(flip_strip);
    for (0..side) |y| {
        for (0..strip_w) |x| {
            const s_off = (y * side + (strip_w - 1 - x)) * 3;
            const d_off = (y * strip_w + x) * 3;
            @memcpy(flip_strip[d_off .. d_off + 3], image.pixels[s_off .. s_off + 3]);
        }
    }
    var spread_img = try resizeRgbBilinear(
        gpa,
        .{ .w = @intCast(strip_w), .h = @intCast(side), .pixels = flip_strip },
        @intCast(ext_w),
        @intCast(side),
    );
    defer spread_img.deinit(gpa);

    const spread_f = try gpa.alloc(f32, ext_w * side * 3);
    defer gpa.free(spread_f);
    for (0..spread_f.len) |i| spread_f[i] = @floatFromInt(spread_img.pixels[i]);
    try blurFloatRgb3Pass(gpa, spread_f, ext_w, side, 65.0);

    // 2. 1px vertical edge average of left min(130, side) cols, blurred vertically with sigma=42
    const edge_cols: usize = @min(@as(usize, 130), side);
    const edge_f = try gpa.alloc(f32, side * 3);
    defer gpa.free(edge_f);
    for (0..side) |y| {
        var sum = [3]f32{ 0, 0, 0 };
        for (0..edge_cols) |x| {
            const off = (y * side + x) * 3;
            inline for (0..3) |c| sum[c] += @floatFromInt(image.pixels[off + c]);
        }
        const inv = 1.0 / @as(f32, @floatFromInt(edge_cols));
        inline for (0..3) |c| edge_f[y * 3 + c] = sum[c] * inv;
    }
    try blurFloatRgb3Pass(gpa, edge_f, 1, side, 42.0);

    // 3. Combine edge and spread
    const ext_f = try gpa.alloc(f32, ext_w * side * 3);
    defer gpa.free(ext_f);
    for (0..side) |y| {
        for (0..ext_w) |x| {
            const weight = 0.35 + 0.4 * (@as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(ext_w)));
            const off = (y * ext_w + x) * 3;
            inline for (0..3) |c| {
                ext_f[off + c] = edge_f[y * 3 + c] * (1.0 - weight) + spread_f[off + c] * weight;
            }
        }
    }

    // 4. Seam blend across `min(112, ext_w)` rightmost columns of `ext_f`
    const seam: usize = @min(@as(usize, 112), ext_w);
    const col_f = try gpa.alloc(f32, side * 3);
    defer gpa.free(col_f);
    for (0..seam) |i| {
        const f = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(seam));
        const span_cols: usize = @min(side, 1 + @as(usize, @intFromFloat(@round(52.0 * (1.0 - f)))));
        const inv = 1.0 / @as(f32, @floatFromInt(span_cols));
        for (0..side) |y| {
            var sum = [3]f32{ 0, 0, 0 };
            for (0..span_cols) |x| {
                const off = (y * side + x) * 3;
                inline for (0..3) |c| sum[c] += @floatFromInt(image.pixels[off + c]);
            }
            inline for (0..3) |c| col_f[y * 3 + c] = sum[c] * inv;
        }
        try blurFloatRgb3Pass(gpa, col_f, 1, side, 22.0 * (1.0 - f));
        const blend = f * f * (3.0 - 2.0 * f);
        const dst_x = ext_w - seam + i;
        for (0..side) |y| {
            const off = (y * ext_w + dst_x) * 3;
            inline for (0..3) |c| {
                ext_f[off + c] = (1.0 - blend) * ext_f[off + c] + blend * col_f[y * 3 + c];
            }
        }
    }

    const total_w = ext_w + side;
    const wide = try gpa.alloc(u8, total_w * side * 3);
    for (0..side) |y| {
        for (0..ext_w) |x| {
            const s_off = (y * ext_w + x) * 3;
            const d_off = (y * total_w + x) * 3;
            inline for (0..3) |c| {
                wide[d_off + c] = @intFromFloat(std.math.clamp(@round(ext_f[s_off + c]), 0.0, 255.0));
            }
        }
        const sq_src = y * side * 3;
        const sq_dst = (y * total_w + ext_w) * 3;
        @memcpy(wide[sq_dst .. sq_dst + side * 3], image.pixels[sq_src .. sq_src + side * 3]);
    }

    return .{ .w = @intCast(total_w), .h = @intCast(side), .pixels = wide };
}

fn buildHalfMip(gpa: Allocator, src: RgbImage) !RgbImage {
    const nw = @max(@as(u32, 1), src.w / 2);
    const nh = @max(@as(u32, 1), src.h / 2);
    const out = try gpa.alloc(u8, @as(usize, nw) * @as(usize, nh) * 3);
    for (0..nh) |y| {
        const sy0 = @min(@as(usize, src.h - 1), y * 2);
        const sy1 = @min(@as(usize, src.h - 1), y * 2 + 1);
        for (0..nw) |x| {
            const sx0 = @min(@as(usize, src.w - 1), x * 2);
            const sx1 = @min(@as(usize, src.w - 1), x * 2 + 1);
            const p00 = (sy0 * @as(usize, src.w) + sx0) * 3;
            const p10 = (sy0 * @as(usize, src.w) + sx1) * 3;
            const p01 = (sy1 * @as(usize, src.w) + sx0) * 3;
            const p11 = (sy1 * @as(usize, src.w) + sx1) * 3;
            const d_off = (y * @as(usize, nw) + x) * 3;
            inline for (0..3) |c| {
                const sum: u32 = @as(u32, src.pixels[p00 + c]) + src.pixels[p10 + c] + src.pixels[p01 + c] + src.pixels[p11 + c];
                out[d_off + c] = @intCast((sum + 2) >> 2);
            }
        }
    }
    return .{ .w = nw, .h = nh, .pixels = out };
}

pub const Artwork = struct {
    portrait: bool,
    side: f32,
    plate_mips: [3]RgbImage,
    palette: [7][3]f32,
    /// Signed film grain offset in `[-4.0 .. +3.0]` (160 × 160 tiled)
    grain: [160 * 160]f32,
    /// Pre-baked 700 × 700 rounded drop shadow alpha `[0.0 .. 1.0]`
    shadow: []f32,

    pub fn deinit(self: *Artwork, gpa: Allocator) void {
        for (&self.plate_mips) |*m| m.deinit(gpa);
        gpa.free(self.shadow);
    }

    pub fn load(gpa: Allocator, io: Io, ffmpeg_exe: []const u8, cover_path: []const u8) !Artwork {
        const file = try Io.Dir.cwd().openFile(io, cover_path, .{ .allow_directory = false });
        defer file.close(io);
        const st = try file.stat(io);
        if (st.size == 0 or st.size > 128 * 1024 * 1024) return error.InvalidCover;

        const raw_bytes = try gpa.alloc(u8, @intCast(st.size));
        defer gpa.free(raw_bytes);
        var r_buf: [8192]u8 = undefined;
        var reader = file.reader(io, &r_buf);
        try reader.interface.readSliceAll(raw_bytes);

        const orient = parseJpegExifOrientation(raw_bytes);

        var img: RgbImage = blk: {
            var cw: c_int = 0;
            var ch: c_int = 0;
            if (lv_decode_image_rgba(raw_bytes.ptr, raw_bytes.len, &cw, &ch)) |rgba_ptr| {
                defer lv_free_image(rgba_ptr);
                const w: u32 = @intCast(cw);
                const h: u32 = @intCast(ch);
                const rgb = try gpa.alloc(u8, @as(usize, w) * @as(usize, h) * 3);
                const matte = [3]u32{ 43, 45, 54 };
                for (0..@as(usize, w) * @as(usize, h)) |idx| {
                    const a: u32 = rgba_ptr[idx * 4 + 3];
                    inline for (0..3) |c| {
                        const fg: u32 = rgba_ptr[idx * 4 + c];
                        rgb[idx * 3 + c] = @intCast((fg * a + matte[c] * (255 - a) + 127) / 255);
                    }
                }
                break :blk .{ .w = w, .h = h, .pixels = rgb };
            }

            // Fallback via FFmpeg for WebP / AVIF / TIFF / HEIC covers
            const res = std.process.run(gpa, io, .{
                .argv = &.{
                    ffmpeg_exe, "-nostdin", "-v", "error", "-i", cover_path,
                    "-frames:v", "1", "-f", "image2pipe", "-vcodec", "ppm", "-",
                },
            }) catch return error.InvalidCover;
            defer gpa.free(res.stdout);
            defer gpa.free(res.stderr);
            if (!res.term.success() or res.stdout.len < 16 or !std.mem.startsWith(u8, res.stdout, "P6")) {
                return error.InvalidCover;
            }
            // Parse binary PPM P6 header
            var p: usize = 2;
            const skipWs = struct {
                fn call(b: []const u8, idx: *usize) void {
                    while (idx.* < b.len) {
                        if (b[idx.*] == '#') {
                            while (idx.* < b.len and b[idx.*] != '\n') : (idx.* += 1) {}
                        } else if (b[idx.*] <= ' ') {
                            idx.* += 1;
                        } else break;
                    }
                }
            }.call;
            const readToken = struct {
                fn call(b: []const u8, idx: *usize) []const u8 {
                    skipWs(b, idx);
                    const s = idx.*;
                    while (idx.* < b.len and b[idx.*] > ' ') : (idx.* += 1) {}
                    return b[s..idx.*];
                }
            }.call;
            const pw = std.fmt.parseInt(u32, readToken(res.stdout, &p), 10) catch return error.InvalidCover;
            const ph = std.fmt.parseInt(u32, readToken(res.stdout, &p), 10) catch return error.InvalidCover;
            _ = readToken(res.stdout, &p); // maxval
            if (p < res.stdout.len and res.stdout[p] <= ' ') p += 1;
            const need = @as(usize, pw) * @as(usize, ph) * 3;
            if (p + need > res.stdout.len) return error.InvalidCover;
            break :blk .{ .w = pw, .h = ph, .pixels = try gpa.dupe(u8, res.stdout[p .. p + need]) };
        };

        img = try applyOrientationRgb(gpa, img, orient);

        // Thumbnail within (2048, 3072) preserving aspect ratio
        if (img.w > 2048 or img.h > 3072) {
            const sx = 2048.0 / @as(f32, @floatFromInt(img.w));
            const sy = 3072.0 / @as(f32, @floatFromInt(img.h));
            const sc = @min(sx, sy);
            const nw = @max(@as(u32, 1), @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(img.w)) * sc))));
            const nh = @max(@as(u32, 1), @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(img.h)) * sc))));
            const resized = try resizeRgbBilinear(gpa, img, nw, nh);
            img.deinit(gpa);
            img = resized;
        }
        defer img.deinit(gpa);

        const portrait = img.h > img.w;
        const side_f: f32 = @floatFromInt(img.w);

        // Extract 7-lobe palette from `img` regions (`scene.py:110-149`)
        const sampleAvg = struct {
            fn call(im: RgbImage, rx: f32, ry: f32) [3]f32 {
                const ix: isize = @intFromFloat(rx * @as(f32, @floatFromInt(im.w)));
                const iy: isize = @intFromFloat(ry * @as(f32, @floatFromInt(im.h)));
                const x0: usize = @intCast(@max(@as(isize, 0), ix - 13));
                const y0: usize = @intCast(@max(@as(isize, 0), iy - 13));
                const x1: usize = @intCast(@min(@as(isize, @intCast(im.w)), ix + 13));
                const y1: usize = @intCast(@min(@as(isize, @intCast(im.h)), iy + 13));
                if (x1 <= x0 or y1 <= y0) return .{ 40, 44, 52 };
                var sum = [3]f64{ 0, 0, 0 };
                var cnt: usize = 0;
                for (y0..y1) |y| {
                    for (x0..x1) |x| {
                        const off = (y * @as(usize, im.w) + x) * 3;
                        inline for (0..3) |c| sum[c] += @floatFromInt(im.pixels[off + c]);
                        cnt += 1;
                    }
                }
                const inv = 1.0 / @as(f64, @floatFromInt(cnt));
                return .{ @floatCast(sum[0] * inv), @floatCast(sum[1] * inv), @floatCast(sum[2] * inv) };
            }
        }.call;

        const tune = struct {
            fn call(c: [3]f32, mul: f32, add: [3]f32) [3]f32 {
                return .{
                    std.math.clamp(c[0] * mul + add[0], 0.0, 255.0),
                    std.math.clamp(c[1] * mul + add[1], 0.0, 255.0),
                    std.math.clamp(c[2] * mul + add[2], 0.0, 255.0),
                };
            }
        }.call;

        const palette: [7][3]f32 = if (portrait) .{
            tune(sampleAvg(img, 0.71, 0.46), 0.60, .{ 4, 5, 10 }),
            tune(sampleAvg(img, 0.81, 0.05), 0.72, .{ 8, -2, -6 }),
            tune(sampleAvg(img, 0.62, 0.23), 0.55, .{ 2, 3, 12 }),
            tune(sampleAvg(img, 0.46, 0.47), 0.42, .{ 4, 6, 8 }),
            tune(sampleAvg(img, 0.70, 0.45), 0.42, .{ 5, 5, 6 }),
            tune(sampleAvg(img, 0.22, 0.17), 0.70, .{ 11, 10, 6 }),
            tune(sampleAvg(img, 0.40, 0.24), 0.38, .{ 0, 0, 5 }),
        } else .{
            tune(sampleAvg(img, 0.17, 0.68), 0.55, .{ -5, -1, 9 }),
            tune(sampleAvg(img, 0.98, 0.80), 0.61, .{ 2, -6, 0 }),
            tune(sampleAvg(img, 0.65, 0.23), 0.55, .{ -6, -4, 2 }),
            tune(sampleAvg(img, 0.61, 0.45), 0.40, .{ -2, 0, 1 }),
            tune(sampleAvg(img, 0.61, 0.45), 0.53, .{ -1, 0, 8 }),
            tune(sampleAvg(img, 0.65, 0.23), 0.64, .{ -3, -2, 5 }),
            tune(sampleAvg(img, 0.17, 0.68), 0.34, .{ -4, 0, 7 }),
        };

        const mip0 = if (portrait)
            try buildPortraitPlate(gpa, img)
        else
            RgbImage{ .w = img.w, .h = img.h, .pixels = try gpa.dupe(u8, img.pixels) };
        errdefer gpa.free(mip0.pixels);

        const mip1 = try buildHalfMip(gpa, mip0);
        errdefer gpa.free(mip1.pixels);
        const mip2 = try buildHalfMip(gpa, mip1);
        errdefer gpa.free(mip2.pixels);

        // Deterministic 160x160 subtle film grain (`scene.py:216-225`)
        var grain: [160 * 160]f32 = undefined;
        var prng = std.Random.DefaultPrng.init(1204);
        const rng = prng.random();
        const pos_choices = [5]f32{ 0.0, 0.0, 1.0, 2.0, 3.0 };
        for (0..160 * 160) |idx| {
            if (rng.boolean()) {
                grain[idx] = pos_choices[rng.uintLessThan(usize, 5)];
            } else {
                grain[idx] = -@as(f32, @floatFromInt(rng.uintLessThan(u32, 5)));
            }
        }

        // Pre-bake 700x700 rounded drop shadow (`(80, 72, 620, 612, r=24, fill=124/255)` blurred sigma=29)
        const sh_rgb = try gpa.alloc(f32, 700 * 700 * 3);
        defer gpa.free(sh_rgb);
        for (0..700) |sy| {
            const py = @as(f32, @floatFromInt(sy)) + 0.5;
            for (0..700) |sx| {
                const px = @as(f32, @floatFromInt(sx)) + 0.5;
                const d = sdRoundRect(px, py, 80.0, 72.0, 540.0, 540.0, 24.0);
                const cov = sat(0.5 - d) * (124.0 / 255.0);
                const off = (sy * 700 + sx) * 3;
                sh_rgb[off] = cov;
                sh_rgb[off + 1] = cov;
                sh_rgb[off + 2] = cov;
            }
        }
        try blurFloatRgb3Pass(gpa, sh_rgb, 700, 700, 29.0);
        const shadow = try gpa.alloc(f32, 700 * 700);
        for (0..700 * 700) |idx| shadow[idx] = std.math.clamp(sh_rgb[idx * 3], 0.0, 1.0);

        return .{
            .portrait = portrait,
            .side = side_f,
            .plate_mips = .{ mip0, mip1, mip2 },
            .palette = palette,
            .grain = grain,
            .shadow = shadow,
        };
    }

    /// Evaluates the 7-lobe domain-warped Gaussian background at continuous time `t`
    /// in full `f32` precision (`out_grid` has length `256 * 144 * 3`).
    pub fn evalBackgroundGrid(self: *const Artwork, t: f32, out_grid: *[BG_W * BG_H * 3]f32) void {
        const p = t * 0.084;
        const ax = [7]f32{
            0.13 + 0.23 * @sin(p * 0.72),
            0.32 + 0.34 * @sin(p * 0.93 + 0.2),
            0.96 + 0.19 * @cos(p * 0.68),
            0.56 + 0.25 * @sin(p * 0.75 + 2.0),
            0.88 + 0.20 * @sin(p * 0.76 - 1.0),
            -0.14 + 0.22 * @cos(p * 0.82),
            0.48 + 0.22 * @cos(p * 0.8 + 1.0),
        };
        const ay = [7]f32{
            0.79 + 0.24 * @cos(p * 0.8),
            -0.06 + 0.25 * @cos(p * 0.73),
            0.08 + 0.23 * @sin(p * 0.86),
            0.90 + 0.22 * @cos(p * 0.89),
            0.65 + 0.25 * @cos(p * 0.75 + 1.0),
            0.32 + 0.22 * @sin(p * 0.64),
            0.33 + 0.20 * @sin(p * 0.8 + 1.0),
        };
        const kx = [7]f32{ -10.0, -12.5, -10.0, -10.0, -12.5, -15.0, -15.0 }; // -2.5 * [4,5,4,4,5,6,6]
        const ky = [7]f32{ -6.25, -7.75, -6.25, -7.5, -6.25, -6.25, -8.75 }; // -2.5 * [2.5,3.1,2.5,3,2.5,2.5,3.5]
        const gains = [7]f32{ 1.2, 1.55, 1.1, 1.7, 1.6, 1.1, 1.4 };

        for (0..BG_H) |gy| {
            const Y = (@as(f32, @floatFromInt(gy)) + 0.5) * (1.0 / 144.0);
            const sin_6y_base = 6.0 * Y + p * 0.88;
            const cos_3y_base = -3.0 * Y + p * 0.8;
            const sin_2y_base = -2.0 * Y - p * 0.7;
            const cos_2y_base = 2.0 * Y + 0.4 * p;

            for (0..BG_W) |gx| {
                const X = (@as(f32, @floatFromInt(gx)) + 0.5) * (1.0 / 256.0);
                const u = X + 0.13 * @sin(sin_6y_base + 2.0 * X) + 0.09 * @cos(4.0 * X + cos_3y_base);
                const v = Y + 0.18 * @sin(5.0 * X + sin_2y_base) + 0.07 * @cos(8.0 * X + cos_2y_base);

                var total: f32 = 0.06;
                var rr: f32 = 1.5;
                var gg: f32 = 1.9;
                var bb: f32 = 3.3;

                inline for (0..7) |j| {
                    const du = u - ax[j];
                    const dv = v - ay[j];
                    const w = @exp(kx[j] * du * du + ky[j] * dv * dv) * gains[j];
                    total += w;
                    rr += w * self.palette[j][0];
                    gg += w * self.palette[j][1];
                    bb += w * self.palette[j][2];
                }

                const scale = (1.05 - 0.19 * X - 0.085 * Y) / total;
                const off = (gy * BG_W + gx) * 3;
                out_grid[off] = std.math.clamp(rr * scale, 0.0, 255.0);
                out_grid[off + 1] = std.math.clamp(gg * scale, 0.0, 255.0);
                out_grid[off + 2] = std.math.clamp(bb * scale, 0.0, 255.0);
            }
        }
    }
};

/// Signed distance to rounded rectangle `[x, x + w] × [y, y + h]` with corner radius `r`.
pub inline fn sdRoundRect(px: f32, py: f32, x: f32, y: f32, w: f32, h: f32, r: f32) f32 {
    const hw = w * 0.5;
    const hh = h * 0.5;
    const rad = @min(r, @min(hw, hh));
    const dx = @abs(px - (x + hw)) - (hw - rad);
    const dy = @abs(py - (y + hh)) - (hh - rad);
    const ox = @max(dx, 0.0);
    const oy = @max(dy, 0.0);
    return @sqrt(ox * ox + oy * oy) + @min(@max(dx, dy), 0.0) - rad;
}
