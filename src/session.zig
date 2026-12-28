//! An HD DVD Advanced Content session without a media framework: the playlist, the Title Timeline and the HDi
//! engine run here, and the host's player decodes the EVOBs it is told to play (`Out.play`). The host reports
//! the title time on screen through `setPts`, posts the user's input, calls `step` at least once per tick, and
//! draws the graphics plane `render` gives it over the video.
//!
//! Single-threaded: every call from the same thread at a time (scripts run on the caller's).

const std = @import("std");
const sys = @import("sys.zig");
const vfs = @import("vfs.zig");
const aacsdisc = @import("aacsdisc.zig");
const xpl = @import("adv/xpl.zig");
const vti_mod = @import("adv/vti.zig");
const tmap = @import("adv/tmap.zig");
const aca = @import("adv/aca.zig");
const uri_mod = @import("adv/uri.zig");
const timeline = @import("adv/timeline.zig");
const access_mod = @import("adv/access.zig");
const engine = @import("adv/engine/engine.zig");
const apps = @import("adv/markup/apps.zig");
const player_api = @import("adv/script/player_api.zig");
const planes = @import("adv/planes.zig");
const sidecar_mod = @import("sidecar.zig");
const fxout = @import("adv/fxout.zig");
const mix = @import("adv/mix.zig");

pub const keys = engine.keys;
const gpa = std.heap.c_allocator;
const sector_size = 2048;
const log = sys.log;

/// What the host must do.
pub const Out = union(enum) {
    /// Play bytes [start, end) of HVDVD_TS/<evob>; `pts` (90 kHz) is shown at title time `time` (frames).
    play: struct { evob: []const u8, start: u64, end: u64, pts: u64, time: u64, title: ?u16 },
    /// No video for this title (or gap): show black; the session keeps the title time itself.
    blank: struct { time: u64, title: ?u16 },
    pause: bool,
    stop,
    /// Main audio stream n (1-based: sub_stream_id & 7 == n - 1); sub-picture stream n (1-based: sub_stream_id
    /// 0x20 + n - 1; 0: subtitles off).
    audio_stream: u8,
    subtitle_stream: u8,
    /// Sent with every play and whenever an application changes them.
    mix: Mix,
    /// Trick play: the player's speed (1: normal, negative: backwards), a frame step forward (1) or back (-1) from a pause.
    speed: f64,
    step: i8,
    /// Standard Content: the angle (1-based) now playing.
    angle: u8,
    /// An arrow key the disc made no use of.
    key: u8,
    /// An application refused a user seek.
    seek_refused,
};

/// An audio or subtitle stream of what plays, for the host's track menu. `stream` is as `Out.audio_stream` and
/// `Out.subtitle_stream` number it; `lang` an ISO 639-1 code, or zeros.
pub const Track = struct {
    subtitle: bool,
    /// An angle of the angle block playing (Standard Content): `stream` is its number, as `Out.angle`.
    angle: bool = false,
    stream: u8,
    lang: [2]u8 = @splat(0),
    description: []const u8 = "",

    pub fn langOf(code: []const u8) [2]u8 {
        return if (code.len >= 2) code[0..2].* else @splat(0);
    }
};

/// A changeLayout: `scale` null places the main video fitted, the sub video at its own size, centred.
pub const Layout = struct { x: i32 = 0, y: i32 = 0, scale: ?[2]u8 = null, crop: [4]u32 = @splat(0) };

/// What the host composes from the clip's streams: the sub video (picture-in-picture) over the main video at
/// `sub_alpha` (0: hidden), the sub audio (commentary) mixed in at `sub_gain`.
pub const Mix = struct {
    main: Layout,
    sub: Layout,
    sub_video: bool,
    sub_audio: bool,
    sub_alpha: u8,
    main_gain: f32,
    sub_gain: f32,
    /// How long the main and sub video take to move to their layouts (ms; 0: at once).
    main_ms: u32 = 0,
    sub_ms: u32 = 0,
};

/// What the host shows of the disc's position (titles 0-based, -1 for none or the First Play title; times
/// in frames of `fps`).
pub const Info = struct {
    title: c_int,
    titles: c_int,
    time: u64,
    duration: u64,
    fps: c_int,
    chapter: c_int,
    chapters: c_int,
    width: c_int,
    height: c_int,
    stopped: bool,
};

/// The disc's file system (an image, a folder or the host's reader), decrypting an encrypted disc.
pub fn openFs(ctx: *const sys.Ctx, path: ?[]const u8, reader: ?sys.Reader) !*vfs.Fs {
    const fs = if (reader) |r| try vfs.Fs.openReader(gpa, ctx, r) else try vfs.Fs.open(gpa, ctx, path orelse return error.NotFound);
    errdefer fs.close();
    switch (aacsdisc.load(ctx, fs)) {
        .none => {},
        .keys => |k| fs.setKeys(k),
        .missing => |why| {
            aacsdisc.report(ctx, why);
            return error.Encrypted;
        },
    }
    return fs;
}

pub const Session = struct {
    ctx: sys.Ctx,
    fs: *vfs.Fs,
    acc: *access_mod.Access,
    pl: xpl.Playlist,
    vti: vti_mod.Vti,
    maps: std.StringHashMapUnmanaged(tmap.Tmap) = .empty,
    playlist_uri: []u8,
    content_id: [36]u8 = undefined,
    content_id_len: u8 = 0,
    has_standard_content: bool,

    eng: engine.Engine,
    side: sidecar_mod.Sidecar,
    /// Effect sounds (Advanced Content's menu sounds), on their own audio output.
    fx: fxout.Output = .{},
    effect_mix: ?[2][mix.hd_channels]u8 = null,
    /// The host's volume (1 = 100 %) and mute, which effect sounds follow.
    volume: f32 = 1,
    muted: bool = false,
    /// The picture's 90 kHz timestamp, and the sub-picture period last drawn.
    pts: u64 = 0,
    sub_drawn: usize = 0,
    has_apps: bool = false,
    frame: ?*planes.Frame = null,

    title: ?usize = null,
    span: ?timeline.Span = null,
    evob: ?*const vti_mod.Evob = null,
    /// The title time on screen, and where the host's clock was when it was last set (blank spans).
    time: u64 = 0,
    blank_since: ?i64 = null,
    blank_from: u64 = 0,
    stopped: bool = false,
    paused: bool = false,
    held: bool = false,
    sub_track: ?u8 = null,
    /// Without applications: the audio track the host chose (null: the clip's first).
    audio_track: ?u8 = null,
    sub_visible: bool = true,
    main_layout: Layout = .{},
    sub_layout: Layout = .{},
    /// A layout change still to be sent, over this long (ms): the host moves the video there gradually.
    main_ms: u32 = 0,
    sub_ms: u32 = 0,
    sub_alpha: u8 = 0,
    main_gain: f32 = 1,
    sub_gain: f32 = 1,
    res_tick: i64 = 0,
    out: std.ArrayList(Out) = .empty,

    /// Takes `fs` (see `openFs`). `menus` false: no applications run, and the longest title plays at once.
    pub fn open(ctx: sys.Ctx, fs: *vfs.Fs, menus: bool) !*Session {
        const s = try gpa.create(Session);
        errdefer gpa.destroy(s);
        s.ctx = ctx;
        try s.load(fs);
        errdefer s.unload();
        s.side = .{ .acc = s.acc };
        s.fx = .{};
        s.effect_mix = null;
        s.volume = 1;
        s.muted = false;
        s.pts = 0;
        s.sub_drawn = 0;
        s.main_layout = .{};
        s.sub_layout = .{};
        s.main_ms = 0;
        s.sub_ms = 0;
        s.sub_alpha = 0;
        s.main_gain = 1;
        s.sub_gain = 1;
        try s.side.start();
        errdefer s.side.deinit();
        s.eng = .init(gpa, s.pl.aperture_w, s.pl.aperture_h, s.pl.tick_base);
        errdefer s.eng.deinit();
        s.frame = try planes.Frame.create(gpa, s.pl.aperture_w, s.pl.aperture_h);
        errdefer s.frame.?.unref();
        if (!menus) {
            if (timeline.longestTitle(&s.pl)) |t| s.startTitle(t, 0) else s.stopped = true;
            return s;
        }
        try s.startApps(null);
        return s;
    }

    /// Starts the playlist's applications (with what a soft reset kept), then its first title.
    fn startApps(s: *Session, kept: ?*player_api.Kept) !void {
        const scene = try apps.Apps.create(gpa, .{
            .pl = &s.pl,
            .loader = .{ .ctx = s.acc, .read = readForApps },
            .menu_language = if (s.acc.menu_language.len > 0) s.acc.menu_language else s.pl.default_language,
            .files = &s.acc.files,
            .playlist_uri = s.playlist_uri,
            .content_id = s.content_id[0..s.content_id_len],
            .has_standard_content = s.has_standard_content,
            .log = logApps,
            .log_ctx = s,
            .script_trace = traceScripts(),
            .kept = kept,
            .interrupt_at = s.ctx.interrupt_at,
        }, s.pl.aperture_w, s.pl.aperture_h);
        s.eng.setScene(scene, sys.nowUs());
        s.has_apps = true;
        if (s.pl.first_play != null) s.startTitle(null, 0) else if (timeline.nextTitle(&s.pl, null)) |t| s.startTitle(t, 0) else s.stopped = true;
    }

    /// Playlist.load: a soft reset with another playlist (§4.3.22.3). The applications restart with what Annex W
    /// keeps (the General Parameters, the selected tracks and Application Group).
    fn loadPlaylist(s: *Session, u: []const u8) !void {
        const bytes = try s.acc.read(u);
        defer gpa.free(bytes);
        var pl = try xpl.parse(gpa, aca.unwrap(bytes));
        // Everything that can fail comes before the swap: s.pl owns the new playlist from there on.
        const frame, const new_uri = blk: {
            errdefer pl.deinit();
            if (!s.acc.trusted and pl.streaming_buffer_kb != 0) {
                log(&s.ctx, sys.MSG_DBG, @src(), "streaming buffer of %u KB ignored: content is not trusted", .{pl.streaming_buffer_kb});
                pl.streaming_buffer_kb = 0;
            }
            const f = try planes.Frame.create(gpa, pl.aperture_w, pl.aperture_h);
            errdefer f.unref();
            break :blk .{ f, try gpa.dupe(u8, u) };
        };
        log(&s.ctx, sys.MSG_DBG, @src(), "soft reset: playlist %.*s", .{ @as(c_int, @intCast(u.len)), u.ptr });

        var kept: player_api.Kept = .{};
        defer kept.deinit(gpa);
        if (s.eng.scene) |sc| {
            apps.Apps.enterThread(sc.ctx);
            kept = apps.Apps.takeKept(sc.ctx);
        }
        s.eng.deinit();
        s.pl.deinit();
        s.pl = pl;
        gpa.free(s.playlist_uri);
        s.playlist_uri = new_uri;
        s.fs.setPlaylist(uri_mod.fileName(new_uri));
        s.acc.configure(&s.pl);
        s.eng = .init(gpa, s.pl.aperture_w, s.pl.aperture_h, s.pl.tick_base);
        if (s.frame) |f| f.unref();
        s.frame = frame;
        s.title = null;
        s.span = null;
        s.evob = null;
        s.held = false;
        s.sub_track = null;
        s.sub_visible = true;
        try s.startApps(&kept);
        // The new playlist plays from its First Play: a pause the old playlist's applications
        // commanded (a logo app pauses before loading the real playlist) does not carry over.
        if (s.paused) {
            s.setPaused(false);
            s.emit(.{ .pause = false });
        }
    }

    fn load(s: *Session, fs: *vfs.Fs) !void {
        const id_bytes = (try fs.readFile(gpa, "ADV_OBJ/DISCID.DAT")) orelse return error.NotAdvancedContent;
        defer gpa.free(id_bytes);
        const disc_id = aca.DiscId.parse(id_bytes) orelse return error.BadDiscId;
        const acc = try access_mod.Access.create(&s.ctx, fs, disc_id);
        errdefer acc.destroy();

        // The highest-numbered VPLST###.XPL, else APLST### (§4.3.22.2 steps 3–4).
        // ponytail: playlists in the persistent storage are not looked for (player.zig does when trusted)
        const names = try fs.listDir(gpa, "ADV_OBJ");
        defer vfs.freeNames(gpa, names);
        var best: ?[]const u8 = null;
        for ([_][]const u8{ "VPLST", "APLST" }) |kind| {
            var best_n: i32 = -1;
            for (names) |n| {
                if (n.len != 12 or !std.ascii.startsWithIgnoreCase(n, kind) or !std.ascii.endsWithIgnoreCase(n, ".XPL")) continue;
                const num = std.fmt.parseInt(i32, n[5..8], 10) catch continue;
                if (num > best_n) {
                    best_n = num;
                    best = n;
                }
            }
            if (best != null) break;
        }
        const path = try std.fmt.allocPrint(gpa, "ADV_OBJ/{s}", .{best orelse return error.NoPlaylist});
        defer gpa.free(path);
        const pl_bytes = (try fs.readFile(gpa, path)) orelse return error.NoPlaylist;
        defer gpa.free(pl_bytes);
        var pl = try xpl.parse(gpa, aca.unwrap(pl_bytes));
        errdefer pl.deinit();
        if (!acc.trusted and pl.streaming_buffer_kb != 0) {
            log(&s.ctx, sys.MSG_DBG, @src(), "streaming buffer of %u KB ignored: content is not trusted", .{pl.streaming_buffer_kb});
            pl.streaming_buffer_kb = 0;
        }
        const pl_uri = try std.fmt.allocPrint(gpa, "file:///dvddisc/{s}", .{path});
        errdefer gpa.free(pl_uri);
        fs.setPlaylist(uri_mod.fileName(pl_uri));
        log(&s.ctx, sys.MSG_DBG, @src(), "playlist %s", .{pl_uri.ptr});

        const vti_bytes = (try fs.readFile(gpa, "HVDVD_TS/HVA00001.VTI")) orelse return error.NoVti;
        defer gpa.free(vti_bytes);
        const v = try vti_mod.parse(gpa, vti_bytes);
        s.fs = fs;
        s.acc = acc;
        s.pl = pl;
        s.vti = v;
        s.playlist_uri = pl_uri;
        s.has_standard_content = fs.exists("HVDVD_TS/HV000I01.IFO");
        s.maps = .empty;
        s.out = .empty;
        s.title = null;
        s.span = null;
        s.evob = null;
        s.time = 0;
        s.blank_since = null;
        s.blank_from = 0;
        s.stopped = false;
        s.paused = false;
        s.held = false;
        s.sub_track = null;
        s.audio_track = null;
        s.sub_visible = true;
        s.res_tick = 0;
        s.frame = null;
        s.has_apps = false;
        s.content_id_len = 0;
        if (aca.DiscId.guid(disc_id.content_id)) |cid| {
            s.content_id = cid;
            s.content_id_len = cid.len;
        }
        acc.configure(&s.pl);
        acc.on_missing = .{ .ctx = s, .f = resourceMissing };
    }

    fn unload(s: *Session) void {
        var it = s.maps.iterator();
        while (it.next()) |kv| {
            gpa.free(kv.key_ptr.*);
            kv.value_ptr.deinit();
        }
        s.maps.deinit(gpa);
        s.vti.deinit();
        s.pl.deinit();
        s.acc.destroy();
        gpa.free(s.playlist_uri);
    }

    pub fn close(s: *Session) void {
        if (s.has_apps) if (s.eng.scene) |sc| apps.Apps.enterThread(sc.ctx);
        s.eng.deinit();
        s.fx.deinit();
        s.side.deinit();
        if (s.frame) |f| f.unref();
        s.out.deinit(gpa);
        s.unload();
        s.fs.close();
        gpa.destroy(s);
    }

    fn logApps(ctx: *anyopaque, msg: []const u8) void {
        const s: *Session = @ptrCast(@alignCast(ctx));
        log(&s.ctx, sys.MSG_DBG, @src(), "%.*s", .{ @as(c_int, @intCast(msg.len)), msg.ptr });
    }

    fn readForApps(ctx: *anyopaque, u: []const u8) anyerror![]u8 {
        const acc: *access_mod.Access = @ptrCast(@alignCast(ctx));
        return acc.read(u);
    }

    fn resourceMissing(ctx: *anyopaque, u: []const u8) void {
        const s: *Session = @ptrCast(@alignCast(ctx));
        s.eng.post(.{ .resource_not_found = gpa.dupe(u8, u) catch return }) catch {};
    }

    fn curTitle(s: *const Session) ?*const xpl.Title {
        return if (s.title) |i| &s.pl.titles[i] else if (s.pl.first_play) |*t| t else null;
    }

    fn loadMap(s: *Session, uri: []const u8) !*const tmap.Tmap {
        if (s.maps.getPtr(uri)) |m| return m;
        const prefix = "file:///dvddisc/";
        if (!std.ascii.startsWithIgnoreCase(uri, prefix)) return error.NotFound;
        const bytes = (try s.fs.readFile(gpa, uri[prefix.len..])) orelse return error.NotFound;
        defer gpa.free(bytes);
        var m = try tmap.parse(gpa, bytes);
        errdefer m.deinit();
        const key = try gpa.dupe(u8, uri);
        errdefer gpa.free(key);
        try s.maps.put(gpa, key, m);
        return s.maps.getPtr(uri).?;
    }

    // ---- the Title Timeline ---------------------------------------------------------------------------------

    fn startTitle(s: *Session, index: ?usize, t: u64) void {
        s.title = index;
        const title = s.curTitle() orelse {
            s.stop();
            return;
        };
        log(&s.ctx, sys.MSG_DBG, @src(), "title %d \"%.*s\" at frame %u", .{
            if (index) |i| @as(c_int, @intCast(i)) else -1, @as(c_int, @intCast(title.id.len)), title.id.ptr, @as(c_uint, @intCast(t)),
        });
        s.acc.startTitle(&s.pl, title, index == null, t);
        s.res_tick = sys.nowUs();
        s.stopped = false;
        // Table W-5: a title starts with the main video in its default place and the sub video hidden.
        s.main_layout = .{};
        s.sub_layout = .{};
        s.sub_alpha = 0;
        s.position(t);
        s.eng.post(.{ .title_begin = .{
            .title = if (index) |i| @intCast(i) else null,
            .duration = title.duration,
            .tick_divisor = title.tick_divisor,
            .time = t,
        } }) catch {};
    }

    /// Tells the host to show title time `t` of the current title.
    fn position(s: *Session, t: u64) void {
        const title = s.curTitle() orelse return;
        const tid: ?u16 = if (s.title) |i| @intCast(i) else null;
        s.time = t;
        if (timeline.spanFrom(title, t)) |span| if (s.playSpan(span, @max(t, span.begin), tid)) return;
        s.span = null;
        s.evob = null;
        s.side.restart(null, 0, 0, @splat(0));
        s.time = @min(t, title.duration);
        s.blank_from = s.time;
        s.blank_since = sys.nowUs();
        s.emit(.{ .blank = .{ .time = s.time, .title = tid } });
    }

    fn playSpan(s: *Session, span: timeline.Span, t: u64, tid: ?u16) bool {
        const m = s.loadMap(span.clip.src) catch |err| {
            log(&s.ctx, sys.MSG_ERR, @src(), "cannot load the time map %.*s (%s)", .{ @as(c_int, @intCast(span.clip.src.len)), span.clip.src.ptr, @errorName(err).ptr });
            return false;
        };
        if (m.tmapis.len == 0) return false;
        const angle: usize = if (span.clip.video.len > 0) span.clip.video[0].angle else 1;
        const mi = &m.tmapis[@min(@max(angle, 1), m.tmapis.len) - 1];
        const evob = s.vti.byIndex(mi.evob_index) orelse return false;
        const r = timeline.sectorRange(mi, span, t, span.end);
        s.span = span;
        s.evob = evob;
        s.time = t;
        s.blank_since = null;
        const tb = s.pl.time_base;
        const start = (@as(u64, evob.adr_ofs) + r.first) * sector_size;
        const end = (@as(u64, evob.adr_ofs) + r.end) * sector_size;
        const path = std.fmt.allocPrint(gpa, "HVDVD_TS/{s}", .{evob.name}) catch return false;
        defer gpa.free(path);
        const palette: [16]u32 = if (s.vti.attrOf(evob)) |a| a.hd_palette else @splat(0);
        s.side.restart(if (s.fs.openFile(path)) |f| vfs.Evobs.one(f) catch null else |_| null, start, end, palette);
        s.pts = timeline.pts(span, tb, evob.start_ptm, t);
        s.emit(.{ .play = .{
            .evob = evob.name,
            .start = start,
            .end = end,
            .pts = s.pts,
            .time = t,
            .title = tid,
        } });
        s.emitMix();
        // Without applications nothing runs Algorithm A1: the chosen track, else the clip's lowest-numbered one
        if (!s.has_apps) {
            var pick: ?AudioPick = null;
            for (span.clip.audio) |a| {
                if (s.audio_track == a.track) {
                    pick = .{ .track = a.track, .stream = a.stream };
                    break;
                }
                if (pick == null or a.track < pick.?.track) pick = .{ .track = a.track, .stream = a.stream };
            }
            if (pick) |a| s.emit(.{ .audio_stream = a.stream });
        }
        log(&s.ctx, sys.MSG_DBG, @src(), "clip %.*s: frames %u-%u, sectors %u-%u", .{
            @as(c_int, @intCast(evob.name.len)), evob.name.ptr, @as(c_uint, @intCast(t)), @as(c_uint, @intCast(span.end)),
            @as(c_uint, @intCast(r.first)),      @as(c_uint, @intCast(r.end)),
        });
        return true;
    }

    fn emit(s: *Session, o: Out) void {
        s.out.append(gpa, o) catch {};
    }

    fn stop(s: *Session) void {
        if (s.stopped) return;
        s.stopped = true;
        s.eng.post(.title_end) catch {};
        s.emit(.stop);
    }

    /// The current span (or title) has been shown to its end.
    fn ended(s: *Session) void {
        const title = s.curTitle() orelse return;
        if (s.span) |span| if (span.end < title.duration) if (timeline.spanFrom(title, span.end)) |next| {
            const tid: ?u16 = if (s.title) |i| @intCast(i) else null;
            if (s.playSpan(next, next.begin, tid)) return;
        };
        if (timeline.nextTitle(&s.pl, s.title)) |i| s.startTitle(i, 0) else s.stop();
    }

    /// The host's player shows this 90 kHz timestamp of the EVOB it was last told to play.
    pub fn setPts(s: *Session, pts90: u64) void {
        const span = s.span orelse return;
        const evob = s.evob orelse return;
        s.time = timeline.titleTimeOfPts(span, s.pl.time_base, evob.start_ptm, pts90);
        s.pts = pts90;
        s.side.setShown(pts90);
    }

    /// The host's player reached the end of what it was told to play.
    pub fn playEnded(s: *Session) void {
        if (!s.stopped) s.ended();
    }

    /// The user's pause (the host already paused its player).
    pub fn setPaused(s: *Session, on: bool) void {
        if (s.paused == on) return;
        s.paused = on;
        if (s.blank_since != null) {
            s.blank_from = s.time;
            s.blank_since = sys.nowUs();
        }
        s.eng.post(.{ .play_state = if (on) .paused else .playing }) catch {};
    }

    /// A host search can bypass stateful HDi navigation. Give applications the same veto as FF/FR.
    pub fn userSeek(s: *Session, t: u64) void {
        if (!s.has_apps) return s.seek(t);
        s.post(.{ .user_seek = .{ .key = if (t < s.time) keys.fr else keys.ff, .time = t } });
    }

    /// Applies a seek within the title (frames), including authored jumps.
    pub fn seek(s: *Session, t: u64) void {
        const title = s.curTitle() orelse return;
        s.position(@min(t, title.duration));
        s.acc.jumped(&s.pl, title, s.title == null, s.time);
        s.eng.post(.{ .jump = s.time }) catch {};
    }

    pub fn info(s: *const Session) Info {
        const title = if (s.title) |i| &s.pl.titles[i] else if (s.pl.first_play) |*t| t else null;
        return .{
            .title = if (s.title) |i| @intCast(i) else -1,
            .titles = @intCast(s.pl.titles.len),
            .time = s.time,
            .duration = if (title) |t| t.duration else 0,
            .fps = @intCast(s.pl.time_base.fps()),
            .chapter = if (title) |t| @intCast(t.chapterAt(s.time)) else 0,
            .chapters = if (title) |t| @intCast(t.chapters.len) else 0,
            .width = @intCast(s.pl.aperture_w),
            .height = @intCast(s.pl.aperture_h),
            .stopped = s.stopped,
        };
    }

    /// Title time (frames) where chapter `n` (0-based) of the current title begins, or null.
    pub fn chapterBegin(s: *const Session, n: usize) ?u64 {
        const title = if (s.title) |i| &s.pl.titles[i] else return null;
        if (n >= title.chapters.len) return null;
        return title.chapters[n].begin;
    }

    pub fn openFile(s: *Session, rel: []const u8) !vfs.Evobs {
        return vfs.Evobs.one(try s.fs.openFile(rel));
    }

    /// The user's title choice (the host's title menu).
    pub fn playTitle(s: *Session, n: c_int, t: u64) void {
        if (n < 0 or n >= s.pl.titles.len) return;
        s.startTitle(@intCast(n), t);
    }

    pub fn post(s: *Session, ev: engine.Event) void {
        if (!s.has_apps and ev == .key_down and keys.isArrow(ev.key_down)) return s.emit(.{ .key = ev.key_down });
        s.eng.post(ev) catch {};
    }

    /// The host's track menu: an audio or subtitle stream as `trackList` numbers it, 0 for subtitles off.
    pub fn selectStream(s: *Session, subtitle: bool, stream: u8) void {
        const span = s.span orelse return;
        if (!subtitle) {
            for (span.clip.audio) |a| if (a.stream == stream) {
                if (s.has_apps) return s.post(.{ .user_audio = a.track });
                s.audio_track = a.track;
                return s.emit(.{ .audio_stream = stream });
            };
            return;
        }
        const track: ?u8 = if (stream == 0) null else for (span.clip.subtitle) |st| {
            if (s.subtitleStream(st.track) == stream) break st.track;
        } else return;
        if (s.has_apps) return s.post(.{ .user_subtitle = track });
        // no applications to run Algorithm A1: the choice plays as made
        s.sub_visible = track != null;
        if (track) |t| s.sub_track = t;
        s.emitSubtitle();
    }

    // ---- the engine -----------------------------------------------------------------------------------------

    /// Runs the engine up to now; true if the graphics plane changed (call `render`).
    pub fn step(s: *Session) bool {
        if (s.has_apps) if (s.eng.scene) |sc| apps.Apps.enterThread(sc.ctx);
        const now = sys.nowUs();
        if (s.blank_since) |since| if (!s.paused and !s.held and !s.stopped) {
            const title = s.curTitle();
            s.time = @min(s.blank_from + s.pl.time_base.frames(now - since), if (title) |t| t.duration else 0);
            if (title) |t| if (s.time >= t.duration) s.ended();
        };
        if (s.span) |span| if (s.time >= span.end and !s.paused) s.ended();
        if (!s.stopped and now - s.res_tick >= 200_000) {
            s.res_tick = now;
            if (s.curTitle()) |title| s.acc.update(&s.pl, title, s.title == null, s.time, false);
        }
        if (s.fx.takeDone()) |id| s.eng.effect_done = id;
        const r = s.eng.step(now, s.time);
        s.runCommands();
        s.fx.update(now, s, fxSettings);
        const sub = if (s.span != null) s.side.drawUnder(null, s.pts, null) else 0;
        defer s.sub_drawn = sub;
        return r.redraw or sub != s.sub_drawn;
    }

    /// When `step` is next due (µs, the clock of `sys.nowUs`).
    pub fn nextDue(s: *const Session) i64 {
        return s.eng.nextTick(sys.nowUs());
    }

    /// Draws the graphics plane, with the sub-picture under it (RGBA, premultiplied alpha), and returns it;
    /// `graphics` tells whether the applications drew anything (a menu), not just a subtitle.
    pub fn render(s: *Session) ?struct { frame: *planes.Frame, graphics: bool, mouse: bool } {
        const f = s.frame orelse return null;
        s.eng.render(f);
        const graphics = f.occupied.count() > 0;
        if (s.span != null and s.side.drawUnder(&f.canvas, s.pts, null) != 0) f.finish(); // so reset clears it too
        return .{ .frame = f, .graphics = graphics, .mouse = s.eng.cursor.enabled };
    }

    fn runCommands(s: *Session) void {
        const e = &s.eng;
        var playlist: ?[]u8 = null;
        defer if (playlist) |u| {
            s.loadPlaylist(u) catch |err| log(&s.ctx, sys.MSG_ERR, @src(), "cannot load the playlist %.*s (%s)", .{ @as(c_int, @intCast(u.len)), u.ptr, @errorName(err).ptr });
            gpa.free(u);
        };
        defer e.outbox.clearRetainingCapacity();
        for (e.outbox.items, 0..) |c, ci| switch (c) {
            .play_title => |i| if (i < s.pl.titles.len) s.startTitle(i, 0),
            .jump => |t| s.seek(t),
            .user_seek => |j| {
                const title: ?u16 = if (s.title) |i| @intCast(i) else null;
                if (title == j.title) s.seek(j.time) else s.emit(.seek_refused);
            },
            .jump_title => |j| {
                if (j.title >= s.pl.titles.len) continue;
                if (s.title == j.title and !s.stopped) s.seek(j.time) else s.startTitle(j.title, j.time);
            },
            .hold => |on| s.held = on,
            .seek_refused => s.emit(.seek_refused),
            .default_key => |k| s.emit(.{ .key = k }),
            .pause => |on| {
                s.setPaused(on);
                s.emit(.{ .pause = on });
            },
            .stop => s.stop(),
            .speed => |x| s.emit(.{ .speed = x }),
            .step => |d| s.emit(.{ .step = d }),
            .tracks => |t| {
                if (t.audio) |n| if (s.audioStream(n)) |st| s.emit(.{ .audio_stream = st });
                if (t.subtitle) |n| s.sub_track = n;
                s.emitSubtitle();
            },
            .subtitle_visible => |v| {
                s.sub_visible = v;
                s.emitSubtitle();
            },
            .effect_play => |p| s.playEffect(p.data, p.repeat, p.id),
            .effect_stop => s.fx.stop(),
            .mixing => |m| {
                var buf: [256]u8 = undefined;
                const text = std.fmt.bufPrintSentinel(&buf, "mixing: main {any} sub L {any} R {any}", .{ m.main, m.sub[0], m.sub[1] }, 0) catch "mixing";
                log(&s.ctx, sys.MSG_DBG, @src(), "%s", .{text.ptr});
                s.effect_mix = m.effect;
                s.main_gain = mix.levelGain(m.main[0]);
                s.sub_gain = (mix.levelGain(m.sub[0][0]) + mix.levelGain(m.sub[1][1])) / 2; // ponytail: one gain, not Table W-4's per-channel matrix
                s.emitMix();
            },
            .layout => |l| {
                (if (l.main) &s.main_layout else &s.sub_layout).* = .{ .x = l.x, .y = l.y, .scale = l.scale, .crop = l.crop };
                (if (l.main) &s.main_ms else &s.sub_ms).* = l.ms;
                s.emitMix();
            },
            .sub_alpha => |a| {
                s.sub_alpha = a;
                s.emitMix();
            },
            .load_playlist => |u| {
                // The engine restarts: the commands after this one were for the old playlist.
                for (e.outbox.items[ci + 1 ..]) |rest| switch (rest) {
                    .effect_play => |x| gpa.free(x.data),
                    .load_playlist => |x| gpa.free(x),
                    else => {},
                };
                playlist = u;
                break;
            },
            .outer_color, .standard_content => {},
        };
    }

    /// Plays an effect sound (takes `data`, a WAV file), replacing any playing.
    fn playEffect(s: *Session, data: []u8, repeat: u32, id: u64) void {
        defer gpa.free(data);
        const w = mix.decodeWav(gpa, data, repeat) catch |err| {
            log(&s.ctx, sys.MSG_WARN, @src(), "effect sound: %s", .{@errorName(err).ptr});
            s.eng.effect_done = id;
            return;
        };
        defer gpa.free(w.samples);
        if (s.fx.play(w.samples, w.channels, w.rate, s.effect_mix, 1, fxSettings(s), sys.nowUs(), id)) |msg| {
            log(&s.ctx, sys.MSG_WARN, @src(), "effect sound: %s", .{msg});
            s.eng.effect_done = id;
        } else if (s.muted) s.eng.effect_done = id;
    }

    fn fxSettings(s: *Session) fxout.Settings {
        return .{ .audible = !s.muted, .amplitude = s.volume };
    }

    pub fn setVolume(s: *Session, volume: f32, muted: bool) void {
        s.volume = volume;
        s.muted = muted;
    }

    fn emitMix(s: *Session) void {
        const clip = (s.span orelse return).clip;
        s.emit(.{ .mix = .{
            .main = s.main_layout,
            .sub = s.sub_layout,
            .sub_video = clip.sub_video != null,
            .sub_audio = clip.sub_audio.len > 0,
            .sub_alpha = s.sub_alpha,
            .main_gain = s.main_gain,
            .sub_gain = s.sub_gain,
            .main_ms = s.main_ms,
            .sub_ms = s.sub_ms,
        } });
        s.main_ms = 0; // sent once: a later mix (levels, the sub video's opacity) finds the video already there
        s.sub_ms = 0;
    }

    fn emitSubtitle(s: *Session) void {
        const st = if (s.sub_visible) if (s.sub_track) |n| s.subtitleStream(n) orelse 0 else 0 else 0;
        s.side.setStream(if (st > 0) @intCast(st - 1) else null);
        s.emit(.{ .subtitle_stream = st });
    }

    const AudioPick = struct { track: u8, stream: u8 };

    fn audioStream(s: *const Session, track: u8) ?u8 {
        const span = s.span orelse return null;
        for (span.clip.audio) |a| if (a.track == track) return a.stream;
        return null;
    }

    /// The current clip's audio and subtitle tracks, with the language and description the title gives them.
    pub fn trackList(s: *const Session, out: []Track) usize {
        const span = s.span orelse return 0;
        const title = s.curTitle() orelse return 0;
        var n: usize = 0;
        for (span.clip.audio) |a| {
            if (n == out.len) break;
            const nav = navTrack(title.audio_nav, a.track);
            if (nav) |v| if (!v.selectable) continue;
            if (nav == null and s.has_apps) continue; // the applications select only tracks the title lists
            out[n] = .{ .subtitle = false, .stream = a.stream, .lang = Track.langOf(if (nav) |v| v.langcode else ""), .description = if (nav != null and nav.?.description.len > 0) nav.?.description else a.description };
            n += 1;
        }
        for (span.clip.subtitle) |st| {
            if (n == out.len) break;
            const nav = navTrack(title.subtitle_nav, st.track);
            if (nav) |v| if (!v.selectable or v.forced) continue;
            if (nav == null and s.has_apps) continue;
            out[n] = .{ .subtitle = true, .stream = s.subtitleStream(st.track) orelse continue, .lang = Track.langOf(if (nav) |v| v.langcode else ""), .description = if (nav != null and nav.?.description.len > 0) nav.?.description else st.description };
            n += 1;
        }
        return n;
    }

    fn navTrack(list: []const xpl.NavTrack, track: u8) ?xpl.NavTrack {
        for (list) |v| if (v.track == track) return v;
        return null;
    }

    /// The sub-picture stream (sub_stream_id 0x20 + n) of a subtitle track, plus 1.
    fn subtitleStream(s: *const Session, track: u8) ?u8 {
        const span = s.span orelse return null;
        const evob = s.evob orelse return null;
        const attr = s.vti.attrOf(evob) orelse return null;
        for (span.clip.subtitle) |st| if (st.track == track) return @as(u8, attr.hdSubpStream(st.stream -| 1) orelse return null) + 1;
        return null;
    }

    /// Takes the host's pending instructions.
    pub fn takeOut(s: *Session, into: *std.ArrayList(Out)) void {
        into.appendSlice(gpa, s.out.items) catch {};
        s.out.clearRetainingCapacity();
    }
};

/// HDDVD_TRACE=1 logs every exception the disc's scripts throw, caught or not (debugging).
fn traceScripts() bool {
    const v = sys.env("HDDVD_TRACE") orelse return false;
    defer gpa.free(v);
    return std.mem.eql(u8, v, "1");
}
