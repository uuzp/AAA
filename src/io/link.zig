const std = @import("std");
const builtin = @import("builtin");
const log = @import("log.zig");
const rename = @import("rename.zig");
const scan = @import("scan.zig");
const cache = @import("cache.zig");
const Dir = std.Io.Dir;

pub const Summary = struct {
    linked: usize = 0,
    copied: usize = 0,
    existing: usize = 0,
};

/// 直接按最终名称写入。复用已扫描的文件，不清空目录，也不覆盖已有文件。
pub fn writeFiles(
    io: std.Io,
    alloc: std.mem.Allocator,
    root: []const u8,
    folder: []const u8,
    files: []const scan.LocalFileInfo,
    info: ?cache.CachedSeasonInfo,
    summary: *Summary,
) !void {
    if (files.len == 0) return;
    var names = try rename.buildNames(alloc, info);
    defer names.deinit();
    const target = try ensureDirectory(io, alloc, root, folder);
    defer alloc.free(target);

    var prev_parent: []const u8 = "";
    var subdir: ?[]u8 = null;
    defer if (subdir) |p| alloc.free(p);

    for (files) |file| {
        const parent = Dir.path.dirname(file.rel_path) orelse "";
        if (!std.mem.eql(u8, parent, prev_parent)) {
            if (subdir) |p| alloc.free(p);
            subdir = null;
            if (parent.len != 0) subdir = try ensureDirectory(io, alloc, target, parent);
            prev_parent = parent;
        }
        const name = names.get(file.rel_path) orelse Dir.path.basename(file.rel_path);
        try checkComponent(name);
        const dest = try Dir.path.join(alloc, &.{ subdir orelse target, name });
        defer alloc.free(dest);

        const copied = linkOrCopy(io, alloc, file.full_path, dest) catch |err| switch (err) {
            error.PathAlreadyExists => {
                summary.existing += 1;
                log.print("  [SKIP] 已存在，保留原文件: {s}\n", .{dest});
                continue;
            },
            else => {
                log.err("无法输出 {s} -> {s}: {s}\n", .{ file.full_path, dest, @errorName(err) });
                return err;
            },
        };
        if (copied) summary.copied += 1 else summary.linked += 1;
    }
}

fn checkComponent(name: []const u8) !void {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
        std.mem.findScalar(u8, name, 0) != null or std.mem.findScalar(u8, name, '/') != null or
        (builtin.os.tag == .windows and std.mem.findAny(u8, name, "\\:") != null))
        return error.InvalidOutputPath;
}

/// 拒绝沿输出子目录中的符号链接写到其它目录。
fn ensureDirectory(io: std.Io, alloc: std.mem.Allocator, root: []const u8, rel: []const u8) ![]u8 {
    if (Dir.path.isAbsolute(rel)) return error.InvalidOutputPath;
    const cwd = Dir.cwd();
    var path = try alloc.dupe(u8, root);
    errdefer alloc.free(path);
    var parts = std.mem.splitAny(u8, rel, if (builtin.os.tag == .windows) "/\\" else "/");
    while (parts.next()) |part| {
        try checkComponent(part);
        const next = try Dir.path.join(alloc, &.{ path, part });
        alloc.free(path);
        path = next;
        cwd.createDir(io, path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                const st = try cwd.statFile(io, path, .{ .follow_symlinks = false });
                if (st.kind != .directory) return error.InvalidOutputPath;
            },
            else => return err,
        };
    }
    return path;
}

fn linkOrCopy(io: std.Io, alloc: std.mem.Allocator, src: []const u8, dst: []const u8) !bool {
    const cwd = Dir.cwd();
    const result = if (builtin.os.tag == .windows)
        windowsHardLink(alloc, src, dst)
    else
        cwd.hardLink(src, cwd, dst, io, .{});
    result catch |err| switch (err) {
        error.CrossDevice, error.OperationUnsupported, error.LinkQuotaExceeded, error.AccessDenied, error.PermissionDenied => {
            // copyFile 先复制到临时文件再提交；跨卷重跑时不要白拷整部视频。
            // 检查后仍使用 replace=false，防止并发创建时覆盖目标。
            if (cwd.statFile(io, dst, .{ .follow_symlinks = false })) |_| {
                return error.PathAlreadyExists;
            } else |stat_err| {
                if (stat_err != error.FileNotFound) return stat_err;
            }
            log.warn("无法硬链接 ({s})，改为复制: {s}\n", .{ @errorName(err), dst });
            try cwd.copyFile(src, cwd, dst, io, .{ .replace = false });
            return true;
        },
        else => return err,
    };
    return false;
}

// Zig 0.17.1 的 Threaded.dirHardLink 在 Windows 上直接返回 OperationUnsupported。
// MoveFileExW 的 MOVEFILE_CREATE_HARDLINK 标志是保留值，不会创建硬链接。
extern "kernel32" fn CreateHardLinkW(new: [*:0]const u16, existing: [*:0]const u16, security: ?*anyopaque) callconv(.winapi) c_int;

fn windowsHardLink(alloc: std.mem.Allocator, src: []const u8, dst: []const u8) (Dir.HardLinkError || std.mem.Allocator.Error || error{InvalidWtf8})!void {
    const src_w = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, src);
    defer alloc.free(src_w);
    const dst_w = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, dst);
    defer alloc.free(dst_w);
    if (CreateHardLinkW(dst_w.ptr, src_w.ptr, null) != 0) return;
    return switch (std.os.windows.GetLastError()) {
        .FILE_EXISTS, .ALREADY_EXISTS => error.PathAlreadyExists,
        .NOT_SAME_DEVICE => error.CrossDevice,
        .INVALID_FUNCTION, .NOT_SUPPORTED => error.OperationUnsupported,
        .TOO_MANY_LINKS => error.LinkQuotaExceeded,
        .ACCESS_DENIED => error.AccessDenied,
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        else => error.Unexpected,
    };
}
