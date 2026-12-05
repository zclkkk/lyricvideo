const std = @import("std");
const Allocator = std.mem.Allocator;
const lyrics_mod = @import("lyrics.zig");
const WordTiming = lyrics_mod.WordTiming;

const inter_bytes = @embedFile("inter_ttf");
const cn_bold_bytes = @embedFile("cn_bold_ttf");
const cn_med_bytes = @embedFile("cn_med_ttf");

pub const LvGlyphCluster = extern struct {
    byte_offset: u32,
    x_start: f32,
    x_end: f32,
};

extern fn lv_shaper_create(
    inter_ttf: [*]const u8,
    inter_len: usize,
    cn_bold_ttf: [*]const u8,
    cn_bold_len: usize,
    cn_med_ttf: [*]const u8,
    cn_med_len: usize,
) ?*anyopaque;
extern fn lv_shaper_destroy(shaper: *anyopaque) void;
extern fn lv_measure_text(
    shaper: *anyopaque,
    utf8: [*]const u8,
    len: usize,
    style: c_int,
    size_px: f32,
    weight: f32,
) f32;
extern fn lv_render_text(
    shaper: *anyopaque,
    utf8: [*]const u8,
    len: usize,
    style: c_int,
    size_px: f32,
    weight: f32,
    dst: ?[*]u8,
    dst_w: c_int,
    dst_h: c_int,
    dst_stride: c_int,
    start_x: f32,
    baseline_y: f32,
    out_clusters: ?[*]LvGlyphCluster,
    max_clusters: usize,
    out_num_clusters: ?*usize,
) f32;

pub const PAD: i32 = 22;
pub const NUM_BLUR_LEVELS: usize = 5;
pub const BLUR_SIGMAS = [NUM_BLUR_LEVELS]f32{ 0.0, 1.1, 2.4, 3.9, 5.6 };

pub const Shaper = struct {
    raw: *anyopaque,

    pub fn init() !Shaper {
        const ptr = lv_shaper_create(
            inter_bytes.ptr,
            inter_bytes.len,
            cn_bold_bytes.ptr,
            cn_bold_bytes.len,
            cn_med_bytes.ptr,
            cn_med_bytes.len,
        ) orelse return error.ShaperInitFailed;
        return .{ .raw = ptr };
    }

    pub fn deinit(self: *Shaper) void {
        lv_shaper_destroy(self.raw);
    }

    pub fn measure(self: Shaper, utf8: []const u8, style: c_int, size_px: f32, weight: f32) f32 {
        if (utf8.len == 0) return 0.0;
        return lv_measure_text(self.raw, utf8.ptr, utf8.len, style, size_px, weight);
    }
};

pub const KaraokeSpan = struct {
    row: u16,
    x0: f32,
    x1: f32,
    start: f32,
    end: f32,
};

pub const RowBand = struct {
    y0: u16,
    y1: u16,
};

pub const TextSprite = struct {
    logical_w: f32,
    logical_h: f32,
    bmp_w: u32,
    bmp_h: u32,
    /// `levels[0]` is sharp alpha; `levels[1..4]` are exact separable Gaussian blurred masks.
    levels: [NUM_BLUR_LEVELS][]u8,
    has_blur: bool,
    primary_rows: []RowBand = &.{},
    karaoke: []KaraokeSpan = &.{},

    pub fn deinit(self: *TextSprite, gpa: Allocator) void {
        gpa.free(self.levels[0]);
        if (self.has_blur) {
            for (1..NUM_BLUR_LEVELS) |k| gpa.free(self.levels[k]);
        }
        if (self.primary_rows.len > 0) gpa.free(self.primary_rows);
        if (self.karaoke.len > 0) gpa.free(self.karaoke);
    }
};

/// Separable 1D Gaussian blur (`src` -> `dst`, both `w * h` bytes).
pub fn gaussianBlurGray(gpa: Allocator, src: []const u8, dst: []u8, w: u32, h: u32, sigma: f32) !void {
    if (sigma <= 0.05 or w == 0 or h == 0) {
        @memcpy(dst, src);
        return;
    }
    const radius: usize = @min(@as(usize, 24), @max(@as(usize, 1), @as(usize, @intFromFloat(@ceil(sigma * 3.0)))));
    const k_len = 2 * radius + 1;
    var kernel: [49]f32 = undefined;
    var k_sum: f32 = 0.0;
    const inv_2s2 = 1.0 / (2.0 * sigma * sigma);
    for (0..k_len) |i| {
        const d: f32 = @as(f32, @floatFromInt(i)) - @as(f32, @floatFromInt(radius));
        const val = @exp(-d * d * inv_2s2);
        kernel[i] = val;
        k_sum += val;
    }
    for (0..k_len) |i| kernel[i] /= k_sum;

    const tmp = try gpa.alloc(f32, @as(usize, w) * @as(usize, h));
    defer gpa.free(tmp);

    const wi: isize = @intCast(w);
    const hi: isize = @intCast(h);
    const rad_i: isize = @intCast(radius);

    // Horizontal pass
    for (0..h) |y| {
        const row_off = y * @as(usize, w);
        for (0..w) |x| {
            const xi: isize = @intCast(x);
            var acc: f32 = 0.0;
            var ki: isize = -rad_i;
            while (ki <= rad_i) : (ki += 1) {
                const sx: usize = @intCast(std.math.clamp(xi + ki, 0, wi - 1));
                acc += @as(f32, @floatFromInt(src[row_off + sx])) * kernel[@intCast(ki + rad_i)];
            }
            tmp[row_off + x] = acc;
        }
    }

    // Vertical pass
    for (0..h) |y| {
        const yi: isize = @intCast(y);
        const row_off = y * @as(usize, w);
        for (0..w) |x| {
            var acc: f32 = 0.0;
            var ki: isize = -rad_i;
            while (ki <= rad_i) : (ki += 1) {
                const sy: usize = @intCast(std.math.clamp(yi + ki, 0, hi - 1));
                acc += tmp[sy * @as(usize, w) + x] * kernel[@intCast(ki + rad_i)];
            }
            dst[row_off + x] = @intFromFloat(std.math.clamp(@round(acc), 0.0, 255.0));
        }
    }
}

fn isHanziCp(cp: u21) bool {
    return cp >= 0x3400 and cp <= 0x9FFF;
}

fn isAsciiAlnum(cp: u21) bool {
    return (cp >= 'A' and cp <= 'Z') or (cp >= 'a' and cp <= 'z') or (cp >= '0' and cp <= '9');
}

fn isClosingPunct(cp: u21) bool {
    return switch (cp) {
        ',', '.', '!', '?', ':', ';', ')', ']', '}',
        '，', '。', '！', '？', '、', '；', '：', '…', '—',
        '）', '】', '》', '」', '』', '”', '’',
        => true,
        else => false,
    };
}

fn isOpeningPunct(cp: u21) bool {
    return switch (cp) {
        '(', '[', '{', '（', '【', '《', '「', '『', '“', '‘' => true,
        else => false,
    };
}

/// Inserts Pangu spacing between ASCII alphanumeric and CJK characters, while producing an
/// `orig_byte -> spaced_byte` table of length `orig.len + 1`.
fn panguSpaceWithMap(gpa: Allocator, orig: []const u8) !struct { text: []u8, byte_map: []u32 } {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var bmap = try gpa.alloc(u32, orig.len + 1);
    errdefer gpa.free(bmap);
    @memset(bmap, 0);

    var prev_cp: u21 = 0;
    var has_prev = false;
    var pos: usize = 0;
    while (pos < orig.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(orig[pos]) catch 1;
        const end_pos = @min(orig.len, pos + seq_len);
        const cp = std.unicode.utf8Decode(orig[pos..end_pos]) catch 0xFFFD;

        if (has_prev) {
            if ((isAsciiAlnum(prev_cp) and isHanziCp(cp)) or (isHanziCp(prev_cp) and isAsciiAlnum(cp))) {
                try out.append(gpa, ' ');
            }
        }

        const spaced_start: u32 = @intCast(out.items.len);
        for (pos..end_pos) |b| bmap[b] = spaced_start + @as(u32, @intCast(b - pos));
        try out.appendSlice(gpa, orig[pos..end_pos]);

        prev_cp = cp;
        has_prev = true;
        pos = end_pos;
    }
    bmap[orig.len] = @intCast(out.items.len);

    return .{
        .text = try out.toOwnedSlice(gpa),
        .byte_map = bmap,
    };
}

const WrappedSlice = struct {
    b0: usize,
    b1: usize,
};

fn trimSliceBounds(s: []const u8, b0_in: usize, b1_in: usize) WrappedSlice {
    var b0 = b0_in;
    var b1 = b1_in;
    while (b0 < b1 and s[b0] == ' ') : (b0 += 1) {}
    while (b1 > b0 and s[b1 - 1] == ' ') : (b1 -= 1) {}
    return .{ .b0 = b0, .b1 = b1 };
}

fn wrapBalancedLines(
    gpa: Allocator,
    shaper: Shaper,
    s: []const u8,
    style: c_int,
    size_px: f32,
    weight: f32,
    max_width: f32,
) ![]WrappedSlice {
    var rows: std.ArrayList(WrappedSlice) = .empty;
    errdefer rows.deinit(gpa);

    const trimmed = trimSliceBounds(s, 0, s.len);
    if (trimmed.b0 >= trimmed.b1) return rows.toOwnedSlice(gpa);

    if (shaper.measure(s[trimmed.b0..trimmed.b1], style, size_px, weight) <= max_width) {
        try rows.append(gpa, trimmed);
        return rows.toOwnedSlice(gpa);
    }

    // Collect valid UTF-8 break boundaries respecting whole ASCII words and CJK kinsoku
    const CpInfo = struct {
        cp: u21,
        b0: usize,
        b1: usize,
    };
    var cps: std.ArrayList(CpInfo) = .empty;
    defer cps.deinit(gpa);

    var pos: usize = trimmed.b0;
    while (pos < trimmed.b1) {
        const seq = std.unicode.utf8ByteSequenceLength(s[pos]) catch 1;
        const next_p = @min(trimmed.b1, pos + seq);
        const cp = std.unicode.utf8Decode(s[pos..next_p]) catch 0xFFFD;
        try cps.append(gpa, .{ .cp = cp, .b0 = pos, .b1 = next_p });
        pos = next_p;
    }

    const isAllowedBreak = struct {
        fn call(items: []const CpInfo, idx: usize) bool {
            if (idx == 0 or idx >= items.len) return false;
            const prev = items[idx - 1].cp;
            const curr = items[idx].cp;
            // Never split inside an ASCII word
            if (prev < 128 and curr < 128 and prev != ' ' and curr != ' ' and prev != '/' and prev != '-') {
                return false;
            }
            // Kinsoku: find first non-space char on line 2 and last non-space char on line 1
            var r = idx;
            while (r < items.len and items[r].cp == ' ') : (r += 1) {}
            if (r < items.len and isClosingPunct(items[r].cp)) return false;

            var l = idx;
            while (l > 0 and items[l - 1].cp == ' ') : (l -= 1) {}
            if (l > 0 and isOpeningPunct(items[l - 1].cp)) return false;
            return true;
        }
    }.call;

    // Try balanced 2-line split first
    var best_diff: f32 = 1.0e30;
    var best_pair: ?[2]WrappedSlice = null;
    for (1..cps.items.len) |idx| {
        if (!isAllowedBreak(cps.items, idx)) continue;
        const cut_byte = cps.items[idx].b0;
        const part_a = trimSliceBounds(s, trimmed.b0, cut_byte);
        const part_b = trimSliceBounds(s, cut_byte, trimmed.b1);
        if (part_a.b0 >= part_a.b1 or part_b.b0 >= part_b.b1) continue;
        const wa = shaper.measure(s[part_a.b0..part_a.b1], style, size_px, weight);
        const wb = shaper.measure(s[part_b.b0..part_b.b1], style, size_px, weight);
        if (@max(wa, wb) <= max_width) {
            const diff = @abs(wa - wb);
            if (diff < best_diff) {
                best_diff = diff;
                best_pair = .{ part_a, part_b };
            }
        }
    }
    if (best_pair) |pair| {
        try rows.append(gpa, pair[0]);
        try rows.append(gpa, pair[1]);
        return rows.toOwnedSlice(gpa);
    }

    // Greedy multi-line wrap fallback for arbitrarily long lines
    var cur_idx: usize = 0;
    while (cur_idx < cps.items.len) {
        while (cur_idx < cps.items.len and cps.items[cur_idx].cp == ' ') : (cur_idx += 1) {}
        if (cur_idx >= cps.items.len) break;

        const start_b = cps.items[cur_idx].b0;
        var best_end_idx = cur_idx + 1;
        var probe = cur_idx + 1;
        while (probe <= cps.items.len) : (probe += 1) {
            const end_b = cps.items[probe - 1].b1;
            const sub = trimSliceBounds(s, start_b, end_b);
            if (shaper.measure(s[sub.b0..sub.b1], style, size_px, weight) <= max_width) {
                if (probe == cps.items.len or isAllowedBreak(cps.items, probe)) {
                    best_end_idx = probe;
                }
            } else {
                break;
            }
        }
        // If a single unbroken token exceeds max_width, split at max fitting character
        if (best_end_idx == cur_idx + 1) {
            var p2 = cur_idx + 1;
            while (p2 <= cps.items.len) : (p2 += 1) {
                const end_b = cps.items[p2 - 1].b1;
                if (shaper.measure(s[start_b..end_b], style, size_px, weight) <= max_width) {
                    best_end_idx = p2;
                } else {
                    break;
                }
            }
        }
        const end_b = cps.items[best_end_idx - 1].b1;
        try rows.append(gpa, trimSliceBounds(s, start_b, end_b));
        cur_idx = best_end_idx;
    }

    return rows.toOwnedSlice(gpa);
}

/// Renders a single-line label (such as track title or artist name) without blur pyramid.
pub fn makeSimpleLabel(
    gpa: Allocator,
    shaper: Shaper,
    raw_text: []const u8,
    style: c_int,
    size_px: f32,
    weight: f32,
    curly_apostrophe: bool,
) !TextSprite {
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(gpa);

    if (curly_apostrophe) {
        for (raw_text) |ch| {
            if (ch == '\'') {
                try text_buf.appendSlice(gpa, "’");
            } else {
                try text_buf.append(gpa, ch);
            }
        }
    } else {
        try text_buf.appendSlice(gpa, raw_text);
    }

    const spaced = try panguSpaceWithMap(gpa, text_buf.items);
    defer gpa.free(spaced.text);
    defer gpa.free(spaced.byte_map);

    const w_f = @max(1.0, @ceil(shaper.measure(spaced.text, style, size_px, weight)));
    const h_f = size_px;
    const bmp_w: u32 = @intFromFloat(w_f + @as(f32, @floatFromInt(PAD * 2)) + 8.0);
    const bmp_h: u32 = @intFromFloat(h_f + @as(f32, @floatFromInt(PAD * 2)) + 8.0);

    const base_mask = try gpa.alloc(u8, @as(usize, bmp_w) * @as(usize, bmp_h));
    @memset(base_mask, 0);

    if (spaced.text.len > 0) {
        _ = lv_render_text(
            shaper.raw,
            spaced.text.ptr,
            spaced.text.len,
            style,
            size_px,
            weight,
            base_mask.ptr,
            @intCast(bmp_w),
            @intCast(bmp_h),
            @intCast(bmp_w),
            @floatFromInt(PAD),
            @as(f32, @floatFromInt(PAD)) + size_px * 0.84,
            null,
            0,
            null,
        );
    }

    var levels: [NUM_BLUR_LEVELS][]u8 = undefined;
    for (0..NUM_BLUR_LEVELS) |k| levels[k] = base_mask;

    return .{
        .logical_w = w_f,
        .logical_h = h_f,
        .bmp_w = bmp_w,
        .bmp_h = bmp_h,
        .levels = levels,
        .has_blur = false,
    };
}

/// Builds a lyric caption sprite supporting mixed CJK/Latin typography, optional bilingual
/// secondary translation, word-level karaoke spans, and a 5-level continuous Gaussian blur pyramid.
pub fn makeLyricCaption(
    gpa: Allocator,
    shaper: Shaper,
    primary_raw: []const u8,
    translation_raw: ?[]const u8,
    words: []const WordTiming,
) !TextSprite {
    const col_width: f32 = 945.0;
    const base_size: f32 = 78.0;
    const primary_weight: f32 = 725.0;
    const primary_leading: f32 = 90.0;

    const spaced_pri = try panguSpaceWithMap(gpa, primary_raw);
    defer gpa.free(spaced_pri.text);
    defer gpa.free(spaced_pri.byte_map);

    var chosen_size: f32 = base_size;
    var pri_rows: []WrappedSlice = &.{};
    var fit_single = false;
    {
        var pt: i32 = 78;
        while (pt >= 70) : (pt -= 1) {
            const ptf: f32 = @floatFromInt(pt);
            const trimmed = trimSliceBounds(spaced_pri.text, 0, spaced_pri.text.len);
            if (trimmed.b0 < trimmed.b1 and
                shaper.measure(spaced_pri.text[trimmed.b0..trimmed.b1], 0, ptf, primary_weight) <= col_width)
            {
                chosen_size = ptf;
                const single = try gpa.alloc(WrappedSlice, 1);
                single[0] = trimmed;
                pri_rows = single;
                fit_single = true;
                break;
            }
        }
    }
    if (!fit_single) {
        pri_rows = try wrapBalancedLines(gpa, shaper, spaced_pri.text, 0, base_size, primary_weight, col_width);
    }
    defer gpa.free(pri_rows);

    // Optional secondary translation layout
    const trans_size: f32 = 42.0;
    const trans_weight: f32 = 500.0;
    const trans_leading: f32 = 54.0;
    const trans_gap: f32 = 22.0;

    var spaced_tr_text: []u8 = &.{};
    defer if (spaced_tr_text.len > 0) gpa.free(spaced_tr_text);
    var tr_rows: []WrappedSlice = &.{};
    defer if (tr_rows.len > 0) gpa.free(tr_rows);

    if (translation_raw) |tr| {
        if (tr.len > 0) {
            const sp_tr = try panguSpaceWithMap(gpa, tr);
            gpa.free(sp_tr.byte_map);
            spaced_tr_text = sp_tr.text;
            tr_rows = try wrapBalancedLines(gpa, shaper, spaced_tr_text, 1, trans_size, trans_weight, col_width);
        }
    }

    var max_w: f32 = 1.0;
    for (pri_rows) |r| {
        max_w = @max(max_w, shaper.measure(spaced_pri.text[r.b0..r.b1], 0, chosen_size, primary_weight));
    }
    for (tr_rows) |r| {
        max_w = @max(max_w, shaper.measure(spaced_tr_text[r.b0..r.b1], 1, trans_size, trans_weight));
    }
    max_w = @ceil(max_w);

    const pri_h: f32 = if (pri_rows.len > 0)
        chosen_size + primary_leading * @as(f32, @floatFromInt(pri_rows.len - 1))
    else
        chosen_size;

    const tr_h: f32 = if (tr_rows.len > 0)
        trans_gap + trans_size + trans_leading * @as(f32, @floatFromInt(tr_rows.len - 1))
    else
        0.0;

    const logical_h = pri_h + tr_h;
    const bmp_w: u32 = @intFromFloat(max_w + @as(f32, @floatFromInt(PAD * 2)) + 12.0);
    const bmp_h: u32 = @intFromFloat(@ceil(logical_h) + @as(f32, @floatFromInt(PAD * 2)) + 16.0);
    const total_px = @as(usize, bmp_w) * @as(usize, bmp_h);

    const base_mask = try gpa.alloc(u8, total_px);
    errdefer gpa.free(base_mask);
    @memset(base_mask, 0);

    var row_bands = try gpa.alloc(RowBand, pri_rows.len);
    errdefer gpa.free(row_bands);

    var karaoke_list: std.ArrayList(KaraokeSpan) = .empty;
    errdefer karaoke_list.deinit(gpa);

    const max_clusters: usize = 512;
    const cluster_buf = try gpa.alloc(LvGlyphCluster, max_clusters);
    defer gpa.free(cluster_buf);

    for (pri_rows, 0..) |r, r_idx| {
        const baseline_y = @as(f32, @floatFromInt(PAD)) + chosen_size * 0.84 + primary_leading * @as(f32, @floatFromInt(r_idx));
        const band_top_f = @max(0.0, baseline_y - chosen_size * 0.98);
        const band_bot_f = @min(@as(f32, @floatFromInt(bmp_h)), baseline_y + chosen_size * 0.30);
        row_bands[r_idx] = .{
            .y0 = @intFromFloat(@floor(band_top_f)),
            .y1 = @intFromFloat(@ceil(band_bot_f)),
        };

        var num_clusters: usize = 0;
        const row_slice = spaced_pri.text[r.b0..r.b1];
        if (row_slice.len > 0) {
            _ = lv_render_text(
                shaper.raw,
                row_slice.ptr,
                row_slice.len,
                0,
                chosen_size,
                primary_weight,
                base_mask.ptr,
                @intCast(bmp_w),
                @intCast(bmp_h),
                @intCast(bmp_w),
                @floatFromInt(PAD),
                baseline_y,
                cluster_buf.ptr,
                max_clusters,
                &num_clusters,
            );
        }

        if (words.len > 0 and num_clusters > 0) {
            for (words) |wt| {
                const ob0 = @min(primary_raw.len, @as(usize, wt.byte_start));
                const ob1 = @min(primary_raw.len, @as(usize, wt.byte_end));
                if (ob1 <= ob0) continue;
                const sb0 = @as(usize, spaced_pri.byte_map[ob0]);
                const sb1 = @as(usize, spaced_pri.byte_map[ob1]);
                const ov0 = @max(sb0, r.b0);
                const ov1 = @min(sb1, r.b1);
                if (ov1 <= ov0) continue;

                const rel0: u32 = @intCast(ov0 - r.b0);
                const rel1: u32 = @intCast(ov1 - r.b0);

                var x0: f32 = 1.0e30;
                var x1: f32 = -1.0e30;
                for (cluster_buf[0..num_clusters]) |cl| {
                    if (cl.byte_offset >= rel0 and cl.byte_offset < rel1) {
                        if (cl.x_start < x0) x0 = cl.x_start;
                        if (cl.x_end > x1) x1 = cl.x_end;
                    }
                }
                if (x1 > x0) {
                    try karaoke_list.append(gpa, .{
                        .row = @intCast(r_idx),
                        .x0 = x0,
                        .x1 = x1,
                        .start = @floatCast(wt.start),
                        .end = @floatCast(wt.end),
                    });
                }
            }
        }
    }

    // Render secondary bilingual translation rows at 68% relative luminance
    if (tr_rows.len > 0) {
        const tr_temp = try gpa.alloc(u8, total_px);
        defer gpa.free(tr_temp);
        @memset(tr_temp, 0);

        const tr_top_base = @as(f32, @floatFromInt(PAD)) + pri_h + trans_gap + trans_size * 0.84;
        for (tr_rows, 0..) |r, r_idx| {
            const baseline_y = tr_top_base + trans_leading * @as(f32, @floatFromInt(r_idx));
            const row_slice = spaced_tr_text[r.b0..r.b1];
            if (row_slice.len > 0) {
                _ = lv_render_text(
                    shaper.raw,
                    row_slice.ptr,
                    row_slice.len,
                    1,
                    trans_size,
                    trans_weight,
                    tr_temp.ptr,
                    @intCast(bmp_w),
                    @intCast(bmp_h),
                    @intCast(bmp_w),
                    @floatFromInt(PAD),
                    baseline_y,
                    null,
                    0,
                    null,
                );
            }
        }

        for (0..total_px) |idx| {
            const ta: u32 = (@as(u32, tr_temp[idx]) * 174 + 127) / 255;
            if (ta > base_mask[idx]) base_mask[idx] = @intCast(ta);
        }
    }

    var levels: [NUM_BLUR_LEVELS][]u8 = undefined;
    levels[0] = base_mask;
    var built: usize = 1;
    errdefer {
        for (1..built) |k| gpa.free(levels[k]);
    }

    for (1..NUM_BLUR_LEVELS) |k| {
        const buf = try gpa.alloc(u8, total_px);
        levels[k] = buf;
        built += 1;
        try gaussianBlurGray(gpa, base_mask, buf, bmp_w, bmp_h, BLUR_SIGMAS[k]);
    }

    return .{
        .logical_w = max_w,
        .logical_h = logical_h,
        .bmp_w = bmp_w,
        .bmp_h = bmp_h,
        .levels = levels,
        .has_blur = true,
        .primary_rows = row_bands,
        .karaoke = try karaoke_list.toOwnedSlice(gpa),
    };
}

test "bilingual mixed-script lyric caption with karaoke spans and blur pyramid" {
    const gpa = std.testing.allocator;
    var shaper = try Shaper.init();
    defer shaper.deinit();

    const words = [_]WordTiming{
        .{ .byte_start = 0, .byte_end = 4, .start = 1.0, .end = 1.4 },
        .{ .byte_start = 4, .byte_end = 7, .start = 1.4, .end = 1.8 },
    };
    var cap = try makeLyricCaption(gpa, shaper, "Stay留", "留下来", &words);
    defer cap.deinit(gpa);

    try std.testing.expect(cap.bmp_w > 100);
    try std.testing.expect(cap.bmp_h > 100);
    try std.testing.expectEqual(@as(usize, 2), cap.karaoke.len);
    try std.testing.expect(cap.karaoke[1].x0 > cap.karaoke[0].x0);
}
