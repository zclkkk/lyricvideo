const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const freetype_dep = b.dependency("freetype", .{});
    const harfbuzz_dep = b.dependency("harfbuzz", .{});
    const stb_dep = b.dependency("stb", .{});

    const pinyin_mod = b.createModule(.{
        .root_source_file = b.path("assets/pinyin.bin"),
    });
    const inter_mod = b.createModule(.{
        .root_source_file = b.path("assets/InterVariable.ttf"),
    });
    const cn_bold_mod = b.createModule(.{
        .root_source_file = b.path("assets/HarmonyOS_SansSC_Bold.ttf"),
    });
    const cn_med_mod = b.createModule(.{
        .root_source_file = b.path("assets/HarmonyOS_SansSC_Medium.ttf"),
    });

    const c_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "lv_c_deps",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = if (optimize == .debug) .fast else optimize,
            .link_libc = true,
            .link_libcpp = true,
        }),
    });

    const ft_flags = &[_][]const u8{
        "-DFT2_BUILD_LIBRARY",
        "-DFT_CONFIG_MODULES_H=\"lv_ftmodule.h\"",
        "-fno-sanitize=undefined",
    };
    c_lib.root_module.addIncludePath(b.path("src"));
    c_lib.root_module.addIncludePath(freetype_dep.path("include"));
    c_lib.root_module.addIncludePath(harfbuzz_dep.path("harfbuzz-10.2.0/src"));
    c_lib.root_module.addIncludePath(stb_dep.path("stb-f58f558c120e9b32c217290b80bad1a0729fbb2c"));

    c_lib.root_module.addCSourceFiles(.{
        .root = freetype_dep.path(""),
        .files = &.{
            "src/base/ftsystem.c",
            "src/base/ftinit.c",
            "src/base/ftdebug.c",
            "src/base/ftbase.c",
            "src/base/ftbbox.c",
            "src/base/ftglyph.c",
            "src/base/ftbitmap.c",
            "src/base/ftmm.c",
            "src/sfnt/sfnt.c",
            "src/truetype/truetype.c",
            "src/cff/cff.c",
            "src/psaux/psaux.c",
            "src/pshinter/pshinter.c",
            "src/psnames/psnames.c",
            "src/autofit/autofit.c",
            "src/smooth/smooth.c",
            "src/gzip/ftgzip.c",
        },
        .flags = ft_flags,
    });

    c_lib.root_module.addCSourceFile(.{
        .file = harfbuzz_dep.path("harfbuzz-10.2.0/src/harfbuzz.cc"),
        .flags = &.{
            "-std=c++17",
            "-DHAVE_FREETYPE=1",
            "-DHB_NO_MT=1",
            "-fno-exceptions",
            "-fno-rtti",
            "-fno-sanitize=undefined",
        },
    });

    c_lib.root_module.addCSourceFile(.{
        .file = b.path("src/c_bridge.c"),
        .flags = &.{
            "-fno-sanitize=undefined",
        },
    });

    const app_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug,
        .link_libc = true,
        .imports = &.{
            .{ .name = "pinyin_bin", .module = pinyin_mod },
            .{ .name = "inter_ttf", .module = inter_mod },
            .{ .name = "cn_bold_ttf", .module = cn_bold_mod },
            .{ .name = "cn_med_ttf", .module = cn_med_mod },
        },
    });
    app_mod.linkLibrary(c_lib);

    const exe = b.addExecutable(.{
        .name = "lyricvideo",
        .root_module = app_mod,
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run lyricvideo");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const exe_tests = b.addTest(.{
        .root_module = app_mod,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_tests.step);
}
