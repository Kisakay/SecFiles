//! `secfiles install` / `secfiles uninstall` (Windows only).
//!
//! The executable is its own installer: it copies itself to
//! %LOCALAPPDATA%\Programs\SecFiles and writes a handful of keys under
//! HKEY_CURRENT_USER, so no admin rights, no PowerShell and no setup tool
//! are involved:
//!
//!   Software\Classes\.sex                       -> SecFiles.File
//!   Software\Classes\SecFiles.File              icon, double-click decrypts
//!   Software\Classes\*\shell\SecFiles           context menu on files
//!   Software\Classes\Directory\shell\SecFiles   context menu on folders
//!   Software\Microsoft\Windows\CurrentVersion\Uninstall\SecFiles
//!                                               entry in Settings > Apps
//!
//! `uninstall` deletes these keys, the keys left by SecFiles 1.x, and the
//! installed copy.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Ui = @import("ui.zig").Ui;

pub const supported = builtin.os.tag == .windows;

const classes = "Software\\Classes\\";
const uninstall_key = "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\SecFiles";
const menu_text = "Encrypt / decrypt with SecFiles";

/// Keys owned by this version.
const owned_keys = [_][]const u8{
    classes ++ ".sex",
    classes ++ "SecFiles.File",
    classes ++ "*\\shell\\SecFiles",
    classes ++ "Directory\\shell\\SecFiles",
    uninstall_key,
};

/// Keys written by the SecFiles 1.x installer.
const legacy_keys = [_][]const u8{
    classes ++ "SexFile",
    classes ++ "*\\shell\\SexifyFile",
    classes ++ "Directory\\shell\\SexifyDirectory",
    classes ++ "Directory\\Background\\shell\\SexifyHere",
    classes ++ "Drive\\shell\\SexifyDrive",
    classes ++ "*\\shell\\OpenWithSexHandler",
};

pub const Error = error{
    Unsupported,
    NoLocalAppData,
    RegistryWriteFailed,
    CopyFailed,
    InvalidWtf8,
    OutOfMemory,
};

pub fn describe(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.Unsupported => "install / uninstall only exist on Windows",
        error.NoLocalAppData => "%LOCALAPPDATA% is not set",
        error.RegistryWriteFailed => "could not write to the registry",
        error.CopyFailed => "could not copy secfiles.exe (is an older copy still running?)",
        else => null,
    };
}

/// True when the Settings > Apps entry exists.
pub fn isInstalled(arena: Allocator) bool {
    if (!supported) return false;
    const key = wide(arena, uninstall_key) catch return false;
    var h: win.HKEY = undefined;
    if (win.RegOpenKeyExW(win.HKCU, key, 0, win.KEY_READ, &h) != 0) return false;
    _ = win.RegCloseKey(h);
    return true;
}

pub fn install(arena: Allocator, u: *Ui, env: *const std.process.Environ.Map, version: []const u8) Error!void {
    if (!supported) return error.Unsupported;

    const dir = try installDir(arena, env);
    const dest = try std.fmt.allocPrint(arena, "{s}\\secfiles.exe", .{dir});
    const self = try selfPath(arena);

    // 1. Copy the executable, unless it already runs from there.
    if (!std.ascii.eqlIgnoreCase(self, dest)) {
        const parent = std.fs.path.dirnameWindows(dir) orelse dir;
        _ = win.CreateDirectoryW(try wide(arena, parent), null);
        _ = win.CreateDirectoryW(try wide(arena, dir), null);
        if (win.CopyFileW(try wide(arena, self), try wide(arena, dest), 0) == 0) return error.CopyFailed;
    }
    u.status(.ok, "Installed", "{s}", .{dest});

    // 2. Start from a clean slate, then register.
    for (legacy_keys ++ owned_keys) |k| deleteTree(arena, k);

    const icon = try std.fmt.allocPrint(arena, "{s},0", .{dest});
    const open = try std.fmt.allocPrint(arena, "\"{s}\" decrypt --pause \"%1\"", .{dest});
    const auto = try std.fmt.allocPrint(arena, "\"{s}\" --pause \"%1\"", .{dest});
    const uninstall_cmd = try std.fmt.allocPrint(arena, "\"{s}\" uninstall", .{dest});

    try setString(arena, classes ++ ".sex", null, "SecFiles.File");
    try setString(arena, classes ++ ".sex", "Content Type", "application/x-secfiles");
    try setString(arena, classes ++ "SecFiles.File", null, "SecFiles encrypted file");
    try setString(arena, classes ++ "SecFiles.File\\DefaultIcon", null, icon);
    try setString(arena, classes ++ "SecFiles.File\\shell\\open", null, "Decrypt with SecFiles");
    try setString(arena, classes ++ "SecFiles.File\\shell\\open\\command", null, open);
    inline for (.{ "*", "Directory" }) |target| {
        const key = classes ++ target ++ "\\shell\\SecFiles";
        try setString(arena, key, null, menu_text);
        try setString(arena, key, "Icon", icon);
        try setString(arena, key ++ "\\command", null, auto);
    }

    try setString(arena, uninstall_key, "DisplayName", "SecFiles");
    try setString(arena, uninstall_key, "DisplayVersion", version);
    try setString(arena, uninstall_key, "Publisher", "Kisakay");
    try setString(arena, uninstall_key, "DisplayIcon", icon);
    try setString(arena, uninstall_key, "InstallLocation", dir);
    try setString(arena, uninstall_key, "UninstallString", uninstall_cmd);
    try setDword(arena, uninstall_key, "NoModify", 1);
    try setDword(arena, uninstall_key, "NoRepair", 1);

    notifyExplorer();
    u.status(.ok, "Registered", ".sex files and the Explorer context menu", .{});
    u.detail("remove it from Settings > Apps, or run: secfiles uninstall", .{});
}

pub fn uninstall(arena: Allocator, u: *Ui, env: *const std.process.Environ.Map) Error!void {
    if (!supported) return error.Unsupported;

    for (owned_keys ++ legacy_keys) |k| deleteTree(arena, k);
    notifyExplorer();
    u.status(.ok, "Removed", ".sex association and Explorer context menu", .{});

    const dir = installDir(arena, env) catch return;
    const dest = try std.fmt.allocPrint(arena, "{s}\\secfiles.exe", .{dir});
    const dest_w = try wide(arena, dest);
    const self = try selfPath(arena);

    if (std.ascii.eqlIgnoreCase(self, dest)) {
        // A running .exe cannot be deleted, but it can be moved away: park
        // it in %TEMP%, which Windows cleans up.
        var tmp: [win.MAX_PATH + 1]u16 = undefined;
        const n = win.GetTempPathW(tmp.len, &tmp);
        if (n == 0 or n >= tmp.len) return;
        const tmp_dir = std.unicode.wtf16LeToWtf8Alloc(arena, tmp[0..n]) catch return;
        const parked = try std.fmt.allocPrint(arena, "{s}secfiles-uninstalled.exe", .{tmp_dir});
        if (win.MoveFileExW(dest_w, try wide(arena, parked), win.MOVEFILE_REPLACE_EXISTING) == 0) {
            u.status(.warn, "Kept", "{s} (delete it by hand)", .{dir});
            return;
        }
    } else {
        _ = win.DeleteFileW(dest_w);
    }
    if (win.RemoveDirectoryW(try wide(arena, dir)) != 0) u.status(.ok, "Removed", "{s}", .{dir});
}

// ---------------------------------------------------------------- helpers

fn installDir(arena: Allocator, env: *const std.process.Environ.Map) Error![]const u8 {
    const base = env.get("LOCALAPPDATA") orelse return error.NoLocalAppData;
    if (base.len == 0) return error.NoLocalAppData;
    return std.fmt.allocPrint(arena, "{s}\\Programs\\SecFiles", .{std.mem.trimEnd(u8, base, "\\")});
}

fn selfPath(arena: Allocator) Error![]const u8 {
    var buf: [32 * 1024]u16 = undefined;
    const n = win.GetModuleFileNameW(null, &buf, buf.len);
    if (n == 0 or n >= buf.len) return error.CopyFailed;
    return std.unicode.wtf16LeToWtf8Alloc(arena, buf[0..n]);
}

fn wide(arena: Allocator, s: []const u8) Error![:0]const u16 {
    return std.unicode.wtf8ToWtf16LeAllocZ(arena, s);
}

fn setString(arena: Allocator, key: []const u8, name: ?[]const u8, value: []const u8) Error!void {
    const v = try wide(arena, value);
    const bytes: u32 = @intCast((v.len + 1) * 2);
    const n = if (name) |nm| (try wide(arena, nm)).ptr else null;
    if (win.RegSetKeyValueW(win.HKCU, try wide(arena, key), n, win.REG_SZ, v.ptr, bytes) != 0)
        return error.RegistryWriteFailed;
}

fn setDword(arena: Allocator, key: []const u8, name: []const u8, value: u32) Error!void {
    if (win.RegSetKeyValueW(win.HKCU, try wide(arena, key), try wide(arena, name), win.REG_DWORD, &value, 4) != 0)
        return error.RegistryWriteFailed;
}

/// Deletes a key and everything below it; a missing key is fine.
fn deleteTree(arena: Allocator, key: []const u8) void {
    const k = wide(arena, key) catch return;
    _ = win.RegDeleteTreeW(win.HKCU, k);
    _ = win.RegDeleteKeyW(win.HKCU, k);
}

fn notifyExplorer() void {
    win.SHChangeNotify(win.SHCNE_ASSOCCHANGED, 0, null, null);
}

const win = struct {
    const HKEY = *opaque {};
    /// The SDK defines it as (HKEY)(ULONG_PTR)(LONG)0x80000001: sign-extended.
    const HKCU: HKEY = @ptrFromInt(@as(usize, @bitCast(@as(isize, @as(i32, @bitCast(@as(u32, 0x80000001)))))));
    const KEY_READ: u32 = 0x20019;
    const REG_SZ: u32 = 1;
    const REG_DWORD: u32 = 4;
    const MAX_PATH = 260;
    const MOVEFILE_REPLACE_EXISTING: u32 = 0x1;
    const SHCNE_ASSOCCHANGED: i32 = 0x08000000;

    extern "advapi32" fn RegSetKeyValueW(key: HKEY, sub: ?[*:0]const u16, name: ?[*:0]const u16, kind: u32, data: ?*const anyopaque, len: u32) callconv(.winapi) i32;
    extern "advapi32" fn RegDeleteTreeW(key: HKEY, sub: ?[*:0]const u16) callconv(.winapi) i32;
    extern "advapi32" fn RegDeleteKeyW(key: HKEY, sub: [*:0]const u16) callconv(.winapi) i32;
    extern "advapi32" fn RegOpenKeyExW(key: HKEY, sub: [*:0]const u16, options: u32, access: u32, out: *HKEY) callconv(.winapi) i32;
    extern "advapi32" fn RegCloseKey(key: HKEY) callconv(.winapi) i32;
    extern "kernel32" fn GetModuleFileNameW(module: ?*anyopaque, buf: [*]u16, len: u32) callconv(.winapi) u32;
    extern "kernel32" fn CopyFileW(from: [*:0]const u16, to: [*:0]const u16, fail_if_exists: c_int) callconv(.winapi) c_int;
    extern "kernel32" fn CreateDirectoryW(path: [*:0]const u16, attrs: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn RemoveDirectoryW(path: [*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteFileW(path: [*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetTempPathW(len: u32, buf: [*]u16) callconv(.winapi) u32;
    extern "shell32" fn SHChangeNotify(event: i32, flags: u32, a: ?*const anyopaque, b: ?*const anyopaque) callconv(.winapi) void;
};
