//! User settings, kept in a small `key = value` file:
//!
//!   Windows  %APPDATA%\SecFiles\config
//!   macOS    ~/Library/Application Support/SecFiles/config
//!   others   $XDG_CONFIG_HOME/secfiles/config  (default ~/.config/secfiles/config)
//!
//! SECFILES_CONFIG overrides the location. Lines starting with `#` are
//! comments. A bad line is reported and ignored, never fatal: settings must
//! not stop anyone from decrypting their files. Command-line options always
//! take precedence over the file.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

pub const Choice = enum { ask, always, never };
pub const ColorChoice = enum { auto, always, never };

pub const Settings = struct {
    delete: Choice = .ask,
    overwrite: Choice = .ask,
    confirm_folders: bool = true,
    color: ColorChoice = .auto,
};

pub const Doc = struct { name: []const u8, values: []const u8, help: []const u8 };

/// One entry per field of `Settings`, in the same order.
pub const docs = [_]Doc{
    .{ .name = "delete", .values = "ask | always | never", .help = "delete each source file once it has been processed" },
    .{ .name = "overwrite", .values = "ask | always | never", .help = "replace an output file that already exists" },
    .{ .name = "confirm_folders", .values = "true | false", .help = "show what a folder holds and ask before processing it" },
    .{ .name = "color", .values = "auto | always | never", .help = "colored output (NO_COLOR still wins)" },
};

const info = @typeInfo(Settings).@"struct";

comptime {
    if (info.field_names.len != docs.len) @compileError("config.docs is out of sync with Settings");
    for (info.field_names, docs) |name, d| {
        if (!std.mem.eql(u8, name, d.name)) @compileError("config.docs is out of sync with Settings");
    }
}

pub const max_file_size = 64 * 1024;

/// Where the file lives, or null when the environment does not say.
pub fn path(arena: Allocator, env: *const std.process.Environ.Map) Allocator.Error!?[]const u8 {
    if (nonEmpty(env, "SECFILES_CONFIG")) |p| return p;
    switch (builtin.os.tag) {
        .windows => {
            const appdata = nonEmpty(env, "APPDATA") orelse return null;
            return try std.fmt.allocPrint(arena, "{s}\\SecFiles\\config", .{std.mem.trimEnd(u8, appdata, "\\")});
        },
        .macos => {
            const home = nonEmpty(env, "HOME") orelse return null;
            return try std.fmt.allocPrint(arena, "{s}/Library/Application Support/SecFiles/config", .{home});
        },
        else => {
            if (nonEmpty(env, "XDG_CONFIG_HOME")) |x| {
                // The XDG spec says to ignore relative paths.
                if (std.fs.path.isAbsolute(x)) return try std.fmt.allocPrint(arena, "{s}/secfiles/config", .{x});
            }
            const home = nonEmpty(env, "HOME") orelse return null;
            return try std.fmt.allocPrint(arena, "{s}/.config/secfiles/config", .{home});
        },
    }
}

fn nonEmpty(env: *const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    return if (v.len == 0) null else v;
}

pub const Loaded = struct {
    settings: Settings = .{},
    /// Null when no location could be worked out.
    path: ?[]const u8 = null,
    exists: bool = false,
    warnings: std.ArrayList([]const u8) = .empty,
};

/// Reads the settings. Never fails: problems end up in `warnings`.
pub fn load(arena: Allocator, io: Io, env: *const std.process.Environ.Map) Allocator.Error!Loaded {
    var l: Loaded = .{ .path = try path(arena, env) };
    const p = l.path orelse return l;
    const text = Dir.cwd().readFileAlloc(io, p, arena, .limited(max_file_size)) catch |err| switch (err) {
        error.FileNotFound => return l,
        error.OutOfMemory => |e| return e,
        else => {
            try l.warnings.append(arena, try std.fmt.allocPrint(arena, "{s}: cannot read ({s}), using defaults", .{ p, @errorName(err) }));
            return l;
        },
    };
    l.exists = true;
    try parse(arena, text, &l.settings, &l.warnings);
    return l;
}

/// Applies every valid `key = value` line of `text` to `settings`.
pub fn parse(arena: Allocator, text: []const u8, settings: *Settings, warnings: *std.ArrayList([]const u8)) Allocator.Error!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |raw| {
        n += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
            try warnings.append(arena, try std.fmt.allocPrint(arena, "config line {d}: expected 'setting = value'", .{n}));
            continue;
        };
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        set(settings, key, value) catch |err| {
            const msg = switch (err) {
                error.UnknownSetting => try std.fmt.allocPrint(arena, "config line {d}: unknown setting '{s}'", .{ n, key }),
                error.InvalidValue => try std.fmt.allocPrint(arena, "config line {d}: '{s}' is not valid for {s} ({s})", .{ n, value, key, docFor(key).?.values }),
            };
            try warnings.append(arena, msg);
        };
    }
}

pub const SetError = error{ UnknownSetting, InvalidValue };

/// Sets one setting from its text form. `default` restores the default.
pub fn set(settings: *Settings, key: []const u8, value: []const u8) SetError!void {
    const defaults: Settings = .{};
    inline for (info.field_names, info.field_types) |name, T| {
        if (std.ascii.eqlIgnoreCase(key, name)) {
            @field(settings, name) = if (std.ascii.eqlIgnoreCase(value, "default"))
                @field(defaults, name)
            else
                try parseValue(T, value);
            return;
        }
    }
    return error.UnknownSetting;
}

fn parseValue(comptime T: type, text: []const u8) SetError!T {
    var buf: [32]u8 = undefined;
    if (text.len > buf.len) return error.InvalidValue;
    const lower = std.ascii.lowerString(&buf, text);
    if (T == bool) {
        inline for (.{ "true", "yes", "on", "1" }) |t| if (std.mem.eql(u8, lower, t)) return true;
        inline for (.{ "false", "no", "off", "0" }) |f| if (std.mem.eql(u8, lower, f)) return false;
        return error.InvalidValue;
    }
    return std.meta.stringToEnum(T, lower) orelse error.InvalidValue;
}

/// Text form of a setting, as written to the file.
pub fn valueText(settings: Settings, key: []const u8) ?[]const u8 {
    inline for (info.field_names) |name| {
        if (std.ascii.eqlIgnoreCase(key, name)) return formatValue(@field(settings, name));
    }
    return null;
}

pub fn isDefault(settings: Settings, key: []const u8) bool {
    const defaults: Settings = .{};
    inline for (info.field_names) |name| {
        if (std.ascii.eqlIgnoreCase(key, name)) return @field(settings, name) == @field(defaults, name);
    }
    return false;
}

fn formatValue(v: anytype) []const u8 {
    if (@TypeOf(v) == bool) return if (v) "true" else "false";
    return @tagName(v);
}

pub fn docFor(key: []const u8) ?Doc {
    for (docs) |d| if (std.ascii.eqlIgnoreCase(d.name, key)) return d;
    return null;
}

/// The whole file, with a comment above each setting.
pub fn render(w: *Io.Writer, settings: Settings) Io.Writer.Error!void {
    try w.writeAll(
        \\# SecFiles settings.
        \\# Edit this file or run: secfiles config <setting> <value>
        \\# Command-line options take precedence over these values.
        \\
    );
    for (docs) |d| {
        try w.print("\n# {s}: {s}\n{s} = {s}\n", .{ d.help, d.values, d.name, valueText(settings, d.name).? });
    }
}

/// Writes the file atomically, creating its folder if needed.
pub fn save(io: Io, file_path: []const u8, settings: Settings) !void {
    var af = try Dir.cwd().createFileAtomic(io, file_path, .{ .replace = true, .make_path = true });
    defer af.deinit(io);
    var buf: [4096]u8 = undefined;
    var fw = af.file.writer(io, &buf);
    try render(&fw.interface, settings);
    try fw.interface.flush();
    try af.replace(io);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "parse: values, comments, bad lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var s: Settings = .{};
    var warnings: std.ArrayList([]const u8) = .empty;
    try parse(arena,
        \\# comment
        \\delete = Always
        \\
        \\confirm_folders=no
        \\overwrite = sometimes
        \\colour = never
        \\nonsense
    , &s, &warnings);
    try testing.expectEqual(Choice.always, s.delete);
    try testing.expectEqual(false, s.confirm_folders);
    try testing.expectEqual(Choice.ask, s.overwrite); // invalid value ignored
    try testing.expectEqual(@as(usize, 3), warnings.items.len);
    try testing.expectEqualStrings("config line 5: 'sometimes' is not valid for overwrite (ask | always | never)", warnings.items[0]);
}

test "render then parse gives the same settings" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const s: Settings = .{ .delete = .never, .overwrite = .always, .confirm_folders = false, .color = .never };
    var out: Io.Writer.Allocating = .init(arena);
    try render(&out.writer, s);
    var back: Settings = .{};
    var warnings: std.ArrayList([]const u8) = .empty;
    try parse(arena, out.written(), &back, &warnings);
    try testing.expectEqual(@as(usize, 0), warnings.items.len);
    try testing.expectEqualDeep(s, back);
}

test "set default" {
    var s: Settings = .{ .delete = .always };
    try set(&s, "delete", "default");
    try testing.expectEqual(Choice.ask, s.delete);
    try testing.expectError(error.UnknownSetting, set(&s, "nope", "x"));
}
