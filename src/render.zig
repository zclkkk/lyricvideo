const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const audio_mod = @import("audio.zig");
const lyrics_mod = @import("lyrics.zig");
const scene_mod = @import("scene.zig");
const text_mod = @import("text.zig");

const Artwork = scene_mod.Artwork;
const RgbImage = scene_mod.RgbImage;
const TextSprite = text_mod.TextSprite;
const Shaper = text_mod.Shaper;
const LyricLine = lyrics_mod.LyricLine;
const MeterBands = audio_mod.MeterBands;

const W = scene_mod.W;
const H = scene_mod.H;
const FPS = audio_mod.FPS;
const BG_W = scene_mod.BG_W;
const BG_H = scene_mod.BG_H;
const sat = scene_mod.sat;
const ease = scene_mod.ease;
const mix = scene_mod.mix;

pub const YUV_FRAME_BYTES: usize = (@as(usize, W) * @as(usize, H) * 3) / 2; // 3,110,400 bytes

const CueItem = struct {
    time: f32,
    sprite: ?TextSprite,
    height: f32,
};

fn buildCues(gpa: Allocator, shaper: Shaper, lines: []const LyricLine) ![]CueItem {
    var list: std.ArrayList(CueItem) = .empty;
    errdefer {
        for (list.items) |*item| {
            if (item.sprite) |*sp| sp.deinit(gpa);
        }
        list.deinit(gpa);
    }

    // Sentinel item 0 (index 0 = pre-first-lyric state, matching `[-10.0]` in `render.py`)
    try list.append(gpa, .{
        .time = -10.0,
        .sprite = null,
        .height = 48.0,
    });

    var prev_start: ?f64 = null;
    var prev_end: ?f64 = null;
    var prev_non_empty = false;

    for (lines) |line| {
        if (prev_non_empty) {
            if (prev_end) |pe| {
                // End-aware instrumental break: never cut off a long sustained vocal note!
                if (line.start - pe > 7.0 and line.start - prev_start.? > 10.0) {
                    const dot_t = @max(prev_start.? + 2.5, pe + 0.8);
                    if (dot_t < line.start - 1.5) {
                        try list.append(gpa, .{
                            .time = @floatCast(dot_t),
                            .sprite = null,
                            .height = 48.0,
                        });
                    }
                }
            } else if (prev_start) |ps| {
                if (line.start - ps > 12.0) {
                    try list.append(gpa, .{
                        .time = @floatCast(ps + 5.0),
                        .sprite = null,
                        .height = 48.0,
                    });
                }
            }
        }

        if (line.text.len == 0) {
            try list.append(gpa, .{
                .time = @floatCast(line.start),
                .sprite = null,
                .height = 48.0,
            });
            prev_non_empty = false;
        } else {
            var sp = try text_mod.makeLyricCaption(gpa, shaper, line.text, line.translation, line.words);
            errdefer sp.deinit(gpa);
            const h = sp.logical_h;
            try list.append(gpa, .{
                .time = @floatCast(line.start),
                .sprite = sp,
                .height = h,
            });
            prev_start = line.start;
            prev_end = line.end;
            prev_non_empty = true;
        }
    }

    return list.toOwnedSlice(gpa);
}

fn bisectRight(times: []const f32, target: f32) usize {
    var lo: usize = 0;
    var hi: usize = times.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (times[mid] <= target) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

const MAX_KARAOKE_ROWS: usize = 4;
const MAX_KARAOKE_W: usize = 1088;

const KaraokeProfile = struct {
    num_rows: usize = 0,
    width: usize = 0,
    row_y0: [MAX_KARAOKE_ROWS]f32 = .{ 0, 0, 0, 0 },
    row_y1: [MAX_KARAOKE_ROWS]f32 = .{ 0, 0, 0, 0 },
    lum: [MAX_KARAOKE_ROWS][MAX_KARAOKE_W]f32 = undefined,
    lift: [MAX_KARAOKE_ROWS][MAX_KARAOKE_W]f32 = undefined,
};

const LyricDrawCmd = struct {
    sprite: *const TextSprite,
    x: f32,
    y: f32,
    scale: f32,
    inv_scale: f32,
    alpha: f32,
    blur_lo: usize,
    blur_hi: usize,
    blur_frac: f32,
    use_vfade: bool,
    has_karaoke: bool,
    karaoke_idx: usize,
    sx0: i32,
    sx1: i32,
    sy0: i32,
    sy1: i32,
};

const DotDrawCmd = struct {
    cx: f32,
    cy: f32,
    rad: f32,
    alpha: f32,
    sx0: i32,
    sx1: i32,
    sy0: i32,
    sy1: i32,
};

const BarDrawCmd = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    r: f32,
    alpha: f32,
    sx0: i32,
    sx1: i32,
    sy0: i32,
    sy1: i32,
};

const SceneContext = struct {
    artwork: *const Artwork,
    track_sprite: TextSprite,
    artist_sprite: TextSprite,
    cues: []CueItem,
    times: []f32,
    centers: []f32,
    first_lyric_time: f32,
    intro_start: f32,
    intro_end: f32,
    vfade: [H]f32,
    bg_x_idx0: [W]u16,
    bg_x_idx1: [W]u16,
    bg_x_frac: [W]f32,
    meters: *const MeterBands,
    total_frames: usize,

    fn scrollAt(self: *const SceneContext, t: f32, delay: f32) f32 {
        const pos = bisectRight(self.times, t + 0.11 - delay);
        const k = if (pos > 0) pos - 1 else 0;
        if (k == 0) return self.centers[0];
        const tspan: f32 = if (k + 1 < self.times.len)
            @min(@as(f32, 0.70), 0.85 * (self.times[k + 1] - self.times[k]))
        else
            0.70;
        const u = sat((t - (self.times[k] - 0.11 + delay)) / @max(tspan, 1e-4));
        const one_m_u = 1.0 - u;
        const quint = 1.0 - (one_m_u * one_m_u * one_m_u * one_m_u) * (1.0 + 4.0 * u);
        return mix(self.centers[k - 1], self.centers[k], quint);
    }
};

const WorkerScratch = struct {
    bg_grid: [BG_W * BG_H * 3]f32 = undefined,
    karaoke_pool: [2]KaraokeProfile = undefined,
    r0: [W]f32 align(32) = undefined,
    g0: [W]f32 align(32) = undefined,
    b0: [W]f32 align(32) = undefined,
    r1: [W]f32 align(32) = undefined,
    g1: [W]f32 align(32) = undefined,
    b1: [W]f32 align(32) = undefined,
};

inline fn sampleRgbBilinear(img: RgbImage, fx: f32, fy: f32) [3]f32 {
    const max_x = @as(f32, @floatFromInt(img.w - 1));
    const max_y = @as(f32, @floatFromInt(img.h - 1));
    const cx = std.math.clamp(fx, 0.0, max_x);
    const cy = std.math.clamp(fy, 0.0, max_y);
    const ix0: usize = @intFromFloat(@floor(cx));
    const iy0: usize = @intFromFloat(@floor(cy));
    const ix1: usize = @min(@as(usize, img.w - 1), ix0 + 1);
    const iy1: usize = @min(@as(usize, img.h - 1), iy0 + 1);
    const tx = cx - @floor(cx);
    const ty = cy - @floor(cy);

    const w: usize = img.w;
    const p00 = (iy0 * w + ix0) * 3;
    const p10 = (iy0 * w + ix1) * 3;
    const p01 = (iy1 * w + ix0) * 3;
    const p11 = (iy1 * w + ix1) * 3;

    var out: [3]f32 = undefined;
    inline for (0..3) |c| {
        const v0 = mix(@floatFromInt(img.pixels[p00 + c]), @floatFromInt(img.pixels[p10 + c]), tx);
        const v1 = mix(@floatFromInt(img.pixels[p01 + c]), @floatFromInt(img.pixels[p11 + c]), tx);
        out[c] = mix(v0, v1, ty);
    }
    return out;
}

inline fn evalStops(comptime N: usize, stops: [N][2]f32, u: f32) f32 {
    if (u <= stops[0][0]) return stops[0][1];
    inline for (0..N - 1) |k| {
        if (u <= stops[k + 1][0]) {
            const t = (u - stops[k][0]) / (stops[k + 1][0] - stops[k][0]);
            return mix(stops[k][1], stops[k + 1][1], t);
        }
    }
    return stops[N - 1][1];
}

inline fn sampleMaskBilinear(mask_buf: []const u8, w: u32, h: u32, fx: f32, fy: f32) f32 {
    if (fx < 0.0 or fy < 0.0) return 0.0;
    const max_x = @as(f32, @floatFromInt(w - 1));
    const max_y = @as(f32, @floatFromInt(h - 1));
    if (fx > max_x or fy > max_y) return 0.0;
    const ix0: usize = @intFromFloat(@floor(fx));
    const iy0: usize = @intFromFloat(@floor(fy));
    const ix1: usize = @min(@as(usize, w - 1), ix0 + 1);
    const iy1: usize = @min(@as(usize, h - 1), iy0 + 1);
    const stride: usize = w;
    const b00 = mask_buf[iy0 * stride + ix0];
    const b10 = mask_buf[iy0 * stride + ix1];
    const b01 = mask_buf[iy1 * stride + ix0];
    const b11 = mask_buf[iy1 * stride + ix1];
    if ((b00 | b10 | b01 | b11) == 0) return 0.0;

    const tx = fx - @floor(fx);
    const ty = fy - @floor(fy);
    const a00: f32 = @floatFromInt(b00);
    const a10: f32 = @floatFromInt(b10);
    const a01: f32 = @floatFromInt(b01);
    const a11: f32 = @floatFromInt(b11);
    return mix(mix(a00, a10, tx), mix(a01, a11, tx), ty) * (1.0 / 255.0);
}

fn buildKaraokeProfile(
    sp: *const TextSprite,
    t: f32,
    active: f32,
    prof: *KaraokeProfile,
) void {
    const r_cnt = @min(MAX_KARAOKE_ROWS, sp.primary_rows.len);
    const w_cnt = @min(MAX_KARAOKE_W, @as(usize, sp.bmp_w));
    prof.num_rows = r_cnt;
    prof.width = w_cnt;

    const base_lum = mix(1.0, 0.48, active);
    for (0..r_cnt) |r| {
        prof.row_y0[r] = @floatFromInt(sp.primary_rows[r].y0);
        prof.row_y1[r] = @floatFromInt(sp.primary_rows[r].y1);
        @memset(prof.lum[r][0..w_cnt], base_lum);
        @memset(prof.lift[r][0..w_cnt], 0.0);
    }

    for (sp.karaoke) |kw| {
        if (kw.row >= r_cnt) continue;
        const r = kw.row;
        const start_lead = kw.start - 0.035;
        if (t <= start_lead) continue;

        const dur = @max(@as(f32, 0.06), kw.end - start_lead);
        const prog = sat((t - start_lead) / dur);

        const ix0: usize = @intFromFloat(@max(0.0, @floor(kw.x0 - 8.0)));
        const ix1: usize = @min(w_cnt, @as(usize, @intFromFloat(@ceil(kw.x1 + 8.0))));
        if (ix1 <= ix0) continue;

        if (prog >= 1.0) {
            const settle = ease(kw.end, kw.end + 0.35, t);
            const lift_val = mix(-2.2, -1.1, settle) * active;
            for (ix0..ix1) |x| {
                const xf = @as(f32, @floatFromInt(x)) + 0.5;
                const edge_in = ease(kw.x0 - 5.0, kw.x0, xf) * (1.0 - ease(kw.x1, kw.x1 + 5.0, xf));
                const target_lum = mix(base_lum, 1.0, edge_in);
                if (target_lum > prof.lum[r][x]) prof.lum[r][x] = target_lum;
                const target_lift = lift_val * edge_in;
                if (target_lift < prof.lift[r][x]) prof.lift[r][x] = target_lift;
            }
        } else {
            const x_edge = mix(kw.x0 - 9.0, kw.x1 + 9.0, prog);
            const wave_lift = -2.4 * @sin(prog * (std.math.pi * 0.5)) * active;
            for (ix0..ix1) |x| {
                const xf = @as(f32, @floatFromInt(x)) + 0.5;
                const sweep = (1.0 - ease(x_edge - 9.0, x_edge + 9.0, xf)) *
                    ease(kw.x0 - 5.0, kw.x0, xf) *
                    (1.0 - ease(kw.x1, kw.x1 + 5.0, xf));
                const target_lum = mix(base_lum, 1.0, sweep);
                if (target_lum > prof.lum[r][x]) prof.lum[r][x] = target_lum;
                const target_lift = wave_lift * sweep;
                if (target_lift < prof.lift[r][x]) prof.lift[r][x] = target_lift;
            }
        }
    }
}

fn makeSpriteCmd(
    sp: *const TextSprite,
    x: f32,
    y: f32,
    scale: f32,
    alpha: f32,
    blur_norm: f32,
    use_vfade: bool,
    has_karaoke: bool,
    karaoke_idx: usize,
) LyricDrawCmd {
    const pad_f: f32 = @floatFromInt(text_mod.PAD);
    const sx0_f = x - pad_f * scale;
    const sy0_f = y - pad_f * scale - 4.0;
    const sx1_f = x + (@as(f32, @floatFromInt(sp.bmp_w)) - pad_f) * scale;
    const sy1_f = y + (@as(f32, @floatFromInt(sp.bmp_h)) - pad_f) * scale + 4.0;

    const bpos = std.math.clamp(blur_norm, 0.0, 1.0) * @as(f32, @floatFromInt(text_mod.NUM_BLUR_LEVELS - 1));
    const lo: usize = @min(text_mod.NUM_BLUR_LEVELS - 1, @as(usize, @intFromFloat(@floor(bpos))));
    const hi: usize = @min(text_mod.NUM_BLUR_LEVELS - 1, lo + 1);
    const frac = bpos - @floor(bpos);

    return .{
        .sprite = sp,
        .x = x,
        .y = y,
        .scale = scale,
        .inv_scale = 1.0 / @max(scale, 1e-4),
        .alpha = alpha,
        .blur_lo = lo,
        .blur_hi = hi,
        .blur_frac = frac,
        .use_vfade = use_vfade,
        .has_karaoke = has_karaoke,
        .karaoke_idx = karaoke_idx,
        .sx0 = @max(0, @as(i32, @intFromFloat(@floor(sx0_f)))),
        .sx1 = @min(@as(i32, W), @as(i32, @intFromFloat(@ceil(sx1_f)))),
        .sy0 = @max(0, @as(i32, @intFromFloat(@floor(sy0_f)))),
        .sy1 = @min(@as(i32, H), @as(i32, @intFromFloat(@ceil(sy1_f)))),
    };
}

fn renderSingleFrame(
    ctx: *const SceneContext,
    frame_idx: usize,
    scratch: *WorkerScratch,
    yuv_out: []u8,
) void {
    const t: f32 = @as(f32, @floatFromInt(frame_idx)) / @as(f32, @floatFromInt(FPS));
    const u: f32 = if (ctx.intro_end > 0.0) ease(ctx.intro_start, ctx.intro_end, t) else 1.0;

    if (u > 0.0) {
        ctx.artwork.evalBackgroundGrid(t, &scratch.bg_grid);
    }

    // Card & plate transform parameters (`scene.py:233-297`, `render.py:199-203`)
    const card_x = 167.0 * u;
    const card_y = 183.0 * u;
    const card_w = mix(@as(f32, @floatFromInt(W)), 548.0, u);
    const card_h = mix(@as(f32, @floatFromInt(H)), 548.0, u);
    const card_r = 22.0 * u;

    const card_ix0: usize = @intFromFloat(@max(0.0, @floor(card_x - 1.5)));
    const card_ix1: usize = @min(@as(usize, W), @as(usize, @intFromFloat(@ceil(card_x + card_w + 1.5))));
    const card_iy0: usize = @intFromFloat(@max(0.0, @floor(card_y - 1.5)));
    const card_iy1: usize = @min(@as(usize, H), @as(usize, @intFromFloat(@ceil(card_y + card_h + 1.5))));

    const mip0 = ctx.artwork.plate_mips[0];
    var plate_x: f32 = 0.0;
    var plate_y: f32 = 0.0;
    var plate_w: f32 = 1.0;
    var plate_h: f32 = 1.0;
    if (ctx.artwork.portrait) {
        const z = (card_h / ctx.artwork.side) * (1.0015 + 0.0025 * (@sin(t * 0.068) + 1.0) * 0.5);
        plate_w = @as(f32, @floatFromInt(mip0.w)) * z;
        plate_h = @as(f32, @floatFromInt(mip0.h)) * z;
        plate_x = card_x + card_w - plate_w;
        plate_y = card_y - (plate_h - card_h) * 0.12;
    } else {
        const iw: f32 = @floatFromInt(mip0.w);
        const ih: f32 = @floatFromInt(mip0.h);
        const z = @max(card_w / iw, card_h / ih) * (1.004 + 0.006 * (1.0 + @sin(t * 0.067 - 0.92)) * 0.5);
        plate_w = iw * z;
        plate_h = ih * z;
        plate_x = card_x + (card_w - plate_w) * (0.57 + 0.009 * @sin(t * 0.051));
        plate_y = card_y + (card_h - plate_h) * (0.18 + 0.014 * @sin(t * 0.052));
    }

    const lod = std.math.clamp(std.math.log2(@max(1.0, @as(f32, @floatFromInt(mip0.w)) / @max(plate_w, 1.0))), 0.0, 2.0);
    const mip_lo: usize = @min(@as(usize, 2), @as(usize, @intFromFloat(@floor(lod))));
    const mip_hi: usize = @min(@as(usize, 2), mip_lo + 1);
    const mip_frac = lod - @floor(lod);

    // Shadow parameters (`u > 0.12`)
    const has_shadow = u > 0.12;
    const sh_alpha = 0.57 * ease(0.12, 0.88, u);
    const sh_x0 = card_x - 80.0;
    const sh_y0 = card_y - 58.0;
    const sh_inv_sx = 548.0 / card_w;
    const sh_inv_sy = 548.0 / card_h;
    const sh_ix0: usize = if (has_shadow) @intFromFloat(@max(0.0, @floor(sh_x0))) else 0;
    const sh_ix1: usize = if (has_shadow) @min(@as(usize, W), @as(usize, @intFromFloat(@ceil(sh_x0 + 700.0 * (card_w / 548.0))))) else 0;
    const sh_iy0: usize = if (has_shadow) @intFromFloat(@max(0.0, @floor(sh_y0))) else 0;
    const sh_iy1: usize = if (has_shadow) @min(@as(usize, H), @as(usize, @intFromFloat(@ceil(sh_y0 + 700.0 * (card_h / 548.0))))) else 0;

    // Collect sprite / dot / bar draw commands for this frame
    var sprite_cmds: [20]LyricDrawCmd = undefined;
    var num_sprites: usize = 0;
    var sprite_colors: [20][3]f32 = undefined;

    var dot_cmds: [3]DotDrawCmd = undefined;
    var num_dots: usize = 0;

    var bar_cmds: [5]BarDrawCmd = undefined;
    var num_bars: usize = 0;

    // Intro title & artist (`inside`)
    const inside = (0.76 + 0.24 * ease(0.0, 0.28, t)) * (1.0 - ease(0.025, 0.6, u));
    if (inside > 0.001) {
        const z_tr = @min(mix(0.91, 0.55, u), (card_w * 0.88) / @max(ctx.track_sprite.logical_w, 1.0));
        sprite_cmds[num_sprites] = makeSpriteCmd(
            &ctx.track_sprite,
            card_x + 133.0 * card_w / @as(f32, @floatFromInt(W)),
            card_y + 804.0 * card_h / @as(f32, @floatFromInt(H)),
            z_tr,
            0.99 * inside,
            0.0,
            false,
            false,
            0,
        );
        sprite_colors[num_sprites] = .{ 255.0, 255.0, 255.0 };
        num_sprites += 1;

        if (ctx.artist_sprite.logical_w > 1.5) {
            const z_ar = @min(mix(0.93, 0.58, u), (card_w * 0.88) / @max(ctx.artist_sprite.logical_w, 1.0));
            sprite_cmds[num_sprites] = makeSpriteCmd(
                &ctx.artist_sprite,
                card_x + 135.0 * card_w / @as(f32, @floatFromInt(W)),
                card_y + 930.0 * card_h / @as(f32, @floatFromInt(H)),
                z_ar,
                0.90 * inside,
                0.0,
                false,
                false,
                0,
            );
            sprite_colors[num_sprites] = .{ 250.0, 250.0, 255.0 };
            num_sprites += 1;
        }
    }

    // Player title & artist below card (`below`)
    const below = ease(0.44, 0.90, u);
    if (below > 0.001) {
        const z_tr = @min(@as(f32, 0.56), 548.0 / @max(@as(f32, 1.0), ctx.track_sprite.logical_w));
        sprite_cmds[num_sprites] = makeSpriteCmd(
            &ctx.track_sprite,
            card_x,
            card_y + card_h + 39.0,
            z_tr,
            0.99 * below,
            0.0,
            false,
            false,
            0,
        );
        sprite_colors[num_sprites] = .{ 255.0, 255.0, 255.0 };
        num_sprites += 1;

        if (ctx.artist_sprite.logical_w > 1.5) {
            const z_ar = @min(@as(f32, 0.72), 490.0 / @max(ctx.artist_sprite.logical_w, 1.0));
            sprite_cmds[num_sprites] = makeSpriteCmd(
                &ctx.artist_sprite,
                card_x + 2.0,
                card_y + card_h + 115.0,
                z_ar,
                0.78 * below,
                0.0,
                false,
                false,
                0,
            );
            sprite_colors[num_sprites] = .{ 247.35, 247.35, 255.0 };
            num_sprites += 1;
        }
    }

    // Scrolling lyrics & audio bars (`vis`)
    const vis = ease(0.85, 0.98, u);
    var karaoke_used: usize = 0;
    if (vis > 0.001) {
        const pos = bisectRight(ctx.times, t);
        const n = if (pos > 0) pos - 1 else 0;
        const xx = 859.0 + 42.0 * (1.0 - vis);

        const k_start = if (n > 6) n - 6 else 0;
        const k_end = @min(ctx.cues.len, n + 7);

        for (k_start..k_end) |k| {
            const cue = &ctx.cues[k];
            const he = cue.height;
            const dist_k: f32 = @floatFromInt(if (k >= n) k - n else n - k);
            const delay = @min(@as(f32, 0.055), 0.013 * dist_k);
            const mid = 497.0 + ctx.centers[k] - ctx.scrollAt(t, delay);

            if (mid + he * 0.5 < 64.0 or mid - he * 0.5 > 1004.0) continue;

            var active: f32 = if (k == 0) 1.0 else ease(ctx.times[k] - 0.09, ctx.times[k] + 0.17, t);
            if (k + 1 < ctx.times.len) {
                active *= 1.0 - ease(ctx.times[k + 1] - 0.13, ctx.times[k + 1] + 0.23, t);
            }

            if (cue.sprite) |*sp| {
                const dist = @abs(mid - 497.0);
                var alpha = mix(@max(@as(f32, 0.26), 0.54 - 0.00036 * dist), 1.0, active) * vis;
                if (n == 0) {
                    alpha *= 0.55 + 0.45 * ease(ctx.first_lyric_time - 0.42, ctx.first_lyric_time - 0.08, t);
                }
                const scale = mix(0.966, 1.0, active);
                const blur_norm = @min(@as(f32, 1.0), (1.0 - active) * (0.44 + dist / 1100.0));

                var use_kar = false;
                var kar_idx: usize = 0;
                if (sp.karaoke.len > 0 and active > 0.02 and karaoke_used < scratch.karaoke_pool.len) {
                    kar_idx = karaoke_used;
                    karaoke_used += 1;
                    buildKaraokeProfile(sp, t, active, &scratch.karaoke_pool[kar_idx]);
                    use_kar = true;
                }

                if (num_sprites < sprite_cmds.len) {
                    sprite_cmds[num_sprites] = makeSpriteCmd(
                        sp,
                        xx,
                        mid - he * scale * 0.5,
                        scale,
                        alpha,
                        blur_norm,
                        true,
                        use_kar,
                        kar_idx,
                    );
                    sprite_colors[num_sprites] = .{ 255.0, 255.0, 255.0 };
                    num_sprites += 1;
                }
            } else {
                // Instrumental 3 pulsing dots (`render.py:240-245`)
                if (active > 0.001) {
                    for (0..3) |j| {
                        const jf: f32 = @floatFromInt(j);
                        const z = (1.0 + @cos(t * 3.25 - jf * 0.75)) * 0.5;
                        const cx = xx + 11.0 + jf * 32.0;
                        const rad = 9.0 + 2.0 * z;
                        dot_cmds[num_dots] = .{
                            .cx = cx,
                            .cy = mid,
                            .rad = rad,
                            .alpha = vis * active * (0.46 + 0.4 * z),
                            .sx0 = @max(0, @as(i32, @intFromFloat(@floor(cx - rad - 1.5)))),
                            .sx1 = @min(@as(i32, W), @as(i32, @intFromFloat(@ceil(cx + rad + 1.5)))),
                            .sy0 = @max(0, @as(i32, @intFromFloat(@floor(mid - rad - 1.5)))),
                            .sy1 = @min(@as(i32, H), @as(i32, @intFromFloat(@ceil(mid + rad + 1.5)))),
                        };
                        num_dots += 1;
                    }
                }
            }
        }

        // 5-band audio meter bars (`render.py:269-273`)
        for (0..5) |j| {
            const band = ctx.meters.bands[j];
            const idx = @min(frame_idx, band.len - 1);
            const bh = 4.0 + 23.0 * band[idx];
            const bx = card_x + card_w - 36.0 + @as(f32, @floatFromInt(j)) * 7.0;
            const by = card_y + card_h + 130.0 - bh * 0.5;
            bar_cmds[num_bars] = .{
                .x = bx,
                .y = by,
                .w = 4.0,
                .h = bh,
                .r = 2.0,
                .alpha = 0.68 * vis,
                .sx0 = @max(0, @as(i32, @intFromFloat(@floor(bx - 1.5)))),
                .sx1 = @min(@as(i32, W), @as(i32, @intFromFloat(@ceil(bx + 5.5)))),
                .sy0 = @max(0, @as(i32, @intFromFloat(@floor(by - 1.5)))),
                .sy1 = @min(@as(i32, H), @as(i32, @intFromFloat(@ceil(by + bh + 1.5)))),
            };
            num_bars += 1;
        }
    }

    const y_plane = yuv_out[0 .. @as(usize, W) * @as(usize, H)];
    const u_plane = yuv_out[@as(usize, W) * @as(usize, H) .. @as(usize, W) * @as(usize, H) + (@as(usize, W) / 2) * (@as(usize, H) / 2)];
    const v_plane = yuv_out[@as(usize, W) * @as(usize, H) + (@as(usize, W) / 2) * (@as(usize, H) / 2) .. YUV_FRAME_BYTES];

    // 4x4 Bayer ordered sub-LSB dithering matrix in [-0.46875 .. +0.46875]
    const bayer4 = [4][4]f32{
        .{ -0.46875, 0.03125, -0.34375, 0.15625 },
        .{ 0.28125, -0.21875, 0.40625, -0.09375 },
        .{ -0.28125, 0.21875, -0.40625, 0.09375 },
        .{ 0.46875, -0.03125, 0.34375, -0.15625 },
    };

    // Process 2 scanlines at a time (`y0`, `y1`), keeping RGB arrays 100% resident in L1 cache
    for (0..H / 2) |cy| {
        inline for (0..2) |pair_k| {
            const py: usize = cy * 2 + pair_k;
            const py_f = @as(f32, @floatFromInt(py)) + 0.5;
            const r_row = if (pair_k == 0) &scratch.r0 else &scratch.r1;
            const g_row = if (pair_k == 0) &scratch.g0 else &scratch.g1;
            const b_row = if (pair_k == 0) &scratch.b0 else &scratch.b1;

            // Layer 1: Background + film grain
            if (u > 0.0) {
                const bg_fy = py_f * (144.0 / 1080.0) - 0.5;
                const by_clamped = std.math.clamp(bg_fy, 0.0, @as(f32, @floatFromInt(BG_H - 1)));
                const gy0: usize = @intFromFloat(@floor(by_clamped));
                const gy1: usize = @min(BG_H - 1, gy0 + 1);
                const ty = by_clamped - @floor(by_clamped);
                const row_g0 = scratch.bg_grid[gy0 * BG_W * 3 .. (gy0 + 1) * BG_W * 3];
                const row_g1 = scratch.bg_grid[gy1 * BG_W * 3 .. (gy1 + 1) * BG_W * 3];
                const grain_row = ctx.artwork.grain[(py % 160) * 160 .. ((py % 160) + 1) * 160];

                var bg_row_lerp: [BG_W * 3]f32 = undefined;
                for (0..BG_W * 3) |bi| {
                    bg_row_lerp[bi] = mix(row_g0[bi], row_g1[bi], ty);
                }

                for (0..W) |px| {
                    const idx0 = @as(usize, ctx.bg_x_idx0[px]) * 3;
                    const idx1 = @as(usize, ctx.bg_x_idx1[px]) * 3;
                    const tx = ctx.bg_x_frac[px];
                    const gr = grain_row[px % 160];
                    r_row[px] = std.math.clamp(mix(bg_row_lerp[idx0], bg_row_lerp[idx1], tx) + gr, 0.0, 255.0);
                    g_row[px] = std.math.clamp(mix(bg_row_lerp[idx0 + 1], bg_row_lerp[idx1 + 1], tx) + gr, 0.0, 255.0);
                    b_row[px] = std.math.clamp(mix(bg_row_lerp[idx0 + 2], bg_row_lerp[idx1 + 2], tx) + gr, 0.0, 255.0);
                }
            } else {
                @memset(r_row, 0.0);
                @memset(g_row, 0.0);
                @memset(b_row, 0.0);
            }

            // Layer 2: Rounded card drop shadow (`scene.py:241-247`)
            if (has_shadow and py >= sh_iy0 and py < sh_iy1) {
                const sfy = (py_f - sh_y0) * sh_inv_sy - 0.5;
                if (sfy >= 0.0 and sfy <= 699.0) {
                    const siy0: usize = @intFromFloat(@floor(sfy));
                    const siy1: usize = @min(@as(usize, 699), siy0 + 1);
                    const sty = sfy - @floor(sfy);
                    for (sh_ix0..sh_ix1) |px| {
                        const sfx = (@as(f32, @floatFromInt(px)) + 0.5 - sh_x0) * sh_inv_sx - 0.5;
                        if (sfx < 0.0 or sfx > 699.0) continue;
                        const six0: usize = @intFromFloat(@floor(sfx));
                        const six1: usize = @min(@as(usize, 699), six0 + 1);
                        const stx = sfx - @floor(sfx);
                        const m0 = mix(ctx.artwork.shadow[siy0 * 700 + six0], ctx.artwork.shadow[siy0 * 700 + six1], stx);
                        const m1 = mix(ctx.artwork.shadow[siy1 * 700 + six0], ctx.artwork.shadow[siy1 * 700 + six1], stx);
                        const a = mix(m0, m1, sty) * sh_alpha;
                        if (a > 0.0005) {
                            // Shadow color: (0.024, 0.037, 0.09) * 255 = (6.12, 9.435, 22.95)
                            r_row[px] = mix(r_row[px], 6.12, a);
                            g_row[px] = mix(g_row[px], 9.435, a);
                            b_row[px] = mix(b_row[px], 22.95, a);
                        }
                    }
                }
            }

            // Layer 3: Cover artwork card + intro vignette + inner border (`scene.py:248-297`)
            if (py >= card_iy0 and py < card_iy1) {
                const m_lo = ctx.artwork.plate_mips[mip_lo];
                const m_hi = ctx.artwork.plate_mips[mip_hi];
                const norm_y_lo = ((py_f - plate_y) / plate_h) * @as(f32, @floatFromInt(m_lo.h)) - 0.5;
                const norm_y_hi = ((py_f - plate_y) / plate_h) * @as(f32, @floatFromInt(m_hi.h)) - 0.5;

                const inv_plate_w_lo = @as(f32, @floatFromInt(m_lo.w)) / plate_w;
                const inv_plate_w_hi = @as(f32, @floatFromInt(m_hi.w)) / plate_w;

                const vig_vert_t = sat((py_f - @as(f32, @floatFromInt(H)) * 0.36) / (@as(f32, @floatFromInt(H)) * 0.64));
                const vig_v_r = mix(0.04 * 255.0, 0.018 * 255.0, vig_vert_t);
                const vig_v_g = mix(0.065 * 255.0, 0.04 * 255.0, vig_vert_t);
                const vig_v_b = mix(0.13 * 255.0, 0.09 * 255.0, vig_vert_t);
                const vig_v_a = vig_vert_t * 0.86 * (1.0 - u);

                const y_deep_inside = (py_f > card_y + card_r + 2.5) and (py_f < card_y + card_h - card_r - 2.5);
                const x_inner_min = card_x + card_r + 2.5;
                const x_inner_max = card_x + card_w - card_r - 2.5;

                for (card_ix0..card_ix1) |px| {
                    const px_f = @as(f32, @floatFromInt(px)) + 0.5;
                    const deep_inside = y_deep_inside and (px_f > x_inner_min) and (px_f < x_inner_max);
                    const card_cov: f32 = if (deep_inside) 1.0 else blk: {
                        const sdf = if (card_r < 0.002)
                            @max(@max(card_x - px_f, px_f - (card_x + card_w)), @max(card_y - py_f, py_f - (card_y + card_h)))
                        else
                            scene_mod.sdRoundRect(px_f, py_f, card_x, card_y, card_w, card_h, card_r);
                        break :blk sat(0.5 - sdf);
                    };

                    if (card_cov > 0.0005) {
                        const fx_lo = (px_f - plate_x) * inv_plate_w_lo - 0.5;
                        const c_lo = sampleRgbBilinear(m_lo, fx_lo, norm_y_lo);
                        var fg = c_lo;
                        if (mip_hi != mip_lo and mip_frac > 0.001) {
                            const fx_hi = (px_f - plate_x) * inv_plate_w_hi - 0.5;
                            const c_hi = sampleRgbBilinear(m_hi, fx_hi, norm_y_hi);
                            fg[0] = mix(c_lo[0], c_hi[0], mip_frac);
                            fg[1] = mix(c_lo[1], c_hi[1], mip_frac);
                            fg[2] = mix(c_lo[2], c_hi[2], mip_frac);
                        }

                        if (u < 1.0) {
                            const rx = sat((px_f - card_x) / @max(card_w, 1.0));
                            if (ctx.artwork.portrait) {
                                const stops = [6][2]f32{
                                    .{ 0.0, 0.83 },  .{ 0.27, 0.74 }, .{ 0.42, 0.57 },
                                    .{ 0.55, 0.24 }, .{ 0.66, 0.02 }, .{ 1.0, 0.0 },
                                };
                                const ov_a = evalStops(6, stops, rx) * (1.0 - u);
                                fg[0] = mix(fg[0], 0.042 * 255.0, ov_a);
                                fg[1] = mix(fg[1], 0.052 * 255.0, ov_a);
                                fg[2] = mix(fg[2], 0.071 * 255.0, ov_a);
                            } else {
                                const side_stops = [4][2]f32{
                                    .{ 0.0, 1.0 }, .{ 0.35, 0.92 }, .{ 0.69, 0.13 }, .{ 1.0, 0.10 },
                                };
                                const ov_a = vig_v_a * evalStops(4, side_stops, rx);
                                fg[0] = mix(fg[0], vig_v_r, ov_a);
                                fg[1] = mix(fg[1], vig_v_g, ov_a);
                                fg[2] = mix(fg[2], vig_v_b, ov_a);
                            }
                        }

                        r_row[px] = mix(r_row[px], fg[0], card_cov);
                        g_row[px] = mix(g_row[px], fg[1], card_cov);
                        b_row[px] = mix(b_row[px], fg[2], card_cov);
                    }

                    // Subtle inner rounded border (`scene.py:293-297`)
                    if (u > 0.05 and !deep_inside) {
                        const bsdf = @abs(scene_mod.sdRoundRect(px_f, py_f, card_x + 0.7, card_y + 0.7, card_w - 1.4, card_h - 1.4, card_r)) - 0.575;
                        const bcov = sat(0.5 - bsdf) * (0.14 * u);
                        if (bcov > 0.0005) {
                            r_row[px] = mix(r_row[px], 0.94 * 255.0, bcov);
                            g_row[px] = mix(g_row[px], 0.96 * 255.0, bcov);
                            b_row[px] = mix(b_row[px], 255.0, bcov);
                        }
                    }
                }
            }

            // Layer 4: Titles, Artist, and Scrolling Lyrics (with continuous blur + karaoke sweep/float)
            const py_i: i32 = @intCast(py);
            const pad_f: f32 = @floatFromInt(text_mod.PAD);

            for (0..num_sprites) |si| {
                const cmd = &sprite_cmds[si];
                if (py_i < cmd.sy0 or py_i >= cmd.sy1 or cmd.sx0 >= cmd.sx1) continue;

                const vfade_mul = if (cmd.use_vfade) ctx.vfade[py] else 1.0;
                const base_alpha = cmd.alpha * vfade_mul;
                if (base_alpha <= 0.001) continue;

                const sp = cmd.sprite;
                const col = sprite_colors[si];
                const by_base = (py_f - cmd.y) * cmd.inv_scale + pad_f;
                const x0_u: usize = @intCast(cmd.sx0);
                const x1_u: usize = @intCast(cmd.sx1);

                // Determine if this scanline intersects a karaoke primary row
                var kar_row: ?usize = null;
                if (cmd.has_karaoke) {
                    const prof = &scratch.karaoke_pool[cmd.karaoke_idx];
                    for (0..prof.num_rows) |kr| {
                        if (by_base >= prof.row_y0[kr] - 3.0 and by_base <= prof.row_y1[kr] + 3.0) {
                            kar_row = kr;
                            break;
                        }
                    }
                }

                for (x0_u..x1_u) |px| {
                    const bx = (@as(f32, @floatFromInt(px)) + 0.5 - cmd.x) * cmd.inv_scale + pad_f;
                    var by = by_base;
                    var kar_mul: f32 = 1.0;

                    if (kar_row) |kr| {
                        const prof = &scratch.karaoke_pool[cmd.karaoke_idx];
                        const kix: usize = @intFromFloat(std.math.clamp(bx, 0.0, @as(f32, @floatFromInt(prof.width - 1))));
                        kar_mul = prof.lum[kr][kix];
                        by -= prof.lift[kr][kix]; // negative lift shifts rendered glyph UP on screen
                    }

                    var mask_a = sampleMaskBilinear(sp.levels[cmd.blur_lo], sp.bmp_w, sp.bmp_h, bx, by);
                    if (sp.has_blur and cmd.blur_hi != cmd.blur_lo and cmd.blur_frac > 0.001) {
                        const mask_b = sampleMaskBilinear(sp.levels[cmd.blur_hi], sp.bmp_w, sp.bmp_h, bx, by);
                        mask_a = mix(mask_a, mask_b, cmd.blur_frac);
                    }

                    const a = mask_a * base_alpha * kar_mul;
                    if (a > 0.0005) {
                        r_row[px] = mix(r_row[px], col[0], a);
                        g_row[px] = mix(g_row[px], col[1], a);
                        b_row[px] = mix(b_row[px], col[2], a);
                    }
                }
            }

            // Layer 5: Instrumental pulsing dots
            for (0..num_dots) |di| {
                const dc = dot_cmds[di];
                if (py_i < dc.sy0 or py_i >= dc.sy1) continue;
                const dy = py_f - dc.cy;
                const x0_u: usize = @intCast(dc.sx0);
                const x1_u: usize = @intCast(dc.sx1);
                for (x0_u..x1_u) |px| {
                    const dx = (@as(f32, @floatFromInt(px)) + 0.5) - dc.cx;
                    const dist = @sqrt(dx * dx + dy * dy);
                    const cov = sat(0.5 - (dist - dc.rad)) * dc.alpha;
                    if (cov > 0.0005) {
                        r_row[px] = mix(r_row[px], 255.0, cov);
                        g_row[px] = mix(g_row[px], 255.0, cov);
                        b_row[px] = mix(b_row[px], 255.0, cov);
                    }
                }
            }

            // Layer 6: 5-band audio meter bars
            for (0..num_bars) |bi| {
                const bc = bar_cmds[bi];
                if (py_i < bc.sy0 or py_i >= bc.sy1) continue;
                const x0_u: usize = @intCast(bc.sx0);
                const x1_u: usize = @intCast(bc.sx1);
                for (x0_u..x1_u) |px| {
                    const px_f = @as(f32, @floatFromInt(px)) + 0.5;
                    const d = scene_mod.sdRoundRect(px_f, py_f, bc.x, bc.y, bc.w, bc.h, bc.r);
                    const cov = sat(0.5 - d) * bc.alpha;
                    if (cov > 0.0005) {
                        r_row[px] = mix(r_row[px], 244.8, cov);
                        g_row[px] = mix(g_row[px], 244.8, cov);
                        b_row[px] = mix(b_row[px], 255.0, cov);
                    }
                }
            }
        }

        // Convert L1-hot scanline pair (y0 = 2*cy, y1 = 2*cy + 1) to ITU-R BT.709 TV-range YUV420p using @Vector(8, f32) SIMD
        const Vec8 = @Vector(8, f32);
        const y0_idx = cy * 2;
        const y1_idx = cy * 2 + 1;
        const dither_row0 = bayer4[y0_idx & 3];
        const dither_row1 = bayer4[y1_idx & 3];
        const dither_uv_row = bayer4[cy & 3];

        const d0_vec: Vec8 = .{
            dither_row0[0], dither_row0[1], dither_row0[2], dither_row0[3],
            dither_row0[0], dither_row0[1], dither_row0[2], dither_row0[3],
        };
        const d1_vec: Vec8 = .{
            dither_row1[0], dither_row1[1], dither_row1[2], dither_row1[3],
            dither_row1[0], dither_row1[1], dither_row1[2], dither_row1[3],
        };

        const y_kr: Vec8 = @splat(0.18258588);
        const y_kg: Vec8 = @splat(0.61423059);
        const y_kb: Vec8 = @splat(0.06200706);
        const y_off: Vec8 = @splat(16.0);
        const y_min: Vec8 = @splat(16.0);
        const y_max: Vec8 = @splat(235.0);

        const y0_dst = y_plane[y0_idx * @as(usize, W) .. (y0_idx + 1) * @as(usize, W)];
        const y1_dst = y_plane[y1_idx * @as(usize, W) .. (y1_idx + 1) * @as(usize, W)];

        var x: usize = 0;
        while (x < W) : (x += 8) {
            const vr0: Vec8 = scratch.r0[x..][0..8].*;
            const vg0: Vec8 = scratch.g0[x..][0..8].*;
            const vb0: Vec8 = scratch.b0[x..][0..8].*;
            const vy0 = std.math.clamp(@round(y_off + vr0 * y_kr + vg0 * y_kg + vb0 * y_kb + d0_vec), y_min, y_max);
            const uy0: @Vector(8, u8) = @intFromFloat(vy0);
            y0_dst[x..][0..8].* = uy0;

            const vr1: Vec8 = scratch.r1[x..][0..8].*;
            const vg1: Vec8 = scratch.g1[x..][0..8].*;
            const vb1: Vec8 = scratch.b1[x..][0..8].*;
            const vy1 = std.math.clamp(@round(y_off + vr1 * y_kr + vg1 * y_kg + vb1 * y_kb + d1_vec), y_min, y_max);
            const uy1: @Vector(8, u8) = @intFromFloat(vy1);
            y1_dst[x..][0..8].* = uy1;
        }

        // 2x2 box average chroma subsampling -> U, V planes
        const u_dst = u_plane[cy * (@as(usize, W) / 2) .. (cy + 1) * (@as(usize, W) / 2)];
        const v_dst = v_plane[cy * (@as(usize, W) / 2) .. (cy + 1) * (@as(usize, W) / 2)];
        const duv_vec: Vec8 = .{
            dither_uv_row[0], dither_uv_row[1], dither_uv_row[2], dither_uv_row[3],
            dither_uv_row[0], dither_uv_row[1], dither_uv_row[2], dither_uv_row[3],
        };
        const cb_kr: Vec8 = @splat(-0.10064373);
        const cb_kg: Vec8 = @splat(-0.33857195);
        const cb_kb: Vec8 = @splat(0.43921569);
        const cr_kr: Vec8 = @splat(0.43921569);
        const cr_kg: Vec8 = @splat(-0.39894216);
        const cr_kb: Vec8 = @splat(-0.04027352);
        const uv_off: Vec8 = @splat(128.0);
        const uv_min: Vec8 = @splat(16.0);
        const uv_max: Vec8 = @splat(240.0);

        var cx: usize = 0;
        while (cx < W / 2) : (cx += 8) {
            var ar: [8]f32 = undefined;
            var ag: [8]f32 = undefined;
            var ab: [8]f32 = undefined;
            inline for (0..8) |lane| {
                const px = (cx + lane) * 2;
                ar[lane] = (scratch.r0[px] + scratch.r0[px + 1] + scratch.r1[px] + scratch.r1[px + 1]) * 0.25;
                ag[lane] = (scratch.g0[px] + scratch.g0[px + 1] + scratch.g1[px] + scratch.g1[px + 1]) * 0.25;
                ab[lane] = (scratch.b0[px] + scratch.b0[px + 1] + scratch.b1[px] + scratch.b1[px + 1]) * 0.25;
            }
            const vr: Vec8 = ar;
            const vg: Vec8 = ag;
            const vb: Vec8 = ab;

            const vcb = std.math.clamp(@round(uv_off + vr * cb_kr + vg * cb_kg + vb * cb_kb + duv_vec), uv_min, uv_max);
            const vcr = std.math.clamp(@round(uv_off + vr * cr_kr + vg * cr_kg + vb * cr_kb - duv_vec), uv_min, uv_max);
            const ucb: @Vector(8, u8) = @intFromFloat(vcb);
            const ucr: @Vector(8, u8) = @intFromFloat(vcr);
            u_dst[cx..][0..8].* = ucb;
            v_dst[cx..][0..8].* = ucr;
        }
    }
}

const BatchJob = struct {
    ctx: *const SceneContext,
    batch_start: usize,
    batch_count: usize,
    next_slot: std.atomic.Value(usize),
    frame_buffers: [][]u8,

    fn workerMain(job: *BatchJob, scratch: *WorkerScratch) void {
        while (true) {
            const slot = job.next_slot.fetchAdd(1, .monotonic);
            if (slot >= job.batch_count) break;
            renderSingleFrame(job.ctx, job.batch_start + slot, scratch, job.frame_buffers[slot]);
        }
    }
};

pub fn renderVideo(
    gpa: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    ffmpeg_exe: []const u8,
    audio_path: []const u8,
    cover_path: []const u8,
    samples: []const f32,
    lines: []const LyricLine,
    title: []const u8,
    artist: []const u8,
    output_path: []const u8,
    log_writer: *Io.Writer,
) !void {
    const duration = @as(f64, @floatFromInt(samples.len)) / @as(f64, @floatFromInt(audio_mod.SAMPLE_RATE));
    const total_frames: usize = @max(@as(usize, 1), @as(usize, @intFromFloat(@ceil(duration * @as(f64, @floatFromInt(FPS))))));

    var meters = try audio_mod.computeMeterBands(gpa, samples, total_frames);
    defer meters.deinit(gpa);

    var artwork = try Artwork.load(gpa, io, ffmpeg_exe, cover_path);
    defer artwork.deinit(gpa);

    var shaper = try Shaper.init();
    defer shaper.deinit();

    var track_sprite = try text_mod.makeSimpleLabel(gpa, shaper, title, 0, 100.0, 735.0, true);
    defer track_sprite.deinit(gpa);

    var artist_sprite = try text_mod.makeSimpleLabel(gpa, shaper, artist, 1, 46.0, 500.0, false);
    defer artist_sprite.deinit(gpa);

    const cues = try buildCues(gpa, shaper, lines);
    defer {
        for (cues) |*c| {
            if (c.sprite) |*sp| sp.deinit(gpa);
        }
        gpa.free(cues);
    }

    const times = try gpa.alloc(f32, cues.len);
    defer gpa.free(times);
    const centers = try gpa.alloc(f32, cues.len);
    defer gpa.free(centers);

    centers[0] = 0.0;
    times[0] = cues[0].time;
    var first_lyric: ?f32 = null;
    for (1..cues.len) |i| {
        times[i] = cues[i].time;
        centers[i] = centers[i - 1] + (cues[i - 1].height + cues[i].height) * 0.5 + 49.0;
        if (first_lyric == null and cues[i].sprite != null) {
            first_lyric = cues[i].time;
        }
    }
    const first_t = first_lyric orelse 0.0;
    const dur_f32: f32 = @floatCast(duration);
    const intro_end = @min(@as(f32, 7.74), @min(first_t, dur_f32 * 0.55));
    const intro_start = @max(@as(f32, 0.0), intro_end - 1.2);

    // Precompute vertical lyric fade gradient (`render.py:254-265`)
    var vfade: [H]f32 = undefined;
    const vstops = [10][2]f32{
        .{ 0, 0.0 },    .{ 76, 0.0 },   .{ 186, 0.40 }, .{ 310, 0.95 }, .{ 400, 1.0 },
        .{ 650, 1.0 },  .{ 844, 0.82 }, .{ 956, 0.22 }, .{ 1002, 0.0 }, .{ 1080, 0.0 },
    };
    for (0..H) |py| {
        vfade[py] = evalStops(10, vstops, @as(f32, @floatFromInt(py)) + 0.5);
    }

    // Precompute horizontal background upsampling indices
    var bg_x0: [W]u16 = undefined;
    var bg_x1: [W]u16 = undefined;
    var bg_xf: [W]f32 = undefined;
    for (0..W) |px| {
        const fx = std.math.clamp((@as(f32, @floatFromInt(px)) + 0.5) * (256.0 / 1920.0) - 0.5, 0.0, @as(f32, @floatFromInt(BG_W - 1)));
        const ix0: u16 = @intFromFloat(@floor(fx));
        bg_x0[px] = ix0;
        bg_x1[px] = @min(@as(u16, BG_W - 1), ix0 + 1);
        bg_xf[px] = fx - @floor(fx);
    }

    const ctx = SceneContext{
        .artwork = &artwork,
        .track_sprite = track_sprite,
        .artist_sprite = artist_sprite,
        .cues = cues,
        .times = times,
        .centers = centers,
        .first_lyric_time = first_t,
        .intro_start = intro_start,
        .intro_end = intro_end,
        .vfade = vfade,
        .bg_x_idx0 = bg_x0,
        .bg_x_idx1 = bg_x1,
        .bg_x_frac = bg_xf,
        .meters = &meters,
        .total_frames = total_frames,
    };

    const encoder = audio_mod.probeBestEncoder(gpa, io, ffmpeg_exe, environ_map.get("LYRICVIDEO_ENCODER"));
    try log_writer.print("正在生成 1080p60 视频（{d:.1} 秒，编码器：{s}）…\n", .{ duration, encoder.ffmpegName() });
    try log_writer.flush();

    const cpu_count = std.Thread.getCpuCount() catch 4;
    const num_workers: usize = @min(@as(usize, 16), @max(@as(usize, 1), cpu_count));
    const batch_size: usize = num_workers * 4;

    const scratches = try gpa.alloc(WorkerScratch, num_workers);
    defer gpa.free(scratches);

    const frame_buffers = try gpa.alloc([]u8, batch_size);
    var allocated_bufs: usize = 0;
    defer {
        for (0..allocated_bufs) |bi| gpa.free(frame_buffers[bi]);
        gpa.free(frame_buffers);
    }
    for (0..batch_size) |bi| {
        frame_buffers[bi] = try gpa.alloc(u8, YUV_FRAME_BYTES);
        allocated_bufs += 1;
    }

    const threads = try gpa.alloc(std.Thread, if (num_workers > 1) num_workers - 1 else 0);
    defer gpa.free(threads);

    var muxer = try audio_mod.spawnVideoMuxer(
        gpa,
        io,
        ffmpeg_exe,
        encoder,
        audio_path,
        title,
        artist,
        output_path,
    );
    errdefer muxer.kill(io);

    const stdin_file = muxer.stdin.?;
    var frame_cursor: usize = 0;
    var next_progress_sec: usize = 20;

    while (frame_cursor < total_frames) {
        const count = @min(batch_size, total_frames - frame_cursor);
        var job = BatchJob{
            .ctx = &ctx,
            .batch_start = frame_cursor,
            .batch_count = count,
            .next_slot = std.atomic.Value(usize).init(0),
            .frame_buffers = frame_buffers[0..count],
        };

        var spawned: usize = 0;
        for (1..num_workers) |wi| {
            threads[wi - 1] = try std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, BatchJob.workerMain, .{ &job, &scratches[wi] });
            spawned += 1;
        }
        BatchJob.workerMain(&job, &scratches[0]);
        for (0..spawned) |ti| threads[ti].join();

        for (0..count) |slot| {
            try stdin_file.writeStreamingAll(io, frame_buffers[slot]);
            const done_f = frame_cursor + slot + 1;
            if (done_f >= next_progress_sec * FPS and done_f < total_frames) {
                try log_writer.print("  {d} / {d:.0} 秒\n", .{ next_progress_sec, duration });
                try log_writer.flush();
                next_progress_sec += 20;
            }
        }

        frame_cursor += count;
    }

    stdin_file.close(io);
    muxer.stdin = null;

    const term = try muxer.wait(io);
    if (!term.success()) {
        return error.FfmpegEncodeFailed;
    }
}
