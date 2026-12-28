//! A disc being played: Advanced Content (session.zig) or Standard Content (standard.zig), behind one interface.

const std = @import("std");
const sys = @import("sys.zig");
const vfs = @import("vfs.zig");
const planes = @import("adv/planes.zig");
const engine = @import("adv/engine/engine.zig");
const session = @import("session.zig");
const Session = session.Session;
const Standard = @import("standard.zig").Standard;

pub const Disc = union(enum) {
    adv: *Session,
    std: *Standard,

    /// ADV_OBJ/DISCID.DAT marks Advanced Content, which a player plays even if Standard VTSs exist (Vol. 1 §4.1.1).
    pub fn open(ctx: *const sys.Ctx, path: ?[]const u8, reader: ?sys.Reader, menus: bool) !Disc {
        const files = try session.openFs(ctx, path, reader);
        errdefer files.close();
        if (files.exists("ADV_OBJ/DISCID.DAT")) return .{ .adv = try Session.open(ctx.*, files, menus) };
        return .{ .std = try Standard.open(ctx, files, menus) };
    }

    pub fn close(d: Disc) void {
        switch (d) {
            inline else => |s| s.close(),
        }
    }

    pub fn fs(d: Disc) *vfs.Fs {
        return switch (d) {
            inline else => |s| s.fs,
        };
    }

    pub fn step(d: Disc) bool {
        return switch (d) {
            inline else => |s| s.step(),
        };
    }

    pub fn nextDue(d: Disc) i64 {
        return switch (d) {
            inline else => |s| s.nextDue(),
        };
    }

    pub const Rendered = struct { frame: *planes.Frame, graphics: bool, mouse: bool };

    pub fn render(d: Disc) ?Rendered {
        return switch (d) {
            inline else => |s| if (s.render()) |r| .{ .frame = r.frame, .graphics = r.graphics, .mouse = r.mouse } else null,
        };
    }

    pub fn takeOut(d: Disc, into: *std.ArrayList(session.Out)) void {
        switch (d) {
            inline else => |s| s.takeOut(into),
        }
    }

    pub fn info(d: Disc) session.Info {
        return switch (d) {
            inline else => |s| s.info(),
        };
    }

    pub fn trackList(d: Disc, out: []session.Track) usize {
        return switch (d) {
            inline else => |s| s.trackList(out),
        };
    }

    pub fn setPts(d: Disc, pts: u64) void {
        switch (d) {
            inline else => |s| s.setPts(pts),
        }
    }

    pub fn playEnded(d: Disc) void {
        switch (d) {
            inline else => |s| s.playEnded(),
        }
    }

    pub fn setPaused(d: Disc, on: bool) void {
        switch (d) {
            inline else => |s| s.setPaused(on),
        }
    }

    /// Standard Content has no effect sounds.
    pub fn setVolume(d: Disc, volume: f32, muted: bool) void {
        if (d == .adv) d.adv.setVolume(volume, muted);
    }

    /// Advanced Content leaves seeking to the host.
    pub fn canSeek(d: Disc) bool {
        return if (d == .std) d.std.canSeek() else true;
    }

    pub fn seek(d: Disc, t: u64) void {
        switch (d) {
            inline else => |s| s.seek(t),
        }
    }

    pub fn userSeek(d: Disc, t: u64) void {
        switch (d) {
            .adv => |s| s.userSeek(t),
            .std => |s| s.seek(t),
        }
    }

    pub fn playTitle(d: Disc, n: c_int, t: u64) void {
        switch (d) {
            inline else => |s| s.playTitle(n, t),
        }
    }

    pub fn post(d: Disc, ev: engine.Event) void {
        switch (d) {
            inline else => |s| s.post(ev),
        }
    }

    /// Standard Content only: Advanced Content has no angle blocks of its own to switch.
    pub fn setAngle(d: Disc, a: u8) void {
        if (d == .std) d.std.setAngle(a);
    }

    pub fn selectStream(d: Disc, subtitle: bool, stream: u8) void {
        switch (d) {
            inline else => |s| s.selectStream(subtitle, stream),
        }
    }

    pub fn chapterBegin(d: Disc, n: usize) ?u64 {
        return switch (d) {
            inline else => |s| s.chapterBegin(n),
        };
    }

    pub fn openFile(d: Disc, rel: []const u8) !vfs.Evobs {
        return switch (d) {
            inline else => |s| s.openFile(rel),
        };
    }
};
