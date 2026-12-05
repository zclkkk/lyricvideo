const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const lyrics_mod = @import("lyrics.zig");
const romanize = @import("romanize.zig");
const Lyrics = lyrics_mod.Lyrics;
const LyricLine = lyrics_mod.LyricLine;
const WordTiming = lyrics_mod.WordTiming;

extern fn lv_ort_run_mms(
    ort_lib_path: [*:0]const u8,
    model_path: [*:0]const u8,
    num_threads: c_int,
    samples: [*]const f32,
    num_samples: usize,
    out_log_probs: *?[*]f32,
    out_frames: *usize,
    out_vocab: *usize,
) c_int;
extern fn lv_free_buf(ptr: *anyopaque) void;

const MODEL_URL = "https://huggingface.co/onnx-community/mms-300m-1130-forced-aligner-ONNX/resolve/2100fb247d8e43962eef24491597fbeb8b469531/onnx/model_quantized.onnx?download=true";
const MODEL_SHA_HEX = "dc79e3bd48bffa9b4fb850d6195710d4eeb13e2fdf1f521eccbca512ab530254";
const MODEL_SIZE: u64 = 317341762;
const FRAME_SEC: f64 = 0.02;

fn fileExistsWithSize(io: Io, abs_path: []const u8, expected_size: ?u64) bool {
    var f = Io.Dir.openFileAbsolute(io, abs_path, .{ .allow_directory = false }) catch return false;
    defer f.close(io);
    if (expected_size) |sz| {
        const st = f.stat(io) catch return false;
        return st.size == sz;
    }
    return true;
}

pub fn getCacheDir(gpa: Allocator, environ_map: *const std.process.Environ.Map) ![]u8 {
    if (builtin.os.tag == .windows) {
        if (environ_map.get("LOCALAPPDATA")) |base| {
            return std.fs.path.join(gpa, &.{ base, "lyricvideo" });
        }
        if (environ_map.get("USERPROFILE")) |home| {
            return std.fs.path.join(gpa, &.{ home, ".cache", "lyricvideo" });
        }
    } else {
        if (environ_map.get("XDG_CACHE_HOME")) |base| {
            if (base.len > 0) return std.fs.path.join(gpa, &.{ base, "lyricvideo" });
        }
        if (environ_map.get("HOME")) |home| {
            return std.fs.path.join(gpa, &.{ home, ".cache", "lyricvideo" });
        }
    }
    return gpa.dupe(u8, ".lyricvideo-cache");
}

pub fn findOrtLibrary(
    gpa: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cache_dir: []const u8,
) ![:0]u8 {
    if (environ_map.get("LYRICVIDEO_ORT_LIB")) |ov| {
        if (ov.len > 0) return gpa.dupeSentinel(u8, ov, 0);
    }

    const lib_names = switch (builtin.os.tag) {
        .windows => &[_][]const u8{ "onnxruntime.dll", "lib\\onnxruntime.dll", "_internal\\onnxruntime.dll" },
        .macos => &[_][]const u8{ "libonnxruntime.dylib", "lib/libonnxruntime.dylib" },
        else => &[_][]const u8{
            "libonnxruntime.so",
            "libonnxruntime.so.1",
            "lib/libonnxruntime.so",
            "lib/libonnxruntime.so.1",
            "_internal/libonnxruntime.so",
        },
    };

    if (std.process.executableDirPathAlloc(io, gpa)) |exe_dir| {
        defer gpa.free(exe_dir);
        for (lib_names) |rel| {
            const cand = try std.fs.path.join(gpa, &.{ exe_dir, rel });
            defer gpa.free(cand);
            if (fileExistsWithSize(io, cand, null)) {
                return gpa.dupeSentinel(u8, cand, 0);
            }
        }
    } else |_| {}

    const base_lib = switch (builtin.os.tag) {
        .windows => "onnxruntime.dll",
        .macos => "libonnxruntime.dylib",
        else => "libonnxruntime.so",
    };
    const cached_lib = try std.fs.path.join(gpa, &.{ cache_dir, base_lib });
    defer gpa.free(cached_lib);
    if (fileExistsWithSize(io, cached_lib, null)) {
        return gpa.dupeSentinel(u8, cached_lib, 0);
    }

    return gpa.dupeSentinel(u8, switch (builtin.os.tag) {
        .windows => "onnxruntime.dll",
        .macos => "libonnxruntime.dylib",
        else => "libonnxruntime.so.1",
    }, 0);
}

pub fn ensureModel(
    gpa: Allocator,
    io: Io,
    cache_dir: []const u8,
    log_writer: *Io.Writer,
) ![:0]u8 {
    try Io.Dir.cwd().createDirPath(io, cache_dir);
    const model_name = "mms-dc79e3bd.onnx";
    const model_path = try std.fs.path.join(gpa, &.{ cache_dir, model_name });
    defer gpa.free(model_path);

    if (fileExistsWithSize(io, model_path, MODEL_SIZE)) {
        return gpa.dupeSentinel(u8, model_path, 0);
    }

    try log_writer.writeAll("首次自动对齐正在下载模型（303 MiB）…\n");
    try log_writer.flush();

    var dir = try Io.Dir.cwd().openDir(io, cache_dir, .{});
    defer dir.close(io);

    var atomic = try dir.createFileAtomic(io, model_name, .{ .replace = true });
    defer atomic.deinit(io);

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const uri = try std.Uri.parse(MODEL_URL);
    var req = try client.request(.GET, uri, .{
        .headers = .{ .user_agent = .{ .override = "Mozilla/5.0" } },
    });
    defer req.deinit();
    try req.sendBodiless();

    var redirect_buf: [8192]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    if (response.head.status != .ok) return error.ModelDownloadFailed;

    var transfer_buf: [16384]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const decompress_buf: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try gpa.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try gpa.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.ModelDownloadFailed,
    };
    defer if (decompress_buf.len > 0) gpa.free(decompress_buf);

    const body_reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var file_buf: [65536]u8 = undefined;
    var fw = atomic.file.writer(io, &file_buf);

    var chunk_buf: [65536]u8 = undefined;
    while (true) {
        const n = body_reader.readSliceShort(&chunk_buf) catch return error.ModelDownloadFailed;
        if (n == 0) break;
        sha.update(chunk_buf[0..n]);
        try fw.interface.writeAll(chunk_buf[0..n]);
    }
    try fw.flush();

    var digest: [32]u8 = undefined;
    sha.final(&digest);
    const hex_digest = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &hex_digest, MODEL_SHA_HEX)) {
        return error.ModelChecksumMismatch;
    }

    try atomic.replace(io);
    return gpa.dupeSentinel(u8, model_path, 0);
}

const PreparedLine = struct {
    orig_index: usize,
    rom: romanize.RomanizedLine,
    base_state: u32,
};

/// Runs Subsequence CTC Viterbi alignment over `(num_frames, vocab_dim)` log-probabilities.
pub fn viterbiAlign(
    gpa: Allocator,
    log_probs: []const f32,
    num_frames: usize,
    vocab_dim: usize,
    reference: Lyrics,
) !Lyrics {
    if (num_frames == 0 or vocab_dim < 31) return error.EmptyEmissions;

    var prepped: std.ArrayList(PreparedLine) = .empty;
    defer {
        for (prepped.items) |*p| p.rom.deinit(gpa);
        prepped.deinit(gpa);
    }

    var state_cursor: u32 = 0;
    for (reference.lines, 0..) |line, idx| {
        var rom = try romanize.romanizeLine(gpa, line.text);
        if (rom.tokens.len == 0 or rom.words.len == 0) {
            rom.deinit(gpa);
            continue;
        }
        const base = state_cursor;
        state_cursor += @intCast(2 * rom.tokens.len);
        try prepped.append(gpa, .{
            .orig_index = idx,
            .rom = rom,
            .base_state = base,
        });
    }

    const m = prepped.items.len;
    if (m == 0) return error.NoAlignableLyrics;

    const post_state: u32 = state_cursor;
    const num_states: usize = @as(usize, post_state) + 1;

    const neg_inf: f32 = -1.0e30;
    const token_bonus: f32 = 3.35;
    const sustain_bonus: f32 = 2.15;
    const intra_wait: f32 = 0.11;
    const repeat_penalty: f32 = 0.35;

    const dp_prev = try gpa.alloc(f32, num_states);
    defer gpa.free(dp_prev);
    const dp_curr = try gpa.alloc(f32, num_states);
    defer gpa.free(dp_curr);

    // Backpointer codes:
    // 0: prev = s (stay)
    // 1: prev = s - 1 (step from adjacent preceding state)
    // 2: prev = s - 2 (direct MATCH(k-1) -> MATCH(k))
    // 3: prev = GAP(i - 1) (skipped unsung line i - 1)
    const bp = try gpa.alloc(u8, num_frames * num_states);
    defer gpa.free(bp);
    @memset(bp, 0);

    @memset(dp_prev, neg_inf);

    const duration = @as(f64, @floatFromInt(num_frames)) * FRAME_SEC;
    const max_ref_time = if (reference.has_timestamps and reference.lines.len > 0)
        reference.lines[reference.lines.len - 1].start
    else
        0.0;
    const full_song_prior = reference.has_timestamps and max_ref_time > 10.0 and duration > 0.75 * max_ref_time;

    // t = 0 initialization
    for (prepped.items, 0..) |pl, i| {
        const gap_s: usize = pl.base_state;
        const init_bias: f32 = if (!reference.has_timestamps)
            -@as(f32, @floatFromInt(i)) * 1.5
        else if (full_song_prior)
            -@as(f32, @floatCast(@max(0.0, reference.lines[pl.orig_index].start))) * 0.06
        else
            -@as(f32, @floatFromInt(i)) * 0.002;

        dp_prev[gap_s] = init_bias;
        const first_tok = pl.rom.tokens[0];
        const m0_s = gap_s + 1;
        dp_prev[m0_s] = init_bias + log_probs[first_tok] + token_bonus;
        bp[m0_s] = 0;
    }
    dp_prev[post_state] = neg_inf;

    // Forward DP over frames t = 1 .. num_frames - 1
    for (1..num_frames) |t| {
        const probs_t = log_probs[t * vocab_dim .. (t + 1) * vocab_dim];
        const bp_row = bp[t * num_states .. (t + 1) * num_states];
        @memset(dp_curr, neg_inf);

        for (prepped.items, 0..) |pl, i| {
            const base: usize = pl.base_state;
            const toks = pl.rom.tokens;
            const k_len = toks.len;

            // 1. GAP(i)
            var best_gap = dp_prev[base];
            var best_gap_bp: u8 = 0;
            if (i > 0) {
                const prev_match_last = base - 1;
                if (dp_prev[prev_match_last] > best_gap) {
                    best_gap = dp_prev[prev_match_last];
                    best_gap_bp = 1;
                }
            }
            dp_curr[base] = best_gap;
            bp_row[base] = best_gap_bp;

            // Optional mid-song skip of line i - 1 if earlier lines already matched strongly
            if (i > 0) {
                const prev_pl = prepped.items[i - 1];
                const prev_gap: usize = prev_pl.base_state;
                const skip_cost: f32 = 4.5 + 0.95 * @as(f32, @floatFromInt(prev_pl.rom.tokens.len));
                const cand_skip = dp_curr[prev_gap] - skip_cost;
                if (cand_skip > dp_curr[base]) {
                    dp_curr[base] = cand_skip;
                    bp_row[base] = 3;
                }
            }

            // 2. MATCH(i, 0)
            {
                const s_m0 = base + 1;
                const v0 = toks[0];
                const emit0 = probs_t[v0];
                const stay = dp_prev[s_m0] + emit0 + sustain_bonus;
                const enter = dp_prev[base] + emit0 + token_bonus;
                if (enter >= stay) {
                    dp_curr[s_m0] = enter;
                    bp_row[s_m0] = 1;
                } else {
                    dp_curr[s_m0] = stay;
                    bp_row[s_m0] = 0;
                }
            }

            // 3. Remaining tokens k = 1 .. k_len - 1 (with preceding WAIT(i, k - 1))
            for (1..k_len) |k| {
                const s_wait = base + 2 * k;
                const s_match = s_wait + 1;
                const s_prev_match = s_wait - 1;

                // WAIT(i, k - 1)
                const w_stay = dp_prev[s_wait] - intra_wait;
                const w_enter = dp_prev[s_prev_match] - intra_wait;
                if (w_enter >= w_stay) {
                    dp_curr[s_wait] = w_enter;
                    bp_row[s_wait] = 1;
                } else {
                    dp_curr[s_wait] = w_stay;
                    bp_row[s_wait] = 0;
                }

                // MATCH(i, k)
                const vk = toks[k];
                const emit_k = probs_t[vk];
                var best_m = dp_prev[s_match] + emit_k + sustain_bonus;
                var best_m_bp: u8 = 0;

                const from_wait = dp_prev[s_wait] + emit_k + token_bonus;
                if (from_wait >= best_m) {
                    best_m = from_wait;
                    best_m_bp = 1;
                }

                const rep_pen: f32 = if (vk == toks[k - 1]) repeat_penalty else 0.0;
                const from_direct = dp_prev[s_prev_match] + emit_k + token_bonus - rep_pen;
                if (from_direct > best_m) {
                    best_m = from_direct;
                    best_m_bp = 2;
                }

                dp_curr[s_match] = best_m;
                bp_row[s_match] = best_m_bp;
            }
        }

        // POST state (GAP(M))
        {
            const p_idx: usize = post_state;
            var best_post = dp_prev[p_idx];
            var best_post_bp: u8 = 0;
            const last_match = p_idx - 1;
            if (dp_prev[last_match] > best_post) {
                best_post = dp_prev[last_match];
                best_post_bp = 1;
            }
            const prev_pl = prepped.items[m - 1];
            const prev_gap: usize = prev_pl.base_state;
            const skip_cost: f32 = 4.5 + 0.95 * @as(f32, @floatFromInt(prev_pl.rom.tokens.len));
            if (dp_curr[prev_gap] - skip_cost > best_post) {
                best_post = dp_curr[prev_gap] - skip_cost;
                best_post_bp = 3;
            }
            dp_curr[p_idx] = best_post;
            bp_row[p_idx] = best_post_bp;
        }

        @memcpy(dp_prev, dp_curr);
    }

    // Select optimal terminal state at frame num_frames - 1 (allowing free suffix exit at any GAP(i>=1),
    // as well as mid-phrase clip cutoff if at least min(3, k_len) tokens of the final line matched!)
    var best_end_state: usize = 0;
    var best_end_score: f32 = neg_inf;

    for (1..m + 1) |i| {
        const gap_s: usize = if (i < m) prepped.items[i].base_state else post_state;
        if (dp_prev[gap_s] > best_end_score) {
            best_end_score = dp_prev[gap_s];
            best_end_state = gap_s;
        }
        // Also allow finishing on the last token of line i - 1 directly at final frame
        const end_match = gap_s - 1;
        if (dp_prev[end_match] > best_end_score) {
            best_end_score = dp_prev[end_match];
            best_end_state = end_match;
        }
    }

    for (prepped.items) |pl| {
        const k_len = pl.rom.tokens.len;
        const min_k = @min(@as(usize, 2), k_len - 1);
        for (min_k..k_len) |k| {
            const s_match: usize = @as(usize, pl.base_state) + 1 + 2 * k;
            if (dp_prev[s_match] > best_end_score) {
                best_end_score = dp_prev[s_match];
                best_end_state = s_match;
            }
            if (k + 1 < k_len) {
                const s_wait = s_match + 1;
                if (dp_prev[s_wait] > best_end_score) {
                    best_end_score = dp_prev[s_wait];
                    best_end_state = s_wait;
                }
            }
        }
    }

    if (best_end_score < 2.5) {
        return error.AlignmentLowConfidence;
    }

    // Backtrack to record exact [first_frame, last_frame] for every matched token
    const UNSET: u32 = std.math.maxInt(u32);
    const total_tokens: usize = post_state / 2;
    const tok_first = try gpa.alloc(u32, total_tokens);
    defer gpa.free(tok_first);
    const tok_last = try gpa.alloc(u32, total_tokens);
    defer gpa.free(tok_last);
    @memset(tok_first, UNSET);
    @memset(tok_last, 0);

    // Helper: binary search which PreparedLine owns state `s`
    const findLineForState = struct {
        fn call(items: []const PreparedLine, s: usize) usize {
            var lo: usize = 0;
            var hi: usize = items.len;
            while (lo + 1 < hi) {
                const mid = lo + (hi - lo) / 2;
                if (items[mid].base_state <= s) {
                    lo = mid;
                } else {
                    hi = mid;
                }
            }
            return lo;
        }
    }.call;

    var cur_s: usize = best_end_state;
    var t_rev: usize = num_frames;
    while (t_rev > 0) {
        const t = t_rev - 1;
        // Unwrap any same-frame line-skip transitions `code == 3`
        while (bp[t * num_states + cur_s] == 3) {
            if (cur_s == post_state) {
                cur_s = prepped.items[m - 1].base_state;
            } else {
                const li = findLineForState(prepped.items, cur_s);
                if (li == 0) break;
                cur_s = prepped.items[li - 1].base_state;
            }
        }

        if (cur_s < post_state) {
            const li = findLineForState(prepped.items, cur_s);
            const base: usize = prepped.items[li].base_state;
            if (cur_s > base) {
                const rel = cur_s - base - 1;
                if (rel % 2 == 0) {
                    // MATCH(li, k) -> global token index = base / 2 + rel / 2
                    const g_tok = (base / 2) + (rel / 2);
                    const tf: u32 = @intCast(t);
                    if (tf < tok_first[g_tok]) tok_first[g_tok] = tf;
                    if (tf > tok_last[g_tok]) tok_last[g_tok] = tf;
                }
            }
        }

        if (t == 0) break;
        const code = bp[t * num_states + cur_s];
        switch (code) {
            0 => {},
            1 => cur_s -= 1,
            2 => cur_s -= 2,
            else => {},
        }
        t_rev -= 1;
    }

    // Reconstruct aligned LyricLines with per-word karaoke timings
    var out_lines: std.ArrayList(LyricLine) = .empty;
    errdefer {
        for (out_lines.items) |*l| l.deinit(gpa);
        out_lines.deinit(gpa);
    }

    for (prepped.items) |pl| {
        const tok_base: usize = pl.base_state / 2;
        const k_len = pl.rom.tokens.len;

        var any_matched = false;
        for (0..k_len) |k| {
            if (tok_first[tok_base + k] != UNSET) {
                any_matched = true;
                break;
            }
        }
        if (!any_matched) continue;

        const orig = reference.lines[pl.orig_index];
        var word_timings: std.ArrayList(WordTiming) = .empty;
        errdefer word_timings.deinit(gpa);

        for (pl.rom.words) |ws| {
            var wf: u32 = UNSET;
            var wl: u32 = 0;
            for (ws.tok_start..ws.tok_end) |k| {
                const f0 = tok_first[tok_base + k];
                const f1 = tok_last[tok_base + k];
                if (f0 != UNSET) {
                    if (f0 < wf) wf = f0;
                    if (f1 > wl) wl = f1;
                }
            }
            if (wf != UNSET) {
                const w_start = @as(f64, @floatFromInt(wf)) * FRAME_SEC;
                const w_end_raw = @as(f64, @floatFromInt(wl + 1)) * FRAME_SEC;
                try word_timings.append(gpa, .{
                    .byte_start = ws.byte_start,
                    .byte_end = ws.byte_end,
                    .start = w_start,
                    .end = @max(w_start + 0.08, w_end_raw),
                });
            }
        }

        if (word_timings.items.len == 0) {
            word_timings.deinit(gpa);
            continue;
        }

        // Smooth word_end into natural syllable sustain (up to +0.26s or next word onset)
        for (0..word_timings.items.len) |wi| {
            const natural_end = word_timings.items[wi].start + 0.26;
            const bound = if (wi + 1 < word_timings.items.len)
                word_timings.items[wi + 1].start
            else
                duration;
            if (word_timings.items[wi].end < natural_end) {
                word_timings.items[wi].end = @min(bound, @max(word_timings.items[wi].end, natural_end));
            }
            if (word_timings.items[wi].end < word_timings.items[wi].start + 0.02) {
                word_timings.items[wi].end = word_timings.items[wi].start + 0.02;
            }
        }

        const line_start = word_timings.items[0].start;
        if (line_start >= duration) {
            word_timings.deinit(gpa);
            continue;
        }
        const line_end = @min(duration, word_timings.items[word_timings.items.len - 1].end);

        const text_copy = try gpa.dupe(u8, orig.text);
        errdefer gpa.free(text_copy);
        const trans_copy = if (orig.translation) |tr| try gpa.dupe(u8, tr) else null;
        errdefer if (trans_copy) |tr| gpa.free(tr);

        try out_lines.append(gpa, .{
            .start = line_start,
            .end = line_end,
            .text = text_copy,
            .translation = trans_copy,
            .words = try word_timings.toOwnedSlice(gpa),
        });
    }

    if (out_lines.items.len == 0) {
        return error.AlignmentLowConfidence;
    }

    return .{
        .lines = try out_lines.toOwnedSlice(gpa),
        .title = if (reference.title) |t| try gpa.dupe(u8, t) else null,
        .artist = if (reference.artist) |a| try gpa.dupe(u8, a) else null,
        .has_timestamps = true,
    };
}

pub fn alignAudio(
    gpa: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    samples: []const f32,
    reference: Lyrics,
    log_writer: *Io.Writer,
) !Lyrics {
    const cache_dir = try getCacheDir(gpa, environ_map);
    defer gpa.free(cache_dir);

    const ort_lib = try findOrtLibrary(gpa, io, environ_map, cache_dir);
    defer gpa.free(ort_lib);

    const model_path = try ensureModel(gpa, io, cache_dir, log_writer);
    defer gpa.free(model_path);

    try log_writer.writeAll("正在按录音对齐歌词…\n");
    try log_writer.flush();

    const cpu_count = std.Thread.getCpuCount() catch 4;
    const threads: c_int = @intCast(@min(@as(usize, 6), @max(@as(usize, 1), cpu_count)));

    var probs_ptr: ?[*]f32 = null;
    var num_frames: usize = 0;
    var vocab_dim: usize = 0;

    const rc = lv_ort_run_mms(
        ort_lib.ptr,
        model_path.ptr,
        threads,
        samples.ptr,
        samples.len,
        &probs_ptr,
        &num_frames,
        &vocab_dim,
    );
    if (rc == -2 or rc == -3) {
        return error.OrtLibraryMissing;
    }
    if (rc != 0 or probs_ptr == null) {
        return error.OrtInferenceFailed;
    }
    const c_probs = probs_ptr.?;
    defer lv_free_buf(@ptrCast(c_probs));

    return viterbiAlign(gpa, c_probs[0 .. num_frames * vocab_dim], num_frames, vocab_dim, reference);
}

test "subsequence CTC Viterbi aligns excerpt clip, tempo drift, and word spans" {
    const gpa = std.testing.allocator;

    // 4-line song; simulate an excerpt clip that ONLY sings lines 1 and 2 (skipping line 0 and line 3)
    const ref_lrc =
        \\[00:05.00]hello world
        \\[00:25.00]stay here
        \\[00:32.00]音乐
        \\[00:50.00]goodbye now
        \\
    ;
    var ref = try lyrics_mod.parseLyricsText(gpa, ref_lrc, false);
    defer ref.deinit(gpa);

    const num_frames: usize = 250; // 5.0 seconds clip
    const vocab_dim: usize = 31;
    const log_probs = try gpa.alloc(f32, num_frames * vocab_dim);
    defer gpa.free(log_probs);

    // Fill background with blank=0 high (-0.05) and tokens low (-9.0)
    for (0..num_frames) |f| {
        const row = log_probs[f * vocab_dim .. (f + 1) * vocab_dim];
        @memset(row, -9.0);
        row[0] = -0.05;
    }

    const emitWord = struct {
        fn call(probs: []f32, vdim: usize, start_f: usize, ascii: []const u8) void {
            for (ascii, 0..) |ch, k| {
                const id = romanize.charToVocab(ch).?;
                for (0..3) |rep| {
                    const f = start_f + k * 4 + rep;
                    probs[f * vdim + id] = -0.15;
                    probs[f * vdim + 0] = -4.0;
                }
            }
        }
    }.call;

    // Line 1: "stay" at frame 40 (0.80s), "here" at frame 75 (1.50s)
    emitWord(log_probs, vocab_dim, 40, "stay");
    emitWord(log_probs, vocab_dim, 75, "here");
    // Line 2: "音" ("yin") at frame 150 (3.00s), "乐" ("yue") at frame 180 (3.60s)
    emitWord(log_probs, vocab_dim, 150, "yin");
    emitWord(log_probs, vocab_dim, 180, "yue");

    var aligned = try viterbiAlign(gpa, log_probs, num_frames, vocab_dim, ref);
    defer aligned.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), aligned.lines.len);
    try std.testing.expectEqualStrings("stay here", aligned.lines[0].text);
    try std.testing.expectEqualStrings("音乐", aligned.lines[1].text);
    try std.testing.expectApproxEqAbs(@as(f64, 0.80), aligned.lines[0].start, 0.05);
    try std.testing.expectApproxEqAbs(@as(f64, 1.50), aligned.lines[0].words[1].start, 0.05);
    try std.testing.expectApproxEqAbs(@as(f64, 3.00), aligned.lines[1].start, 0.05);
    try std.testing.expectApproxEqAbs(@as(f64, 3.60), aligned.lines[1].words[1].start, 0.05);
}
