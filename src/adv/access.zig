//! The Data Access Manager (HD DVD Vol. 1 §4.3.8) and the File Cache Manager's player side: reading URIs from
//! the disc, the File Cache, the persistent storage (kept on disk between sessions) and network servers (through VLC's own
//! access modules), the File Cache resources (resman.zig) and the archives multiplexed in the P-EVOB
//! (advpck.zig).

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("../sys.zig");
const vfs = @import("../vfs.zig");
const xpl = @import("xpl.zig");
const aca = @import("aca.zig");
const uri = @import("uri.zig");
const advpck = @import("advpck.zig");
const resman = @import("resman.zig");
const pstore = @import("pstore.zig");
const memfs = @import("memfs.zig");
const manifest = @import("manifest.zig");
const filecache = @import("filecache.zig");
const files_mod = @import("script/files.zig");

const gpa = std.heap.c_allocator;


const log = sys.log;

fn z(buf: []u8, s: []const u8) [*:0]const u8 {
    const n = @min(s.len, buf.len - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    return @ptrCast(buf.ptr);
}

pub const Access = struct {
    obj: *const sys.Ctx,
    fs: *vfs.Fs,
    store: pstore.Store,
    res: resman.Manager,
    collector: advpck.Collector,
    /// The system parameter Menu Language (VLC's --menu-language), else the playlist's default language.
    menu_language: []u8,
    /// Applications of the current title already checked (debug), and the Playlist Application.
    checked: std.DynamicBitSetUnmanaged = .{},
    /// Scratch for one title's application states, grown to its segment count (held under lock).
    apps_buf: []resman.App = &.{},
    checked_playlist: bool = false,
    /// Told of each resource that could not be loaded (the player tells the applications), on the demux thread.
    on_missing: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque, []const u8) void } = null,
    /// The demux thread updates the File Cache while the engine thread reads it.
    lock: sys.Mutex = .{},
    /// Files as the applications' scripts see them (Annex Z.3), over the File Cache, the store and the disc.
    files: files_mod.Files = undefined,
    trusted: bool = false,
    /// The Primary Video Set is being read from the disc: scripts cannot read disc files (Z.3).
    disc_busy: std.atomic.Value(bool) = .init(false),

    pub fn create(obj: *const sys.Ctx, fs: *vfs.Fs, disc: aca.DiscId) !*Access {
        const a = try gpa.create(Access);
        errdefer gpa.destroy(a);
        const lang = try gpa.dupe(u8, obj.menu_language);
        a.* = .{
            .obj = obj,
            .fs = fs,
            .store = try pstore.Store.init(gpa, aca.DiscId.guid(disc.provider_id), @bitCast(sys.nowUs())),
            .res = resman.Manager.init(gpa),
            .collector = .{ .gpa = gpa },
            .menu_language = lang,
            .trusted = obj.trust_content,
        };
        a.loadStore();
        a.res.keys = fs.keys;
        a.res.cache.now_ms = wallMs;
        a.files = .{
            .gpa = gpa,
            .temp = &a.res.cache.temp,
            .store = &a.store,
            .trusted = a.trusted,
            .backend = .{
                .ctx = a,
                .resource = filesResource,
                .disc_read = filesDiscRead,
                .disc_list = filesDiscList,
                .disc_stat = filesDiscStat,
                .lock = filesLock,
                .unlock = filesUnlock,
                .disc_busy = filesDiscBusy,
                .now_ms = filesNow,
                .cache_available = filesCacheAvailable,
                .resource_modified = filesResourceModified,
            },
        };
        return a;
    }

    // ---- the script API's files (files.zig's Backend; called with the lock held) -------------------------

    fn of(ctx: *anyopaque) *Access {
        return @ptrCast(@alignCast(ctx));
    }

    fn filesResource(ctx: *anyopaque, u: []const u8) ?[]const u8 {
        return of(ctx).res.lookup(u);
    }

    fn filesDiscRead(ctx: *anyopaque, g: std.mem.Allocator, path: []const u8) anyerror!?[]u8 {
        return of(ctx).fs.readFile(g, path);
    }

    /// The files (or the folders) of a disc folder: an entry that opens as a file is a file.
    fn filesDiscList(ctx: *anyopaque, g: std.mem.Allocator, path: []const u8, dirs: bool) anyerror![][]u8 {
        const a = of(ctx);
        const names = try a.fs.listDir(g, path);
        defer g.free(names);
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |n| g.free(n);
            out.deinit(g);
        }
        for (names, 0..) |n, i| {
            const keep = blk: {
                const full = std.fmt.allocPrint(gpa, "{s}/{s}", .{ path, n }) catch break :blk false;
                defer gpa.free(full);
                var f = a.fs.openFile(full) catch break :blk dirs;
                f.close();
                break :blk !dirs;
            };
            if (keep) {
                out.append(g, n) catch |err| {
                    for (names[i..]) |m| g.free(m);
                    return err;
                };
            } else g.free(n);
        }
        return out.toOwnedSlice(g);
    }

    fn filesDiscStat(ctx: *anyopaque, path: []const u8) ?files_mod.Stat {
        const a = of(ctx);
        if (a.fs.openFile(path)) |f| {
            var x = f;
            defer x.close();
            return .{ .dir = false, .size = x.size, .modified = 0 };
        } else |_| {}
        const names = a.fs.listDir(gpa, path) catch return null;
        vfs.freeNames(gpa, names);
        return .{ .dir = true, .size = 0, .modified = 0 };
    }

    fn filesLock(ctx: *anyopaque) void {
        of(ctx).lock.lock();
    }

    fn filesUnlock(ctx: *anyopaque) void {
        of(ctx).lock.unlock();
    }

    fn filesDiscBusy(ctx: *anyopaque) bool {
        return of(ctx).disc_busy.load(.monotonic);
    }

    fn filesNow(_: *anyopaque) i64 {
        return wallMs();
    }

    /// File dates are calendar dates (scripts read them as Date objects), not VLC's monotonic clock.
    fn wallMs() i64 {
        if (builtin.os.tag == .windows) {
            // 100 ns units since 1601.
            const t = std.os.windows.ntdll.RtlGetSystemTimePrecise();
            return @divTrunc(t, 10_000) - 11_644_473_600_000;
        }
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
        return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
    }

    fn filesResourceModified(ctx: *anyopaque, u: []const u8) ?i64 {
        return of(ctx).res.cache.storedAt(u);
    }

    fn filesCacheAvailable(ctx: *anyopaque) u64 {
        return of(ctx).res.cache.availableBlocks() * filecache.block_size;
    }

    pub fn destroy(a: *Access) void {
        a.saveStore();
        a.collector.deinit();
        a.res.deinit();
        a.store.deinit();
        a.checked.deinit(gpa);
        gpa.free(a.apps_buf);
        gpa.free(a.menu_language);
        gpa.destroy(a);
    }

    /// The Required device's contents, kept between discs and sessions: $HDDVD_STORAGE, else a file in the
    /// user's application data folder.
    fn storePath() ?[]u8 {
        if (sys.env("HDDVD_STORAGE")) |p| return p;
        const base, const rel = switch (builtin.os.tag) {
            .windows => .{ sys.env("APPDATA"), "\\libhddvd\\storage.bin" },
            .macos => .{ sys.env("HOME"), "/Library/Application Support/libhddvd/storage.bin" },
            else => if (sys.env("XDG_DATA_HOME")) |x| .{ @as(?[]u8, x), "/libhddvd/storage.bin" } else .{ sys.env("HOME"), "/.local/share/libhddvd/storage.bin" },
        };
        const b = base orelse return null;
        defer gpa.free(b);
        return std.mem.concat(gpa, u8, &.{ b, rel }) catch null;
    }

    fn loadStore(a: *Access) void {
        const path = storePath() orelse return;
        defer gpa.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io(), path, gpa, .limited(pstore.required_capacity + (16 << 20))) catch return;
        defer gpa.free(bytes);
        var path_buf: [512]u8 = undefined;
        const loaded = memfs.Fs.load(gpa, bytes) catch {
            log(a.obj, sys.MSG_WARN, @src(), "persistent storage %s is damaged; starting empty", .{z(&path_buf, path)});
            return;
        };
        const d = a.store.required();
        d.fs.deinit();
        d.fs = loaded;
        log(a.obj, sys.MSG_DBG, @src(), "persistent storage %s", .{z(&path_buf, path)});
    }

    /// Written to a temporary file then renamed, so a crash never leaves half a store.
    fn saveStore(a: *Access) void {
        const path = storePath() orelse return;
        defer gpa.free(path);
        const bytes = a.store.required().fs.save(gpa) catch return;
        defer gpa.free(bytes);
        const io = sys.io();
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(io, dir) catch {};
        const tmp = std.mem.concat(gpa, u8, &.{ path, ".tmp" }) catch return;
        defer gpa.free(tmp);
        cwd.writeFile(io, .{ .sub_path = tmp, .data = bytes }) catch |err| {
            log(a.obj, sys.MSG_WARN, @src(), "cannot save persistent storage (%s)", .{@errorName(err).ptr});
            return;
        };
        cwd.rename(tmp, cwd, path, io) catch |err| {
            log(a.obj, sys.MSG_WARN, @src(), "cannot save persistent storage (%s)", .{@errorName(err).ptr});
        };
    }

    pub fn source(a: *Access) resman.Source {
        return .{ .ctx = a, .fetch = fetchCb, .event = eventCb };
    }

    fn fetchCb(ctx: *anyopaque, u: []const u8) anyerror![]u8 {
        const a: *Access = @ptrCast(@alignCast(ctx));
        return a.fetch(u);
    }

    /// Reads a file from where its URI points (not from the File Cache's Resource Area).
    pub fn fetch(a: *Access, u: []const u8) ![]u8 {
        if (!uri.valid(u)) return error.BadUri;
        if (!uri.allowed(u, a.trusted)) return error.NotPermitted;
        const loc = uri.locate(u) orelse return error.UnsupportedUri;
        switch (loc.area) {
            .disc => {
                const path = try uri.percentDecode(gpa, loc.path);
                defer gpa.free(path);
                return (try a.fs.readFile(gpa, path)) orelse error.FileNotFound;
            },
            .filecache => {
                const path = try uri.percentDecode(gpa, std.mem.trimEnd(u8, loc.path, "/"));
                defer gpa.free(path);
                return gpa.dupe(u8, try a.res.cache.temp.read(path));
            },
            .required, .additional, .common_required, .common_additional => return gpa.dupe(u8, try a.store.read(u)),
            // ponytail: no network access yet (only trusted content reaches here); add a host fetch callback
            .network => return error.UnsupportedUri,
        }
    }

    fn eventCb(ctx: *anyopaque, e: resman.Event) void {
        const a: *Access = @ptrCast(@alignCast(ctx));
        var b: [1024]u8 = undefined;
        switch (e) {
            .loaded => |l| log(a.obj, sys.MSG_DBG, @src(), "File Cache: %s loaded (%u bytes%s)", .{
                z(&b, l.uri), @as(c_uint, @intCast(l.bytes)), if (l.pushed) " from the Advanced stream".ptr else "".ptr,
            }),
            .failed => |f| {
                log(a.obj, sys.MSG_ERR, @src(), "File Cache: cannot load %s (%s)", .{ z(&b, f.uri), @errorName(f.err).ptr });
                if (a.on_missing) |m| m.f(m.ctx, f.uri);
            },
            .unusable => |x| log(a.obj, sys.MSG_DBG, @src(), "File Cache: the multiplexed %s is encrypted; reading %s", .{
                z(b[0..256], x.name), z(b[256..], x.uri),
            }),
        }
    }

    /// Reads a file as an application does: from the File Cache's Resource Area under its original URI if it
    /// is there, else from the URI's own location (Annex Z.3). Archive members are only in the File Cache.
    /// Caller frees.
    pub fn read(a: *Access, u: []const u8) ![]u8 {
        if (!uri.allowed(u, a.trusted)) return error.NotPermitted;
        a.lock.lock();
        defer a.lock.unlock();
        if (a.res.lookup(u)) |d| return gpa.dupe(u8, d);
        if (uri.archiveMember(u) != null) return error.FileNotFound;
        const d = try a.fetch(u);
        defer gpa.free(d);
        return gpa.dupe(u8, aca.unwrap(d));
    }

    // ---- the player's hooks -------------------------------------------------------------------------------

    /// Startup (§4.3.22.2 step 5): the Data Cache is configured for this playlist.
    pub fn configure(a: *Access, pl: *const xpl.Playlist) void {
        a.lock.lock();
        defer a.lock.unlock();
        a.res.configure(pl);
        a.checked_playlist = false;
    }

    fn language(a: *const Access, pl: *const xpl.Playlist) []const u8 {
        return if (a.menu_language.len > 0) a.menu_language else pl.default_language;
    }

    /// A title starts (null: the FirstPlayTitle) at title time `t`.
    pub fn startTitle(a: *Access, pl: *const xpl.Playlist, title: *const xpl.Title, first_play: bool, t: u64) void {
        a.lock.lock();
        defer a.lock.unlock();
        a.collector.reset();
        a.res.setTitle(pl, title, first_play, a.language(pl)) catch {};
        a.checked.resize(gpa, title.apps.len, false) catch {};
        a.checked.unsetAll();
        a.updateLocked(pl, title, first_play, t, t > 0);
    }

    /// The timeline jumped within the title.
    pub fn jumped(a: *Access, pl: *const xpl.Playlist, title: *const xpl.Title, first_play: bool, t: u64) void {
        a.lock.lock();
        defer a.lock.unlock();
        a.collector.reset();
        a.updateLocked(pl, title, first_play, t, true);
    }

    /// The title time on screen moved on.
    pub fn update(a: *Access, pl: *const xpl.Playlist, title: *const xpl.Title, first_play: bool, t: u64, jump: bool) void {
        a.lock.lock();
        defer a.lock.unlock();
        a.updateLocked(pl, title, first_play, t, jump);
    }

    fn updateLocked(a: *Access, pl: *const xpl.Playlist, title: *const xpl.Title, first_play: bool, t: u64, jump: bool) void {
        if (a.apps_buf.len < title.apps.len) {
            const grown = gpa.alloc(resman.App, title.apps.len) catch {
                const apps = a.apps_buf;
                resman.defaultApps(title, t, apps);
                a.res.update(t, apps, jump, a.source());
                a.checkApps(pl, title, first_play, apps);
                return;
            };
            gpa.free(a.apps_buf);
            a.apps_buf = grown;
        }
        const apps = a.apps_buf[0..title.apps.len];
        resman.defaultApps(title, t, apps);
        a.res.update(t, apps, jump, a.source());
        a.checkApps(pl, title, first_play, apps);
    }

    /// A sector read from the P-EVOB: Advanced packs are collected into archives for the File Cache.
    pub fn sector(a: *Access, s: []const u8) void {
        a.lock.lock();
        defer a.lock.unlock();
        const file = (a.collector.feed(s) catch null) orelse return;
        log(a.obj, sys.MSG_DBG, @src(), "Advanced stream: %.*s complete (id %u, %u bytes)", .{
            @as(c_int, @intCast(file.name.len)), file.name.ptr, @as(c_uint, file.id), @as(c_uint, @intCast(file.data.len)),
        });
        a.res.pushed(file, a.source());
    }

    // ---- debug check: what each application needs resolves ------------------------------------------------

    fn checkApps(a: *Access, pl: *const xpl.Playlist, title: *const xpl.Title, first_play: bool, apps: []const resman.App) void {
        if (!first_play and !a.checked_playlist) if (resman.Manager.playlistApp(pl, a.language(pl))) |app| {
            a.checked_playlist = true;
            a.checkManifest(app.src, "Playlist Application");
        };
        for (title.apps, 0..) |app, i| {
            if (i >= apps.len or i >= a.checked.bit_length or a.checked.isSet(i)) continue;
            if (apps[i].state == .invalid) continue;
            a.checked.set(i);
            a.checkManifest(app.src, if (app.subtitle) "Advanced Subtitle" else "Application");
        }
    }

    /// Logs whether a manifest and everything it names can be read from the File Cache.
    fn checkManifest(a: *Access, src: []const u8, kind: [*:0]const u8) void {
        var b: [1024]u8 = undefined;
        const bytes = a.res.lookup(src) orelse {
            log(a.obj, sys.MSG_WARN, @src(), "%s %s: manifest not in the File Cache", .{ kind, z(&b, src) });
            return;
        };
        var m = manifest.parse(gpa, bytes, src) catch |err| {
            log(a.obj, sys.MSG_WARN, @src(), "%s %s: bad manifest (%s)", .{ kind, z(&b, src), @errorName(err).ptr });
            return;
        };
        defer m.deinit();
        var missing: u32 = 0;
        for (m.scripts) |s| missing += a.expect(s);
        if (m.markup) |s| missing += a.expect(s);
        for (m.resources) |s| if (a.res.cache.find(s) == null or !a.res.cache.find(s).?.loaded()) {
            log(a.obj, sys.MSG_WARN, @src(), "  resource %s not loaded", .{z(&b, s)});
            missing += 1;
        };
        log(a.obj, sys.MSG_DBG, @src(), "%s %s: %u scripts, %s markup, %u resources, %u missing", .{
            kind,                                   z(&b, src),
            @as(c_uint, @intCast(m.scripts.len)),   if (m.markup != null) "a".ptr else "no".ptr,
            @as(c_uint, @intCast(m.resources.len)), missing,
        });
    }

    fn expect(a: *Access, u: []const u8) u32 {
        if (a.res.lookup(u) != null) return 0;
        var b: [1024]u8 = undefined;
        log(a.obj, sys.MSG_WARN, @src(), "  %s not in the File Cache", .{z(&b, u)});
        return 1;
    }
};
