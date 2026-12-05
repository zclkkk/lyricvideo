const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const romanize = @import("romanize.zig");
pub const audio = @import("audio.zig");
pub const lyrics = @import("lyrics.zig");
pub const aligner = @import("align.zig");
pub const text = @import("text.zig");
pub const scene = @import("scene.zig");
pub const render = @import("render.zig");

const CliArgs = struct {
    audio_path: []const u8,
    cover_path: []const u8,
    title: ?[]const u8 = null,
    artist: ?[]const u8 = null,
    lrc_path: ?[]const u8 = null,
    source: ?[]const u8 = null,
    output_path: ?[]const u8 = null,
};

fn printHelp(w: *Io.Writer) !void {
    try w.writeAll(
        \\用法: lyricvideo <audio> <cover> [选项]
        \\
        \\将录音（WAV/FLAC/MP3/M4A 等）和封面制作为 1080p60 滚动歌词视频（支持双语副行与逐字卡拉 OK）。
        \\
        \\位置参数:
        \\  audio                 音频文件路径（WAV / FLAC / MP3 / M4A / OGG / OPUS）
        \\  cover                 PNG / JPEG / WebP 封面路径
        \\
        \\可选参数:
        \\  --title <歌名>        视频上显示的歌名，也是在线取词的默认搜索词
        \\  --artist <演唱者>     视频上显示的演唱者
        \\  --lrc <歌词文件>      本地 LRC / Enhanced LRC / YRC / 纯文本歌词（默认优先使用录音旁同名 .lrc）
        \\  --source <ID或链接>   网易云歌曲数字 ID 或歌曲链接（在线取词时使用）
        \\  -o, --output <路径>   输出 MP4 路径（默认为音频同目录同名 .mp4）
        \\  -h, --help            显示此帮助信息
        \\  --version             显示版本号
        \\
        \\画面使用 HarmonyOS Sans 和 Inter 字体。
        \\
    );
    try w.flush();
}

fn parseCli(args: []const [:0]const u8, stdout_w: *Io.Writer) !?CliArgs {
    var positional: [2][]const u8 = undefined;
    var pos_count: usize = 0;

    var title: ?[]const u8 = null;
    var artist: ?[]const u8 = null;
    var lrc_path: ?[]const u8 = null;
    var source: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try printHelp(stdout_w);
            return null;
        }
        if (std.mem.eql(u8, arg, "--version")) {
            try stdout_w.writeAll("lyricvideo 0.3.0\n");
            try stdout_w.flush();
            return null;
        }
        if (std.mem.eql(u8, arg, "--title")) {
            if (i + 1 >= args.len) return error.MissingOptionValue;
            i += 1;
            title = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--title=")) {
            title = arg["--title=".len..];
            continue;
        }
        if (std.mem.eql(u8, arg, "--artist")) {
            if (i + 1 >= args.len) return error.MissingOptionValue;
            i += 1;
            artist = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--artist=")) {
            artist = arg["--artist=".len..];
            continue;
        }
        if (std.mem.eql(u8, arg, "--lrc")) {
            if (i + 1 >= args.len) return error.MissingOptionValue;
            i += 1;
            lrc_path = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--lrc=")) {
            lrc_path = arg["--lrc=".len..];
            continue;
        }
        if (std.mem.eql(u8, arg, "--source")) {
            if (i + 1 >= args.len) return error.MissingOptionValue;
            i += 1;
            source = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--source=")) {
            source = arg["--source=".len..];
            continue;
        }
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            if (i + 1 >= args.len) return error.MissingOptionValue;
            i += 1;
            output_path = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--output=")) {
            output_path = arg["--output=".len..];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        }
        if (pos_count >= 2) return error.TooManyPositionalArgs;
        positional[pos_count] = arg;
        pos_count += 1;
    }

    if (pos_count < 2) return error.MissingPositionalArgs;

    return .{
        .audio_path = positional[0],
        .cover_path = positional[1],
        .title = title,
        .artist = artist,
        .lrc_path = lrc_path,
        .source = source,
        .output_path = output_path,
    };
}

fn replaceExtension(gpa: Allocator, path: []const u8, new_ext: []const u8) ![]u8 {
    const ext = std.fs.path.extension(path);
    const stem_part = path[0 .. path.len - ext.len];
    return std.fmt.allocPrint(gpa, "{s}{s}", .{ stem_part, new_ext });
}

fn isRegularFile(io: Io, path: []const u8) bool {
    var f = Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false }) catch return false;
    f.close(io);
    return true;
}

fn writeSidecarPreserve(io: Io, lrc_path: []const u8, content: []const u8) !void {
    const dir_part = std.fs.path.dirname(lrc_path) orelse ".";
    const base_part = std.fs.path.basename(lrc_path);
    var dir = try Io.Dir.cwd().openDir(io, dir_part, .{});
    defer dir.close(io);

    var atomic = try dir.createFileAtomic(io, base_part, .{ .replace = false });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, content);
    atomic.link(io) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

fn runApp(
    gpa: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cli: CliArgs,
    stdout_w: *Io.Writer,
) !void {
    if (!isRegularFile(io, cli.audio_path)) {
        return error.AudioFileNotFound;
    }
    if (!isRegularFile(io, cli.cover_path)) {
        return error.CoverFileNotFound;
    }

    const abs_audio = try Io.Dir.cwd().realPathFileAlloc(io, cli.audio_path, gpa);
    defer gpa.free(abs_audio);
    const abs_cover = try Io.Dir.cwd().realPathFileAlloc(io, cli.cover_path, gpa);
    defer gpa.free(abs_cover);

    const default_lrc = try replaceExtension(gpa, abs_audio, ".lrc");
    defer gpa.free(default_lrc);

    const output_mp4 = if (cli.output_path) |op| blk: {
        if (std.fs.path.isAbsolute(op)) {
            break :blk try gpa.dupe(u8, op);
        } else {
            const cwd_path = try std.process.currentPathAlloc(io, gpa);
            defer gpa.free(cwd_path);
            break :blk try std.fs.path.join(gpa, &.{ cwd_path, op });
        }
    } else try replaceExtension(gpa, abs_audio, ".mp4");
    defer gpa.free(output_mp4);

    if (std.mem.eql(u8, output_mp4, abs_audio) or std.mem.eql(u8, output_mp4, abs_cover) or std.mem.eql(u8, output_mp4, default_lrc)) {
        return error.OutputCollidesWithInput;
    }
    if (cli.lrc_path) |lp| {
        if (Io.Dir.cwd().realPathFileAlloc(io, lp, gpa)) |abs_lp| {
            defer gpa.free(abs_lp);
            if (std.mem.eql(u8, output_mp4, abs_lp)) return error.OutputCollidesWithInput;
        } else |_| {}
    }

    const audio_stem = std.fs.path.stem(abs_audio);
    const ffmpeg_exe = try audio.findFfmpeg(gpa, io);
    defer gpa.free(ffmpeg_exe);

    const samples = try audio.decodeMono16k(gpa, io, ffmpeg_exe, abs_audio);
    defer gpa.free(samples);

    const local_lrc = cli.lrc_path orelse default_lrc;
    const has_local = cli.lrc_path != null or isRegularFile(io, default_lrc);

    var lrc_data: lyrics.Lyrics = if (has_local) blk: {
        if (!isRegularFile(io, local_lrc)) return error.LrcFileNotFound;
        var loaded = try lyrics.readLrcFile(gpa, io, local_lrc);
        if (loaded.has_timestamps) {
            try stdout_w.print("使用本地歌词：{s}\n", .{local_lrc});
            try stdout_w.flush();
            break :blk loaded;
        }
        // Plain un-timed text file provided via --lrc / .lrc: run acoustic forced alignment!
        defer loaded.deinit(gpa);
        var aligned = try aligner.alignAudio(gpa, io, environ_map, samples, loaded, stdout_w);
        errdefer aligned.deinit(gpa);
        const ser = try lyrics.serializeLrc(
            gpa,
            aligned,
            cli.title orelse loaded.title orelse audio_stem,
            cli.artist orelse loaded.artist orelse "",
        );
        defer gpa.free(ser);
        if (!std.mem.eql(u8, local_lrc, default_lrc)) {
            try writeSidecarPreserve(io, default_lrc, ser);
        }
        try stdout_w.print("已按录音对齐纯文本歌词：{s}\n", .{local_lrc});
        try stdout_w.flush();
        break :blk aligned;
    } else blk: {
        const search_title = cli.title orelse audio_stem;
        var reference = try lyrics.fetchOnlineLyrics(gpa, io, search_title, cli.source, stdout_w);
        defer reference.deinit(gpa);

        var aligned = try aligner.alignAudio(gpa, io, environ_map, samples, reference, stdout_w);
        errdefer aligned.deinit(gpa);

        const ser = try lyrics.serializeLrc(
            gpa,
            aligned,
            cli.title orelse aligned.title orelse audio_stem,
            cli.artist orelse aligned.artist orelse "",
        );
        defer gpa.free(ser);
        try writeSidecarPreserve(io, default_lrc, ser);
        try stdout_w.print("对齐歌词：{s}\n", .{default_lrc});
        try stdout_w.flush();
        break :blk aligned;
    };
    defer lrc_data.deinit(gpa);

    const final_title = cli.title orelse lrc_data.title orelse audio_stem;
    const final_artist = cli.artist orelse lrc_data.artist orelse "";
    const duration = @as(f64, @floatFromInt(samples.len)) / @as(f64, @floatFromInt(audio.SAMPLE_RATE));

    var valid_lines: std.ArrayList(lyrics.LyricLine) = .empty;
    defer valid_lines.deinit(gpa);
    var any_non_empty = false;
    for (lrc_data.lines) |line| {
        if (line.start < duration) {
            try valid_lines.append(gpa, line);
            if (line.text.len > 0) any_non_empty = true;
        }
    }
    if (!any_non_empty) {
        return error.NoLyricsInDuration;
    }

    const out_dir = std.fs.path.dirname(output_mp4) orelse ".";
    const out_base = std.fs.path.basename(output_mp4);
    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const temp_name = try std.fmt.allocPrint(gpa, ".lyricvideo-{s}.mp4", .{&rand_hex});
    defer gpa.free(temp_name);
    const temp_mp4 = try std.fs.path.join(gpa, &.{ out_dir, temp_name });
    defer gpa.free(temp_mp4);

    errdefer {
        Io.Dir.cwd().deleteFile(io, temp_mp4) catch {};
    }

    try render.renderVideo(
        gpa,
        io,
        environ_map,
        ffmpeg_exe,
        abs_audio,
        abs_cover,
        samples,
        valid_lines.items,
        final_title,
        final_artist,
        temp_mp4,
        stdout_w,
    );

    var dir_handle = try Io.Dir.cwd().openDir(io, out_dir, .{});
    defer dir_handle.close(io);
    try dir_handle.rename(temp_name, dir_handle, out_base, io);

    try stdout_w.print("已生成：{s}\n", .{output_mp4});
    try stdout_w.flush();
}

fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.MissingPositionalArgs, error.TooManyPositionalArgs, error.UnknownOption, error.MissingOptionValue => "参数错误，请运行 lyricvideo --help 查看用法。",
        error.AudioFileNotFound => "找不到音频文件。",
        error.CoverFileNotFound => "找不到封面文件。",
        error.LrcFileNotFound => "找不到指定的歌词文件。",
        error.OutputCollidesWithInput => "输出 MP4 与输入文件重名。",
        error.FfmpegFailed => "无法启动 FFmpeg，请确认同目录或系统 PATH 中存在 ffmpeg。",
        error.AudioDecodeFailed => "无法解码音频文件。",
        error.EmptyAudio => "录音里没有可读取的音频。",
        error.InvalidCover => "无法读取封面图像（支持 PNG / JPEG / WebP）。",
        error.InvalidSource => "--source 需要网易云歌曲数字 ID，或带歌曲 ID 的网易云链接。",
        error.SongNotFound => "在线词库没有搜到歌曲，请指定 --source 或 --lrc。",
        error.NoUsableLyrics => "该歌曲没有可用的逐行歌词，请指定 --lrc。",
        error.NeteaseApiError, error.HttpStatusNotOk => "在线取词网络请求失败，请检查网络或提供本地 --lrc。",
        error.OrtLibraryMissing => "未找到 onnxruntime 动态库（libonnxruntime.so / onnxruntime.dll），请使用完整发布包或指定本地 --lrc。",
        error.ModelDownloadFailed, error.ModelChecksumMismatch => "自动对齐模型下载不完整，请重试。",
        error.OrtInferenceFailed => "ONNX 自动对齐模型推理失败。",
        error.NoAlignableLyrics, error.AlignmentLowConfidence => "录音与歌词未能可靠匹配，请检查 --source 或提供校时 --lrc。",
        error.NoLyricsInDuration => "录音时长范围内没有带时间的歌词。",
        error.FfmpegEncodeFailed => "FFmpeg 视频编码失败。",
        else => @errorName(err),
    };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout_w = &stdout_fw.interface;

    var stderr_buf: [2048]u8 = undefined;
    var stderr_fw: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
    const stderr_w = &stderr_fw.interface;

    const args = try init.minimal.args.toSlice(arena);
    const maybe_cli = parseCli(args, stdout_w) catch |err| {
        stderr_w.print("lyricvideo：{s}\n", .{describeError(err)}) catch {};
        stderr_w.flush() catch {};
        std.process.exit(1);
    };
    const cli = maybe_cli orelse return;

    runApp(gpa, io, init.environ_map, cli, stdout_w) catch |err| {
        stderr_w.print("lyricvideo：{s}\n", .{describeError(err)}) catch {};
        stderr_w.flush() catch {};
        std.process.exit(1);
    };
}

test "all modules compile and pass unit tests" {
    _ = romanize;
    _ = audio;
    _ = lyrics;
    _ = aligner;
    _ = text;
    _ = scene;
    _ = render;
}
