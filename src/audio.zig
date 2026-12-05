const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const SAMPLE_RATE: u32 = 16000;
pub const FPS: u32 = 60;

pub const VideoEncoderKind = enum {
    h264_nvenc,
    h264_qsv,
    h264_videotoolbox,
    h264_amf,
    libx264,

    pub fn ffmpegName(self: VideoEncoderKind) []const u8 {
        return switch (self) {
            .h264_nvenc => "h264_nvenc",
            .h264_qsv => "h264_qsv",
            .h264_videotoolbox => "h264_videotoolbox",
            .h264_amf => "h264_amf",
            .libx264 => "libx264",
        };
    }
};

fn fileExists(io: Io, abs_path: []const u8) bool {
    var f = Io.Dir.openFileAbsolute(io, abs_path, .{ .allow_directory = false }) catch return false;
    f.close(io);
    return true;
}

/// Finds `ffmpeg` next to our executable (or inside `lib/`/`bin/`), falling back to PATH.
pub fn findFfmpeg(gpa: Allocator, io: Io) ![]u8 {
    const exe_name = if (builtin.os.tag == .windows) "ffmpeg.exe" else "ffmpeg";
    if (std.process.executableDirPathAlloc(io, gpa)) |exe_dir| {
        defer gpa.free(exe_dir);
        const rels = [_][]const u8{
            exe_name,
            if (builtin.os.tag == .windows) "bin\\ffmpeg.exe" else "bin/ffmpeg",
            if (builtin.os.tag == .windows) "lib\\ffmpeg.exe" else "lib/ffmpeg",
            if (builtin.os.tag == .windows) "_internal\\ffmpeg.exe" else "_internal/ffmpeg",
        };
        for (rels) |rel| {
            const candidate = try std.fs.path.join(gpa, &.{ exe_dir, rel });
            if (fileExists(io, candidate)) return candidate;
            gpa.free(candidate);
        }
    } else |_| {}

    return gpa.dupe(u8, exe_name);
}

/// Decodes any FFmpeg-supported audio file into 16 kHz mono f32 PCM in memory.
pub fn decodeMono16k(gpa: Allocator, io: Io, ffmpeg_exe: []const u8, audio_path: []const u8) ![]f32 {
    const res = std.process.run(gpa, io, .{
        .argv = &.{
            ffmpeg_exe,
            "-nostdin",
            "-v",
            "error",
            "-i",
            audio_path,
            "-map",
            "0:a:0",
            "-vn",
            "-ac",
            "1",
            "-ar",
            "16000",
            "-f",
            "f32le",
            "-",
        },
    }) catch return error.FfmpegFailed;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    if (!res.term.success()) {
        return error.AudioDecodeFailed;
    }
    const sample_count = res.stdout.len / 4;
    if (sample_count == 0) {
        return error.EmptyAudio;
    }

    const samples = try gpa.alloc(f32, sample_count);
    for (0..sample_count) |i| {
        const bits = std.mem.readInt(u32, res.stdout[i * 4 ..][0..4], .little);
        samples[i] = @bitCast(bits);
    }
    return samples;
}

pub const MeterBands = struct {
    bands: [5][]f32,

    pub fn deinit(self: *MeterBands, gpa: Allocator) void {
        for (&self.bands) |b| gpa.free(b);
    }
};

/// Computes the 5-band audio meter envelopes (130, 320, 760, 1750, 4000 Hz, 1.2 octaves)
/// directly in memory using RBJ constant-skirt bandpass biquad filters at 16 kHz.
pub fn computeMeterBands(gpa: Allocator, samples: []const f32, num_frames: usize) !MeterBands {
    const freqs = [5]f64{ 130.0, 320.0, 760.0, 1750.0, 4000.0 };
    const fs: f64 = @floatFromInt(SAMPLE_RATE);
    const bw_octaves: f64 = 1.2;
    const frame_count = @max(@as(usize, 1), num_frames);

    var out: MeterBands = undefined;
    var initialized: usize = 0;
    errdefer {
        for (0..initialized) |k| gpa.free(out.bands[k]);
    }

    const rms_buf = try gpa.alloc(f32, frame_count);
    defer gpa.free(rms_buf);
    const sorted_buf = try gpa.alloc(f32, frame_count);
    defer gpa.free(sorted_buf);
    const counts = try gpa.alloc(u32, frame_count);
    defer gpa.free(counts);

    for (freqs, 0..) |hz, band_idx| {
        const levels = try gpa.alloc(f32, frame_count);
        out.bands[band_idx] = levels;
        initialized += 1;

        @memset(rms_buf, 0.0);
        @memset(counts, 0);

        const w0 = 2.0 * std.math.pi * hz / fs;
        const sin_w0 = @sin(w0);
        const cos_w0 = @cos(w0);
        const sinh_arg = (std.math.ln2 * 0.5) * bw_octaves * (w0 / sin_w0);
        const alpha = sin_w0 * std.math.sinh(sinh_arg);
        const inv_a0 = 1.0 / (1.0 + alpha);

        const b0 = alpha * inv_a0;
        const b2 = -alpha * inv_a0;
        const a1 = (-2.0 * cos_w0) * inv_a0;
        const a2 = (1.0 - alpha) * inv_a0;

        // Direct Form II Transposed biquad
        var z1: f64 = 0.0;
        var z2: f64 = 0.0;
        for (samples, 0..) |s_f32, i| {
            const x: f64 = s_f32;
            const y = b0 * x + z1;
            z1 = -a1 * y + z2;
            z2 = b2 * x - a2 * y;

            const f_idx = @min(frame_count - 1, (i * FPS) / SAMPLE_RATE);
            rms_buf[f_idx] += @floatCast(y * y);
            counts[f_idx] += 1;
        }

        for (0..frame_count) |f| {
            if (counts[f] > 0) {
                rms_buf[f] = @sqrt(rms_buf[f] / @as(f32, @floatFromInt(counts[f])));
            } else {
                rms_buf[f] = 0.0;
            }
        }

        @memcpy(sorted_buf, rms_buf);
        std.mem.sort(f32, sorted_buf, {}, std.sort.asc(f32));
        const p97_pos = ((frame_count - 1) * 97) / 100;
        const denom = @max(sorted_buf[p97_pos], 1e-8);

        var last: f32 = 0.0;
        for (0..frame_count) |f| {
            const norm = @min(@as(f32, 1.0), std.math.pow(f32, rms_buf[f] / denom, 0.78));
            const coeff: f32 = if (norm > last) 0.42 else 0.13;
            last += coeff * (norm - last);
            levels[f] = last;
        }
    }

    return out;
}

fn testEncoder(gpa: Allocator, io: Io, ffmpeg_exe: []const u8, name: []const u8) bool {
    const res = std.process.run(gpa, io, .{
        .argv = &.{
            ffmpeg_exe,
            "-nostdin",
            "-hide_banner",
            "-v",
            "error",
            "-f",
            "lavfi",
            "-i",
            "color=c=black:s=256x256:r=60",
            "-frames:v",
            "1",
            "-pix_fmt",
            "yuv420p",
            "-c:v",
            name,
            "-f",
            "null",
            "-",
        },
    }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return res.term.success();
}

/// Probes available hardware H.264 encoders by encoding 1 test frame, falling back to `libx264`.
pub fn probeBestEncoder(
    gpa: Allocator,
    io: Io,
    ffmpeg_exe: []const u8,
    env_override: ?[]const u8,
) VideoEncoderKind {
    if (env_override) |ov| {
        if (std.mem.eql(u8, ov, "libx264")) return .libx264;
        if (std.mem.eql(u8, ov, "h264_nvenc") and testEncoder(gpa, io, ffmpeg_exe, "h264_nvenc")) return .h264_nvenc;
        if (std.mem.eql(u8, ov, "h264_qsv") and testEncoder(gpa, io, ffmpeg_exe, "h264_qsv")) return .h264_qsv;
        if (std.mem.eql(u8, ov, "h264_amf") and testEncoder(gpa, io, ffmpeg_exe, "h264_amf")) return .h264_amf;
        if (std.mem.eql(u8, ov, "h264_videotoolbox") and testEncoder(gpa, io, ffmpeg_exe, "h264_videotoolbox")) return .h264_videotoolbox;
    }

    const candidates = switch (builtin.os.tag) {
        .macos => &[_]VideoEncoderKind{.h264_videotoolbox},
        else => &[_]VideoEncoderKind{ .h264_nvenc, .h264_qsv, .h264_amf },
    };
    for (candidates) |kind| {
        if (testEncoder(gpa, io, ffmpeg_exe, kind.ffmpegName())) {
            return kind;
        }
    }
    return .libx264;
}

pub fn spawnVideoMuxer(
    gpa: Allocator,
    io: Io,
    ffmpeg_exe: []const u8,
    encoder: VideoEncoderKind,
    audio_path: []const u8,
    title: []const u8,
    artist: []const u8,
    output_path: []const u8,
) !std.process.Child {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);

    const cpu_count = std.Thread.getCpuCount() catch 4;
    const threads_str = try std.fmt.allocPrint(gpa, "{d}", .{@min(@as(usize, 8), @max(@as(usize, 1), cpu_count))});
    defer gpa.free(threads_str);
    const meta_title = try std.fmt.allocPrint(gpa, "title={s}", .{title});
    defer gpa.free(meta_title);
    const meta_artist = try std.fmt.allocPrint(gpa, "artist={s}", .{artist});
    defer gpa.free(meta_artist);

    try argv.appendSlice(gpa, &.{
        ffmpeg_exe,
        "-nostdin",
        "-v",
        "error",
        "-y",
        "-f",
        "rawvideo",
        "-pixel_format",
        "yuv420p",
        "-color_range",
        "tv",
        "-colorspace",
        "bt709",
        "-color_primaries",
        "bt709",
        "-color_trc",
        "bt709",
        "-s",
        "1920x1080",
        "-framerate",
        "60",
        "-i",
        "pipe:0",
        "-i",
        audio_path,
        "-map",
        "0:v:0",
        "-map",
        "1:a:0",
        "-c:v",
        encoder.ffmpegName(),
    });

    switch (encoder) {
        .h264_nvenc => try argv.appendSlice(gpa, &.{
            "-preset", "p4", "-tune", "hq", "-rc", "vbr", "-cq", "18", "-b:v", "0", "-pix_fmt", "yuv420p",
        }),
        .h264_qsv => try argv.appendSlice(gpa, &.{
            "-preset", "medium", "-global_quality", "18", "-pix_fmt", "nv12",
        }),
        .h264_videotoolbox => try argv.appendSlice(gpa, &.{
            "-q:v", "74", "-pix_fmt", "yuv420p",
        }),
        .h264_amf => try argv.appendSlice(gpa, &.{
            "-quality", "balanced", "-rc", "cqp", "-qp_i", "17", "-qp_p", "18", "-pix_fmt", "yuv420p",
        }),
        .libx264 => try argv.appendSlice(gpa, &.{
            "-threads:v",   threads_str,
            "-preset",      "veryfast",
            "-crf",         "17",
            "-x264-params", "aq-mode=3",
            "-pix_fmt",     "yuv420p",
        }),
    }

    try argv.appendSlice(gpa, &.{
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
        meta_title,
        "-metadata",
        meta_artist,
        "-movflags",
        "+faststart",
        output_path,
    });

    return std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .inherit,
    });
}

test "meter bands synthetic sine response" {
    const gpa = std.testing.allocator;
    const len: usize = 16000; // 1.0s
    var samples = try gpa.alloc(f32, len);
    defer gpa.free(samples);
    for (0..len) |i| {
        const t = @as(f32, @floatFromInt(i)) / 16000.0;
        samples[i] = 0.5 * @sin(2.0 * std.math.pi * 760.0 * t);
    }
    var meters = try computeMeterBands(gpa, samples, 60);
    defer meters.deinit(gpa);
    // Band 2 (760 Hz) should strongly respond and settle near 1.0
    try std.testing.expect(meters.bands[2][59] > 0.85);
}
