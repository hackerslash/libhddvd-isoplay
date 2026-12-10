//! What the library needs from its host: a log sink, the user's settings, positional reads of
//! a disc image, and a lock that works across the host's threads.

const std = @import("std");
const builtin = @import("builtin");

pub const MSG_INFO: c_int = 0;
pub const MSG_ERR: c_int = 1;
pub const MSG_WARN: c_int = 2;
pub const MSG_DBG: c_int = 3;

pub const LogFn = *const fn (ctx: ?*anyopaque, level: c_int, msg: [*:0]const u8) callconv(.c) void;

/// Reads up to `len` bytes at `offset`; returns the count (short only at the end), or -1.
pub const ReadFn = *const fn (ctx: ?*anyopaque, offset: u64, buf: [*]u8, len: usize) callconv(.c) i64;

pub const Reader = struct {
    ctx: ?*anyopaque,
    read: ReadFn,
    size: u64,

    pub fn pread(r: Reader, offset: u64, buf: []u8) error{ReadFailed}!usize {
        var done: usize = 0;
        while (done < buf.len) {
            const n = r.read(r.ctx, offset + done, buf[done..].ptr, buf.len - done);
            if (n < 0) return error.ReadFailed;
            if (n == 0) break;
            done += @intCast(n);
        }
        return done;
    }
};

pub const Ctx = struct {
    log_fn: ?LogFn = null,
    log_ctx: ?*anyopaque = null,
    /// The Menu Language system parameter (ISO 639), empty: the playlist's default.
    menu_language: []const u8 = "",
    /// Lets Advanced Content reach the network and use a streaming buffer.
    trust_content: bool = false,
    /// KEYDB.cfg; null: libaacs's locations.
    keydb: ?[]const u8 = null,
    /// When the disc's scripts are aborted (see `hddvd_interrupt`); null: never.
    interrupt_at: ?*const std.atomic.Value(i64) = null,
};

extern "c" fn snprintf(buf: [*]u8, len: usize, fmt: [*:0]const u8, ...) c_int;

/// printf-style, like vlc_Log.
pub fn log(ctx: *const Ctx, level: c_int, src: std.builtin.SourceLocation, comptime fmt: [*:0]const u8, args: anytype) void {
    _ = src;
    const f = ctx.log_fn orelse return;
    var buf: [2048]u8 = undefined;
    _ = @call(.auto, snprintf, .{ &buf, buf.len, fmt } ++ args);
    f(ctx.log_ctx, level, @ptrCast(&buf));
}

pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub const Mutex = struct {
    m: std.Io.Mutex = .init,

    pub fn lock(x: *Mutex) void {
        x.m.lockUncancelable(io());
    }

    pub fn unlock(x: *Mutex) void {
        x.m.unlock(io());
    }
};

/// A local file with positional reads.
pub const File = struct {
    f: std.Io.File,
    size: u64,

    pub fn open(path: []const u8) error{OpenFailed}!File {
        const f = std.Io.Dir.cwd().openFile(io(), path, .{}) catch return error.OpenFailed;
        const st = f.stat(io()) catch {
            f.close(io());
            return error.OpenFailed;
        };
        if (st.kind != .file) {
            f.close(io());
            return error.OpenFailed;
        }
        return .{ .f = f, .size = st.size };
    }

    pub fn close(x: *File) void {
        x.f.close(io());
    }

    pub fn pread(x: *File, offset: u64, buf: []u8) error{ReadFailed}!usize {
        return x.f.readPositionalAll(io(), buf, offset) catch error.ReadFailed;
    }

    pub fn reader(x: *File) Reader {
        return .{ .ctx = x, .read = readCb, .size = x.size };
    }

    fn readCb(ctx: ?*anyopaque, offset: u64, buf: [*]u8, len: usize) callconv(.c) i64 {
        const x: *File = @ptrCast(@alignCast(ctx));
        return @intCast(x.pread(offset, buf[0..len]) catch return -1);
    }
};

/// Names in a local folder (free each and the slice with gpa).
pub fn listDir(gpa: std.mem.Allocator, path: []const u8) ![][]u8 {
    var d = try std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true });
    defer d.close(io());
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |n| gpa.free(n);
        out.deinit(gpa);
    }
    var it = d.iterate();
    while (try it.next(io())) |e| {
        const n = try gpa.dupe(u8, e.name);
        out.append(gpa, n) catch |err| {
            gpa.free(n);
            return err;
        };
    }
    return out.toOwnedSlice(gpa);
}

/// Monotonic microseconds.
pub fn nowUs() i64 {
    return std.Io.Clock.awake.now(io()).toMicroseconds();
}

pub fn sleepMs(ms: u32) void {
    io().sleep(.fromMilliseconds(ms), .awake) catch {};
}

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;

/// An environment variable (owned): from the process environment on Windows (UTF-16, so any user name
/// works), from the C library elsewhere.
pub fn env(name: []const u8) ?[]u8 {
    if (builtin.os.tag == .windows) {
        const e: std.process.Environ = .{ .block = .global };
        return e.getAlloc(std.heap.c_allocator, name) catch null;
    }
    var z: [64]u8 = undefined;
    const nz = std.fmt.bufPrintSentinel(&z, "{s}", .{name}, 0) catch return null;
    const v = getenv(nz.ptr) orelse return null;
    return std.heap.c_allocator.dupe(u8, std.mem.span(v)) catch null;
}
