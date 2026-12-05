const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

extern fn lv_gb18030_to_utf8(data: [*]const u8, len: usize, out_len: *usize) ?[*]u8;
extern fn lv_free_buf(ptr: [*]u8) void;

pub const WordTiming = struct {
    byte_start: u32,
    byte_end: u32,
    start: f64,
    end: f64,
};

pub const LyricLine = struct {
    start: f64,
    end: ?f64 = null,
    text: []u8,
    translation: ?[]u8 = null,
    words: []WordTiming = &.{},

    pub fn deinit(self: *LyricLine, gpa: Allocator) void {
        gpa.free(self.text);
        if (self.translation) |tr| gpa.free(tr);
        if (self.words.len > 0) gpa.free(self.words);
    }

    pub fn clone(self: LyricLine, gpa: Allocator) !LyricLine {
        const txt = try gpa.dupe(u8, self.text);
        errdefer gpa.free(txt);
        const tr = if (self.translation) |t| try gpa.dupe(u8, t) else null;
        errdefer if (tr) |t| gpa.free(t);
        const w = if (self.words.len > 0) try gpa.dupe(WordTiming, self.words) else &[_]WordTiming{};
        return .{
            .start = self.start,
            .end = self.end,
            .text = txt,
            .translation = tr,
            .words = w,
        };
    }
};

pub const Lyrics = struct {
    lines: []LyricLine,
    title: ?[]u8 = null,
    artist: ?[]u8 = null,
    has_timestamps: bool = true,

    pub fn deinit(self: *Lyrics, gpa: Allocator) void {
        for (self.lines) |*line| line.deinit(gpa);
        gpa.free(self.lines);
        if (self.title) |t| gpa.free(t);
        if (self.artist) |a| gpa.free(a);
    }
};

fn trimAsciiAndSpace(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        if (s[start] <= ' ') {
            start += 1;
        } else if (start + 3 <= s.len and s[start] == 0xE3 and s[start + 1] == 0x80 and s[start + 2] == 0x80) {
            start += 3; // U+3000 ideographic space
        } else {
            break;
        }
    }
    var end: usize = s.len;
    while (end > start) {
        if (s[end - 1] <= ' ') {
            end -= 1;
        } else if (end >= start + 3 and s[end - 3] == 0xE3 and s[end - 2] == 0x80 and s[end - 1] == 0x80) {
            end -= 3;
        } else {
            break;
        }
    }
    return s[start..end];
}

fn isCreditLine(raw: []const u8) bool {
    const s = trimAsciiAndSpace(raw);
    if (s.len == 0) return false;

    const prefixes = [_][]const u8{
        "作词",                 "作曲",             "编曲",         "制作人",       "制作",
        "混音",                 "录音",             "母带",         "和声编写",     "吉他",
        "贝斯",                 "鼓",               "统筹",         "出品",         "词曲",
        "词",                   "曲",               "原唱",         "演唱",         "翻唱",
        "监制",                 "策划",             "封面",         "推广",         "发行",
        "版权",                 "制作统筹",         "音乐总监",     "音乐制作总监", "执行音乐总监",
        "执行音乐制作总监",     "灯光总监",         "灯光设计总监", "舞台总监",     "舞台创意总监",
        "官方指定音乐合作伙伴", "音乐合作伙伴",     "人声编辑",     "弦乐",         "和声",
        "OP",                   "SP",
    };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, s, p)) {
            const rest = trimAsciiAndSpace(s[p.len..]);
            if (std.mem.startsWith(u8, rest, ":") or std.mem.startsWith(u8, rest, "：")) return true;
        }
    }

    const ascii_prefixes = [_][]const u8{
        "lyrics by",   "lyrics",   "written by", "composed by",
        "composer",    "arranged by", "arranger", "producer",
        "produced by", "mixed by", "mastered by",
    };
    for (ascii_prefixes) |ap| {
        if (s.len > ap.len and std.ascii.eqlIgnoreCase(s[0..ap.len], ap)) {
            const rest = trimAsciiAndSpace(s[ap.len..]);
            if (std.mem.startsWith(u8, rest, ":") or std.mem.startsWith(u8, rest, "：")) return true;
        }
    }
    return false;
}

fn isRightsNotice(raw: []const u8) bool {
    var s = trimAsciiAndSpace(raw);
    if (std.mem.startsWith(u8, s, "(")) {
        s = s[1..];
    } else if (std.mem.startsWith(u8, s, "（")) {
        s = s["（".len..];
    }
    if (!std.mem.startsWith(u8, s, "未经")) return false;
    const after = s["未经".len..];
    const has_auth = std.mem.startsWith(u8, after, "著作权人") or
        std.mem.startsWith(u8, after, "版权方") or
        std.mem.startsWith(u8, after, "授权") or
        std.mem.startsWith(u8, after, "许可");
    if (!has_auth) return false;
    return std.mem.findPosLinear(u8, after, 0, "翻唱") != null or
        std.mem.findPosLinear(u8, after, 0, "翻录") != null or
        std.mem.findPosLinear(u8, after, 0, "使用") != null or
        std.mem.findPosLinear(u8, after, 0, "转载") != null;
}

fn isGlossAllowedChar(cp: u21) bool {
    return (cp >= 0x3400 and cp <= 0x9FFF) or
        cp == ' ' or cp == '，' or cp == '、' or cp == '！' or cp == '。' or cp == '？';
}

/// Filters credits/rights notices and removes NetEase inline CJK glosses attached directly to ASCII words.
pub fn cleanSungLine(gpa: Allocator, raw: []const u8) ![]u8 {
    if (isCreditLine(raw) or isRightsNotice(raw)) {
        return gpa.dupe(u8, "");
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var i: usize = 0;
    while (i < raw.len) {
        if (i > 0 and std.ascii.isAlphabetic(raw[i - 1])) {
            var open_len: usize = 0;
            if (raw[i] == '(') {
                open_len = 1;
            } else if (std.mem.startsWith(u8, raw[i..], "（")) {
                open_len = "（".len;
            }
            if (open_len > 0) {
                var j = i + open_len;
                var char_count: usize = 0;
                var first_is_han = false;
                var valid_gloss = false;
                var after_close: usize = j;

                while (j < raw.len) {
                    if (raw[j] == ')') {
                        valid_gloss = first_is_han and char_count >= 1 and char_count <= 33;
                        after_close = j + 1;
                        break;
                    } else if (std.mem.startsWith(u8, raw[j..], "）")) {
                        valid_gloss = first_is_han and char_count >= 1 and char_count <= 33;
                        after_close = j + "）".len;
                        break;
                    }
                    const seq_len = std.unicode.utf8ByteSequenceLength(raw[j]) catch break;
                    if (j + seq_len > raw.len) break;
                    const cp = std.unicode.utf8Decode(raw[j .. j + seq_len]) catch break;
                    if (char_count == 0) {
                        if (cp < 0x3400 or cp > 0x9FFF) break;
                        first_is_han = true;
                    } else if (!isGlossAllowedChar(cp)) {
                        break;
                    }
                    char_count += 1;
                    if (char_count > 33) break;
                    j += seq_len;
                }

                if (valid_gloss) {
                    i = after_close;
                    continue;
                }
            }
        }
        try out.append(gpa, raw[i]);
        i += 1;
    }

    const trimmed = trimAsciiAndSpace(out.items);
    const result = try gpa.dupe(u8, trimmed);
    out.deinit(gpa);
    return result;
}

/// Parses `[mm:ss.xx]` or `<mm:ss.xx>` starting at `s[0]` (given `open_ch` and `close_ch`).
fn parseTimeTag(s: []const u8, open_ch: u8, close_ch: u8) ?struct { time: f64, len: usize } {
    if (s.len < 6 or s[0] != open_ch) return null;
    var i: usize = 1;
    const min_start = i;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
    if (i == min_start or i >= s.len or s[i] != ':') return null;
    const minutes = std.fmt.parseInt(u32, s[min_start..i], 10) catch return null;
    i += 1;

    const sec_start = i;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
    if (i == sec_start or i - sec_start > 2) return null;
    const seconds = std.fmt.parseInt(u32, s[sec_start..i], 10) catch return null;
    if (seconds >= 60) return null;

    var frac: f64 = 0.0;
    if (i < s.len and (s[i] == '.' or s[i] == ':')) {
        i += 1;
        const frac_start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
        if (i == frac_start) return null;
        var scale: f64 = 0.1;
        for (s[frac_start..i]) |d| {
            frac += @as(f64, @floatFromInt(d - '0')) * scale;
            scale *= 0.1;
        }
    }

    if (i >= s.len or s[i] != close_ch) return null;
    const total = @as(f64, @floatFromInt(minutes * 60 + seconds)) + frac;
    return .{ .time = total, .len = i + 1 };
}

/// Parses NetEase YRC line: `[start_ms,dur_ms](w_start_ms,w_dur_ms,0)word...`
fn parseYrcLine(gpa: Allocator, line: []const u8, filter_credits: bool) !?LyricLine {
    if (line.len < 5 or line[0] != '[') return null;
    const close_br = std.mem.findScalarPos(u8, line, 1, ']') orelse return null;
    const header = line[1..close_br];
    const comma = std.mem.findScalar(u8, header, ',') orelse return null;
    const line_start_ms = std.fmt.parseInt(u64, header[0..comma], 10) catch return null;
    const line_dur_ms = std.fmt.parseInt(u64, header[comma + 1 ..], 10) catch return null;

    const body = line[close_br + 1 ..];
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(gpa);
    var words: std.ArrayList(WordTiming) = .empty;
    errdefer words.deinit(gpa);

    var i: usize = 0;
    while (i < body.len) {
        if (body[i] == '(') {
            if (std.mem.findScalarPos(u8, body, i + 1, ')')) |end_p| {
                const meta = body[i + 1 .. end_p];
                var it = std.mem.splitScalar(u8, meta, ',');
                const ws_str = it.next() orelse "";
                const wd_str = it.next() orelse "";
                if (std.fmt.parseInt(u64, ws_str, 10)) |ws_ms| {
                    if (std.fmt.parseInt(u64, wd_str, 10)) |wd_ms| {
                        var j = end_p + 1;
                        while (j < body.len and body[j] != '(') : (j += 1) {}
                        const seg = body[end_p + 1 .. j];
                        if (seg.len > 0) {
                            const b0: u32 = @intCast(text_buf.items.len);
                            try text_buf.appendSlice(gpa, seg);
                            const b1: u32 = @intCast(text_buf.items.len);
                            const w_start = @as(f64, @floatFromInt(ws_ms)) / 1000.0;
                            const w_end = @as(f64, @floatFromInt(ws_ms + wd_ms)) / 1000.0;
                            try words.append(gpa, .{
                                .byte_start = b0,
                                .byte_end = b1,
                                .start = w_start,
                                .end = @max(w_start + 0.02, w_end),
                            });
                        }
                        i = j;
                        continue;
                    } else |_| {}
                } else |_| {}
            }
        }
        try text_buf.append(gpa, body[i]);
        i += 1;
    }

    const raw_text = trimAsciiAndSpace(text_buf.items);
    if (raw_text.len == 0) {
        words.deinit(gpa);
        return null;
    }
    if (filter_credits and (isCreditLine(raw_text) or isRightsNotice(raw_text))) {
        words.deinit(gpa);
        return null;
    }

    // Adjust word byte offsets if leading spaces were trimmed
    const lead_trim: u32 = @intCast(@intFromPtr(raw_text.ptr) - @intFromPtr(text_buf.items.ptr));
    const final_len: u32 = @intCast(raw_text.len);
    var kept_words: std.ArrayList(WordTiming) = .empty;
    errdefer kept_words.deinit(gpa);
    for (words.items) |w| {
        if (w.byte_end <= lead_trim or w.byte_start >= lead_trim + final_len) continue;
        const nb0 = if (w.byte_start > lead_trim) w.byte_start - lead_trim else 0;
        const nb1 = @min(final_len, w.byte_end - lead_trim);
        if (nb1 > nb0) {
            try kept_words.append(gpa, .{
                .byte_start = nb0,
                .byte_end = nb1,
                .start = w.start,
                .end = w.end,
            });
        }
    }
    words.deinit(gpa);

    const start_s = @as(f64, @floatFromInt(line_start_ms)) / 1000.0;
    const end_s = @as(f64, @floatFromInt(line_start_ms + line_dur_ms)) / 1000.0;
    const text_owned = try gpa.dupe(u8, raw_text);
    errdefer gpa.free(text_owned);

    return LyricLine{
        .start = start_s,
        .end = if (end_s > start_s) end_s else null,
        .text = text_owned,
        .words = try kept_words.toOwnedSlice(gpa),
    };
}

/// Parses inline `<mm:ss.xx>` Enhanced LRC word tags inside a line's body.
fn parseEnhancedBody(
    gpa: Allocator,
    line_start: f64,
    body_raw: []const u8,
) !struct { text: []u8, words: []WordTiming, line_end: ?f64 } {
    const RawPiece = struct {
        time: f64,
        b0: u32,
        b1: u32,
    };

    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(gpa);
    var pieces: std.ArrayList(RawPiece) = .empty;
    defer pieces.deinit(gpa);

    var has_word_tags = false;
    var cur_time = line_start;
    var trailing_end: ?f64 = null;

    var i: usize = 0;
    while (i < body_raw.len) {
        if (body_raw[i] == '<') {
            if (parseTimeTag(body_raw[i..], '<', '>')) |tag| {
                has_word_tags = true;
                cur_time = tag.time;
                i += tag.len;
                const seg_start = i;
                while (i < body_raw.len) {
                    if (body_raw[i] == '<' and parseTimeTag(body_raw[i..], '<', '>') != null) break;
                    i += 1;
                }
                const seg = body_raw[seg_start..i];
                if (seg.len > 0) {
                    const b0: u32 = @intCast(text_buf.items.len);
                    try text_buf.appendSlice(gpa, seg);
                    const b1: u32 = @intCast(text_buf.items.len);
                    try pieces.append(gpa, .{ .time = cur_time, .b0 = b0, .b1 = b1 });
                    trailing_end = null;
                } else {
                    trailing_end = cur_time;
                }
                continue;
            }
        }
        const seg_start = i;
        while (i < body_raw.len) {
            if (body_raw[i] == '<' and parseTimeTag(body_raw[i..], '<', '>') != null) break;
            i += 1;
        }
        const seg = body_raw[seg_start..i];
        if (seg.len > 0) {
            const b0: u32 = @intCast(text_buf.items.len);
            try text_buf.appendSlice(gpa, seg);
            const b1: u32 = @intCast(text_buf.items.len);
            try pieces.append(gpa, .{ .time = cur_time, .b0 = b0, .b1 = b1 });
        }
    }

    const trimmed = trimAsciiAndSpace(text_buf.items);
    const text_owned = try gpa.dupe(u8, trimmed);
    errdefer gpa.free(text_owned);

    if (!has_word_tags or trimmed.len == 0 or pieces.items.len == 0) {
        return .{ .text = text_owned, .words = &.{}, .line_end = null };
    }

    const lead_trim: u32 = @intCast(@intFromPtr(trimmed.ptr) - @intFromPtr(text_buf.items.ptr));
    const final_len: u32 = @intCast(trimmed.len);

    var words: std.ArrayList(WordTiming) = .empty;
    errdefer words.deinit(gpa);

    for (pieces.items, 0..) |p, idx| {
        if (p.b1 <= lead_trim or p.b0 >= lead_trim + final_len) continue;
        const nb0 = if (p.b0 > lead_trim) p.b0 - lead_trim else 0;
        const nb1 = @min(final_len, p.b1 - lead_trim);
        if (nb1 <= nb0) continue;

        const next_t = if (idx + 1 < pieces.items.len)
            pieces.items[idx + 1].time
        else if (trailing_end) |te|
            te
        else
            p.time + 0.32;

        try words.append(gpa, .{
            .byte_start = nb0,
            .byte_end = nb1,
            .start = p.time,
            .end = @max(p.time + 0.02, next_t),
        });
    }

    return .{
        .text = text_owned,
        .words = try words.toOwnedSlice(gpa),
        .line_end = trailing_end,
    };
}

pub fn parseLyricsText(gpa: Allocator, raw_utf8: []const u8, filter_credits: bool) !Lyrics {
    var content = raw_utf8;
    if (std.mem.startsWith(u8, content, "\xEF\xBB\xBF")) {
        content = content[3..];
    }

    var title: ?[]u8 = null;
    errdefer if (title) |t| gpa.free(t);
    var artist: ?[]u8 = null;
    errdefer if (artist) |a| gpa.free(a);
    var offset_sec: f64 = 0.0;

    var timed_rows: std.ArrayList(LyricLine) = .empty;
    errdefer {
        for (timed_rows.items) |*r| r.deinit(gpa);
        timed_rows.deinit(gpa);
    }

    var plain_rows: std.ArrayList([]u8) = .empty;
    defer {
        for (plain_rows.items) |p| gpa.free(p);
        plain_rows.deinit(gpa);
    }

    var line_it = std.mem.splitScalar(u8, content, '\n');
    while (line_it.next()) |raw_line_cr| {
        const line = std.mem.trimEnd(u8, raw_line_cr, "\r");
        const trimmed = trimAsciiAndSpace(line);
        if (trimmed.len == 0) continue;

        // Skip NetEase YRC JSON metadata lines `{...}`
        if (trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}') continue;

        // Check `[tag:value]` metadata
        if (trimmed[0] == '[' and trimmed[trimmed.len - 1] == ']' and std.mem.findScalar(u8, trimmed, ']') == trimmed.len - 1) {
            if (std.mem.findScalarPos(u8, trimmed, 1, ':')) |colon| {
                const tag_key = trimmed[1..colon];
                var all_alpha = tag_key.len > 0;
                for (tag_key) |ch| {
                    if (!std.ascii.isAlphabetic(ch)) {
                        all_alpha = false;
                        break;
                    }
                }
                if (all_alpha) {
                    const val = trimAsciiAndSpace(trimmed[colon + 1 .. trimmed.len - 1]);
                    if (std.ascii.eqlIgnoreCase(tag_key, "ti") and val.len > 0) {
                        if (title) |old| gpa.free(old);
                        title = try gpa.dupe(u8, val);
                    } else if (std.ascii.eqlIgnoreCase(tag_key, "ar") and val.len > 0) {
                        if (artist) |old| gpa.free(old);
                        artist = try gpa.dupe(u8, val);
                    } else if (std.ascii.eqlIgnoreCase(tag_key, "offset")) {
                        if (std.fmt.parseInt(i64, val, 10)) |ms| {
                            offset_sec = @as(f64, @floatFromInt(ms)) / 1000.0;
                        } else |_| {}
                    }
                    continue;
                }
            }
        }

        // Check NetEase YRC line `[start_ms,dur_ms](...)`
        if (try parseYrcLine(gpa, trimmed, filter_credits)) |yrc_line| {
            try timed_rows.append(gpa, yrc_line);
            continue;
        }

        // Parse 1 or more `[mm:ss.xx]` stamps on the line
        var stamps: std.ArrayList(f64) = .empty;
        defer stamps.deinit(gpa);
        var last_stamp_end: usize = 0;
        var pos: usize = 0;
        while (pos < line.len) {
            if (line[pos] == '[') {
                if (parseTimeTag(line[pos..], '[', ']')) |st| {
                    try stamps.append(gpa, st.time);
                    pos += st.len;
                    last_stamp_end = pos;
                    continue;
                }
            }
            pos += 1;
        }

        if (stamps.items.len > 0) {
            const body = line[last_stamp_end..];
            for (stamps.items) |st_time| {
                var parsed = try parseEnhancedBody(gpa, st_time, body);
                if (filter_credits and parsed.text.len > 0) {
                    const cleaned = try cleanSungLine(gpa, parsed.text);
                    if (cleaned.len == 0) {
                        gpa.free(cleaned);
                        gpa.free(parsed.text);
                        if (parsed.words.len > 0) gpa.free(parsed.words);
                        continue;
                    }
                    if (!std.mem.eql(u8, cleaned, parsed.text)) {
                        gpa.free(parsed.text);
                        parsed.text = cleaned;
                        if (parsed.words.len > 0) {
                            gpa.free(parsed.words);
                            parsed.words = &.{};
                        }
                    } else {
                        gpa.free(cleaned);
                    }
                }
                try timed_rows.append(gpa, .{
                    .start = st_time,
                    .end = parsed.line_end,
                    .text = parsed.text,
                    .words = parsed.words,
                });
            }
        } else {
            const cleaned = try cleanSungLine(gpa, trimmed);
            if (cleaned.len > 0) {
                try plain_rows.append(gpa, cleaned);
            } else {
                gpa.free(cleaned);
            }
        }
    }

    if (timed_rows.items.len == 0 and plain_rows.items.len > 0) {
        var untimed = try gpa.alloc(LyricLine, plain_rows.items.len);
        for (plain_rows.items, 0..) |p, idx| {
            untimed[idx] = .{
                .start = @as(f64, @floatFromInt(idx)) * 3.0,
                .text = try gpa.dupe(u8, p),
            };
        }
        return .{
            .lines = untimed,
            .title = title,
            .artist = artist,
            .has_timestamps = false,
        };
    }

    // Apply LRC [offset:] and stable sort by start timestamp
    if (offset_sec != 0.0) {
        for (timed_rows.items) |*row| {
            row.start = @max(0.0, row.start - offset_sec);
            if (row.end) |e| row.end = @max(row.start, e - offset_sec);
            for (row.words) |*w| {
                w.start = @max(0.0, w.start - offset_sec);
                w.end = @max(w.start + 0.02, w.end - offset_sec);
            }
        }
    }

    const SortCtx = struct {
        pub fn lessThan(_: void, a: LyricLine, b: LyricLine) bool {
            return a.start < b.start;
        }
    };
    std.sort.block(LyricLine, timed_rows.items, {}, SortCtx.lessThan);

    // Group identical timestamps into primary + bilingual translation
    var merged: std.ArrayList(LyricLine) = .empty;
    errdefer {
        for (merged.items) |*m| m.deinit(gpa);
        merged.deinit(gpa);
    }

    for (timed_rows.items) |*row| {
        if (merged.items.len > 0) {
            var prev = &merged.items[merged.items.len - 1];
            if (@abs(row.start - prev.start) <= 0.015) {
                if (row.text.len == 0) {
                    row.deinit(gpa);
                    continue;
                }
                if (prev.text.len == 0) {
                    prev.deinit(gpa);
                    prev.* = row.*;
                    row.* = .{ .start = 0, .text = try gpa.dupe(u8, "") };
                    row.deinit(gpa);
                    continue;
                }
                if (!std.mem.eql(u8, prev.text, row.text)) {
                    if (prev.translation) |old_tr| {
                        if (!std.mem.eql(u8, old_tr, row.text)) {
                            const joined = try std.fmt.allocPrint(gpa, "{s}  {s}", .{ old_tr, row.text });
                            gpa.free(old_tr);
                            prev.translation = joined;
                        }
                    } else {
                        prev.translation = try gpa.dupe(u8, row.text);
                    }
                }
                row.deinit(gpa);
                continue;
            }
        }
        try merged.append(gpa, row.*);
    }
    // Ownership of surviving rows transferred to `merged`; free only the backing array of `timed_rows`.
    timed_rows.items.len = 0;
    timed_rows.deinit(gpa);

    return .{
        .lines = try merged.toOwnedSlice(gpa),
        .title = title,
        .artist = artist,
        .has_timestamps = true,
    };
}

fn decodeToUtf8(gpa: Allocator, bytes: []const u8) ![]u8 {
    if (bytes.len >= 2 and bytes[0] == 0xFF and bytes[1] == 0xFE) {
        const u16_len = (bytes.len - 2) / 2;
        const u16_buf = try gpa.alloc(u16, u16_len);
        defer gpa.free(u16_buf);
        for (0..u16_len) |i| {
            u16_buf[i] = std.mem.readInt(u16, bytes[2 + i * 2 ..][0..2], .little);
        }
        return std.unicode.utf16LeToUtf8Alloc(gpa, u16_buf);
    }
    if (bytes.len >= 2 and bytes[0] == 0xFE and bytes[1] == 0xFF) {
        const u16_len = (bytes.len - 2) / 2;
        const u16_buf = try gpa.alloc(u16, u16_len);
        defer gpa.free(u16_buf);
        for (0..u16_len) |i| {
            u16_buf[i] = std.mem.readInt(u16, bytes[2 + i * 2 ..][0..2], .big);
        }
        return std.unicode.utf16LeToUtf8Alloc(gpa, u16_buf);
    }
    if (std.unicode.utf8ValidateSlice(bytes)) {
        return gpa.dupe(u8, bytes);
    }
    var out_len: usize = 0;
    if (lv_gb18030_to_utf8(bytes.ptr, bytes.len, &out_len)) |c_buf| {
        defer lv_free_buf(c_buf);
        return gpa.dupe(u8, c_buf[0..out_len]);
    }
    return error.InvalidLyricsEncoding;
}

pub fn readLrcFile(gpa: Allocator, io: Io, path: []const u8) !Lyrics {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.size > 16 * 1024 * 1024) return error.LyricsFileTooLarge;
    const raw = try gpa.alloc(u8, @intCast(stat.size));
    defer gpa.free(raw);

    var r_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &r_buf);
    try reader.interface.readSliceAll(raw);

    const utf8 = try decodeToUtf8(gpa, raw);
    defer gpa.free(utf8);
    return parseLyricsText(gpa, utf8, false);
}

fn formatStamp(writer: *Io.Writer, ch_open: u8, ch_close: u8, time_sec: f64) !void {
    const clamped = @max(0.0, time_sec);
    const total_cs: u64 = @intFromFloat(@round(clamped * 100.0));
    const minutes = total_cs / 6000;
    const rem_cs = total_cs % 6000;
    const secs = rem_cs / 100;
    const cs = rem_cs % 100;
    try writer.print("{c}{d:0>2}:{d:0>2}.{d:0>2}{c}", .{ ch_open, minutes, secs, cs, ch_close });
}

pub fn serializeLrc(gpa: Allocator, lyrics: Lyrics, title: []const u8, artist: []const u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;

    try w.print("[ti:{s}]\n[ar:{s}]\n\n", .{ title, artist });
    for (lyrics.lines) |line| {
        try formatStamp(w, '[', ']', line.start);
        if (line.words.len > 0 and line.text.len > 0) {
            var cursor: u32 = 0;
            for (line.words) |wt| {
                if (wt.byte_start > cursor and wt.byte_start <= line.text.len) {
                    try w.writeAll(line.text[cursor..wt.byte_start]);
                }
                if (wt.byte_end > wt.byte_start and wt.byte_end <= line.text.len) {
                    try formatStamp(w, '<', '>', wt.start);
                    try w.writeAll(line.text[wt.byte_start..wt.byte_end]);
                    cursor = wt.byte_end;
                }
            }
            if (cursor < line.text.len) {
                try w.writeAll(line.text[cursor..]);
            }
            const tail_end = line.end orelse line.words[line.words.len - 1].end;
            try formatStamp(w, '<', '>', tail_end);
            try w.writeByte('\n');
        } else {
            try w.print("{s}\n", .{line.text});
        }

        if (line.translation) |tr| {
            if (tr.len > 0) {
                try formatStamp(w, '[', ']', line.start);
                try w.print("{s}\n", .{tr});
            }
        }
    }

    return aw.toOwnedSlice();
}

pub fn urlEncode(gpa: Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const hex = "0123456789ABCDEF";
    for (input) |b| {
        if (std.ascii.isAlphanumeric(b) or b == '-' or b == '_' or b == '.' or b == '~') {
            try out.append(gpa, b);
        } else {
            try out.appendSlice(gpa, &.{ '%', hex[b >> 4], hex[b & 0x0F] });
        }
    }
    return out.toOwnedSlice(gpa);
}

pub fn httpGetBytes(gpa: Allocator, io: Io, url: []const u8, referer: ?[]const u8) ![]u8 {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    var extra_buf: [3]std.http.Header = undefined;
    var extra_len: usize = 0;
    extra_buf[extra_len] = .{ .name = "Accept", .value = "*/*" };
    extra_len += 1;
    if (referer) |ref| {
        extra_buf[extra_len] = .{ .name = "Referer", .value = ref };
        extra_len += 1;
    }

    var body: Io.Writer.Allocating = .init(gpa);
    defer body.deinit();

    const res = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
        .headers = .{
            .user_agent = .{ .override = "Mozilla/5.0" },
        },
        .extra_headers = extra_buf[0..extra_len],
    });
    if (res.status != .ok) {
        return error.HttpStatusNotOk;
    }
    return body.toOwnedSlice();
}

pub fn parseNeteaseSongId(gpa: Allocator, source: []const u8) ![]u8 {
    var all_digits = source.len > 0;
    for (source) |ch| {
        if (!std.ascii.isDigit(ch)) {
            all_digits = false;
            break;
        }
    }
    if (all_digits) return gpa.dupe(u8, source);

    const uri = std.Uri.parse(source) catch return error.InvalidSource;
    const host_raw = if (uri.host) |h| switch (h) {
        .raw => |r| r,
        .percent_encoded => |p| p,
    } else return error.InvalidSource;

    const ok_host = std.ascii.eqlIgnoreCase(host_raw, "music.163.com") or
        std.ascii.eqlIgnoreCase(host_raw, "y.music.163.com") or
        std.ascii.eqlIgnoreCase(host_raw, "m.music.163.com");
    if (!ok_host) return error.InvalidSource;

    // Look for `?id=123` or `&id=123` or `/song/123` across the full source string
    const patterns = [_][]const u8{ "?id=", "&id=", "/song/" };
    for (patterns) |pat| {
        if (std.mem.findPosLinear(u8, source, 0, pat)) |idx| {
            const d_start = idx + pat.len;
            var d_end = d_start;
            while (d_end < source.len and std.ascii.isDigit(source[d_end])) : (d_end += 1) {}
            if (d_end > d_start) return gpa.dupe(u8, source[d_start..d_end]);
        }
    }
    return error.InvalidSource;
}

fn attachTranslations(gpa: Allocator, base: *Lyrics, trans: Lyrics) !void {
    for (base.lines) |*line| {
        if (line.translation != null) continue;
        var best_diff: f64 = 0.55;
        var best_txt: ?[]const u8 = null;
        for (trans.lines) |tl| {
            if (tl.text.len == 0) continue;
            const d = @abs(tl.start - line.start);
            if (d < best_diff) {
                best_diff = d;
                best_txt = tl.text;
            }
        }
        if (best_txt) |bt| {
            if (!std.mem.eql(u8, bt, line.text)) {
                line.translation = try gpa.dupe(u8, bt);
            }
        }
    }
}

fn fetchNetease(gpa: Allocator, io: Io, title: []const u8, source: ?[]const u8, log_writer: *Io.Writer) !Lyrics {
    const song_id = if (source) |src|
        try parseNeteaseSongId(gpa, src)
    else blk: {
        const enc = try urlEncode(gpa, title);
        defer gpa.free(enc);
        const search_url = try std.fmt.allocPrint(
            gpa,
            "https://music.163.com/api/search/get?s={s}&type=1&limit=8",
            .{enc},
        );
        defer gpa.free(search_url);

        const body = try httpGetBytes(gpa, io, search_url, "https://music.163.com/");
        defer gpa.free(body);

        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
        defer parsed.deinit();

        const root = parsed.value;
        if (root != .object) return error.NeteaseApiError;
        if (root.object.get("code")) |c| {
            if (c == .integer and c.integer != 200) return error.NeteaseApiError;
        }
        const res_obj = root.object.get("result") orelse return error.SongNotFound;
        if (res_obj != .object) return error.SongNotFound;
        const songs_val = res_obj.object.get("songs") orelse return error.SongNotFound;
        if (songs_val != .array or songs_val.array.items.len == 0) return error.SongNotFound;

        var chosen = songs_val.array.items[0];
        for (songs_val.array.items) |item| {
            if (item == .object) {
                if (item.object.get("name")) |nm| {
                    if (nm == .string and std.ascii.eqlIgnoreCase(nm.string, title)) {
                        chosen = item;
                        break;
                    }
                }
            }
        }
        if (chosen != .object) return error.SongNotFound;
        const id_val = chosen.object.get("id") orelse return error.SongNotFound;
        const id_int: i64 = switch (id_val) {
            .integer => |v| v,
            else => return error.SongNotFound,
        };
        const name_str = if (chosen.object.get("name")) |nm| (if (nm == .string) nm.string else title) else title;

        var artists_buf: std.ArrayList(u8) = .empty;
        defer artists_buf.deinit(gpa);
        if (chosen.object.get("artists")) |arts| {
            if (arts == .array) {
                for (arts.array.items) |art| {
                    if (art == .object) {
                        if (art.object.get("name")) |an| {
                            if (an == .string) {
                                if (artists_buf.items.len > 0) try artists_buf.appendSlice(gpa, " / ");
                                try artists_buf.appendSlice(gpa, an.string);
                            }
                        }
                    }
                }
            }
        }
        try log_writer.print("网易云选曲：{s} · {s}（{d}）\n", .{ name_str, artists_buf.items, id_int });
        try log_writer.flush();
        break :blk try std.fmt.allocPrint(gpa, "{d}", .{id_int});
    };
    defer gpa.free(song_id);

    const lyric_url = try std.fmt.allocPrint(
        gpa,
        "https://music.163.com/api/song/lyric?id={s}&lv=-1&tv=-1&yv=-1",
        .{song_id},
    );
    defer gpa.free(lyric_url);

    const body = try httpGetBytes(gpa, io, lyric_url, "https://music.163.com/");
    defer gpa.free(body);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.NeteaseApiError;
    if (root.object.get("code")) |c| {
        if (c == .integer and c.integer != 200) return error.NeteaseApiError;
    }

    var base_lyrics: ?Lyrics = null;
    errdefer if (base_lyrics) |*bl| bl.deinit(gpa);

    // Prefer verbatim word-level YRC if available
    if (root.object.get("yrc")) |yrc_obj| {
        if (yrc_obj == .object) {
            if (yrc_obj.object.get("lyric")) |yr_str| {
                if (yr_str == .string and yr_str.string.len > 0) {
                    var cand = try parseLyricsText(gpa, yr_str.string, true);
                    if (cand.lines.len > 0 and cand.has_timestamps) {
                        base_lyrics = cand;
                    } else {
                        cand.deinit(gpa);
                    }
                }
            }
        }
    }

    if (base_lyrics == null) {
        if (root.object.get("lrc")) |lrc_obj| {
            if (lrc_obj == .object) {
                if (lrc_obj.object.get("lyric")) |lr_str| {
                    if (lr_str == .string and lr_str.string.len > 0) {
                        var cand = try parseLyricsText(gpa, lr_str.string, true);
                        if (cand.lines.len > 0) {
                            base_lyrics = cand;
                        } else {
                            cand.deinit(gpa);
                        }
                    }
                }
            }
        }
    }

    var result = base_lyrics orelse return error.NoUsableLyrics;
    errdefer result.deinit(gpa);

    // Attach official NetEase translated lyrics (`tlyric`) if present
    if (root.object.get("tlyric")) |tl_obj| {
        if (tl_obj == .object) {
            if (tl_obj.object.get("lyric")) |tl_str| {
                if (tl_str == .string and tl_str.string.len > 0) {
                    var trans = try parseLyricsText(gpa, tl_str.string, true);
                    defer trans.deinit(gpa);
                    if (trans.lines.len > 0 and trans.has_timestamps) {
                        try attachTranslations(gpa, &result, trans);
                    }
                }
            }
        }
    }

    return result;
}

fn fetchLrclib(gpa: Allocator, io: Io, title: []const u8, log_writer: *Io.Writer) !Lyrics {
    const enc = try urlEncode(gpa, title);
    defer gpa.free(enc);
    const url = try std.fmt.allocPrint(gpa, "https://lrclib.net/api/search?q={s}", .{enc});
    defer gpa.free(url);

    const body = try httpGetBytes(gpa, io, url, null);
    defer gpa.free(body);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    if (parsed.value != .array or parsed.value.array.items.len == 0) return error.SongNotFound;

    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        if (item.object.get("syncedLyrics")) |sl| {
            if (sl == .string and sl.string.len > 0) {
                var cand = try parseLyricsText(gpa, sl.string, true);
                if (cand.lines.len > 0) {
                    const t_name = if (item.object.get("trackName")) |tn| (if (tn == .string) tn.string else title) else title;
                    const a_name = if (item.object.get("artistName")) |an| (if (an == .string) an.string else "") else "";
                    try log_writer.print("LRCLIB 选曲：{s} · {s}\n", .{ t_name, a_name });
                    try log_writer.flush();
                    return cand;
                }
                cand.deinit(gpa);
            }
        }
    }
    return error.NoUsableLyrics;
}

pub fn fetchOnlineLyrics(gpa: Allocator, io: Io, title: []const u8, source: ?[]const u8, log_writer: *Io.Writer) !Lyrics {
    if (fetchNetease(gpa, io, title, source, log_writer)) |res| {
        return res;
    } else |err| {
        if (source != null) return err;
        return fetchLrclib(gpa, io, title, log_writer) catch return err;
    }
}

test "enhanced bilingual LRC parse, gloss strip, and lossless roundtrip" {
    const gpa = std.testing.allocator;

    const cleaned = try cleanSungLine(gpa, "Stay(停留) with me (yeah)");
    defer gpa.free(cleaned);
    try std.testing.expectEqualStrings("Stay with me (yeah)", cleaned);

    const credit = try cleanSungLine(gpa, "作词 : 方文山");
    defer gpa.free(credit);
    try std.testing.expectEqualStrings("", credit);

    const sample_lrc =
        \\[ti:Stay With Me]
        \\[ar:Miki Matsubara]
        \\[00:12.34]<00:12.34>Stay <00:12.75>with <00:13.10>me<00:13.85>
        \\[00:12.34]留在我身边
        \\[00:16.00]真夜中のドアをたたき
        \\[00:16.00]敲响午夜的门扉
        \\
    ;
    var parsed = try parseLyricsText(gpa, sample_lrc, false);
    defer parsed.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), parsed.lines.len);
    try std.testing.expectEqualStrings("Stay with me", parsed.lines[0].text);
    try std.testing.expectEqualStrings("留在我身边", parsed.lines[0].translation.?);
    try std.testing.expectEqual(@as(usize, 3), parsed.lines[0].words.len);
    try std.testing.expectApproxEqAbs(@as(f64, 13.85), parsed.lines[0].end.?, 0.005);

    const serialized = try serializeLrc(gpa, parsed, parsed.title.?, parsed.artist.?);
    defer gpa.free(serialized);

    var reparsed = try parseLyricsText(gpa, serialized, false);
    defer reparsed.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), reparsed.lines.len);
    try std.testing.expectEqualStrings("Stay with me", reparsed.lines[0].text);
    try std.testing.expectEqualStrings("留在我身边", reparsed.lines[0].translation.?);
    try std.testing.expectEqual(@as(usize, 3), reparsed.lines[0].words.len);
}
