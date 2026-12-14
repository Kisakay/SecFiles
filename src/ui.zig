//! Console front-end: styled status lines, prompts, hidden password input,
//! progress, and the Windows console quirks (VT mode, UTF-8, echo).
//!
//! Output style is deliberately plain: a right-aligned verb column in the
//! manner of cargo/zig, no banners, no emojis, ASCII only so it renders the
//! same in conhost, Windows Terminal and any Unix terminal.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const File = Io.File;

const is_windows = builtin.os.tag == .windows;

pub const Style = enum {
    ok, // bold green
    busy, // bold cyan
    warn, // bold yellow
    err, // bold red
    dim,
    bold,

    fn code(s: Style) []const u8 {
        return switch (s) {
            .ok => "\x1b[1;32m",
            .busy => "\x1b[1;36m",
            .warn => "\x1b[1;33m",
            .err => "\x1b[1;31m",
            .dim => "\x1b[2m",
            .bold => "\x1b[1m",
        };
    }
};

const reset = "\x1b[0m";
/// Width of the verb column ("  Encrypting").
pub const verb_width = 12;

pub const Ui = struct {
    io: Io,
    out: *Io.Writer,
    in: *Io.Reader,
    color: bool,
    /// stderr is an interactive terminal (progress line allowed).
    out_tty: bool,
    /// stdin is an interactive terminal (prompts make sense, echo can be hidden).
    in_tty: bool,
    /// Set while a progress line is on screen, so the next line clears it.
    progress_shown: bool = false,

    pub fn style(u: *Ui, s: Style, text: []const u8) void {
        if (u.color) {
            u.out.print("{s}{s}{s}", .{ s.code(), text, reset }) catch {};
        } else {
            u.out.writeAll(text) catch {};
        }
    }

    fn clearProgress(u: *Ui) void {
        if (!u.progress_shown) return;
        u.out.writeAll("\r\x1b[2K") catch {};
        u.progress_shown = false;
    }

    /// `  Encrypting report.pdf`
    pub fn status(u: *Ui, s: Style, verb: []const u8, comptime fmt: []const u8, args: anytype) void {
        u.clearProgress();
        u.out.splatByteAll(' ', verb_width -| verb.len) catch {};
        u.style(s, verb);
        u.out.writeByte(' ') catch {};
        u.out.print(fmt, args) catch {};
        u.out.writeByte('\n') catch {};
        u.flush();
    }

    /// Dimmed secondary line aligned under the status text.
    pub fn detail(u: *Ui, comptime fmt: []const u8, args: anytype) void {
        u.clearProgress();
        u.out.splatByteAll(' ', verb_width + 1) catch {};
        if (u.color) u.out.writeAll(Style.dim.code()) catch {};
        u.out.print(fmt, args) catch {};
        if (u.color) u.out.writeAll(reset) catch {};
        u.out.writeByte('\n') catch {};
        u.flush();
    }

    pub fn errorLine(u: *Ui, comptime fmt: []const u8, args: anytype) void {
        u.status(.err, "error", fmt, args);
    }

    pub fn line(u: *Ui, comptime fmt: []const u8, args: anytype) void {
        u.clearProgress();
        u.out.print(fmt ++ "\n", args) catch {};
        u.flush();
    }

    pub fn flush(u: *Ui) void {
        u.out.flush() catch {};
    }

    /// Redraws `  Encrypting name  42%` in place. Only on a terminal.
    pub fn progress(u: *Ui, verb: []const u8, name: []const u8, done: u64, total: u64) void {
        if (!u.out_tty or total == 0) return;
        const pct: u64 = @min(100, done * 100 / total);
        u.out.writeAll("\r\x1b[2K") catch {};
        u.out.splatByteAll(' ', verb_width -| verb.len) catch {};
        u.style(.busy, verb);
        u.out.print(" {s} ", .{name}) catch {};
        var buf: [8]u8 = undefined;
        u.style(.dim, std.fmt.bufPrint(&buf, "{d:>3}%", .{pct}) catch "");
        u.progress_shown = true;
        u.flush();
    }

    // ------------------------------------------------------------ input

    pub const InputError = error{ EndOfInput, ReadFailed, LineTooLong };

    /// Prints `question` and reads one line. The slice is only valid until
    /// the next read.
    pub fn ask(u: *Ui, question: []const u8) InputError![]const u8 {
        u.clearProgress();
        u.style(.bold, question);
        u.out.writeByte(' ') catch {};
        u.flush();
        return u.readLine();
    }

    fn readLine(u: *Ui) InputError![]const u8 {
        const raw = u.in.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => return error.LineTooLong,
            error.ReadFailed => return error.ReadFailed,
        } orelse return error.EndOfInput;
        return std.mem.trimEnd(u8, raw, "\r");
    }

    /// `[Y/n]` style question. Without a terminal, returns the default.
    pub fn confirm(u: *Ui, question: []const u8, default: bool) bool {
        if (!u.in_tty) return default;
        while (true) {
            u.clearProgress();
            u.style(.bold, question);
            u.style(.dim, if (default) " [Y/n] " else " [y/N] ");
            u.flush();
            const answer = std.mem.trim(u8, u.readLine() catch return default, " \t");
            if (answer.len == 0) return default;
            switch (std.ascii.toLower(answer[0])) {
                'y', 'o' => return true, // "oui" works too
                'n' => return false,
                else => {},
            }
        }
    }

    /// Reads a password without echo when stdin is a terminal. The returned
    /// slice points into `buf`; the caller zeroes it when done.
    pub fn password(u: *Ui, label: []const u8, buf: []u8) InputError![]const u8 {
        u.clearProgress();
        u.style(.bold, label);
        u.out.writeByte(' ') catch {};
        u.flush();

        var echo: EchoGuard = .{};
        if (u.in_tty) echo.disable();
        defer {
            echo.restore();
            // The Enter key was not echoed (or the input was piped).
            u.out.writeByte('\n') catch {};
            u.flush();
        }

        const got = try u.readLine();
        if (got.len > buf.len) return error.LineTooLong;
        @memcpy(buf[0..got.len], got);
        // Scrub the copy left in the stdin buffer.
        std.crypto.secureZero(u8, @constCast(got));
        return buf[0..got.len];
    }

    pub fn pause(u: *Ui) void {
        if (!u.in_tty) return;
        u.out.writeByte('\n') catch {};
        u.style(.dim, "Press Enter to close.");
        u.flush();
        _ = u.readLine() catch {};
    }
};

/// Turns terminal echo off and back on.
const EchoGuard = struct {
    saved: Saved = undefined,
    active: bool = false,

    const Saved = if (is_windows) u32 else std.posix.termios;

    fn disable(g: *EchoGuard) void {
        if (is_windows) {
            const h = File.stdin().handle;
            var mode: u32 = 0;
            if (win.GetConsoleMode(h, &mode) == 0) return;
            g.saved = mode;
            if (win.SetConsoleMode(h, mode & ~win.ENABLE_ECHO_INPUT) == 0) return;
        } else {
            const fd = std.posix.STDIN_FILENO;
            const t = std.posix.tcgetattr(fd) catch return;
            g.saved = t;
            var quiet = t;
            quiet.lflag.ECHO = false;
            std.posix.tcsetattr(fd, .NOW, quiet) catch return;
        }
        g.active = true;
    }

    fn restore(g: *EchoGuard) void {
        if (!g.active) return;
        if (is_windows) {
            _ = win.SetConsoleMode(File.stdin().handle, g.saved);
        } else {
            std.posix.tcsetattr(std.posix.STDIN_FILENO, .NOW, g.saved) catch {};
        }
        g.active = false;
    }
};

/// The few kernel32 calls std does not wrap.
const win = struct {
    const HANDLE = std.os.windows.HANDLE;
    const ENABLE_ECHO_INPUT: u32 = 0x0004;
    const CP_UTF8: c_uint = 65001;

    extern "kernel32" fn GetConsoleMode(h: HANDLE, mode: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleMode(h: HANDLE, mode: u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleOutputCP(cp: c_uint) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleCP(cp: c_uint) callconv(.winapi) c_int;
    extern "kernel32" fn GetConsoleProcessList(list: [*]u32, count: u32) callconv(.winapi) u32;
};

pub const Console = struct {
    color: bool,
    out_tty: bool,
    in_tty: bool,
};

/// Prepares the console (UTF-8 code pages and VT escapes on Windows) and
/// decides whether colors are used. NO_COLOR and CLICOLOR_FORCE win over
/// `color_off` / `color_on` (the user setting).
pub fn setupConsole(io: Io, env: *const std.process.Environ.Map, color_off: bool, color_on: bool) Console {
    if (is_windows) {
        _ = win.SetConsoleOutputCP(win.CP_UTF8);
        _ = win.SetConsoleCP(win.CP_UTF8);
    }
    const no_color = if (env.get("NO_COLOR")) |v| v.len > 0 else color_off;
    const force = if (env.get("CLICOLOR_FORCE")) |v| v.len > 0 else color_on;
    const mode = Io.Terminal.Mode.detect(io, File.stderr(), no_color, force) catch .no_color;
    return .{
        .color = mode == .escape_codes,
        .out_tty = File.stderr().isTty(io) catch false,
        .in_tty = File.stdin().isTty(io) catch false,
    };
}

/// True when this process is the only one attached to its console, i.e. it
/// was started from Explorer and the window will vanish on exit.
pub fn ownsConsoleWindow() bool {
    if (!is_windows) return false;
    var list: [2]u32 = undefined;
    return win.GetConsoleProcessList(&list, list.len) == 1;
}

pub fn formatSize(buf: []u8, bytes: u64) []const u8 {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB" };
    if (bytes < 1024) return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "?";
    var size: f64 = @floatFromInt(bytes);
    var i: usize = 0;
    while (size >= 1024 and i < units.len - 1) : (i += 1) size /= 1024;
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ size, units[i] }) catch "?";
}

pub fn formatDuration(buf: []u8, ns: i96) []const u8 {
    const ms: u64 = @intCast(@max(0, @divTrunc(ns, std.time.ns_per_ms)));
    if (ms < 1000) return std.fmt.bufPrint(buf, "{d} ms", .{ms}) catch "?";
    return std.fmt.bufPrint(buf, "{d}.{d:0>2} s", .{ ms / 1000, (ms % 1000) / 10 }) catch "?";
}

test formatSize {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("512 B", formatSize(&b, 512));
    try std.testing.expectEqualStrings("1.5 KiB", formatSize(&b, 1536));
    try std.testing.expectEqualStrings("2.0 MiB", formatSize(&b, 2 * 1024 * 1024));
}
