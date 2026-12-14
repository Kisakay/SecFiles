//! SecFiles: password-based file encryption.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const ui_mod = @import("ui.zig");
const Ui = ui_mod.Ui;
const jobs = @import("jobs.zig");
const Mode = jobs.Mode;
const installer = @import("install.zig");
const config = @import("config.zig");

pub const version = "2.0.1";

const usage =
    \\Encrypt and decrypt files with a password.
    \\
    \\Usage:
    \\  secfiles                        interactive mode
    \\  secfiles [options] <path>...    encrypt plain files, decrypt .sex files
    \\  secfiles encrypt [options] <path>...
    \\  secfiles decrypt [options] <path>...
    \\  secfiles install                (Windows) add .sex files and the Explorer menu
    \\  secfiles uninstall              (Windows) remove them
    \\  secfiles config [<setting> [<value>]]
    \\                                  show or change the settings
    \\
    \\Folders are processed recursively. Encrypting writes <name>.sex next to
    \\the original; decrypting writes the original name back.
    \\
    \\Options:
    \\  -d, --delete    delete each source file once it has been processed
    \\  -k, --keep      keep the source files, whatever the settings say
    \\  -f, --force     overwrite existing output files
    \\  -y, --yes       do not ask for confirmation
    \\      --pause     wait for Enter before exiting
    \\  -h, --help      show this help
    \\  -V, --version   show the version
    \\      --          treat every following argument as a path
    \\
    \\Environment:
    \\  NO_COLOR        disable colors
    \\  CLICOLOR_FORCE  force colors, even when not writing to a terminal
    \\  SECFILES_CONFIG use this settings file instead of the default one
    \\
    \\Exit status: 0 success, 1 a file failed, 2 bad usage.
    \\
;

const Cli = struct {
    command: ?Mode = null,
    setup: ?enum { install, uninstall } = null,
    config_cmd: bool = false,
    paths: std.ArrayList([]const u8) = .empty,
    delete: bool = false,
    keep: bool = false,
    force: bool = false,
    yes: bool = false,
    pause: bool = false,
    help: bool = false,
    show_version: bool = false,
    /// From the settings file; the flags above take precedence.
    settings: config.Settings = .{},
};

const UsageError = error{Usage};

fn parseArgs(arena: Allocator, u: *Ui, args: []const [:0]const u8) (UsageError || Allocator.Error)!Cli {
    var cli: Cli = .{};
    var only_paths = false;
    for (args, 0..) |arg, i| {
        if (only_paths or arg.len < 2 or arg[0] != '-') {
            if (i == 0 and !only_paths) {
                if (std.mem.eql(u8, arg, "encrypt")) {
                    cli.command = .encrypt;
                    continue;
                }
                if (std.mem.eql(u8, arg, "decrypt")) {
                    cli.command = .decrypt;
                    continue;
                }
                if (std.mem.eql(u8, arg, "install")) {
                    cli.setup = .install;
                    continue;
                }
                if (std.mem.eql(u8, arg, "uninstall")) {
                    cli.setup = .uninstall;
                    continue;
                }
                if (std.mem.eql(u8, arg, "config")) {
                    cli.config_cmd = true;
                    continue;
                }
            }
            try cli.paths.append(arena, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            only_paths = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            const name = arg[2..];
            if (std.mem.eql(u8, name, "delete")) {
                cli.delete = true;
            } else if (std.mem.eql(u8, name, "keep")) {
                cli.keep = true;
            } else if (std.mem.eql(u8, name, "force")) {
                cli.force = true;
            } else if (std.mem.eql(u8, name, "yes")) {
                cli.yes = true;
            } else if (std.mem.eql(u8, name, "pause")) {
                cli.pause = true;
            } else if (std.mem.eql(u8, name, "help")) {
                cli.help = true;
            } else if (std.mem.eql(u8, name, "version")) {
                cli.show_version = true;
            } else {
                u.errorLine("unknown option '{s}' (see --help)", .{arg});
                return error.Usage;
            }
        } else for (arg[1..]) |ch| switch (ch) {
            'd' => cli.delete = true,
            'k' => cli.keep = true,
            'f' => cli.force = true,
            'y' => cli.yes = true,
            'h' => cli.help = true,
            'V' => cli.show_version = true,
            else => {
                u.errorLine("unknown option '-{c}' (see --help)", .{ch});
                return error.Usage;
            },
        };
    }
    if (cli.delete and cli.keep) {
        u.errorLine("--delete and --keep cannot be used together", .{});
        return error.Usage;
    }
    return cli;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const gpa = init.gpa;

    var settings_file = try config.load(arena, io, init.environ_map);
    const color = settings_file.settings.color;
    const console = ui_mod.setupConsole(io, init.environ_map, color == .never, color == .always);
    var out_buf: [4096]u8 = undefined;
    var out = Io.File.stderr().writerStreaming(io, &out_buf);
    var in_buf: [4096]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(io, &in_buf);
    var u: Ui = .{
        .io = io,
        .out = &out.interface,
        .in = &in.interface,
        .color = console.color,
        .out_tty = console.out_tty,
        .in_tty = console.in_tty,
    };

    const all_args = try init.minimal.args.toSlice(arena);
    var cli = parseArgs(arena, &u, all_args[1..]) catch |err| switch (err) {
        error.Usage => return 2,
        else => |e| return e,
    };
    cli.settings = settings_file.settings;
    for (settings_file.warnings.items) |w| u.status(.warn, "Warning", "{s}", .{w});

    if (cli.help) {
        u.style(.bold, "SecFiles " ++ version);
        u.line("\n{s}", .{usage});
        return 0;
    }
    if (cli.show_version) {
        u.line("secfiles {s}", .{version});
        return 0;
    }

    const from_explorer = ui_mod.ownsConsoleWindow();
    const pause = cli.pause or from_explorer;
    defer if (pause) u.pause();

    if (cli.config_cmd) return configCommand(io, &u, &settings_file, cli.paths.items);

    if (cli.setup) |setup| {
        if (cli.paths.items.len != 0) {
            u.errorLine("{s} takes no path (see --help)", .{@tagName(setup)});
            return 2;
        }
        const result = switch (setup) {
            .install => installer.install(arena, &u, init.environ_map, version),
            .uninstall => installer.uninstall(arena, &u, init.environ_map),
        };
        result catch |err| {
            u.errorLine("{s}", .{installer.describe(err) orelse jobs.describe(err)});
            return 1;
        };
        return 0;
    }

    if (cli.paths.items.len == 0) {
        if (cli.command != null) {
            u.errorLine("no path given (see --help)", .{});
            return 2;
        }
        // Double-clicked and not installed yet: offer to install.
        if (installer.supported and from_explorer and !installer.isInstalled(arena)) {
            u.style(.bold, "SecFiles " ++ version);
            u.line("\n", .{});
            if (u.confirm("Add SecFiles to the Explorer menu and open .sex files with it?", true)) {
                installer.install(arena, &u, init.environ_map, version) catch |err| {
                    u.errorLine("{s}", .{installer.describe(err) orelse jobs.describe(err)});
                    return 1;
                };
                return 0;
            }
            u.line("", .{});
        }
        return interactive(gpa, io, &u, cli);
    }
    const ok = run(gpa, io, &u, cli, cli.paths.items) catch |err| {
        u.errorLine("{s}", .{jobs.describe(err)});
        return 1;
    };
    return if (ok) 0 else 1;
}

fn interactive(gpa: Allocator, io: Io, u: *Ui, cli: Cli) u8 {
    u.style(.bold, "SecFiles " ++ version);
    u.line("", .{});
    u.style(.dim, "Drop a file or folder here, or type its path. Empty line to quit.\n");
    var failures = false;
    while (true) {
        u.line("", .{});
        const raw = u.ask(">") catch break;
        const path = trimPath(raw);
        if (path.len == 0) break;
        // `raw` lives in the stdin buffer, which the next prompt reuses.
        const owned = gpa.dupe(u8, path) catch break;
        defer gpa.free(owned);
        const ok = run(gpa, io, u, cli, &.{owned}) catch |err| blk: {
            u.errorLine("{s}", .{jobs.describe(err)});
            break :blk false;
        };
        if (!ok) failures = true;
    }
    return if (failures) 1 else 0;
}

/// Strips whitespace and the quotes Windows adds to dropped / copied paths.
fn trimPath(raw: []const u8) []const u8 {
    var p = std.mem.trim(u8, raw, " \t\r\n");
    if (p.len >= 2 and (p[0] == '"' or p[0] == '\'') and p[p.len - 1] == p[0]) p = p[1 .. p.len - 1];
    return p;
}

const Target = struct {
    path: []const u8,
    mode: Mode,
    kind: enum { file, dir },
    /// Files to process, relative to the folder (folders only).
    files: []const []const u8 = &.{},
    bytes: u64,
};

/// Plans, confirms and runs one batch. Returns false if anything failed.
fn run(gpa: Allocator, io: Io, u: *Ui, cli: Cli, paths: []const []const u8) !bool {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Work out what to do with each path.
    var targets: std.ArrayList(Target) = .empty;
    var plan_failed = false;
    for (paths) |path| {
        const t = planTarget(arena, io, u, cli, path) catch |err| {
            u.errorLine("{s}: {s}", .{ path, jobs.describe(err) });
            plan_failed = true;
            continue;
        } orelse continue;
        try targets.append(arena, t);
    }
    if (targets.items.len == 0) return !plan_failed;

    var file_count: usize = 0;
    var any_encrypt = false;
    var needs_confirm = false;
    for (targets.items) |t| {
        file_count += if (t.kind == .dir) t.files.len else 1;
        if (t.mode == .encrypt) any_encrypt = true;
        if (t.kind == .dir) needs_confirm = true;
    }
    if (file_count == 0) {
        u.status(.warn, "Nothing", "to do: no matching files", .{});
        return !plan_failed;
    }

    // 2. Show the plan and confirm when it touches folders.
    for (targets.items) |t| {
        var sb: [32]u8 = undefined;
        const verb = if (t.mode == .encrypt) "Encrypt" else "Decrypt";
        switch (t.kind) {
            .file => u.status(.busy, verb, "{s}  ({s})", .{ t.path, ui_mod.formatSize(&sb, t.bytes) }),
            .dir => u.status(.busy, verb, "{s}  ({d} file{s}, {s})", .{
                t.path, t.files.len, plural(t.files.len), ui_mod.formatSize(&sb, t.bytes),
            }),
        }
    }
    const interactive_tty = u.in_tty and !cli.yes;
    if (needs_confirm and interactive_tty and cli.settings.confirm_folders and !u.confirm("Continue?", true)) {
        u.status(.warn, "Cancelled", "nothing was changed", .{});
        return true;
    }
    // Flags first, then the setting; `ask` only asks on a terminal.
    const delete = if (cli.delete) true else if (cli.keep) false else switch (cli.settings.delete) {
        .always => blk: {
            u.status(.warn, "Delete", "{s} afterwards (setting delete = always, -k to keep)", .{
                if (any_encrypt) "the originals" else "the .sex files",
            });
            break :blk true;
        },
        .never => false,
        .ask => interactive_tty and u.confirm(if (any_encrypt) "Delete the originals once encrypted?" else "Delete the .sex files once decrypted?", false),
    };

    // 3. Password.
    var pw_buf: [max_password]u8 = undefined;
    defer std.crypto.secureZero(u8, &pw_buf);
    const password = try askPassword(u, any_encrypt, &pw_buf) orelse {
        u.status(.warn, "Cancelled", "no password given", .{});
        return true;
    };

    // 4. Work.
    var keys: jobs.Keyring = .{ .gpa = gpa, .io = io, .password = password };
    defer keys.deinit();
    var ctx = try jobs.Ctx.init(gpa, io, u, &keys, .{
        .delete_source = delete,
        .overwrite = cli.force or cli.settings.overwrite == .always,
        .ask_overwrite = interactive_tty and cli.settings.overwrite == .ask,
    });
    defer ctx.deinit();

    const start = Io.Timestamp.now(io, .awake);
    for (targets.items) |t| switch (t.kind) {
        .file => jobs.processFile(&ctx, Dir.cwd(), t.path, t.path, t.mode),
        .dir => {
            var dir = Dir.cwd().openDir(io, t.path, .{}) catch |err| {
                u.errorLine("{s}: {s}", .{ t.path, jobs.describe(err) });
                ctx.stats.failed += t.files.len;
                continue;
            };
            defer dir.close(io);
            jobs.processTree(&ctx, dir, t.path, t.files, t.mode);
        },
    };
    const elapsed = start.durationTo(Io.Timestamp.now(io, .awake));

    // 5. Summary.
    const s = ctx.stats;
    if (file_count > 1 or s.failed > 0 or s.skipped > 0) {
        var sb: [32]u8 = undefined;
        var tb: [32]u8 = undefined;
        const style: ui_mod.Style = if (s.failed > 0) .err else if (s.skipped > 0) .warn else .ok;
        u.status(style, "Finished", "{d} file{s}, {s} in {s}", .{
            s.ok, plural(s.ok), ui_mod.formatSize(&sb, s.bytes), ui_mod.formatDuration(&tb, elapsed.nanoseconds),
        });
        if (s.failed > 0 or s.skipped > 0) u.detail("{d} failed, {d} skipped", .{ s.failed, s.skipped });
    }
    if (s.legacy > 0) {
        u.status(.warn, "Note", "{d} file{s} used the old SecFiles format,", .{ s.legacy, plural(s.legacy) });
        u.detail("which cannot detect tampering. Encrypting again upgrades them.", .{});
    }
    return s.failed == 0 and !plan_failed;
}

/// `secfiles config [<setting> [<value>]]`
fn configCommand(io: Io, u: *Ui, loaded: *config.Loaded, args: []const []const u8) u8 {
    const file = loaded.path orelse {
        u.errorLine("cannot locate the settings file; set SECFILES_CONFIG", .{});
        return 1;
    };
    switch (args.len) {
        0 => {
            u.status(.busy, "Settings", "{s}", .{file});
            if (!loaded.exists) u.detail("not created yet: these are the defaults", .{});
            u.line("", .{});
            for (config.docs) |d| {
                const v = config.valueText(loaded.settings, d.name).?;
                u.out.print("  {s}", .{d.name}) catch {};
                u.out.splatByteAll(' ', 17 -| d.name.len) catch {};
                u.style(if (config.isDefault(loaded.settings, d.name)) .dim else .bold, v);
                u.out.splatByteAll(' ', 8 -| v.len) catch {};
                u.style(.dim, d.help);
                u.line("", .{});
            }
            u.line("", .{});
            u.style(.dim, "Change one with: secfiles config <setting> <value>   (value 'default' resets it)\n");
            u.flush();
            return 0;
        },
        1 => {
            const v = config.valueText(loaded.settings, args[0]) orelse return unknownSetting(u, args[0]);
            u.line("{s}", .{v});
            return 0;
        },
        2 => {
            config.set(&loaded.settings, args[0], args[1]) catch |err| switch (err) {
                error.UnknownSetting => return unknownSetting(u, args[0]),
                error.InvalidValue => {
                    u.errorLine("'{s}' is not valid for {s} ({s})", .{ args[1], args[0], config.docFor(args[0]).?.values });
                    return 2;
                },
            };
            config.save(io, file, loaded.settings) catch |err| {
                u.errorLine("{s}: {s}", .{ file, jobs.describe(err) });
                return 1;
            };
            const d = config.docFor(args[0]).?;
            u.status(.ok, "Saved", "{s} = {s}", .{ d.name, config.valueText(loaded.settings, d.name).? });
            u.detail("{s}", .{file});
            return 0;
        },
        else => {
            u.errorLine("usage: secfiles config [<setting> [<value>]]", .{});
            return 2;
        },
    }
}

fn unknownSetting(u: *Ui, name: []const u8) u8 {
    u.errorLine("unknown setting '{s}'", .{name});
    u.out.splatByteAll(' ', ui_mod.verb_width + 1) catch {};
    u.style(.dim, "settings:");
    for (config.docs) |d| {
        u.out.writeByte(' ') catch {};
        u.style(.dim, d.name);
    }
    u.line("", .{});
    return 2;
}

fn planTarget(arena: Allocator, io: Io, u: *Ui, cli: Cli, path: []const u8) !?Target {
    const st = try Dir.cwd().statFile(io, path, .{});
    switch (st.kind) {
        .file => {
            const mode = cli.command orelse (if (jobs.hasExtension(path)) Mode.decrypt else Mode.encrypt);
            if (mode == .decrypt and !jobs.hasExtension(path)) return error.NotSecFile;
            return .{ .path = path, .mode = mode, .kind = .file, .bytes = st.size };
        },
        .directory => {
            var dir = try Dir.cwd().openDir(io, path, .{ .iterate = true });
            defer dir.close(io);
            const mode = cli.command orelse blk: {
                const counts = try jobs.scan(arena, io, dir, null);
                if (counts.sealed == 0) break :blk Mode.encrypt;
                if (counts.plain == 0) break :blk Mode.decrypt;
                // Mixed folder: ask.
                if (!u.in_tty) {
                    u.errorLine("{s}: holds both plain and .sex files; use 'encrypt' or 'decrypt'", .{path});
                    return null;
                }
                u.status(.warn, "Mixed", "{s}: {d} plain file{s}, {d} .sex file{s}", .{
                    path, counts.plain, plural(counts.plain), counts.sealed, plural(counts.sealed),
                });
                while (true) {
                    const a = std.mem.trim(u8, try u.ask("Encrypt or decrypt? [e/d]"), " \t");
                    if (a.len == 0) continue;
                    switch (std.ascii.toLower(a[0])) {
                        'e' => break :blk Mode.encrypt,
                        'd' => break :blk Mode.decrypt,
                        else => {},
                    }
                }
            };
            const found = try jobs.scan(arena, io, dir, mode);
            return .{ .path = path, .mode = mode, .kind = .dir, .files = found.files.items, .bytes = found.bytes };
        },
        else => return error.NotSecFile,
    }
}

const max_password = 1024;

/// Asks for the password (twice when encrypting on a terminal). Null when
/// the user enters nothing.
fn askPassword(u: *Ui, confirm_it: bool, buf: *[max_password]u8) !?[]const u8 {
    while (true) {
        const pw = try u.password("Password:", buf);
        if (pw.len == 0) return null;
        if (!confirm_it or !u.in_tty) return pw;

        var again_buf: [max_password]u8 = @splat(0);
        defer std.crypto.secureZero(u8, &again_buf);
        const again = try u.password("Confirm: ", &again_buf);
        // Compare whole zero-padded buffers in constant time.
        var a: [max_password]u8 = @splat(0);
        defer std.crypto.secureZero(u8, &a);
        @memcpy(a[0..pw.len], pw);
        if (pw.len == again.len and std.crypto.timing_safe.eql([max_password]u8, a, again_buf)) return pw;
        u.status(.err, "Mismatch", "the passwords differ, try again", .{});
    }
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

test {
    _ = @import("container.zig");
    _ = @import("jobs.zig");
    _ = @import("ui.zig");
    _ = @import("install.zig");
    _ = @import("config.zig");
}

test trimPath {
    try std.testing.expectEqualStrings("C:\\a b\\c.txt", trimPath("  \"C:\\a b\\c.txt\"\r\n"));
    try std.testing.expectEqualStrings("/tmp/x", trimPath("'/tmp/x'"));
}
