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
    dry_run: bool = false,
    planned: usize = 0,
    conflicts: usize = 0,
    destinations: std.StringHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *Summary, alloc: std.mem.Allocator) void {
        var keys = self.destinations.keyIterator();
        while (keys.next()) |key| alloc.free(key.*);
        self.destinations.deinit(alloc);
    }

    /// 预演不落盘，需在整次运行中记住先前工作单元占用的目标路径。
    fn firstDestination(self: *Summary, alloc: std.mem.Allocator, dest: []const u8) !bool {
        const key = if (builtin.os.tag == .windows) blk: {
            const wide = try std.unicode.wtf8ToWtf16LeAlloc(alloc, dest);
            defer alloc.free(wide);
            for (wide) |*c| c.* = if (c.* == '/') '\\' else std.os.windows.toUpperWtf16(c.*);
            break :blk try std.unicode.wtf16LeToWtf8Alloc(alloc, wide);
        } else try alloc.dupe(u8, dest);
        errdefer alloc.free(key);
        if ((try self.destinations.getOrPut(alloc, key)).found_existing) {
            alloc.free(key);
            return false;
        }
        return true;
    }

    fn preview(self: *Summary, io: std.Io, alloc: std.mem.Allocator, src: []const u8, dest: []const u8) !void {
        const status: []const u8 = if (!try self.firstDestination(alloc, dest)) blk: {
            self.conflicts += 1;
            break :blk "本轮目标重名";
        } else if (try exists(io, dest)) blk: {
            self.existing += 1;
            break :blk "已有跳过";
        } else blk: {
            self.planned += 1;
            break :blk "计划创建";
        };
        log.print("  [DRY-RUN] {s}: {s} -> {s}\n", .{ status, src, dest });
    }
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
    const target = try ensureDirectory(io, alloc, root, folder, summary.dry_run);
    defer alloc.free(target);

    var prev_parent: []const u8 = "";
    var subdir: ?[]u8 = null;
    defer if (subdir) |p| alloc.free(p);

    for (files) |file| {
        const parent = Dir.path.dirname(file.rel_path) orelse "";
        if (!std.mem.eql(u8, parent, prev_parent)) {
            if (subdir) |p| alloc.free(p);
            subdir = null;
            if (parent.len != 0) subdir = try ensureDirectory(io, alloc, target, parent, summary.dry_run);
            prev_parent = parent;
        }
        const name = names.get(file.rel_path) orelse Dir.path.basename(file.rel_path);
        try checkComponent(name);
        const dest = try Dir.path.join(alloc, &.{ subdir orelse target, name });
        defer alloc.free(dest);

        if (summary.dry_run) {
            try summary.preview(io, alloc, file.full_path, dest);
            continue;
        }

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
fn ensureDirectory(io: std.Io, alloc: std.mem.Allocator, root: []const u8, rel: []const u8, dry_run: bool) ![]u8 {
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
        if (!dry_run) {
            if (cwd.createDir(io, path, .default_dir)) |_| {
                continue;
            } else |err| {
                if (err != error.PathAlreadyExists) return err;
            }
        }
        const st = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| {
            if (dry_run and err == error.FileNotFound) continue;
            return err;
        };
        if (st.kind != .directory) return error.InvalidOutputPath;
    }
    return path;
}

fn exists(io: std.Io, path: []const u8) !bool {
    _ = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return false;
        return err;
    };
    return true;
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
            if (try exists(io, dst)) return error.PathAlreadyExists;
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

test "dry run leaves missing directories absent and identifies existing and repeated destinations" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(base);
    try tmp.dir.createDirPath(t.io, "out/Show");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "out/Show/E01.mkv", .data = "keep" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "original.mkv", .data = "video" });
    const src = try Dir.path.join(alloc, &.{ base, "original.mkv" });
    defer alloc.free(src);
    var summary: Summary = .{ .dry_run = true };
    defer summary.deinit(alloc);
    const files = [_]scan.LocalFileInfo{
        .{ .rel_path = "E01.mkv", .name_only = "E01", .ext = ".mkv", .full_path = src },
        .{ .rel_path = "subs/Épisode.ass", .name_only = "Épisode", .ext = ".ass", .full_path = src },
    };
    try writeFiles(t.io, alloc, base, "out/Show", &files, null, &summary);
    try t.expectEqual(1, summary.existing);
    try t.expectEqual(1, summary.planned);
    try t.expectEqual(0, summary.conflicts);
    try writeFiles(t.io, alloc, base, "out/Show", files[1..], null, &summary);
    try t.expectEqual(1, summary.conflicts);
    const variants = [_]scan.LocalFileInfo{
        .{ .rel_path = "SUBS/épisode.ASS", .name_only = "épisode", .ext = ".ASS", .full_path = src },
    };
    try writeFiles(t.io, alloc, base, "out/show", &variants, null, &summary);
    try t.expectEqual(if (builtin.os.tag == .windows) @as(usize, 2) else 1, summary.conflicts);
    const root = try Dir.path.join(alloc, &.{ base, "not-yet" });
    defer alloc.free(root);
    try writeFiles(t.io, alloc, root, "Show", &files, null, &summary);
    try t.expectEqual(if (builtin.os.tag == .windows) @as(usize, 3) else 4, summary.planned);
    try t.expectEqual(0, summary.linked + summary.copied);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "not-yet", .{}));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out/Show/subs", .{}));
    try t.expectEqual(1, (try tmp.dir.statFile(t.io, "original.mkv", .{})).nlink);
    const kept = try tmp.dir.readFileAlloc(t.io, "out/Show/E01.mkv", alloc, .limited(32));
    defer alloc.free(kept);
    try t.expectEqualStrings("keep", kept);
    try t.expectError(error.InvalidOutputPath, writeFiles(t.io, alloc, base, "out/../escape", &files, null, &summary));
    try t.expectError(error.InvalidOutputPath, writeFiles(t.io, alloc, base, "original.mkv", &files, null, &summary));
}

test "preview and actual output both reject a symlinked subdirectory" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(base);
    try tmp.dir.createDirPath(t.io, "outside");
    tmp.dir.symLink(t.io, "outside", "redirect", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    const files = [_]scan.LocalFileInfo{
        .{ .rel_path = "E01.mkv", .name_only = "E01", .ext = ".mkv", .full_path = "missing.mkv" },
    };
    var summary: Summary = .{ .dry_run = true };
    defer summary.deinit(alloc);
    try t.expectError(error.InvalidOutputPath, writeFiles(t.io, alloc, base, "redirect", &files, null, &summary));
    summary.dry_run = false;
    try t.expectError(error.InvalidOutputPath, writeFiles(t.io, alloc, base, "redirect", &files, null, &summary));
}
