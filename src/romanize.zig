const std = @import("std");
const Allocator = std.mem.Allocator;

const pinyin_blob align(8) = @embedFile("pinyin_bin").*;

/// MMS-300m-1130-forced-aligner vocabulary mapping (0 is CTC blank).
pub fn charToVocab(ch: u8) ?u8 {
    return switch (ch) {
        'a' => 4,
        'b' => 20,
        'c' => 23,
        'd' => 16,
        'e' => 6,
        'f' => 27,
        'g' => 17,
        'h' => 18,
        'i' => 5,
        'j' => 25,
        'k' => 14,
        'l' => 15,
        'm' => 13,
        'n' => 7,
        'o' => 8,
        'p' => 21,
        'q' => 29,
        'r' => 12,
        's' => 11,
        't' => 10,
        'u' => 9,
        'v' => 24,
        'w' => 22,
        'x' => 30,
        'y' => 19,
        'z' => 26,
        '\'' => 28,
        else => null,
    };
}

pub const WordSpan = struct {
    byte_start: u32,
    byte_end: u32,
    tok_start: u32,
    tok_end: u32,
};

pub const RomanizedLine = struct {
    tokens: []u8,
    words: []WordSpan,

    pub fn deinit(self: *RomanizedLine, gpa: Allocator) void {
        gpa.free(self.tokens);
        gpa.free(self.words);
    }
};

const PinyinDict = struct {
    num_syllables: u16,
    num_phrases: u16,
    pool_len: u32,
    syllables_off: usize,
    chars_off: usize,
    phrases_off: usize,
    pool_off: usize,

    fn load() PinyinDict {
        const num_syllables = std.mem.readInt(u16, pinyin_blob[8..10], .little);
        const num_phrases = std.mem.readInt(u16, pinyin_blob[10..12], .little);
        const pool_len = std.mem.readInt(u32, pinyin_blob[12..16], .little);
        const syllables_off: usize = 16;
        const chars_off = syllables_off + @as(usize, num_syllables) * 8;
        const phrases_off = chars_off + 27648 * 2;
        const pool_off = phrases_off + @as(usize, num_phrases) * 8;
        return .{
            .num_syllables = num_syllables,
            .num_phrases = num_phrases,
            .pool_len = pool_len,
            .syllables_off = syllables_off,
            .chars_off = chars_off,
            .phrases_off = phrases_off,
            .pool_off = pool_off,
        };
    }

    fn syllable(self: PinyinDict, idx: u16) []const u8 {
        if (idx == 0 or idx >= self.num_syllables) return "";
        const off = self.syllables_off + @as(usize, idx) * 8;
        const len = pinyin_blob[off];
        return pinyin_blob[off + 1 .. off + 1 + len];
    }

    fn charSyllable(self: PinyinDict, cp: u21) []const u8 {
        if (cp < 0x3400 or cp > 0x9FFF) return "";
        const off = self.chars_off + @as(usize, @intCast(cp - 0x3400)) * 2;
        const idx = std.mem.readInt(u16, pinyin_blob[off..][0..2], .little);
        return self.syllable(idx);
    }

    fn poolAt(self: PinyinDict, index: usize) u16 {
        const off = self.pool_off + index * 2;
        return std.mem.readInt(u16, pinyin_blob[off..][0..2], .little);
    }

    /// Attempts to match a multi-character heteronym phrase starting at `cps[0..]`.
    /// Writes matched syllable indices into `out_syls` and returns matched length (2..8), or 0.
    fn matchPhrase(self: PinyinDict, cps: []const u21, out_syls: *[8][]const u8) usize {
        const max_len = @min(@as(usize, 8), cps.len);
        if (max_len < 2) return 0;
        for (cps[0..max_len], 0..) |cp, idx| {
            if (cp < 0x3400 or cp > 0x9FFF) {
                if (idx < 2) return 0;
                return self.matchPhraseExactMax(cps[0..idx], out_syls);
            }
        }
        return self.matchPhraseExactMax(cps[0..max_len], out_syls);
    }

    fn matchPhraseExactMax(self: PinyinDict, cps: []const u21, out_syls: *[8][]const u8) usize {
        var len = cps.len;
        while (len >= 2) : (len -= 1) {
            if (self.findExactPhrase(cps[0..len], out_syls)) return len;
        }
        return 0;
    }

    fn findExactPhrase(self: PinyinDict, target: []const u21, out_syls: *[8][]const u8) bool {
        var lo: usize = 0;
        var hi: usize = self.num_phrases;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const entry_off = self.phrases_off + mid * 8;
            const p_off = std.mem.readInt(u32, pinyin_blob[entry_off..][0..4], .little);
            const p_len = std.mem.readInt(u16, pinyin_blob[entry_off + 4 ..][0..2], .little);
            const cmp = self.cmpPhrase(p_off, p_len, target);
            switch (cmp) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => {
                    for (0..target.len) |k| {
                        const syl_idx = self.poolAt(p_off + p_len + k);
                        out_syls[k] = self.syllable(syl_idx);
                    }
                    return true;
                },
            }
        }
        return false;
    }

    fn cmpPhrase(self: PinyinDict, p_off: u32, p_len: u16, target: []const u21) std.math.Order {
        const min_l = @min(@as(usize, p_len), target.len);
        for (0..min_l) |k| {
            const a: u21 = self.poolAt(p_off + k);
            const b: u21 = target[k];
            if (a < b) return .lt;
            if (a > b) return .gt;
        }
        return std.math.order(@as(usize, p_len), target.len);
    }
};

fn isHanzi(cp: u21) bool {
    return cp >= 0x3400 and cp <= 0x9FFF;
}

fn isKana(cp: u21) bool {
    return (cp >= 0x3041 and cp <= 0x3096) or (cp >= 0x30A1 and cp <= 0x30FA) or cp == 0x30FC;
}

fn isSmallYoon(cp: u21) bool {
    const h = if (cp >= 0x30A1 and cp <= 0x30FA) cp - 0x60 else cp;
    return h == 0x3083 or h == 0x3085 or h == 0x3087 or
        h == 0x3041 or h == 0x3043 or h == 0x3045 or h == 0x3047 or h == 0x3049;
}

fn isHangul(cp: u21) bool {
    return cp >= 0xAC00 and cp <= 0xD7A3;
}

fn kanaBaseRomaji(cp_raw: u21) []const u8 {
    const cp = if (cp_raw >= 0x30A1 and cp_raw <= 0x30F6) cp_raw - 0x60 else cp_raw;
    return switch (cp) {
        0x3041, 0x3042 => "a",
        0x3043, 0x3044 => "i",
        0x3045, 0x3046 => "u",
        0x3047, 0x3048 => "e",
        0x3049, 0x304A => "o",
        0x304B => "ka",
        0x304C => "ga",
        0x304D => "ki",
        0x304E => "gi",
        0x304F => "ku",
        0x3050 => "gu",
        0x3051 => "ke",
        0x3052 => "ge",
        0x3053 => "ko",
        0x3054 => "go",
        0x3055 => "sa",
        0x3056 => "za",
        0x3057 => "shi",
        0x3058 => "ji",
        0x3059 => "su",
        0x305A => "zu",
        0x305B => "se",
        0x305C => "ze",
        0x305D => "so",
        0x305E => "zo",
        0x305F => "ta",
        0x3060 => "da",
        0x3061 => "chi",
        0x3062 => "ji",
        0x3064 => "tsu",
        0x3065 => "zu",
        0x3066 => "te",
        0x3067 => "de",
        0x3068 => "to",
        0x3069 => "do",
        0x306A => "na",
        0x306B => "ni",
        0x306C => "nu",
        0x306D => "ne",
        0x306E => "no",
        0x306F => "ha",
        0x3070 => "ba",
        0x3071 => "pa",
        0x3072 => "hi",
        0x3073 => "bi",
        0x3074 => "pi",
        0x3075 => "fu",
        0x3076 => "bu",
        0x3077 => "pu",
        0x3078 => "he",
        0x3079 => "be",
        0x307A => "pe",
        0x307B => "ho",
        0x307C => "bo",
        0x307D => "po",
        0x307E => "ma",
        0x307F => "mi",
        0x3080 => "mu",
        0x3081 => "me",
        0x3082 => "mo",
        0x3083, 0x3084 => "ya",
        0x3085, 0x3086 => "yu",
        0x3087, 0x3088 => "yo",
        0x3089 => "ra",
        0x308A => "ri",
        0x308B => "ru",
        0x308C => "re",
        0x308D => "ro",
        0x308E, 0x308F => "wa",
        0x3090 => "wi",
        0x3091 => "we",
        0x3092 => "o",
        0x3093 => "n",
        0x3094, 0x30F4 => "vu",
        else => "",
    };
}

fn foldLatinChar(cp_in: u21, buf: *[4]u8) []const u8 {
    var cp = cp_in;
    if (cp >= 0xFF01 and cp <= 0xFF5E) cp -= 0xFEE0;
    if (cp == 0x2019 or cp == 0x2018 or cp == 0x02BC) cp = '\'';
    if (cp >= 'A' and cp <= 'Z') cp += 32;
    if ((cp >= 'a' and cp <= 'z') or cp == '\'') {
        buf[0] = @intCast(cp);
        return buf[0..1];
    }
    if (cp >= '0' and cp <= '9') {
        return switch (cp) {
            '0' => "zero",
            '1' => "one",
            '2' => "two",
            '3' => "three",
            '4' => "four",
            '5' => "five",
            '6' => "six",
            '7' => "seven",
            '8' => "eight",
            '9' => "nine",
            else => "",
        };
    }
    return switch (cp) {
        0x00C0...0x00C5, 0x00E0...0x00E5, 0x0100...0x0105, 0x01CD, 0x01CE => "a",
        0x00C6, 0x00E6 => "ae",
        0x00C7, 0x00E7, 0x0106...0x010D => "c",
        0x00C8...0x00CB, 0x00E8...0x00EB, 0x0112...0x011B => "e",
        0x00CC...0x00CF, 0x00EC...0x00EF, 0x0128...0x0131, 0x01CF, 0x01D0 => "i",
        0x00D1, 0x00F1, 0x0143...0x0148 => "n",
        0x00D2...0x00D6, 0x00D8, 0x00F2...0x00F6, 0x00F8, 0x014C...0x0151, 0x01D1, 0x01D2 => "o",
        0x0152, 0x0153 => "oe",
        0x00D9...0x00DC, 0x00F9...0x00FC, 0x0168...0x0173, 0x01D3...0x01DC => "u",
        0x00DD, 0x00FD, 0x00FF, 0x0176...0x0178 => "y",
        0x00DF => "ss",
        0x0141, 0x0142 => "l",
        0x015A...0x0161 => "s",
        0x0179...0x017E => "z",
        else => "",
    };
}

fn appendAsciiTokens(gpa: Allocator, tokens: *std.ArrayList(u8), ascii_str: []const u8) !void {
    for (ascii_str) |ch| {
        if (charToVocab(ch)) |id| {
            try tokens.append(gpa, id);
        }
    }
}

const DecodedCp = struct {
    cp: u21,
    byte_start: u32,
    byte_end: u32,
};

pub fn romanizeLine(gpa: Allocator, line: []const u8) !RomanizedLine {
    const dict = PinyinDict.load();

    var decoded: std.ArrayList(DecodedCp) = .empty;
    defer decoded.deinit(gpa);

    var it = (try std.unicode.Utf8View.init(line)).iterator();
    var byte_pos: u32 = 0;
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch 0xFFFD;
        const next_pos = byte_pos + @as(u32, @intCast(slice.len));
        try decoded.append(gpa, .{
            .cp = cp,
            .byte_start = byte_pos,
            .byte_end = next_pos,
        });
        byte_pos = next_pos;
    }

    var cps_only = try gpa.alloc(u21, decoded.items.len);
    defer gpa.free(cps_only);
    for (decoded.items, 0..) |d, idx| cps_only[idx] = d.cp;

    var tokens: std.ArrayList(u8) = .empty;
    errdefer tokens.deinit(gpa);
    var words: std.ArrayList(WordSpan) = .empty;
    errdefer words.deinit(gpa);

    const n = decoded.items.len;
    var i: usize = 0;
    while (i < n) {
        const cp = cps_only[i];

        // 1. CJK Hanzi (with multi-char heteronym phrase lookup, emitted 1 char = 1 WordSpan)
        if (isHanzi(cp)) {
            var phrase_syls: [8][]const u8 = undefined;
            const matched = dict.matchPhrase(cps_only[i..], &phrase_syls);
            if (matched >= 2) {
                for (0..matched) |k| {
                    const t0: u32 = @intCast(tokens.items.len);
                    try appendAsciiTokens(gpa, &tokens, phrase_syls[k]);
                    const t1: u32 = @intCast(tokens.items.len);
                    if (t1 > t0) {
                        try words.append(gpa, .{
                            .byte_start = decoded.items[i + k].byte_start,
                            .byte_end = decoded.items[i + k].byte_end,
                            .tok_start = t0,
                            .tok_end = t1,
                        });
                    }
                }
                i += matched;
                continue;
            }
            const syl = dict.charSyllable(cp);
            const t0: u32 = @intCast(tokens.items.len);
            try appendAsciiTokens(gpa, &tokens, syl);
            const t1: u32 = @intCast(tokens.items.len);
            if (t1 > t0) {
                try words.append(gpa, .{
                    .byte_start = decoded.items[i].byte_start,
                    .byte_end = decoded.items[i].byte_end,
                    .tok_start = t0,
                    .tok_end = t1,
                });
            }
            i += 1;
            continue;
        }

        // 2. Japanese Hiragana / Katakana (group sokuon + base + small yoon + choonpu)
        if (isKana(cp)) {
            const b_start = decoded.items[i].byte_start;
            const t0: u32 = @intCast(tokens.items.len);
            var geminate = false;
            if ((cp == 0x3063 or cp == 0x30C3) and i + 1 < n and isKana(cps_only[i + 1])) {
                geminate = true;
                i += 1;
            }
            const main_cp = cps_only[i];
            var end_idx = i;
            const base_rom = kanaBaseRomaji(main_cp);
            if (geminate and base_rom.len > 0) {
                try appendAsciiTokens(gpa, &tokens, base_rom[0..1]);
            }
            if (i + 1 < n and isSmallYoon(cps_only[i + 1]) and base_rom.len >= 2 and base_rom[base_rom.len - 1] == 'i') {
                const yoon_rom = kanaBaseRomaji(cps_only[i + 1]);
                try appendAsciiTokens(gpa, &tokens, base_rom[0 .. base_rom.len - 1]);
                if (base_rom.len == 3 and (std.mem.eql(u8, base_rom, "shi") or std.mem.eql(u8, base_rom, "chi")) and yoon_rom.len >= 2) {
                    try appendAsciiTokens(gpa, &tokens, yoon_rom[1..]);
                } else if (std.mem.eql(u8, base_rom, "ji") and yoon_rom.len >= 2) {
                    try appendAsciiTokens(gpa, &tokens, yoon_rom[1..]);
                } else {
                    try appendAsciiTokens(gpa, &tokens, yoon_rom);
                }
                end_idx = i + 1;
            } else {
                try appendAsciiTokens(gpa, &tokens, base_rom);
            }
            if (end_idx + 1 < n and cps_only[end_idx + 1] == 0x30FC) {
                if (tokens.items.len > t0) {
                    const last_tok = tokens.items[tokens.items.len - 1];
                    try tokens.append(gpa, last_tok);
                }
                end_idx += 1;
            }
            const t1: u32 = @intCast(tokens.items.len);
            if (t1 > t0) {
                try words.append(gpa, .{
                    .byte_start = b_start,
                    .byte_end = decoded.items[end_idx].byte_end,
                    .tok_start = t0,
                    .tok_end = t1,
                });
            }
            i = end_idx + 1;
            continue;
        }

        // 3. Korean Hangul syllable block
        if (isHangul(cp)) {
            const leads = [_][]const u8{ "g", "kk", "n", "d", "tt", "r", "m", "b", "pp", "s", "ss", "", "j", "jj", "ch", "k", "t", "p", "h" };
            const vowels = [_][]const u8{ "a", "ae", "ya", "yae", "eo", "e", "yeo", "ye", "o", "wa", "wae", "oe", "yo", "u", "wo", "we", "wi", "yu", "eu", "ui", "i" };
            const tails = [_][]const u8{ "", "k", "k", "ks", "n", "nj", "nh", "t", "l", "lk", "lm", "lb", "ls", "lt", "lp", "lh", "m", "p", "ps", "t", "t", "ng", "t", "t", "k", "t", "p", "h" };
            const s = cp - 0xAC00;
            const lead = s / 588;
            const vowel = (s % 588) / 28;
            const tail = s % 28;
            const t0: u32 = @intCast(tokens.items.len);
            try appendAsciiTokens(gpa, &tokens, leads[lead]);
            try appendAsciiTokens(gpa, &tokens, vowels[vowel]);
            try appendAsciiTokens(gpa, &tokens, tails[tail]);
            const t1: u32 = @intCast(tokens.items.len);
            if (t1 > t0) {
                try words.append(gpa, .{
                    .byte_start = decoded.items[i].byte_start,
                    .byte_end = decoded.items[i].byte_end,
                    .tok_start = t0,
                    .tok_end = t1,
                });
            }
            i += 1;
            continue;
        }

        // 4. Contiguous Latin / alphanumeric word (including internal apostrophes)
        var fold_buf: [4]u8 = undefined;
        const first_fold = foldLatinChar(cp, &fold_buf);
        if (first_fold.len > 0 and first_fold[0] != '\'') {
            const b_start = decoded.items[i].byte_start;
            const t0: u32 = @intCast(tokens.items.len);
            var end_idx = i;
            while (i < n) {
                const cur_fold = foldLatinChar(cps_only[i], &fold_buf);
                if (cur_fold.len == 0) break;
                // Only keep apostrophe if internal or contraction
                if (cur_fold[0] == '\'') {
                    if (i + 1 >= n) break;
                    var next_buf: [4]u8 = undefined;
                    const next_fold = foldLatinChar(cps_only[i + 1], &next_buf);
                    if (next_fold.len == 0 or next_fold[0] == '\'') break;
                }
                try appendAsciiTokens(gpa, &tokens, cur_fold);
                end_idx = i;
                i += 1;
            }
            const t1: u32 = @intCast(tokens.items.len);
            if (t1 > t0) {
                try words.append(gpa, .{
                    .byte_start = b_start,
                    .byte_end = decoded.items[end_idx].byte_end,
                    .tok_start = t0,
                    .tok_end = t1,
                });
            }
            continue;
        }

        i += 1;
    }

    return .{
        .tokens = try tokens.toOwnedSlice(gpa),
        .words = try words.toOwnedSlice(gpa),
    };
}

test "romanize CJK heteronyms, English, Kana, and Hangul" {
    const gpa = std.testing.allocator;

    // 音乐 (yinyue) vs 快乐 (kuaile)
    {
        var r1 = try romanizeLine(gpa, "音乐快乐");
        defer r1.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 4), r1.words.len);
        // 乐 in 音乐 -> yue (19, 9, 6); 乐 in 快乐 -> le (15, 6)
        const yue = r1.tokens[r1.words[1].tok_start..r1.words[1].tok_end];
        const le = r1.tokens[r1.words[3].tok_start..r1.words[3].tok_end];
        try std.testing.expectEqualSlices(u8, &.{ 19, 9, 6 }, yue);
        try std.testing.expectEqualSlices(u8, &.{ 15, 6 }, le);
    }

    // Mixed English contraction + Japanese + Korean
    {
        var r2 = try romanizeLine(gpa, "Don’t きょう 사랑");
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 5), r2.words.len);
        try std.testing.expectEqualStrings("Don’t", "Don’t きょう 사랑"[r2.words[0].byte_start..r2.words[0].byte_end]);
    }
}
