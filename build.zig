//! Builds libhddvd-isoplay (hddvd-isoplay.dll, libhddvd-isoplay.{dylib,so}): HD DVD playback, menus included, for any player.
//!
//!   zig build                                   # native: lib/, include/hddvd.h, lib/pkgconfig/libhddvd-isoplay.pc
//!   zig build -Dtarget=x86_64-windows-gnu       # Windows x64 DLL
//!   zig build -Dtarget=x86_64-macos             # Intel Mac
//!   zig build test                              # unit tests
//!
//! Linux needs libasound2-dev (-Dalsa-include for a cross build).

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // ReleaseSafe by default: a Debug build is too slow to composite and mix Advanced Content in real time.
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Optimization mode: debug, safe, fast or small (default: safe)") orelse .safe;
    // Release builds carry no debug info (it holds the build machine's paths); -Dstrip=false keeps it, for profiling.
    const strip = b.option(bool, "strip", "Strip debug info (default: unless -Doptimize=debug)") orelse (optimize != .debug);

    const alsa_include = b.option([]const u8, "alsa-include", "Linux: folder holding alsa/asoundlib.h (default: the system's)");

    // stb_image and stb_truetype (build.zig.zon), for images and fonts: @import("stb"), plus src/stb.c.
    const stb_dir = b.dependency("stb", .{}).path("");
    const stb_c = b.addTranslateC(.{
        .root_source_file = b.path("src/stb.h"),
        .target = target,
        .optimize = optimize,
    });
    stb_c.addIncludePath(stb_dir);

    // QuickJS-ng (build.zig.zon) for HDi scripts, patched for the HD DVD script profile: @import("quickjs").
    const qjs = QuickJs.init(b);

    // `zig build test`: the unit tests, built for and run on the host whatever -Dtarget is.
    const stb_host = b.addTranslateC(.{
        .root_source_file = b.path("src/stb.h"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    stb_host.addIncludePath(stb_dir);
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true, // spu.zig allocates with std.heap.c_allocator, like the library
        .imports = &.{
            .{ .name = "stb", .module = stb_host.createModule() },
            .{ .name = "quickjs", .module = qjs.translate(b.graph.host, optimize) },
        },
    });
    addStb(b, test_mod, stb_dir);
    qjs.addTo(test_mod, b.graph.host, true);
    const filter = b.option([]const u8, "test-filter", "Run only the tests whose name contains this");
    const tests = b.addTest(.{ .root_module = test_mod, .filters = if (filter) |f| b.dupeStrings(&.{f}) else &.{} });
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(tests).step);

    // `zig build lib` (the shared library, src/capi.zig, with its header and pkg-config file), `zig build render`
    // (tools/render.zig).
    const core = coreModule(b, "src/lib.zig", target, optimize, stb_c, stb_dir, qjs, alsa_include);
    const capi = b.addLibrary(.{
        .name = "hddvd-isoplay",
        .linkage = .dynamic,
        .version = .{ .major = 0, .minor = 3, .patch = 5 },
        .root_module = coreModule(b, "src/capi.zig", target, optimize, stb_c, stb_dir, qjs, alsa_include),
    });
    capi.root_module.strip = strip;
    const lib_step = b.step("lib", "Build libhddvd-isoplay, its header and pkg-config file");
    lib_step.dependOn(&b.addInstallArtifact(capi, .{}).step);
    lib_step.dependOn(&b.addInstallHeaderFile(b.path("include/hddvd.h"), "hddvd.h").step);
    const pc = b.addWriteFiles().add("libhddvd-isoplay.pc",
        \\prefix=${pcfiledir}/../..
        \\libdir=${prefix}/lib
        \\includedir=${prefix}/include
        \\
        \\Name: libhddvd-isoplay
        \\Description: HD DVD playback, menus included
        \\Version: 0.3.2
        \\Libs: -L${libdir} -lhddvd-isoplay
        \\Cflags: -I${includedir}
        \\
    );
    lib_step.dependOn(&b.addInstallFile(pc, "lib/pkgconfig/libhddvd-isoplay.pc").step);
    b.getInstallStep().dependOn(lib_step);
    const render = b.addExecutable(.{
        .name = "hddvd-render",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/render.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "hddvd", .module = core }},
        }),
    });
    const render_step = b.step("render", "Build tools/render.zig");
    render_step.dependOn(&b.addInstallArtifact(render, .{}).step);
}

fn coreModule(b: *std.Build, root: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, stb_c: *std.Build.Step.TranslateC, stb_dir: std.Build.LazyPath, qjs: QuickJs, alsa_include: ?[]const u8) *std.Build.Module {
    const m = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .imports = &.{
            .{ .name = "stb", .module = stb_c.createModule() },
            .{ .name = "quickjs", .module = qjs.translate(target, optimize) },
        },
    });
    addStb(b, m, stb_dir);
    qjs.addTo(m, target, false);
    addRtAudio(b, m, target, alsa_include);
    m.addIncludePath(b.path("src"));
    m.addCSourceFiles(.{ .files = &.{"src/crt.c"}, .flags = &.{"-std=gnu11"} });
    return m;
}

fn addStb(b: *std.Build, m: *std.Build.Module, stb_dir: std.Build.LazyPath) void {
    m.addIncludePath(stb_dir);
    m.addCSourceFiles(.{ .files = &.{"src/stb.c"}, .flags = &.{ "-std=gnu11", "-fno-sanitize=undefined" } });
    _ = b;
}

/// RtAudio (build.zig.zon) and src/fx_glue.cpp: an audio output for effect sounds, which play even while the video is paused
/// (adv/fxout.zig), on CoreAudio, DirectSound or ALSA. DirectSound, not WASAPI: RtAudio's WASAPI resamples
/// through Media Foundation, which Windows N editions lack, and the DLL would then not load at all.
fn addRtAudio(b: *std.Build, m: *std.Build.Module, target: std.Build.ResolvedTarget, alsa_include: ?[]const u8) void {
    const dir = b.dependency("rtaudio", .{}).path("");
    const api: []const u8 = switch (target.result.os.tag) {
        .macos => "-D__MACOSX_CORE__",
        .windows => "-D__WINDOWS_DS__",
        else => "-D__LINUX_ALSA__",
    };
    const flags: []const []const u8 = &.{ "-std=c++17", "-fno-sanitize=undefined", "-fvisibility=hidden", "-w", api };
    m.addIncludePath(dir);
    m.addCSourceFiles(.{ .root = dir, .files = &.{"RtAudio.cpp"}, .flags = flags });
    m.addCSourceFiles(.{ .files = &.{"src/fx_glue.cpp"}, .flags = flags });
    switch (target.result.os.tag) {
        .macos => {
            addMacosFrameworkPath(b, m, target);
            m.linkFramework("CoreAudio", .{});
            m.linkFramework("CoreFoundation", .{});
        },
        .windows => for ([_][]const u8{ "ole32", "dsound", "winmm" }) |l| m.linkSystemLibrary(l, .{}),
        else => {
            if (alsa_include) |d| m.addSystemIncludePath(.{ .cwd_relative = d });
            m.linkSystemLibrary("asound", .{});
        },
    }
}

/// macOS framework search path from the system SDK, needed for RtAudio's CoreAudio/CoreFoundation
/// `-framework` link inputs (and `<CoreAudio/AudioHardware.h>` includes, which are not in Zig's
/// bundled macOS headers). Zig only resolves this itself through its native-target detection
/// (`NativePaths`, via `xcrun`); with an explicit -Dtarget it has no framework search paths at
/// all, so even a native-arch build like -Dtarget=aarch64-macos on a Mac fails to find frameworks.
fn addMacosFrameworkPath(b: *std.Build, m: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if (b.graph.host.result.os.tag != .macos) return;
    const sdk: ?[]const u8 = sdk: {
        if (b.graph.environ_map.get("SDKROOT")) |p| if (p.len > 0) break :sdk p;
        if (!std.zig.system.darwin.isSdkInstalled(b.graph.arena, b.graph.io)) break :sdk null;
        break :sdk std.zig.system.darwin.getSdk(b.graph.arena, b.graph.io, &target.result);
    };
    if (sdk) |s| {
        // The SDK path becomes include/link flags, resolved from state the configuration cache
        // cannot track (xcrun, env), so the resolved configuration must not be reused.
        b.graph.poisonCache();
        m.addSystemFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{s}) });
        // Framework stubs re-export libraries like libobjc.A.dylib, resolved in the SDK's usr/lib
        // (what NativePaths does for native builds; SIP no longer pastes dylibs into /usr/lib).
        m.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{s}) });
    }
}

const QuickJs = struct {
    b: *std.Build,
    dir: std.Build.LazyPath,
    /// quickjs.c with the HD DVD profile (src/qjs_patch.zig).
    patched: std.Build.LazyPath,

    fn init(b: *std.Build) QuickJs {
        const dep = b.dependency("quickjs", .{});
        const tool = b.addExecutable(.{
            .name = "qjs_patch",
            .root_module = b.createModule(.{ .root_source_file = b.path("src/qjs_patch.zig"), .target = b.graph.host }),
        });
        const run = b.addRunArtifact(tool);
        run.addFileArg(dep.path("quickjs.c"));
        return .{ .b = b, .dir = dep.path(""), .patched = run.addOutputFileArg("quickjs.c") };
    }

    fn translate(q: QuickJs, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
        const t = q.b.addTranslateC(.{
            .root_source_file = q.dir.path(q.b, "quickjs.h"),
            .target = target,
            .optimize = optimize,
        });
        return t.createModule();
    }

    /// Compiles QuickJS-ng into `m`. Its asserts stay on in the tests (they catch leaked values when a runtime
    /// is freed) and are off in the plugin.
    fn addTo(q: QuickJs, m: *std.Build.Module, target: std.Build.ResolvedTarget, asserts: bool) void {
        const b = q.b;
        var flags: std.ArrayList([]const u8) = .empty;
        flags.appendSlice(b.allocator, &.{ "-std=gnu11", "-funsigned-char", "-fno-sanitize=undefined", "-w", "-D_GNU_SOURCE" }) catch @panic("OOM");
        if (!asserts) flags.append(b.allocator, "-DNDEBUG") catch @panic("OOM");
        if (target.result.os.tag == .windows) flags.appendSlice(b.allocator, &.{ "-DWIN32_LEAN_AND_MEAN", "-D_WIN32_WINNT=0x0601" }) catch @panic("OOM");
        m.addIncludePath(q.dir);
        m.addCSourceFile(.{ .file = q.patched, .flags = flags.items });
        m.addCSourceFiles(.{ .root = q.dir, .files = &.{ "dtoa.c", "libregexp.c", "libunicode.c" }, .flags = flags.items });
    }
};
