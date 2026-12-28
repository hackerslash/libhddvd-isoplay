//! The C API (include/hddvd.h). A session's calls come from one thread at a time; disc files
//! (hddvd_file_*) may be read from any thread.

const std = @import("std");
const sys = @import("sys.zig");
const vfs = @import("vfs.zig");
const session = @import("session.zig");
const Disc = @import("disc.zig").Disc;

const gpa = std.heap.c_allocator;

pub const Options = extern struct {
    /// A disc image or folder; or null and `read` (a disc image of `size` bytes).
    path: ?[*:0]const u8 = null,
    read: ?sys.ReadFn = null,
    read_ctx: ?*anyopaque = null,
    size: u64 = 0,
    log: ?sys.LogFn = null,
    log_ctx: ?*anyopaque = null,
    menu_language: ?[*:0]const u8 = null,
    keydb: ?[*:0]const u8 = null,
    trust_content: c_int = 0,
    /// Nonzero: no disc menus (no applications run); title 1 plays at once.
    no_menus: c_int = 0,
};

pub const OutKind = enum(c_int) { play = 1, blank = 2, pause = 3, stop = 4, audio_stream = 5, subtitle_stream = 6, mix = 7, speed = 8, step = 9, angle = 10, key = 11, seek_refused = 12 };

/// A changeLayout; scale_d 0: the default place.
pub const Layout = extern struct { x: c_int, y: c_int, scale_n: c_int, scale_d: c_int, crop: [4]c_int };

pub const Out = extern struct {
    kind: c_int,
    /// play: HVDVD_TS/<evob>.
    evob: [64]u8,
    start: u64,
    end: u64,
    pts: u64,
    time: u64,
    /// pause: 0/1; audio/subtitle stream; play/blank: title index, -1 for the First Play title; mix: bit 0 the
    /// clip has a sub video, bit 1 a sub audio.
    value: c_int,
    /// mix: the main and sub video layouts, the sub video's opacity (0–255, 0 hidden) and the audio gains.
    main: Layout,
    sub: Layout,
    sub_alpha: c_int,
    main_gain: f32,
    sub_gain: f32,
    /// mix: how long the main and sub video take to move to their layouts, in ms (0: at once).
    main_ms: c_int,
    sub_ms: c_int,
};

fn layoutOf(l: session.Layout) Layout {
    return .{
        .x = l.x,
        .y = l.y,
        .scale_n = if (l.scale) |sc| sc[0] else 0,
        .scale_d = if (l.scale) |sc| sc[1] else 0,
        .crop = .{ @intCast(l.crop[0]), @intCast(l.crop[1]), @intCast(l.crop[2]), @intCast(l.crop[3]) },
    };
}

pub const Info = extern struct {
    /// Index into the playlist's titles, -1 for the First Play title.
    title: c_int,
    titles: c_int,
    /// Title time and duration, in frames.
    time: u64,
    duration: u64,
    fps: c_int,
    chapter: c_int,
    chapters: c_int,
    width: c_int,
    height: c_int,
    stopped: c_int,
};

const Handle = struct {
    d: Disc,
    ctx: sys.Ctx,
    lang: ?[:0]u8,
    keydb: ?[:0]u8,
    out: std.ArrayList(session.Out) = .empty,
    next: usize = 0,
    interrupt_at: std.atomic.Value(i64) = .init(0),
};

fn ctxOf(o: *const Options) sys.Ctx {
    return .{
        .log_fn = o.log,
        .log_ctx = o.log_ctx,
        .menu_language = if (o.menu_language) |l| std.mem.span(l) else "",
        .keydb = if (o.keydb) |k| std.mem.span(k) else null,
        .trust_content = o.trust_content != 0,
    };
}

fn readerOf(o: *const Options) ?sys.Reader {
    const r = o.read orelse return null;
    return .{ .ctx = o.read_ctx, .read = r, .size = o.size };
}

/// 1: Advanced Content, 2: Standard Content only, 0: not an HD DVD.
export fn hddvd_probe(o: *const Options) c_int {
    const ctx = ctxOf(o);
    const fs = (if (readerOf(o)) |r| vfs.Fs.openReader(gpa, &ctx, r) else vfs.Fs.open(gpa, &ctx, std.mem.span(o.path orelse return 0))) catch return 0;
    defer fs.close();
    if (fs.exists("ADV_OBJ/DISCID.DAT")) return 1;
    if (fs.exists("HVDVD_TS/HV000I01.IFO")) return 2;
    return 0;
}

export fn hddvd_open(o: *const Options) ?*Handle {
    const h = gpa.create(Handle) catch return null;
    h.* = .{ .d = undefined, .ctx = undefined, .lang = null, .keydb = null };
    h.lang = if (o.menu_language) |l| gpa.dupeSentinel(u8, std.mem.span(l), 0) catch null else null;
    h.keydb = if (o.keydb) |k| gpa.dupeSentinel(u8, std.mem.span(k), 0) catch null else null;
    h.ctx = ctxOf(o);
    h.ctx.interrupt_at = &h.interrupt_at;
    h.ctx.menu_language = h.lang orelse "";
    h.ctx.keydb = if (h.keydb) |k| k else null;
    h.d = Disc.open(&h.ctx, if (o.path) |p| std.mem.span(p) else null, readerOf(o), o.no_menus == 0) catch |err| {
        sys.log(&h.ctx, sys.MSG_ERR, @src(), "cannot open the disc (%s)", .{@errorName(err).ptr});
        if (h.lang) |l| gpa.free(l);
        if (h.keydb) |k| gpa.free(k);
        gpa.destroy(h);
        return null;
    };
    return h;
}

export fn hddvd_close(h: *Handle) void {
    h.out.deinit(gpa);
    h.d.close();
    if (h.lang) |l| gpa.free(l);
    if (h.keydb) |k| gpa.free(k);
    gpa.destroy(h);
}

/// From any thread, while `h` is open: the disc's scripts get `ms` more milliseconds, then each one is aborted,
/// those `hddvd_close` runs included. For a host closing a disc whose script may never return.
export fn hddvd_interrupt(h: *Handle, ms: c_int) void {
    const at = sys.nowUs() + @as(i64, @max(0, ms)) * 1000;
    _ = h.interrupt_at.cmpxchgStrong(0, at, .monotonic, .monotonic);
}

/// Runs the engine; 1 if the graphics plane changed.
export fn hddvd_step(h: *Handle) c_int {
    return @intFromBool(h.d.step());
}

/// Microseconds until the next `hddvd_step` is due.
export fn hddvd_next_due(h: *Handle) i64 {
    return @max(0, h.d.nextDue() - sys.nowUs());
}

/// Copies the graphics plane (width x height, premultiplied BGRA) into `bgra` (stride in bytes). Returns 0 if
/// nothing is visible, else bit 0 (anything visible), bit 1 (the applications drew something: a menu) and bit 2
/// (the disc takes the mouse).
export fn hddvd_render(h: *Handle, bgra: [*]u8, stride: usize) c_int {
    const r = h.d.render() orelse return 0;
    const f = r.frame;
    const w = f.canvas.w;
    var any = false;
    for (0..f.canvas.h) |y| {
        const row = f.canvas.row(y);
        const out = bgra[y * stride ..][0 .. w * 4];
        for (row, 0..) |p, x| {
            out[x * 4] = p[2];
            out[x * 4 + 1] = p[1];
            out[x * 4 + 2] = p[0];
            out[x * 4 + 3] = p[3];
            any = any or p[3] != 0;
        }
    }
    return @as(c_int, @intFromBool(any)) | @as(c_int, @intFromBool(r.graphics)) << 1 | @as(c_int, @intFromBool(r.mouse)) << 2;
}

/// The next instruction for the host's player; 0 when there is none.
export fn hddvd_take(h: *Handle, out: *Out) c_int {
    if (h.next == h.out.items.len) {
        h.out.clearRetainingCapacity();
        h.next = 0;
        h.d.takeOut(&h.out);
        if (h.out.items.len == 0) return 0;
    }
    const o = h.out.items[h.next];
    h.next += 1;
    out.* = std.mem.zeroes(Out);
    switch (o) {
        .play => |p| {
            out.kind = @intFromEnum(OutKind.play);
            const n = @min(p.evob.len, out.evob.len - 1);
            @memcpy(out.evob[0..n], p.evob[0..n]);
            out.start = p.start;
            out.end = p.end;
            out.pts = p.pts;
            out.time = p.time;
            out.value = if (p.title) |t| t else -1;
        },
        .blank => |b| {
            out.kind = @intFromEnum(OutKind.blank);
            out.time = b.time;
            out.value = if (b.title) |t| t else -1;
        },
        .pause => |on| {
            out.kind = @intFromEnum(OutKind.pause);
            out.value = @intFromBool(on);
        },
        .stop => out.kind = @intFromEnum(OutKind.stop),
        .speed => |x| {
            out.kind = @intFromEnum(OutKind.speed);
            out.value = @intFromFloat(@round(x * 1000));
        },
        .step => |d| {
            out.kind = @intFromEnum(OutKind.step);
            out.value = d;
        },
        .angle => |a| {
            out.kind = @intFromEnum(OutKind.angle);
            out.value = a;
        },
        .key => |k| {
            out.kind = @intFromEnum(OutKind.key);
            out.value = k;
        },
        .seek_refused => out.kind = @intFromEnum(OutKind.seek_refused),
        .audio_stream => |n| {
            out.kind = @intFromEnum(OutKind.audio_stream);
            out.value = n;
        },
        .subtitle_stream => |n| {
            out.kind = @intFromEnum(OutKind.subtitle_stream);
            out.value = n;
        },
        .mix => |m| {
            out.kind = @intFromEnum(OutKind.mix);
            out.value = @as(c_int, @intFromBool(m.sub_video)) | @as(c_int, @intFromBool(m.sub_audio)) << 1;
            out.main = layoutOf(m.main);
            out.sub = layoutOf(m.sub);
            out.sub_alpha = m.sub_alpha;
            out.main_gain = m.main_gain;
            out.sub_gain = m.sub_gain;
            out.main_ms = @intCast(m.main_ms);
            out.sub_ms = @intCast(m.sub_ms);
        },
    }
    return 1;
}

export fn hddvd_info(h: *Handle, out: *Info) void {
    const i = h.d.info();
    out.* = .{
        .title = i.title,
        .titles = i.titles,
        .time = i.time,
        .duration = i.duration,
        .fps = i.fps,
        .chapter = i.chapter,
        .chapters = i.chapters,
        .width = i.width,
        .height = i.height,
        .stopped = @intFromBool(i.stopped),
    };
}

pub const Track = extern struct { kind: c_int, stream: c_int, lang: [4]u8, description: [64]u8 };

/// The audio and subtitle streams of what plays, with their languages: up to `max`, returns how many.
export fn hddvd_tracks(h: *Handle, out: [*]Track, max: c_int) c_int {
    var buf: [64]session.Track = undefined;
    const n = h.d.trackList(buf[0..@min(buf.len, @as(usize, @intCast(@max(0, max))))]);
    for (buf[0..n], out) |t, *o| {
        o.* = .{ .kind = @intFromEnum(if (t.angle) OutKind.angle else if (t.subtitle) OutKind.subtitle_stream else OutKind.audio_stream), .stream = t.stream, .lang = @splat(0), .description = @splat(0) };
        if (t.lang[0] != 0) o.lang[0..2].* = t.lang;
        const d = @min(t.description.len, o.description.len - 1);
        @memcpy(o.description[0..d], t.description[0..d]);
    }
    return @intCast(n);
}

/// The 90 kHz timestamp the host's player shows, of the EVOB it was last told to play.
export fn hddvd_set_pts(h: *Handle, pts: u64) void {
    h.d.setPts(pts);
}

/// 0 while the disc forbids seeking and chapter skips (a warning it plays first), else 1.
export fn hddvd_can_seek(h: *Handle) c_int {
    return @intFromBool(h.d.canSeek());
}

export fn hddvd_play_ended(h: *Handle) void {
    h.d.playEnded();
}

/// The host's volume (1.0 = 100 %) and mute, for the disc's effect sounds.
export fn hddvd_set_volume(h: *Handle, volume: f32, muted: c_int) void {
    h.d.setVolume(volume, muted != 0);
}

export fn hddvd_set_paused(h: *Handle, on: c_int) void {
    h.d.setPaused(on != 0);
}

/// A seek in the current title, in frames, whatever the disc's applications say (the host's rewind).
export fn hddvd_seek(h: *Handle, frames: u64) void {
    h.d.seek(frames);
}

/// A user seek in the current title, in frames, which the disc's applications may refuse.
export fn hddvd_user_seek(h: *Handle, frames: u64) void {
    h.d.userSeek(frames);
}

/// The host's track menu: kind HDDVD_OUT_AUDIO or HDDVD_OUT_SUBTITLE, a stream as hddvd_tracks gives it (0: subtitles off).
export fn hddvd_select(h: *Handle, kind: c_int, stream: c_int) void {
    if (stream < 0 or stream > 255) return;
    if (kind == @intFromEnum(OutKind.angle)) return h.d.setAngle(@intCast(stream));
    h.d.selectStream(kind == @intFromEnum(OutKind.subtitle_stream), @intCast(stream));
}

/// A remote control key (Annex V virtual key code): pressed and released.
export fn hddvd_key(h: *Handle, vk: c_int) void {
    const k = std.math.cast(u8, vk) orelse return;
    h.d.post(.{ .key_down = k });
    h.d.post(.{ .key_up = k });
}

/// The mouse, in aperture pixels: kind 0 move, 1 button down, 2 button up.
export fn hddvd_mouse(h: *Handle, kind: c_int, x: c_int, y: c_int) void {
    const p: @import("adv/engine/engine.zig").Point = .{ .x = x, .y = y };
    h.d.post(switch (kind) {
        1 => .{ .mouse_down = p },
        2 => .{ .mouse_up = p },
        else => .{ .mouse_move = p },
    });
}

// ---- disc files, for the host's player ----------------------------------------------------------------------

const File = struct { f: vfs.Evobs, lock: sys.Mutex = .{} };

/// Opens HVDVD_TS/<evob> (or any disc-relative path) of the session's disc, decrypted as it is read. On Standard
/// Content, the first file of an EVOB set opens the whole set, as play instructions' offsets count.
export fn hddvd_file_open(h: *Handle, rel: [*:0]const u8) ?*File {
    const f = h.d.openFile(std.mem.span(rel)) catch return null;
    const x = gpa.create(File) catch {
        var c = f;
        c.close();
        return null;
    };
    x.* = .{ .f = f };
    return x;
}

export fn hddvd_file_size(f: *File) u64 {
    return f.f.size;
}

/// Reads at `offset`; returns the count (short only at the end), -1 on error.
export fn hddvd_file_read(f: *File, offset: u64, buf: [*]u8, len: usize) i64 {
    f.lock.lock();
    defer f.lock.unlock();
    return @intCast(f.f.pread(offset, buf[0..len]) catch return -1);
}

export fn hddvd_file_close(f: *File) void {
    f.f.close();
    gpa.destroy(f);
}

/// Title time (frames) where chapter `n` (0-based) of the current title begins, or -1.
export fn hddvd_chapter_begin(h: *Handle, n: c_int) i64 {
    if (n < 0) return -1;
    return @intCast(h.d.chapterBegin(@intCast(n)) orelse return -1);
}

/// Plays title `n` (0-based index into the disc's titles) from frame `frames`.
export fn hddvd_play_title(h: *Handle, n: c_int, frames: u64) void {
    h.d.playTitle(n, frames);
}
