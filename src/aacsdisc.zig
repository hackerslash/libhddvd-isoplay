//! The AACS keys of a disc (the disc-side half of aacs.zig): the AACS folder (found by content: the first
//! root folder holding MKBROM.AACS, the *_BAK mirrors behind) and its title key files. Keys come from
//! KEYDB.cfg or the libaacs cache, and go to `vfs.Fs.setKeys`, which decrypts from then on.
//!
//! A disc without an AACS folder, or a decrypted copy that kept one, plays as it is. An encrypted disc
//! whose keys cannot be found is reported to the user (`report`), and does not open.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const vfs = @import("vfs.zig");
const aacs = @import("aacs.zig");

const gpa = std.heap.c_allocator;

const log = sys.log;

/// Where the README explains how to play encrypted discs.
const help_url = "https://github.com/hackerslash/libhddvd-isoplay#encrypted-discs";

/// Why an encrypted disc has no keys.
pub const Missing = union(enum) {
    /// No KEYDB.cfg was found; the disc ID of its first title key file, if it has one.
    no_keydb: ?[20]u8,
    /// The KEYDB.cfg set in the preferences (--hddvd-keydb) cannot be read.
    unreadable_keydb,
    /// The database has no entry for the disc (its first title key file's disc ID).
    unknown_disc: [20]u8,
    /// The database's VUK for the disc does not open its title key file.
    wrong_key: [20]u8,
};

pub const Result = union(enum) {
    /// Nothing to decrypt: no AACS folder, or a copy whose content is already decrypted.
    none,
    /// The disc's keys (`gpa.create`d), for `vfs.Fs.setKeys`.
    keys: *aacs.Keys,
    /// The disc is encrypted and cannot be played.
    missing: Missing,
};

/// Probes the disc (read as stored: call it before `setKeys`).
pub fn load(obj: *const sys.Ctx, fs: *vfs.Fs) Result {
    const dir = findDir(fs) orelse return .none;
    defer gpa.free(dir);

    const names = fs.listDir(gpa, dir) catch return .none;
    defer vfs.freeNames(gpa, names);

    const db = loadDbText(obj);
    const text = switch (db) {
        .text => |t| t,
        else => null,
    };
    defer if (text) |t| gpa.free(t);

    var keys: aacs.Keys = .{};
    const cache_dir = cacheDirectory();
    defer if (cache_dir) |dir_path| gpa.free(dir_path);
    const reference_vuk = firstPlaylistVuk(fs, dir, names, text orelse "", cache_dir);
    var missing: ?Missing = switch (db) {
        .text => null,
        .none => .{ .no_keydb = null },
        .unreadable => .unreadable_keydb,
    };
    for (names) |name| {
        if (!std.ascii.startsWithIgnoreCase(name, "VTKF") or !std.ascii.endsWithIgnoreCase(name, ".AACS")) continue;
        const rel = std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name }) catch continue;
        defer gpa.free(rel);
        const bytes = (fs.readFile(gpa, rel) catch null) orelse continue;
        defer gpa.free(bytes);
        if (bytes.len != aacs.tkf_len) continue;
        const tkf_bytes: *const [aacs.tkf_len]u8 = bytes[0..aacs.tkf_len];

        const id = aacs.discId(bytes);
        const db_keys = aacs.findDbKeys(text orelse "", id);
        const tkf = resolveTitleKeys(tkf_bytes, db_keys, cache_dir, id, reference_vuk) orelse {
            if (db_keys.vuk != null or (db_keys.media_key != null and db_keys.volume_id != null)) {
                missing = .{ .wrong_key = id };
            } else if (missing == null) {
                missing = .{ .unknown_disc = id };
            } else if (missing.? == .no_keydb and missing.?.no_keydb == null) {
                missing = .{ .no_keydb = id };
            }
            continue;
        };
        _ = keys.add(tkf, std.mem.sliceTo(tkf_bytes[0x10..][0..12], 0));
    }

    if (keys.n > 0) {
        log(obj, sys.MSG_INFO, @src(), "AACS: %u title key file(s) known", .{@as(c_uint, @intCast(keys.n))});
        const k = gpa.create(aacs.Keys) catch return .{ .missing = .{ .no_keydb = null } };
        k.* = keys;
        return .{ .keys = k };
    }
    if (!contentEncrypted(fs)) {
        log(obj, sys.MSG_DBG, @src(), "AACS: the content is not encrypted (a decrypted copy)", .{});
        return .none;
    }
    return .{ .missing = missing orelse .{ .no_keydb = null } };
}

fn firstPlaylistVuk(fs: *vfs.Fs, dir: []const u8, names: []const []const u8, db_text: []const u8, cache_dir: ?[]const u8) ?[16]u8 {
    // libaacs caches the VUK under VTKF000.AACS's ID, even on a disc with multiple playlists.
    for (names) |name| {
        if (!std.ascii.eqlIgnoreCase(name, "VTKF000.AACS")) continue;
        const rel = std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name }) catch return null;
        defer gpa.free(rel);
        const bytes = (fs.readFile(gpa, rel) catch null) orelse return null;
        defer gpa.free(bytes);
        if (bytes.len != aacs.tkf_len) return null;
        const id = aacs.discId(bytes);
        const entry = authenticatedKeys(bytes[0..aacs.tkf_len], aacs.findDbKeys(db_text, id), cache_dir, id) orelse return null;
        return entry.vuk;
    }
    return null;
}

const AuthenticatedKeys = struct { vuk: [16]u8, keys: aacs.Tkf };

fn authenticatedKeys(tkf: *const [aacs.tkf_len]u8, db: aacs.DbKeys, cache_dir: ?[]const u8, id: [20]u8) ?AuthenticatedKeys {
    if (!std.mem.eql(u8, tkf[0..12], "DVD_HD_V_TKF")) return null;
    if (db.vuk) |vuk| {
        if (aacs.parseTkf(tkf, vuk)) |keys| return .{ .vuk = vuk, .keys = keys } else |_| {}
    }
    if (cachedKey(cache_dir, "vuk", id)) |vuk| {
        if (aacs.parseTkf(tkf, vuk)) |keys| return .{ .vuk = vuk, .keys = keys } else |_| {}
    }
    const media_keys = [_]?[16]u8{ db.media_key, cachedKey(cache_dir, "mk", id) };
    const volume_ids = [_]?[16]u8{ db.volume_id, cachedKey(cache_dir, "vid", id) };
    for (media_keys) |candidate_key| {
        const media_key = candidate_key orelse continue;
        for (volume_ids) |candidate_id| {
            const volume_id = candidate_id orelse continue;
            const vuk = aacs.aesG(media_key, volume_id);
            if (aacs.parseTkf(tkf, vuk)) |keys| return .{ .vuk = vuk, .keys = keys } else |_| {}
        }
    }
    return null;
}

fn resolveTitleKeys(tkf: *const [aacs.tkf_len]u8, db: aacs.DbKeys, cache_dir: ?[]const u8, id: [20]u8, reference_vuk: ?[16]u8) ?aacs.Tkf {
    if (!std.mem.eql(u8, tkf[0..12], "DVD_HD_V_TKF")) return null;
    if (authenticatedKeys(tkf, db, cache_dir, id)) |entry| return entry.keys;
    if (reference_vuk) |vuk| {
        if (aacs.parseTkf(tkf, vuk)) |keys| return keys else |_| {}
    }
    return if (db.title_keys.used != 0) db.title_keys else null;
}

fn cacheDirectory() ?[]u8 {
    if (sys.env("AACS_NO_CACHE")) |value| {
        gpa.free(value);
        return null;
    }
    if (builtin.os.tag == .windows) return sys.env("APPDATA");
    if (builtin.os.tag != .macos) {
        if (sys.env("XDG_CACHE_HOME")) |path| {
            if (path.len != 0) return path;
            gpa.free(path);
        }
    }
    const home = sys.env("HOME") orelse return null;
    defer gpa.free(home);
    const suffix = if (builtin.os.tag == .macos) "/Library/Caches" else "/.cache";
    return std.fmt.allocPrint(gpa, "{s}{s}", .{ home, suffix }) catch null;
}

fn cachedKey(cache_dir: ?[]const u8, key_type: []const u8, id: [20]u8) ?[16]u8 {
    const hex = std.fmt.bytesToHex(id, .lower);
    const path = std.fs.path.join(gpa, &.{ cache_dir orelse return null, "aacs", key_type, &hex }) catch return null;
    defer gpa.free(path);
    const text = readPath(path, 64) orelse return null;
    defer gpa.free(text);
    return aacs.hexKey(std.mem.trim(u8, text, " \t\r\n"));
}

/// The AACS folder: the first root folder holding MKBROM.AACS, preferring those not named *_BAK.
fn findDir(fs: *vfs.Fs) ?[]u8 {
    const dirs = fs.listDir(gpa, "") catch return null;
    defer vfs.freeNames(gpa, dirs);
    for ([2]bool{ true, false }) |skip_bak| {
        for (dirs) |name| {
            if (skip_bak and std.ascii.endsWithIgnoreCase(name, "_BAK")) continue;
            const rel = std.fmt.allocPrint(gpa, "{s}/MKBROM.AACS", .{name}) catch return null;
            defer gpa.free(rel);
            if (fs.exists(rel)) return gpa.dupe(u8, name) catch null;
        }
    }
    return null;
}

/// Whether the disc's content is still encrypted: an Advanced Content playlist still wrapped, or
/// scrambled packs at the start of the first EVOBs (a decrypted copy keeps the AACS folder, but clears
/// both).
fn contentEncrypted(fs: *vfs.Fs) bool {
    if (fs.listDir(gpa, "ADV_OBJ")) |names| {
        defer vfs.freeNames(gpa, names);
        for (names) |name| {
            if (!std.ascii.endsWithIgnoreCase(name, ".XPL")) continue;
            const rel = std.fmt.allocPrint(gpa, "ADV_OBJ/{s}", .{name}) catch continue;
            defer gpa.free(rel);
            const d = (fs.readFile(gpa, rel) catch null) orelse continue;
            defer gpa.free(d);
            if (aacs.fileEncrypted(d)) return true;
        }
    } else |_| {}

    const names = fs.listDir(gpa, "HVDVD_TS") catch return false;
    defer vfs.freeNames(gpa, names);
    var evobs: usize = 0;
    for (names) |name| {
        if (!std.ascii.endsWithIgnoreCase(name, ".EVO")) continue;
        if (evobs == 4) break;
        evobs += 1;
        const rel = std.fmt.allocPrint(gpa, "HVDVD_TS/{s}", .{name}) catch continue;
        defer gpa.free(rel);
        var f = fs.openFile(rel) catch continue;
        defer f.close();
        var pack: [aacs.pack_len]u8 = undefined;
        for (0..512) |k| {
            if ((f.pread(k * aacs.pack_len, &pack) catch break) != pack.len) break;
            if (aacs.classifyPack(&pack) == .scrambled) return true;
        }
    }
    return false;
}

/// Tells the user why an encrypted disc cannot play (a VLC error dialog, and the log).
pub fn report(obj: *const sys.Ctx, why: Missing) void {
    var buf: [1024]u8 = undefined;
    var hex: [40]u8 = undefined;
    const text = switch (why) {
        .no_keydb => |id| std.fmt.bufPrintSentinel(&buf,
            \\This HD DVD is encrypted (AACS). Playing it needs a key database, KEYDB.cfg, with the disc's key, and none was found{s}{s}{s}.
            \\
            \\Put KEYDB.cfg in {s}, or set its path in the player's settings.
            \\
            \\See {s}
        , .{
            if (id != null) " (disc ID " else "",
            if (id) |d| idHex(&hex, &d) else "",
            if (id != null) ")" else "",
            default_hint,
            help_url,
        }, 0),
        .unreadable_keydb => std.fmt.bufPrintSentinel(&buf,
            \\This HD DVD is encrypted (AACS). Playing it needs a key database, KEYDB.cfg, with the disc's key, and the one set in the settings cannot be read.
            \\
            \\Check its path.
            \\
            \\See {s}
        , .{help_url}, 0),
        .unknown_disc => |id| std.fmt.bufPrintSentinel(&buf,
            \\This HD DVD is encrypted (AACS), and the key database has no key for it (disc ID {s}).
            \\
            \\Add the disc's entry to KEYDB.cfg.
            \\
            \\See {s}
        , .{ idHex(&hex, &id), help_url }, 0),
        .wrong_key => |id| std.fmt.bufPrintSentinel(&buf,
            \\This HD DVD is encrypted (AACS), and the key database's key for it is wrong (disc ID {s}).
            \\
            \\Correct the disc's entry in KEYDB.cfg.
            \\
            \\See {s}
        , .{ idHex(&hex, &id), help_url }, 0),
    } catch return;
    log(obj, sys.MSG_ERR, @src(), "%s", .{text.ptr});
}

fn idHex(buf: *[40]u8, id: *const [20]u8) []const u8 {
    const hex = "0123456789ABCDEF";
    for (id, 0..) |b, i| {
        buf[i * 2] = hex[b >> 4];
        buf[i * 2 + 1] = hex[b & 15];
    }
    return buf;
}

// ---- the key database ---------------------------------------------------------------------------------------

/// Where libaacs looks for KEYDB.cfg: its configuration folder under an environment variable.
const default_paths: []const struct { env: []const u8, rel: []const u8 } = switch (builtin.os.tag) {
    .windows => &.{.{ .env = "APPDATA", .rel = "\\aacs\\KEYDB.cfg" }},
    .macos => &.{
        .{ .env = "AACS_HOME", .rel = "/aacs/KEYDB.cfg" },
        .{ .env = "HOME", .rel = "/Library/Preferences/aacs/KEYDB.cfg" },
        .{ .env = "HOME", .rel = "/.config/aacs/KEYDB.cfg" },
    },
    else => &.{
        .{ .env = "AACS_HOME", .rel = "/aacs/KEYDB.cfg" },
        .{ .env = "XDG_CONFIG_HOME", .rel = "/aacs/KEYDB.cfg" },
        .{ .env = "HOME", .rel = "/.config/aacs/KEYDB.cfg" },
    },
};

/// The same, for the user.
const default_hint = switch (builtin.os.tag) {
    .windows => "%APPDATA%\\aacs\\",
    .macos => "~/Library/Preferences/aacs/ or ~/.config/aacs/",
    else => "~/.config/aacs/",
};

const DbText = union(enum) { text: []u8, none, unreadable };

/// The KEYDB.cfg text (owned): --hddvd-keydb=<file> if set, else the first of libaacs's locations that
/// exists.
fn loadDbText(obj: *const sys.Ctx) DbText {
    if (obj.keydb) |s| {
        if (readPath(s, 64 << 20)) |t| {
            log(obj, sys.MSG_DBG, @src(), "AACS: key database %.*s", .{ @as(c_int, @intCast(s.len)), s.ptr });
            return .{ .text = t };
        }
        log(obj, sys.MSG_DBG, @src(), "AACS: cannot read the key database %.*s", .{ @as(c_int, @intCast(s.len)), s.ptr });
        return .unreadable;
    }
    for (default_paths) |d| {
        const base = sys.env(d.env) orelse continue;
        defer gpa.free(base);
        if (base.len == 0) continue;
        const path = std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ base, d.rel }, 0) catch return .none;
        defer gpa.free(path);
        if (readPath(path, 64 << 20)) |t| {
            log(obj, sys.MSG_DBG, @src(), "AACS: key database %s", .{path.ptr});
            return .{ .text = t };
        }
    }
    log(obj, sys.MSG_DBG, @src(), "AACS: no key database", .{});
    return .none;
}

/// Reads a local file straight from the OS. Not through VLC: a stream would run VLC's stream filters and
/// playlist probes over it. Zig's own file API uses no C runtime, so nothing crosses VLC's on Windows.
fn readPath(path: []const u8, limit: usize) ?[]u8 {
    var t: std.Io.Threaded = .init_single_threaded;
    return std.Io.Dir.cwd().readFileAlloc(t.io(), path, gpa, .limited(limit)) catch null;
}

test "HD DVD resolves cached VUKs, media key and volume ID pairs, and direct title keys" {
    const media_key: [16]u8 = @splat(0x12);
    const volume_id: [16]u8 = @splat(0x34);
    const title_key: [16]u8 = @splat(0x56);
    const vuk = aacs.aesG(media_key, volume_id);
    var tkf: [aacs.tkf_len]u8 = @splat(0);
    @memcpy(tkf[0..12], "DVD_HD_V_TKF");
    tkf[0x80] = 0x80;
    std.crypto.core.aes.Aes128.initEnc(vuk).encrypt(tkf[0x84..0x94], &title_key);
    std.crypto.auth.cmac.CmacAes128.create(tkf[0x9a0..][0..16], tkf[0..0x9a0], &vuk);
    const id = aacs.discId(&tkf);

    const derived = resolveTitleKeys(&tkf, .{ .media_key = media_key, .volume_id = volume_id }, null, id, null).?;
    try std.testing.expectEqual(title_key, derived.kt(1).?);
    const reused = resolveTitleKeys(&tkf, .{}, null, id, vuk).?;
    try std.testing.expectEqual(title_key, reused.kt(1).?);
    try std.testing.expect(resolveTitleKeys(&tkf, .{}, null, id, @splat(0)) == null);

    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const cache = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &dir.sub_path });
    defer gpa.free(cache);
    try dir.dir.createDirPath(std.testing.io, "aacs/vuk");
    const filename = std.fmt.bytesToHex(id, .lower);
    const path = try std.fs.path.join(gpa, &.{ "aacs", "vuk", &filename });
    defer gpa.free(path);
    const vuk_hex = std.fmt.bytesToHex(vuk, .lower);
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = &vuk_hex });
    const cached = resolveTitleKeys(&tkf, .{ .vuk = @splat(0) }, cache, id, null).?;
    try std.testing.expectEqual(title_key, cached.kt(1).?);

    try dir.dir.deleteFile(std.testing.io, path);
    try dir.dir.createDirPath(std.testing.io, "aacs/vid");
    const vid_path = try std.fs.path.join(gpa, &.{ "aacs", "vid", &filename });
    defer gpa.free(vid_path);
    const vid_hex = std.fmt.bytesToHex(volume_id, .lower);
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = vid_path, .data = &vid_hex });
    const mixed = resolveTitleKeys(&tkf, .{ .media_key = media_key, .volume_id = @splat(0) }, cache, id, null).?;
    try std.testing.expectEqual(title_key, mixed.kt(1).?);

    var db: aacs.DbKeys = .{};
    db.title_keys.slots[3] = title_key;
    db.title_keys.used = 1;
    const direct = resolveTitleKeys(&tkf, db, null, id, null).?;
    try std.testing.expectEqual(title_key, direct.kt(3).?);
    try std.testing.expectEqual(@as(u16, 1), direct.used);
}
