//! Standard Content (HVDVD_TS with IFOs): the navigation VM (vm.zig) runs the disc's menus and titles, and the
//! host's player plays the cells it reaches, a run of consecutive cells as one byte range. Menu buttons come
//! from the highlight information in the EVOBs' navigation packs (read by the sidecar) and are drawn into the
//! graphics plane with the button sub-pictures. Times are in milliseconds (fps 1000).

const std = @import("std");
const sys = @import("sys.zig");
const vfs = @import("vfs.zig");
const nav = @import("nav.zig");
const ifo = @import("ifo.zig");
const hli = @import("hli.zig");
const vm_mod = @import("vm.zig");
const planes = @import("adv/planes.zig");
const engine = @import("adv/engine/engine.zig");
const session = @import("session.zig");
const sidecar_mod = @import("sidecar.zig");

const keys = engine.keys;
const gpa = std.heap.c_allocator;
const log = sys.log;
const sector = nav.sector_size;
pub const width = 1920;
pub const height = 1080;

/// User operation numbers (Annex J) checked before acting on user input.
const Uop = struct {
    const title_play = 2;
    const time_ptt_search = 5;
    const prev_pg = 6;
    const next_pg = 7;
    const menu_title = 10;
    const menu_root = 11;
    const resume_op = 16;
    const button = 17;
    const still_off = 18;
    const forward_scan = 8;
    const backward_scan = 9;
};

const no_end = std.math.maxInt(u32); // an HLI time of FFFFFFFF: through a still

pub const Standard = struct {
    ctx: *const sys.Ctx,
    fs: *vfs.Fs,
    disc: nav.Disc,
    vm: vm_mod.Vm,
    side: sidecar_mod.Sidecar = .{ .nav = true },
    frame: *planes.Frame,
    out: std.ArrayList(session.Out) = .empty,

    /// The VM generation the host's run was started for, or caught up with as the run went on.
    gen: u32 = std.math.maxInt(u32),
    /// The run the host plays: cells run_first..run_last of the PGC; the PGC time at its start (µs).
    run_first: u16 = 0,
    run_last: u16 = 0,
    run_us: i64 = 0,
    /// Where the run starts (byte in the EVOBS) and its first EVOBU's start time (90 kHz).
    run_start: u64 = 0,
    run_ptm: u64 = 0,
    /// How long the run lasts (µs).
    run_len: i64 = 0,
    playing: bool = false,
    /// The host has shown the run's start: its timestamps are the run's, not the previous clip's.
    fresh: bool = false,
    pts: u64 = 0,
    time_ms: u64 = 0,
    /// A still in progress: until this time (µs), or -1 until the user ends it.
    still_until: ?i64 = null,
    paused: bool = false,
    /// Trick play: the player's speed (1: normal, negative: backwards).
    speed: f64 = 1,
    /// The title (0-based) the last run played, null for a menu: trick play ends with it.
    run_title: ?u16 = null,
    stopped: bool = false,

    /// The highlight information on screen, and what has been read but not yet reached.
    hli: ?hli.Hli = null,
    pending: std.ArrayList(hli.Hli) = .empty,
    activated: u8 = 0,
    selection_ended: bool = false,
    /// Buttons have appeared outside the menus: a game, whose arrow keys are never the player's.
    game: bool = false,
    /// Bumped whenever the highlight changes.
    hl_gen: usize = 0,
    drawn: usize = 0,

    audio: ?u16 = null,
    subtitle: ?u8 = null,

    /// Takes `fs`. `menus` false: the longest title plays at once.
    pub fn open(ctx: *const sys.Ctx, fs: *vfs.Fs, menus: bool) !*Standard {
        var d = try ifo.loadDisc(gpa, fs);
        errdefer d.deinit();
        const s = try gpa.create(Standard);
        errdefer gpa.destroy(s);
        s.* = .{ .ctx = ctx, .fs = fs, .disc = d, .vm = undefined, .frame = try planes.Frame.create(gpa, width, height) };
        errdefer s.frame.unref();
        s.vm = .init(&s.disc, @bitCast(sys.nowUs()));
        try s.side.start();
        log(ctx, sys.MSG_INFO, @src(), "HD DVD Standard Content: %u titles, %u title sets, first play %s", .{
            @as(c_uint, @intCast(s.disc.titles.len)), @as(c_uint, @intCast(s.disc.vts.len)),
            @as([*:0]const u8, if (s.disc.fp_pgc != null) "yes" else "no"),
        });
        if (menus) s.vm.start();
        if (!menus or s.vm.phase == .stopped) s.vm.titlePlay(s.mainTitle());
        s.follow();
        return s;
    }

    pub fn close(s: *Standard) void {
        s.side.deinit();
        s.frame.unref();
        s.out.deinit(gpa);
        s.pending.deinit(gpa);
        s.disc.deinit();
        s.fs.close();
        gpa.destroy(s);
    }

    /// The longest title (1-based), the film on most discs.
    fn mainTitle(s: *const Standard) u16 {
        var best: usize = 0;
        for (s.disc.titles, 0..) |t, i| if (t.duration_us > s.disc.titles[best].duration_us) {
            best = i;
        };
        return @intCast(best + 1);
    }

    fn emit(s: *Standard, o: session.Out) void {
        s.out.append(gpa, o) catch {};
    }

    pub fn takeOut(s: *Standard, into: *std.ArrayList(session.Out)) void {
        into.appendSlice(gpa, s.out.items) catch {};
        s.out.clearRetainingCapacity();
    }

    // ---- following the VM -----------------------------------------------------------------------------------

    /// Starts what the VM moved to, if it moved.
    fn follow(s: *Standard) void {
        if (s.vm.phase == .stopped) {
            if (!s.stopped) {
                s.stopped = true;
                s.playing = false;
                s.clearHli();
                s.emit(.stop);
            }
            return;
        }
        if (s.vm.phase != .play_cell) {
            if (s.still_until == null) s.still_until = if (s.vm.still == 255) -1 else sys.nowUs() + @as(i64, s.vm.still) * std.time.us_per_s;
            return;
        }
        s.still_until = null;
        if (s.vm.generation == s.gen) return;
        s.gen = s.vm.generation;
        s.startRun();
    }

    /// Tells the host to play the current cell and the ones that follow it without a break.
    fn startRun(s: *Standard) void {
        const p = s.vm.pgc() orelse return;
        const c = s.vm.cell() orelse return;
        var last = s.vm.celln;
        while (last < p.cells.len) : (last += 1) {
            const cur = p.cells[last - 1];
            const next = p.cells[last];
            if (cur.still != 0 or cur.cmd_count != 0 or cur.block_type == 1 or next.block_type == 1 or
                next.stc_discontinuity or next.first_sector != cur.last_sector + 1) break;
        }
        const evos = s.vm.evos();
        if (evos.len == 0) {
            log(s.ctx, sys.MSG_ERR, @src(), "no EVOB for the cell", .{});
            return s.vm.cellPresented();
        }
        var start = (@as(u64, c.first_sector) + s.vm.start_offset) * sector;
        const end = (@as(u64, p.cells[last - 1].last_sector) + 1) * sector;
        var files = vfs.Evobs.open(s.fs, evos) catch null;
        s.run_ptm = 0;
        // A time search lands anywhere in a cell: play from the EVOBU that starts next.
        if (files) |*f| if (navPack(f, start, end)) |np| {
            start = np.pos;
            s.run_ptm = np.ptm;
        };
        s.run_start = start;
        s.run_first = s.vm.celln;
        s.run_last = last;
        s.run_us = cellsBefore(p, s.vm.celln) + offsetUs(c, @intCast(start / sector - c.first_sector));
        s.time_ms = @intCast(@divTrunc(s.run_us, 1000));
        s.run_len = cellsBefore(p, last) + p.cells[last - 1].duration_us - s.run_us;
        s.side.restart(files, start, end, p.hd_palette);
        s.clearHli();
        s.pts = 0;
        s.fresh = false;
        s.playing = true;
        s.stopped = false;
        const name = evos[0][(std.mem.lastIndexOfScalar(u8, evos[0], '/') orelse return) + 1 ..];
        log(s.ctx, sys.MSG_DBG, @src(), "%s PGC %u cells %u-%u: %.*s bytes %llu-%llu", .{
            @tagName(s.vm.domain).ptr,  @as(c_uint, s.vm.pgcn),                          @as(c_uint, s.run_first),
            @as(c_uint, s.run_last),    @as(c_int, @intCast(name.len)),                  name.ptr,
            @as(c_ulonglong, start), @as(c_ulonglong, end),
        });
        const ttn, _ = s.vm.titleChapter();
        const title: ?u16 = if (s.vm.inMenu() or ttn == 0) null else ttn - 1;
        if (s.speed != 1 and (title == null or title != s.run_title)) s.setSpeed(1);
        s.run_title = title;
        if (s.angleBlock()) |b| s.emit(.{ .angle = b.current });
        s.emit(.{ .play = .{ .evob = name, .start = start, .end = end, .pts = s.run_ptm, .time = s.time_ms, .title = title } });
    }

    /// The first navigation pack at or after byte `at` (before `end`): where an EVOBU starts, and its
    /// EVOBU_S_PTM.
    fn navPack(f: *vfs.Evobs, at: u64, end: u64) ?struct { pos: u64, ptm: u64 } {
        var buf: [32 * sector]u8 = undefined;
        var pos = at;
        while (pos < end and pos < at + 4096 * sector) : (pos += buf.len) {
            const n = f.pread(pos, buf[0..@intCast(@min(buf.len, end - pos))]) catch return null;
            if (n < sector) return null;
            var off: usize = 0;
            while (off + sector <= n) : (off += sector) {
                if (pciPtm(buf[off..][0..sector])) |ptm| return .{ .pos = pos + off, .ptm = ptm };
            }
        }
        return null;
    }

    fn pciPtm(pack: *const [sector]u8) ?u64 {
        if (!std.mem.eql(u8, pack[0..4], &.{ 0, 0, 1, 0xba })) return null;
        var q: usize = 14 + @as(usize, pack[13] & 7);
        while (q + 7 + 16 <= sector and std.mem.eql(u8, pack[q..][0..3], &.{ 0, 0, 1 })) {
            const len = std.mem.readInt(u16, pack[q + 4 ..][0..2], .big);
            if (pack[q + 3] == 0xbf and pack[q + 6] == 0x00) return std.mem.readInt(u32, pack[q + 7 + 12 ..][0..4], .big);
            q += 6 + len;
        }
        return null;
    }

    /// The PGC time (µs) where cell `n` (1-based) starts: the first-angle cells before it.
    fn cellsBefore(p: *const nav.Pgc, n: u16) i64 {
        var first = n; // an angle's cell starts where its block does
        while (first > 1 and first <= p.cells.len and p.cells[first - 1].block_type == 1 and p.cells[first - 1].block_mode > 1) first -= 1;
        var t: i64 = 0;
        for (p.cells[0 .. first - 1]) |c| if (c.block_mode <= 1) {
            t += c.duration_us;
        };
        return t;
    }

    fn offsetUs(c: nav.Cell, sectors: u32) i64 {
        const span = c.last_sector - c.first_sector + 1;
        return @divTrunc(c.duration_us * @min(sectors, span), span);
    }

    /// The run's time on screen (µs from its start), from the host's timestamp.
    /// A timestamp from before the run (the host's previous clip still reporting) counts as none.
    fn runElapsedUs(s: *Standard) ?i64 {
        if (s.pts < s.run_ptm or s.pts == 0) return null;
        const us: i64 = @intCast((s.pts - s.run_ptm) * 100 / 9);
        return if (us > s.run_len + std.time.us_per_s) null else us;
    }

    /// Moves the VM on to the next cell of the run once the host shows it.
    fn advanceInRun(s: *Standard) void {
        const elapsed = s.runElapsedUs() orelse return;
        const p = s.vm.pgc() orelse return;
        s.time_ms = @intCast(@divTrunc(s.run_us + elapsed, 1000));
        if (s.vm.celln >= s.run_last) return;
        const first = p.cells[s.run_first - 1];
        var end = -offsetUs(first, @intCast(s.run_start / sector - first.first_sector));
        for (p.cells[s.run_first - 1 .. s.vm.celln]) |c| end += c.duration_us;
        if (elapsed < end) return;
        const n = s.vm.celln;
        s.vm.cellPresented();
        if (s.vm.phase == .play_cell and s.vm.celln == n + 1) s.gen = s.vm.generation;
    }

    // ---- the host ---------------------------------------------------------------------------------------------

    /// The 90 kHz timestamp the host's player shows, of the run it was last told to play.
    pub fn setPts(s: *Standard, pts: u64) void {
        if (!s.fresh) {
            if (pts < s.run_ptm or pts > s.run_ptm + 2 * 90_000) return;
            s.fresh = true;
        }
        s.pts = pts;
        s.side.setShown(pts);
    }

    /// The host showed the whole run: its remaining cells are presented.
    pub fn playEnded(s: *Standard) void {
        if (!s.playing) return;
        s.playing = false;
        if (s.tickHli(true)) return s.follow();
        while (s.vm.phase == .play_cell and s.vm.generation == s.gen and s.vm.celln <= s.run_last) {
            const n = s.vm.celln;
            s.vm.cellPresented();
            if (s.vm.phase == .play_cell and s.vm.celln == n + 1 and s.vm.celln <= s.run_last) s.gen = s.vm.generation else break;
        }
        s.follow();
    }

    pub fn setPaused(s: *Standard, on: bool) void {
        s.paused = on;
    }

    /// Whether a time search would be carried out: in a title, unless the disc forbids it there (a warning).
    pub fn canSeek(s: *Standard) bool {
        return !s.vm.inMenu() and s.vm.uopAllowed(Uop.time_ptt_search, s.side.uopMask());
    }

    /// Time search within the current title (ms).
    pub fn seek(s: *Standard, ms: u64) void {
        if (!s.canSeek()) return;
        const p = s.vm.pgc() orelse return;
        var left: i64 = @intCast(ms * 1000);
        for (p.cells, 1..) |c, n| {
            if (c.block_mode > 1) continue;
            if (left < c.duration_us or n == p.cells.len) {
                const span: i64 = c.last_sector - c.first_sector;
                const sectors: u32 = if (c.duration_us > 0) @intCast(@divTrunc(span * std.math.clamp(left, 0, c.duration_us), c.duration_us)) else 0;
                s.vm.seekCell(@intCast(n), sectors);
                return s.follow();
            }
            left -= c.duration_us;
        }
    }

    /// Plays title `n` (0-based) from `ms`.
    pub fn playTitle(s: *Standard, n: c_int, ms: u64) void {
        if (n < 0 or n >= s.disc.titles.len or !s.vm.uopAllowed(Uop.title_play, s.side.uopMask())) return;
        s.vm.titlePlay(@intCast(n + 1));
        s.follow();
        if (ms > 0) s.seek(ms);
    }

    /// The host's track menu: SPRM1/2 as the title's audio and sub-picture keys set them; 0 turns subtitles off.
    pub fn selectStream(s: *Standard, subtitle: bool, stream: u8) void {
        if (s.vm.domain != .tt) return;
        if (!subtitle) {
            if (stream > 0) s.vm.sprm[1] = stream - 1;
        } else if (stream == 0) {
            s.vm.sprm[2] &= ~@as(u16, 0x40);
        } else s.vm.sprm[2] = 0x40 | @as(u16, stream - 1);
        s.tracks();
    }

    pub fn post(s: *Standard, ev: engine.Event) void {
        switch (ev) {
            .key_down => |k| s.key(k),
            .mouse_move => |pt| if (s.buttonsUsable()) {
                const btn = hli.hit(&s.hli.?, pt.x, pt.y);
                if (btn != 0 and btn != s.vm.button()) s.selectButton(btn, false);
            },
            .mouse_up => |pt| if (s.buttonsUsable()) {
                const btn = hli.hit(&s.hli.?, pt.x, pt.y);
                if (btn != 0) s.activateButton(btn);
            },
            else => {},
        }
    }

    fn key(s: *Standard, k: keys.Key) void {
        const uop = s.side.uopMask();
        if (keys.isArrow(k) and s.hli == null and !s.game and !s.vm.inMenu()) return s.emit(.{ .key = k });
        switch (k) {
            keys.up => s.navigate(.up),
            keys.down => s.navigate(.down),
            keys.left => s.navigate(.left),
            keys.right => s.navigate(.right),
            keys.enter => if (s.buttonsUsable()) {
                s.activateButton(s.vm.button());
            } else if (s.still_until != null and s.hli == null and s.vm.uopAllowed(Uop.still_off, uop)) {
                s.vm.stillDone();
            },
            keys.menu => _ = s.callMenu(.root) or s.callMenu(.title),
            keys.top_menu => _ = s.callMenu(.title) or s.callMenu(.root),
            keys.esc => if (s.vm.inMenu() and s.vm.uopAllowed(Uop.resume_op, uop)) {
                _ = s.vm.userResume();
            },
            keys.skip_next => if (s.vm.uopAllowed(Uop.next_pg, uop)) s.vm.nextProgram(),
            keys.skip_prev => if (s.vm.uopAllowed(Uop.prev_pg, uop)) s.vm.prevProgram(),
            keys.pause => {
                s.setSpeed(1);
                s.emit(.{ .pause = !s.paused });
            },
            keys.play => {
                s.setSpeed(1);
                if (s.paused) s.emit(.{ .pause = false });
            },
            keys.ff, keys.sf => if (s.vm.uopAllowed(Uop.forward_scan, uop)) {
                if (s.paused) s.emit(.{ .pause = false });
                s.setSpeed(keys.nextSpeed(k == keys.ff, if (s.speed > 0) s.speed else 1));
            },
            keys.fr, keys.sr => if (s.vm.uopAllowed(Uop.backward_scan, uop)) {
                if (s.paused) s.emit(.{ .pause = false });
                const next = keys.nextSpeed(k == keys.fr, if (s.speed < 0) -s.speed else 1);
                s.setSpeed(if (next == 1) 1 else -next);
            },
            keys.angle => if (s.angleBlock()) |b| s.setAngle(@intCast(b.current % b.count + 1)),
            keys.step_next, keys.step_prev => {
                s.setSpeed(1);
                if (!s.paused) s.emit(.{ .pause = true });
                s.emit(.{ .step = if (k == keys.step_next) 1 else -1 });
            },
            else => {},
        }
        s.follow();
    }

    /// The current cell's angle block: its first cell (1-based) and how many angles it has; null outside one.
    fn angleBlock(s: *const Standard) ?struct { first: u16, count: u16, current: u8 } {
        if (s.vm.domain != .tt) return null;
        const p = s.vm.pgc() orelse return null;
        var first = s.vm.celln;
        if (first == 0 or first > p.cells.len or p.cells[first - 1].block_type != 1) return null;
        while (first > 1 and p.cells[first - 1].block_mode != 1) first -= 1;
        var last = first;
        while (last < p.cells.len and p.cells[last - 1].block_mode != 3 and p.cells[last].block_type == 1) last += 1;
        const count = last - first + 1;
        // SPRM3 can name an angle the block lacks: the VM then plays the first
        const a = s.vm.sprm[3];
        return .{ .first = first, .count = count, .current = @intCast(if (a >= 1 and a <= count) a else 1) };
    }

    /// Plays angle `a` of the angle block playing, from where the current angle is.
    pub fn setAngle(s: *Standard, a: u8) void {
        const b = s.angleBlock() orelse return;
        if (a < 1 or a > b.count or b.current == a) return;
        const p = s.vm.pgc() orelse return;
        const c = p.cells[b.first + a - 2];
        const into = std.math.clamp(@as(i64, @intCast(s.time_ms)) * 1000 - cellsBefore(p, b.first), 0, c.duration_us);
        const span: i64 = c.last_sector - c.first_sector;
        s.vm.sprm[3] = a;
        s.vm.seekCell(b.first, if (c.duration_us > 0) @intCast(@divTrunc(span * into, c.duration_us)) else 0);
        s.follow();
    }

    /// The title set's audio and sub-picture streams with their languages (in a title; none in menus), and the
    /// angles of the angle block playing.
    pub fn trackList(s: *const Standard, out: []session.Track) usize {
        if (s.vm.domain != .tt) return 0;
        const vts = s.vm.vts() orelse return 0;
        var n: usize = 0;
        if (s.angleBlock()) |b| for (1..b.count + 1) |a| if (n < out.len) {
            out[n] = .{ .subtitle = false, .angle = true, .stream = @intCast(a) };
            n += 1;
        };
        for (vts.audio_lang[0..vts.n_audio], 0..) |*l, i| {
            if (n == out.len) break;
            out[n] = .{ .subtitle = false, .stream = @intCast(i + 1), .lang = langOf(l) };
            n += 1;
        }
        for (vts.subp_lang[0..vts.n_subp], 0..) |*l, i| {
            if (n == out.len) break;
            out[n] = .{ .subtitle = true, .stream = @intCast(i + 1), .lang = langOf(l) };
            n += 1;
        }
        return n;
    }

    /// A stream attribute's language code (two letters in a big-endian u16), or zeros.
    fn langOf(l: *const u16) [2]u8 {
        return if (l.* == 0 or l.* == 0xffff) @splat(0) else .{ @intCast(l.* >> 8), @truncate(l.*) };
    }

    fn setSpeed(s: *Standard, x: f64) void {
        if (s.speed == x) return;
        s.speed = x;
        s.emit(.{ .speed = x });
    }

    fn callMenu(s: *Standard, which: vm_mod.Menu) bool {
        const uop: u5 = if (which == .title) Uop.menu_title else Uop.menu_root;
        if (!s.vm.uopAllowed(uop, s.side.uopMask())) return false;
        return s.vm.menuCall(which);
    }

    // ---- buttons ----------------------------------------------------------------------------------------------

    fn clearHli(s: *Standard) void {
        s.pending.clearRetainingCapacity();
        s.hli = null;
        s.activated = 0;
        s.selection_ended = false;
        s.hl_gen +%= 1;
        s.side.setButtons(0);
    }

    /// Highlight information the sidecar read, waiting for its start to be on screen.
    fn pullHlis(s: *Standard) void {
        while (s.side.takeHli()) |h| {
            const p = s.vm.pgc() orelse continue;
            if (p.hli_off) continue;
            if (s.pending.items.len == 8) _ = s.pending.orderedRemove(0);
            s.pending.append(gpa, h) catch continue;
            // Button sub-pictures are forced: collect their streams now, before the highlight starts.
            var mask: u32 = 0;
            for (h.sp_use) |u| if (u & 0x80 != 0) {
                mask |= @as(u32, 1) << @intCast(u & 0x1f);
            };
            s.side.setButtons(mask);
        }
    }

    /// True once a 90 kHz time of the run is (or was) on screen; with `all`, everything has been shown.
    fn reached(s: *const Standard, ptm: u32, all: bool) bool {
        return all or !s.playing or s.pts >= ptm;
    }

    /// The highlight timeline (5.1.4.1): starts, the end of the selection period (forced activation) and ends.
    /// True if a forced activation moved the VM.
    fn tickHli(s: *Standard, all: bool) bool {
        while (s.pending.items.len > 0 and s.reached(s.pending.items[0].start_ptm, all)) s.promote(s.pending.orderedRemove(0));
        const h = &(s.hli orelse return false);
        if (!s.selection_ended and h.select_end_ptm != no_end and s.reached(h.select_end_ptm, all)) {
            s.selection_ended = true;
            s.hl_gen +%= 1;
            if (s.activated == 0 and h.force_activate != 0) {
                const gen = s.vm.generation;
                s.activateButton(if (h.force_activate == 63) s.vm.button() else h.force_activate);
                if (s.vm.generation != gen) return true;
            }
        }
        if (s.hli) |cur| if (cur.end_ptm != no_end and s.reached(cur.end_ptm, all)) {
            s.hli = null;
            s.activated = 0;
            s.hl_gen +%= 1;
        };
        return false;
    }

    fn promote(s: *Standard, h: hli.Hli) void {
        // Status 2 repeats the highlight on screen, 3 changes only its commands: the selection stays.
        if (s.hli) |*cur| if (h.status == 2 or h.status == 3) {
            if (h.status == 3) for (&cur.buttons, h.buttons) |*b, nb| {
                b.cmds = nb.cmds;
            };
            return;
        };
        s.hli = h;
        if (!s.vm.inMenu()) s.game = true;
        s.activated = 0;
        s.selection_ended = false;
        s.hl_gen +%= 1;
        if (h.force_select != 0) {
            s.vm.setButton(h.force_select);
        } else if (s.vm.button() == 0 or s.vm.button() > h.n_buttons) {
            s.vm.setButton(@max(1, @min(s.vm.button(), h.n_buttons)));
        }
    }

    fn buttonsUsable(s: *Standard) bool {
        return s.hli != null and s.activated == 0 and !s.selection_ended and s.vm.uopAllowed(Uop.button, s.side.uopMask());
    }

    fn activateButton(s: *Standard, btn: u8) void {
        const h = &(s.hli orelse return);
        if (btn == 0 or btn > h.n_buttons) return;
        s.vm.setButton(btn);
        s.activated = btn;
        s.hl_gen +%= 1;
        const cmds = h.buttons[btn - 1].cmds;
        s.vm.activateButton(&cmds);
        s.follow();
    }

    fn selectButton(s: *Standard, btn: u8, allow_auto: bool) void {
        const h = &(s.hli orelse return);
        if (btn == 0 or btn > h.n_buttons) return;
        if (allow_auto and h.buttons[btn - 1].auto_action) return s.activateButton(btn);
        s.vm.setButton(btn);
        s.hl_gen +%= 1;
    }

    fn navigate(s: *Standard, dir: hli.Dir) void {
        if (!s.buttonsUsable()) return;
        const h = &s.hli.?;
        const cur = s.vm.button();
        if (cur == 0 or cur > h.n_buttons) return;
        const target = h.buttons[cur - 1].adjacent[@intFromEnum(dir)];
        if (target != 0 and target != cur) s.selectButton(target, true);
    }

    fn highlight(s: *const Standard) ?hli.Highlight {
        const h = &(s.hli orelse return null);
        if (s.activated == 0 and s.selection_ended) return null;
        const p = s.vm.pgc() orelse return null;
        return hli.highlight(h, if (s.activated != 0) s.activated else s.vm.button(), s.activated != 0, &p.hd_palette);
    }

    // ---- the engine -------------------------------------------------------------------------------------------

    /// Runs the disc up to now; true if the graphics plane changed (call `render`).
    pub fn step(s: *Standard) bool {
        s.pullHlis();
        if (s.tickHli(false)) s.follow();
        if (s.playing and s.vm.phase == .play_cell and s.vm.generation == s.gen) s.advanceInRun();
        if (s.still_until) |until| if (until >= 0 and sys.nowUs() >= until and !s.paused) {
            s.still_until = null;
            s.vm.stillDone();
        };
        s.follow();
        s.tracks();
        const id = s.side.drawUnder(null, s.pts, null) +% s.hl_gen;
        defer s.drawn = id;
        return id != s.drawn;
    }

    pub fn nextDue(s: *const Standard) i64 {
        _ = s;
        return sys.nowUs() + 20_000;
    }

    /// The audio and sub-picture streams the VM's registers select.
    fn tracks(s: *Standard) void {
        const a = s.vm.audioStream();
        if (s.audio != a) {
            s.audio = a;
            if (a < 8) s.emit(.{ .audio_stream = @intCast(a + 1) });
        }
        const sp = s.vm.subpictureStream();
        const st: u8 = if (sp & 0x40 != 0 and sp & 0x3f < 32) @intCast((sp & 0x1f) + 1) else 0;
        if (s.subtitle != st) {
            s.subtitle = st;
            s.side.setStream(if (st > 0) @intCast(st - 1) else null);
            s.emit(.{ .subtitle_stream = st });
        }
    }

    /// Draws the graphics plane: the subtitle and the menu buttons, the selected one highlighted.
    pub fn render(s: *Standard) ?struct { frame: *planes.Frame, graphics: bool, mouse: bool } {
        const f = s.frame;
        f.reset();
        const hl = s.highlight();
        _ = s.side.drawUnder(&f.canvas, s.pts, if (hl) |*x| x else null);
        f.finish();
        const usable = s.buttonsUsable();
        return .{ .frame = f, .graphics = usable, .mouse = usable };
    }

    pub fn info(s: *const Standard) session.Info {
        const ttn, const ptt = s.vm.titleChapter();
        const in_title = !s.vm.inMenu() and ttn >= 1 and ttn <= s.disc.titles.len;
        const p = s.vm.pgc();
        return .{
            .title = if (in_title) ttn - 1 else -1,
            .titles = @intCast(s.disc.titles.len),
            .time = if (in_title) s.time_ms else 0,
            .duration = if (in_title) if (p) |x| @intCast(@divTrunc(x.duration_us, 1000)) else 0 else 0,
            .fps = 1000,
            .chapter = if (in_title) ptt else 0,
            .chapters = if (in_title) s.disc.titles[ttn - 1].n_ptt else 0,
            .width = width,
            .height = height,
            .stopped = s.stopped,
        };
    }

    /// Where chapter `n` (0-based) of the current title begins (ms), or null.
    pub fn chapterBegin(s: *const Standard, n: usize) ?u64 {
        const ttn, _ = s.vm.titleChapter();
        if (s.vm.inMenu() or ttn == 0 or ttn > s.disc.titles.len) return null;
        const ch = s.disc.titles[ttn - 1].chapter_us;
        if (n >= ch.len) return null;
        return @intCast(@divTrunc(ch[n], 1000));
    }

    /// The disc's files for the host: the first file of an EVOBS opens the whole EVOBS.
    pub fn openFile(s: *Standard, rel: []const u8) !vfs.Evobs {
        if (s.evobsStarting(rel)) |list| return vfs.Evobs.open(s.fs, list);
        return vfs.Evobs.one(try s.fs.openFile(rel));
    }

    fn evobsStarting(s: *const Standard, rel: []const u8) ?[]const []u8 {
        if (s.disc.vmgm_evos.len > 0 and std.ascii.eqlIgnoreCase(s.disc.vmgm_evos[0], rel)) return s.disc.vmgm_evos;
        for (s.disc.vts) |v| {
            if (v.title_evos.len > 0 and std.ascii.eqlIgnoreCase(v.title_evos[0], rel)) return v.title_evos;
            if (v.menu_evos.len > 0 and std.ascii.eqlIgnoreCase(v.menu_evos[0], rel)) return v.menu_evos;
        }
        return null;
    }
};

test "an angle's cell starts where its block does" {
    const cell = struct {
        fn make(secs: i64, mode: u2) nav.Cell {
            return .{ .first_sector = 0, .last_sector = 0, .duration_us = secs * 1_000_000, .block_mode = mode, .block_type = if (mode != 0) 1 else 0, .seamless = false, .stc_discontinuity = false, .still = 0, .cmd_count = 0, .cmd_first = 0 };
        }
    };
    // 10 s, then a 3-angle block of 4 s, then 6 s.
    var cells = [_]nav.Cell{ cell.make(10, 0), cell.make(4, 1), cell.make(4, 2), cell.make(4, 3), cell.make(6, 0) };
    var p: nav.Pgc = undefined;
    p.cells = &cells;
    for ([_]u16{ 2, 3, 4 }) |n| try std.testing.expectEqual(10_000_000, Standard.cellsBefore(&p, n));
    try std.testing.expectEqual(14_000_000, Standard.cellsBefore(&p, 5));
}
