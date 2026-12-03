//! Encrypting / decrypting files and directory trees on disk.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const container = @import("container.zig");
const ui_mod = @import("ui.zig");
const Ui = ui_mod.Ui;

pub const extension = ".sex";

pub const Mode = enum {
    encrypt,
    decrypt,

    pub fn verb(m: Mode) []const u8 {
        return switch (m) {
            .encrypt => "Encrypting",
            .decrypt => "Decrypting",
        };
    }
    pub fn past(m: Mode) []const u8 {
        return switch (m) {
            .encrypt => "Encrypted",
            .decrypt => "Decrypted",
        };
    }
};

/// Holds the password for one run and the keys derived from it. Argon2id
/// runs once per distinct salt, so a folder of 1000 files costs one
/// derivation, not 1000.
pub const Keyring = struct {
    gpa: Allocator,
    io: Io,
    password: []const u8,
    kdf: container.KdfParams = .default,
    /// Salt shared by every file encrypted during this run.
    run_salt: ?[container.salt_len]u8 = null,
    cache: std.ArrayList(Entry) = .empty,
    legacy: ?container.Key = null,

    const Entry = struct {
        salt: [container.salt_len]u8,
        kdf: container.KdfParams,
        key: container.Key,
    };

    pub fn deinit(k: *Keyring) void {
        for (k.cache.items) |*e| std.crypto.secureZero(u8, &e.key);
        k.cache.deinit(k.gpa);
        if (k.legacy) |*l| std.crypto.secureZero(u8, l);
    }

    pub fn master(k: *Keyring, salt: [container.salt_len]u8, kdf: container.KdfParams) !container.Key {
        for (k.cache.items) |e| {
            if (std.mem.eql(u8, &e.salt, &salt) and std.meta.eql(e.kdf, kdf)) return e.key;
        }
        var key: container.Key = undefined;
        try std.crypto.pwhash.argon2.kdf(k.gpa, &key, k.password, &salt, .{
            .t = kdf.t,
            .m = kdf.m_kib,
            .p = @intCast(kdf.p),
        }, .argon2id, k.io);
        try k.cache.append(k.gpa, .{ .salt = salt, .kdf = kdf, .key = key });
        return key;
    }

    pub fn legacyKey(k: *Keyring) container.Key {
        if (k.legacy == null) k.legacy = container.legacyKey(k.password);
        return k.legacy.?;
    }

    /// Fresh header for a new file: shared run salt, per-file salt and nonce.
    pub fn newHeader(k: *Keyring) !container.Header {
        if (k.run_salt == null) {
            var s: [container.salt_len]u8 = undefined;
            try k.io.randomSecure(&s);
            k.run_salt = s;
        }
        var h: container.Header = .{
            .kdf = k.kdf,
            .chunk_size = container.default_chunk_size,
            .kdf_salt = k.run_salt.?,
            .file_salt = undefined,
            .nonce_prefix = undefined,
        };
        try k.io.randomSecure(&h.file_salt);
        try k.io.randomSecure(&h.nonce_prefix);
        return h;
    }
};

pub const Options = struct {
    delete_source: bool = false,
    overwrite: bool = false,
    /// Ask before overwriting when not `overwrite` (needs a terminal).
    ask_overwrite: bool = false,
};

pub const Stats = struct {
    ok: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    bytes: u64 = 0,
    legacy: usize = 0,
};

pub const Ctx = struct {
    gpa: Allocator,
    io: Io,
    ui: *Ui,
    keys: *Keyring,
    opts: Options,
    stats: Stats = .{},
    /// Reused across files.
    scratch: []u8,
    rbuf: []u8,
    wbuf: []u8,

    pub fn init(gpa: Allocator, io: Io, u: *Ui, keys: *Keyring, opts: Options) !Ctx {
        const scratch = try gpa.alloc(u8, @max(container.scratchLen(container.max_chunk_size), container.legacy_scratch_len));
        errdefer gpa.free(scratch);
        const rbuf = try gpa.alloc(u8, 256 * 1024);
        errdefer gpa.free(rbuf);
        const wbuf = try gpa.alloc(u8, 256 * 1024);
        return .{ .gpa = gpa, .io = io, .ui = u, .keys = keys, .opts = opts, .scratch = scratch, .rbuf = rbuf, .wbuf = wbuf };
    }

    pub fn deinit(c: *Ctx) void {
        std.crypto.secureZero(u8, c.scratch);
        c.gpa.free(c.scratch);
        c.gpa.free(c.rbuf);
        c.gpa.free(c.wbuf);
    }
};

pub fn hasExtension(name: []const u8) bool {
    return name.len > extension.len and std.ascii.endsWithIgnoreCase(name, extension);
}

/// Output path for `path`: appends or strips `.sex`. Null when a file to
/// decrypt does not end with `.sex`.
pub fn outputPath(buf: []u8, path: []const u8, mode: Mode) ?[]const u8 {
    return switch (mode) {
        .encrypt => std.fmt.bufPrint(buf, "{s}" ++ extension, .{path}) catch null,
        .decrypt => if (hasExtension(std.fs.path.basename(path))) path[0 .. path.len - extension.len] else null,
    };
}

/// Human description of the errors a user can actually hit.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.AuthenticationFailed => "wrong password, or the file is damaged",
        error.Truncated => "not a valid .sex file (bad length)",
        error.NotSecFile => "not a .sex file",
        error.UnsupportedVersion => "made by a newer version of SecFiles",
        error.CorruptHeader => "the file header is damaged",
        error.TooLarge => "file too large",
        error.FileNotFound => "no such file or directory",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.PathAlreadyExists => "the output file already exists",
        error.IsDir => "is a directory",
        error.NoSpaceLeft => "no space left on device",
        error.ReadOnlyFileSystem => "read-only file system",
        error.OutOfMemory => "out of memory",
        error.FileBusy => "the file is in use by another program",
        error.NameTooLong => "path too long",
        error.EntropyUnavailable => "the system random generator is unavailable",
        error.EndOfInput => "no input (stdin was closed)",
        else => @errorName(err),
    };
}

const ProgressState = struct {
    ui: *Ui,
    verb: []const u8,
    name: []const u8,
    total: u64,
    last_pct: u64 = 101,

    fn cb(ctx: *anyopaque, done: u64) void {
        const s: *ProgressState = @ptrCast(@alignCast(ctx));
        const pct = if (s.total == 0) 100 else done * 100 / s.total;
        if (pct == s.last_pct) return;
        s.last_pct = pct;
        s.ui.progress(s.verb, s.name, done, s.total);
    }
};

/// Files below this size finish too fast for a progress line to be useful.
const progress_threshold = 16 * 1024 * 1024;

/// Encrypts or decrypts one file. `path` is relative to `dir`; `shown` is
/// what the user sees. Errors are reported and counted, not returned.
pub fn processFile(c: *Ctx, dir: Dir, path: []const u8, shown: []const u8, mode: Mode) void {
    processFileInner(c, dir, path, shown, mode) catch |err| {
        c.stats.failed += 1;
        c.ui.errorLine("{s}: {s}", .{ shown, describe(err) });
    };
}

fn processFileInner(c: *Ctx, dir: Dir, path: []const u8, shown: []const u8, mode: Mode) !void {
    const io = c.io;
    var out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out_path = outputPath(&out_buf, path, mode) orelse return error.NotSecFile;
    const out_name = std.fs.path.basename(out_path);

    var overwrite = c.opts.overwrite;
    if (!overwrite) {
        if (dir.statFile(io, out_path, .{})) |_| {
            var q: [512]u8 = undefined;
            const question = std.fmt.bufPrint(&q, "{s} already exists. Overwrite?", .{out_name}) catch "Output exists. Overwrite?";
            if (c.opts.ask_overwrite and c.ui.confirm(question, false)) {
                overwrite = true;
            } else {
                c.stats.skipped += 1;
                c.ui.status(.warn, "Skipped", "{s} (output already exists, use --force)", .{shown});
                return;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        }
    }

    const src = try dir.openFile(io, path, .{});
    defer src.close(io);
    const size = try src.length(io);

    var reader = src.reader(io, c.rbuf);
    var af = try dir.createFileAtomic(io, out_path, .{ .replace = overwrite });
    defer af.deinit(io);
    var writer = af.file.writer(io, c.wbuf);

    var ps: ProgressState = .{ .ui = c.ui, .verb = mode.verb(), .name = shown, .total = size };
    const progress: ?container.Progress = if (size >= progress_threshold and c.ui.out_tty)
        .{ .context = &ps, .callback = ProgressState.cb }
    else
        null;

    // The timer starts once the key is known: Argon2id runs once per batch
    // and would otherwise be billed to the first file.
    var start = Io.Timestamp.now(io, .awake);
    var legacy = false;
    switch (mode) {
        .encrypt => {
            const header = try c.keys.newHeader();
            const master = try c.keys.master(header.kdf_salt, header.kdf);
            start = Io.Timestamp.now(io, .awake);
            try container.encrypt(&reader.interface, &writer.interface, header, master, c.scratch, progress);
        },
        .decrypt => {
            const prefix = reader.interface.peek(container.magic.len) catch |e| switch (e) {
                error.EndOfStream => return error.Truncated,
                else => |x| return x,
            };
            switch (container.detect(prefix)) {
                .v2 => {
                    const header = try container.readHeader(&reader.interface);
                    const master = try c.keys.master(header.kdf_salt, header.kdf);
                    start = Io.Timestamp.now(io, .awake);
                    try container.decrypt(&reader.interface, &writer.interface, header, master, c.scratch, progress);
                },
                .legacy => {
                    legacy = true;
                    try container.decryptLegacy(&reader.interface, &writer.interface, size, c.keys.legacyKey(), c.scratch, progress);
                },
            }
        },
    }
    try writer.interface.flush();
    if (overwrite) try af.replace(io) else try af.link(io);
    const elapsed = start.durationTo(Io.Timestamp.now(io, .awake));

    c.stats.ok += 1;
    c.stats.bytes += size;
    if (legacy) c.stats.legacy += 1;

    var sb: [32]u8 = undefined;
    var tb: [32]u8 = undefined;
    c.ui.status(.ok, mode.past(), "{s} -> {s}", .{ shown, out_name });
    c.ui.detail("{s} in {s}{s}", .{
        ui_mod.formatSize(&sb, size),
        ui_mod.formatDuration(&tb, elapsed.nanoseconds),
        if (legacy) ", legacy format" else "",
    });

    if (c.opts.delete_source) {
        try dir.deleteFile(io, path);
        c.ui.detail("removed {s}", .{std.fs.path.basename(path)});
    }
}

pub const Scan = struct {
    /// Paths relative to the scanned directory, owned by the arena.
    files: std.ArrayList([]const u8) = .empty,
    bytes: u64 = 0,
    plain: usize = 0,
    sealed: usize = 0,
};

/// Lists the files under `dir` that `mode` applies to (none when `mode` is
/// null: only counts them). Symbolic links are not followed.
pub fn scan(arena: Allocator, io: Io, dir: Dir, mode: ?Mode) !Scan {
    var s: Scan = .{};
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const is_sealed = hasExtension(entry.basename);
        if (is_sealed) s.sealed += 1 else s.plain += 1;
        const wanted = if (mode) |m| switch (m) {
            .encrypt => !is_sealed,
            .decrypt => is_sealed,
        } else false;
        if (!wanted) continue;
        const st = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        s.bytes += st.size;
        try s.files.append(arena, try arena.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, s.files.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return s;
}

/// Processes every file of a previous `scan`.
pub fn processTree(c: *Ctx, dir: Dir, root_shown: []const u8, files: []const []const u8, mode: Mode) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for (files) |rel| {
        const shown = std.fmt.bufPrint(&buf, "{s}{c}{s}", .{ std.mem.trimEnd(u8, root_shown, "/\\"), std.fs.path.sep, rel }) catch rel;
        processFile(c, dir, rel, shown, mode);
    }
}

test outputPath {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a.txt.sex", outputPath(&b, "a.txt", .encrypt).?);
    try std.testing.expectEqualStrings("a.txt", outputPath(&b, "a.txt.sex", .decrypt).?);
    try std.testing.expectEqualStrings("a.sex.txt", outputPath(&b, "a.sex.txt.SEX", .decrypt).?);
    try std.testing.expect(outputPath(&b, "a.txt", .decrypt) == null);
    try std.testing.expect(outputPath(&b, "dir/.sex", .decrypt) == null);
}
