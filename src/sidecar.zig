//! Reads the EVOB the host's player is playing, a few seconds ahead of it, for what that player does not do:
//! the selected sub-picture streams' units (decoded here), the Advanced packs that carry archives for the File
//! Cache (handed to access.zig) and, on Standard Content, the navigation packs' highlight information (menu
//! buttons). On its own thread: a slow disc never holds up scripts or menus.

const std = @import("std");
const sys = @import("sys.zig");
const vfs = @import("vfs.zig");
const spu = @import("spu.zig");
const raster = @import("adv/raster.zig");
const access_mod = @import("adv/access.zig");
const hli = @import("hli.zig");

const gpa = std.heap.c_allocator;
const sector = 2048;
/// How far ahead of the picture to read (90 kHz).
const lead = 4 * 90_000;
/// Periods kept, oldest dropped first.
const max_periods = 64;

pub const Period = struct {
    /// 90 kHz stream timestamps; stop 0: until the stream's next unit.
    start: u64,
    stop: u64,
    stream: u5,
    forced: bool,
    depth8: bool,
    bm: *spu.Bitmap,
    /// The unit's own colours, premultiplied RGBA, by pixel value.
    own: [256]raster.Px,
};

pub const Sidecar = struct {
    /// Advanced Content: the File Cache's archives.
    acc: ?*access_mod.Access = null,
    /// Standard Content: collect highlight information.
    nav: bool = false,
    thread: ?std.Thread = null,
    lock: sys.Mutex = .{},

    // Under lock:
    quit: bool = false,
    file: ?vfs.Evobs = null,
    pos: u64 = 0,
    end: u64 = 0,
    /// Bumped by every restart: work read for an older one is dropped.
    serial: u32 = 0,
    /// The picture's timestamp (90 kHz), or null before the host reports one.
    shown: ?u64 = null,
    /// Decoding stream (0x20 + n) shown as subtitles, or null; streams carrying menu buttons (bit n).
    stream: ?u5 = null,
    buttons: u32 = 0,
    /// Highlight information read (oldest first) and the last EVOBU's user operation mask.
    hlis: std.ArrayList(hli.Hli) = .empty,
    uop: u32 = 0,
    palette: [16]u32 = @splat(0),
    periods: std.ArrayList(Period) = .empty,
    /// Bumped when `periods` changes.
    gen: u32 = 0,

    pub fn start(x: *Sidecar) !void {
        x.thread = try std.Thread.spawn(.{}, run, .{x});
    }

    pub fn deinit(x: *Sidecar) void {
        x.lock.lock();
        x.quit = true;
        x.lock.unlock();
        if (x.thread) |t| t.join();
        if (x.file) |*f| f.close();
        x.clearPeriods();
        x.periods.deinit(gpa);
        x.hlis.deinit(gpa);
    }

    fn clearPeriods(x: *Sidecar) void {
        for (x.periods.items) |p| p.bm.unref();
        x.periods.clearRetainingCapacity();
        x.gen +%= 1;
    }

    fn collects(x: *const Sidecar, stream: u5) bool {
        if (x.stream == stream) return true;
        return x.buttons & (@as(u32, 1) << stream) != 0;
    }

    /// Read `file` (taken) from byte `pos` to `end`, with the 16-entry palette its sub-pictures use.
    pub fn restart(x: *Sidecar, file: ?vfs.Evobs, pos: u64, end: u64, palette: [16]u32) void {
        x.lock.lock();
        defer x.lock.unlock();
        if (x.file) |*f| f.close();
        x.file = file;
        x.pos = pos;
        x.end = end;
        x.palette = palette;
        x.serial +%= 1;
        x.shown = null;
        x.hlis.clearRetainingCapacity();
        x.clearPeriods();
    }

    pub fn setStream(x: *Sidecar, stream: ?u5) void {
        x.lock.lock();
        defer x.lock.unlock();
        if (x.stream == stream) return;
        x.stream = stream;
        x.dropUncollected();
    }

    /// The streams (bit n: 0x20 + n) whose units are menu buttons.
    pub fn setButtons(x: *Sidecar, mask: u32) void {
        x.lock.lock();
        defer x.lock.unlock();
        if (x.buttons == mask) return;
        x.buttons = mask;
        x.dropUncollected();
    }

    fn dropUncollected(x: *Sidecar) void {
        var i: usize = 0;
        while (i < x.periods.items.len) {
            if (x.collects(x.periods.items[i].stream)) {
                i += 1;
            } else x.periods.orderedRemove(i).bm.unref();
        }
        x.gen +%= 1;
    }

    /// The oldest highlight information not yet taken.
    pub fn takeHli(x: *Sidecar) ?hli.Hli {
        x.lock.lock();
        defer x.lock.unlock();
        if (x.hlis.items.len == 0) return null;
        return x.hlis.orderedRemove(0);
    }

    pub fn uopMask(x: *Sidecar) u32 {
        x.lock.lock();
        defer x.lock.unlock();
        return x.uop;
    }

    pub fn setShown(x: *Sidecar, pts: u64) void {
        x.lock.lock();
        defer x.lock.unlock();
        x.shown = pts;
    }

    /// Draws what is on screen at `pts` (the subtitle and the buttons, `hl` highlighting a button) under what
    /// `canvas` holds (if given); returns its identity (0: nothing).
    pub fn drawUnder(x: *Sidecar, canvas_opt: ?*raster.Canvas, pts: u64, hl: ?*const hli.Highlight) usize {
        x.lock.lock();
        defer x.lock.unlock();
        var id: usize = 0;
        for (0..32) |n| {
            const stream: u5 = @intCast(n);
            if (!x.collects(stream)) continue;
            const p = x.periodAt(stream, pts) orelse continue;
            id = id *% 31 +% (@intFromPtr(p.bm) ^ p.start);
            const canvas = canvas_opt orelse continue;
            const button_hl = if (x.buttons & (@as(u32, 1) << stream) != 0) hl else null;
            draw(canvas, p, button_hl);
        }
        return id;
    }

    fn periodAt(x: *const Sidecar, stream: u5, pts: u64) ?*const Period {
        var best: ?*const Period = null;
        const items = x.periods.items;
        for (items, 0..) |*p, i| {
            if (p.stream != stream or pts < p.start) continue;
            const stop = if (p.stop != 0) p.stop else nextStart(items[i + 1 ..], stream);
            if (pts >= stop) continue;
            if (best == null or p.start >= best.?.start) best = p;
        }
        return best;
    }

    fn nextStart(rest: []const Period, stream: u5) u64 {
        for (rest) |q| if (q.stream == stream) return q.start;
        return std.math.maxInt(u64);
    }

    // ---- the reader thread ----------------------------------------------------------------------------------

    fn run(x: *Sidecar) void {
        var buf: [64 * sector]u8 = undefined;
        var units: [32]struct { data: std.ArrayList(u8) = .empty, pts: u64 = 0, done: bool = false } = @splat(.{});
        defer for (&units) |*u| u.data.deinit(gpa);
        var hli_asm: hli.Assembler = .{};
        var serial: u32 = 0;
        var last_pts: u64 = 0;
        while (true) {
            x.lock.lock();
            if (x.quit) {
                x.lock.unlock();
                return;
            }
            if (x.serial != serial) {
                serial = x.serial;
                for (&units) |*u| {
                    u.data.clearRetainingCapacity();
                    u.done = false;
                }
                hli_asm.reset();
                last_pts = 0;
            }
            const behind = if (x.shown) |s| last_pts == 0 or last_pts < s + lead else last_pts == 0;
            const go = x.file != null and x.pos < x.end and behind;
            var n: usize = 0;
            const pos = x.pos;
            if (go) {
                const want: usize = @intCast(@min(buf.len, x.end - pos));
                n = x.file.?.pread(pos, buf[0..want]) catch 0;
                n -= n % sector;
                x.pos = if (n == 0) x.end else pos + n;
            }
            var want = x.buttons | if (x.stream) |st| @as(u32, 1) << st else 0;
            const palette = x.palette;
            x.lock.unlock();
            // A stream collected only now (its highlight identified, or the selected subtitle): decode
            // its retained unit, whose packets passed before it was collected.
            for (0..32) |i| {
                const st: u5 = @intCast(i);
                if (want & (@as(u32, 1) << st) == 0) continue;
                const u = &units[st];
                if (u.done or u.data.items.len == 0) continue;
                const size = spu.unitSize(u.data.items) orelse continue;
                if (u.data.items.len < size or size < 4) continue;
                u.done = true;
                x.decode(serial, u.data.items[0..size], u.pts, st, &palette);
                u.data.clearRetainingCapacity();
            }
            if (n == 0) {
                sys.sleepMs(20);
                continue;
            }
            var off: usize = 0;
            while (off < n) : (off += sector) {
                const pack = buf[off..][0..sector];
                if (x.acc) |acc| acc.sector(pack);
                if (scr(pack)) |t| last_pts = t;
                if (x.nav) want |= x.navPack(serial, pack, &hli_asm);
                const pkt = subPicture(pack) orelse continue;
                const u = &units[pkt.stream];
                if (pkt.pts) |p| {
                    u.data.clearRetainingCapacity();
                    u.done = false;
                    u.pts = p;
                } else if (u.data.items.len == 0) continue;
                u.data.appendSlice(gpa, pkt.data) catch continue;
                const size = spu.unitSize(u.data.items) orelse continue;
                if (u.data.items.len < size) continue;
                // Not collected yet: keep the unit for the decode above once its stream is.
                if (size >= 4 and want & (@as(u32, 1) << pkt.stream) != 0) {
                    x.decode(serial, u.data.items[0..size], u.pts, pkt.stream, &palette);
                    u.data.clearRetainingCapacity();
                }
            }
        }
    }

    fn decode(x: *Sidecar, serial: u32, data: []const u8, pts: u64, stream: u5, palette: *const [16]u32) void {
        var evbuf: [spu.max_events]spu.Event = undefined;
        const events = spu.parse(data, &evbuf) catch return;
        var new: std.ArrayList(Period) = .empty;
        defer new.deinit(gpa);
        for (events, 0..) |ev, i| {
            if (!ev.st.on) continue;
            const bm = spu.Bitmap.decode(data, ev.st) catch continue;
            var p: Period = .{
                .start = pts + usTo90k(ev.delay_us),
                .stop = if (i + 1 < events.len) pts + usTo90k(events[i + 1].delay_us) else 0,
                .stream = stream,
                .forced = ev.st.forced,
                .depth8 = ev.st.depth8,
                .bm = bm,
                .own = undefined,
            };
            for (spu.ownColors(ev.st, palette), &p.own) |c, *o| o.* = premul(c);
            new.append(gpa, p) catch bm.unref();
        }
        x.lock.lock();
        defer x.lock.unlock();
        if (x.serial != serial or !x.collects(stream)) {
            for (new.items) |p| p.bm.unref();
            return;
        }
        for (new.items) |p| {
            if (x.periods.items.len == max_periods) x.periods.orderedRemove(0).bm.unref();
            x.periods.append(gpa, p) catch p.bm.unref();
        }
        x.gen +%= 1;
    }

    /// A navigation pack's PCI (the EVOBU's user operation mask) and highlight information. Returns the button
    /// streams of a highlight completed by this pack, collected from here on: their units may follow at once.
    fn navPack(x: *Sidecar, serial: u32, s: *const [sector]u8, asm_: *hli.Assembler) u32 {
        if (!std.mem.eql(u8, s[0..4], &.{ 0, 0, 1, 0xba })) return 0;
        var q: usize = 14 + @as(usize, s[13] & 7);
        while (q + 7 <= sector and std.mem.eql(u8, s[q..][0..3], &.{ 0, 0, 1 })) {
            const len = std.mem.readInt(u16, s[q + 4 ..][0..2], .big);
            const end = @min(sector, q + 6 + len);
            if (s[q + 3] == 0xbf and q + 7 <= end) {
                const data = s[q + 7 .. end];
                switch (s[q + 6]) {
                    0x00 => if (data.len >= 12) { // PCI_GI: +8 EVOBU_UOP_CTL
                        x.lock.lock();
                        defer x.lock.unlock();
                        if (x.serial != serial) return 0;
                        x.uop = std.mem.readInt(u32, data[8..12], .big);
                    },
                    0x08 => if (asm_.feed(data)) |h| if (h.n_buttons > 0) {
                        x.lock.lock();
                        defer x.lock.unlock();
                        if (x.serial != serial) return 0;
                        if (x.hlis.items.len == 8) _ = x.hlis.orderedRemove(0);
                        x.hlis.append(gpa, h) catch {};
                        var mask: u32 = 0;
                        for (h.sp_use) |u| if (u & 0x80 != 0) {
                            mask |= @as(u32, 1) << @intCast(u & 0x1f);
                        };
                        x.buttons |= mask;
                        return mask;
                    },
                    else => {},
                }
            }
            q += 6 + len;
        }
        return 0;
    }
};

/// Draws period `p` under what `canvas` holds ("destination over"), the button rectangle of `hl` in its colours.
fn draw(canvas: *raster.Canvas, p: *const Period, hl: ?*const hli.Highlight) void {
    var hl_px: [256]raster.Px = undefined;
    if (hl) |h| {
        if (p.depth8) {
            for (h.lut8, &hl_px) |c, *o| o.* = premul(c);
        } else for (0..256) |v| {
            hl_px[v] = premul(h.lut2[v & 3]);
        }
    }
    const bm = p.bm;
    for (0..bm.h) |row| {
        const y = @as(usize, bm.y) + row;
        if (y >= canvas.h) break;
        const line = canvas.row(y);
        const row_hl = if (hl) |h| y >= h.sy and y <= h.ey else false;
        for (0..bm.w) |col| {
            const cx = @as(usize, bm.x) + col;
            if (cx >= canvas.w) break;
            const v = bm.px[row * bm.w + col];
            const s = if (row_hl and cx >= hl.?.sx and cx <= hl.?.ex) hl_px[v] else p.own[v];
            if (s[3] == 0) continue;
            const d = &line[cx];
            const k: u32 = 255 - d[3];
            for (0..4) |c| d[c] = @intCast(@as(u32, d[c]) + (@as(u32, s[c]) * k + 127) / 255);
        }
    }
}

fn usTo90k(us: i64) u64 {
    return @intCast(@divTrunc(@max(us, 0) * 9, 100));
}

/// {Y, Cb, Cr, A} (studio range, BT.709) to premultiplied RGBA.
fn premul(c: [4]u8) raster.Px {
    if (c[3] == 0) return .{ 0, 0, 0, 0 };
    const y: i32 = (@as(i32, c[0]) - 16) * 1192;
    const u: i32 = @as(i32, c[1]) - 128;
    const v: i32 = @as(i32, c[2]) - 128;
    const rgb = [3]i32{ (y + 1836 * v + 512) >> 10, (y - 218 * u - 546 * v + 512) >> 10, (y + 2163 * u + 512) >> 10 };
    var out: raster.Px = undefined;
    for (rgb, 0..) |ch, i| out[i] = @intCast((@as(u32, @intCast(std.math.clamp(ch, 0, 255))) * c[3] + 127) / 255);
    out[3] = c[3];
    return out;
}

const SpPacket = struct { stream: u5, pts: ?u64, data: []const u8 };

/// The sub-picture payload of a pack (private stream 1, sub_stream_id 0x20–0x3F), if it carries one.
fn subPicture(s: *const [sector]u8) ?SpPacket {
    if (!std.mem.eql(u8, s[0..4], &.{ 0, 0, 1, 0xba })) return null;
    var q: usize = 14 + @as(usize, s[13] & 7);
    while (q + 9 <= sector and std.mem.eql(u8, s[q..][0..3], &.{ 0, 0, 1 })) {
        const len = std.mem.readInt(u16, s[q + 4 ..][0..2], .big);
        const next = q + 6 + len;
        if (s[q + 3] == 0xbd) {
            const sub = q + 9 + @as(usize, s[q + 8]);
            if (sub >= sector or sub >= next) return null;
            const id = s[sub];
            if (id & 0xe0 != 0x20) return null;
            const pts: ?u64 = if (s[q + 7] & 0x80 != 0) pesPts(s[q + 9 ..][0..5]) else null;
            return .{ .stream = @intCast(id & 0x1f), .pts = pts, .data = s[sub + 1 .. @min(next, sector)] };
        }
        q = next;
    }
    return null;
}

fn pesPts(b: *const [5]u8) u64 {
    return (@as(u64, b[0] >> 1 & 7) << 30) | (@as(u64, b[1]) << 22) | (@as(u64, b[2] >> 1) << 15) | (@as(u64, b[3]) << 7) | (b[4] >> 1);
}

/// The pack's system clock reference base (90 kHz).
fn scr(s: *const [sector]u8) ?u64 {
    if (!std.mem.eql(u8, s[0..4], &.{ 0, 0, 1, 0xba })) return null;
    const b = s[4..9];
    return (@as(u64, b[0] >> 3 & 7) << 30) | (@as(u64, b[0] & 3) << 28) | (@as(u64, b[1]) << 20) |
        (@as(u64, b[2] >> 3) << 15) | (@as(u64, b[2] & 3) << 13) | (@as(u64, b[3]) << 5) | (b[4] >> 3);
}
