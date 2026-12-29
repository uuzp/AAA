const std = @import("std");
const builtin = @import("builtin");
const log = @import("log.zig");
const rename = @import("rename.zig");
const scan = @import("scan.zig");
const cache = @import("cache.zig");
const Dir = std.Io.Dir;

const PlannedFile = struct {
    src: []const u8,
    dest: []const u8,
    root_len: usize,
    skip: bool = false,

    fn relativeParent(self: PlannedFile, root: []const u8) ![]const u8 {
        if (!std.mem.eql(u8, self.dest[0..self.root_len], root)) return error.InvalidOutputPath;
        var rel = self.dest[self.root_len..];
        if (Dir.path.isSep(rel[0])) rel = rel[1..];
        return Dir.path.dirname(rel) orelse error.InvalidOutputPath;
    }

    fn deinit(self: PlannedFile, alloc: std.mem.Allocator) void {
        alloc.free(self.src);
        alloc.free(self.dest);
    }
};

pub const Summary = struct {
    linked: usize = 0,
    copied: usize = 0,
    existing: usize = 0,
    dry_run: bool = false,
    defer_writes: bool = false,
    planned: usize = 0,
    conflicts: usize = 0,
    destinations: std.StringHashMapUnmanaged(enum { file, directory }) = .empty,
    pending: std.ArrayList(PlannedFile) = .empty,
    failed: bool = false,

    pub fn deinit(self: *Summary, alloc: std.mem.Allocator) void {
        var entries = self.destinations.iterator();
        while (entries.next()) |entry| {
            // 目录键借用首个包含它的文件键前缀。
            if (entry.value_ptr.* == .file) alloc.free(entry.key_ptr.*);
        }
        self.destinations.deinit(alloc);
        for (self.pending.items) |item| item.deinit(alloc);
        self.pending.deinit(alloc);
    }

    /// 先检查整条路径，再占用文件和其所有父目录；文件与目录重名也按先到先得。
    fn reserveDestination(self: *Summary, alloc: std.mem.Allocator, dest: []const u8) !bool {
        const key = if (builtin.os.tag == .windows) blk: {
            const wide = try std.unicode.wtf8ToWtf16LeAlloc(alloc, dest);
            defer alloc.free(wide);
            for (wide) |*c| c.* = if (c.* == '/') '\\' else std.os.windows.toUpperWtf16(c.*);
            break :blk try std.unicode.wtf16LeToWtf8Alloc(alloc, wide);
        } else try alloc.dupe(u8, dest);
        var reserved = false;
        defer if (!reserved) alloc.free(key);
        if (self.destinations.contains(key)) return false;
        var parent_count: u32 = 0;
        var path: []const u8 = key;
        while (Dir.path.dirname(path)) |parent| {
            if (self.destinations.get(parent)) |kind| {
                if (kind == .file) return false;
                break;
            }
            parent_count += 1;
            path = parent;
        }
        try self.destinations.ensureUnusedCapacity(alloc, 1 + parent_count);
        self.destinations.putAssumeCapacityNoClobber(key, .file);
        reserved = true;
        path = key;
        for (0..parent_count) |_| {
            path = Dir.path.dirname(path).?;
            self.destinations.putAssumeCapacityNoClobber(path, .directory);
        }
        return true;
    }

    fn plan(self: *Summary, io: std.Io, alloc: std.mem.Allocator, root: []const u8, src: []const u8, dest: []const u8) !void {
        const status: []const u8 = if (try exists(io, dest)) blk: {
            self.existing += 1;
            break :blk "已有跳过";
        } else if (!try self.reserveDestination(alloc, dest)) blk: {
            self.conflicts += 1;
            break :blk "本轮目标重名";
        } else blk: {
            self.planned += 1;
            if (!self.dry_run) {
                try self.pending.ensureUnusedCapacity(alloc, 1);
                const source = try alloc.dupe(u8, src);
                errdefer alloc.free(source);
                self.pending.appendAssumeCapacity(.{
                    .src = source,
                    .dest = try alloc.dupe(u8, dest),
                    .root_len = root.len,
                });
                return;
            }
            break :blk "计划创建";
        };
        if (self.dry_run) {
            log.print("  [DRY-RUN] {s}: {s} -> {s}\n", .{ status, src, dest });
        } else {
            log.print("  [SKIP] {s}: {s} -> {s}\n", .{ status, src, dest });
        }
    }

    /// 批量预检通过后才允许落盘。先只读复查整批，再按创建时的实际状态执行。
    pub fn commit(self: *Summary, io: std.Io, alloc: std.mem.Allocator, root: []const u8) !void {
        if (self.dry_run or !self.defer_writes) return;
        if (self.failed) return error.OutputPreflightFailed;
        if (self.pending.items.len == 0) return;
        try checkRoot(io, root);
        var last: []const u8 = "";
        for (self.pending.items) |*item| {
            const rel = try item.relativeParent(root);
            if (!std.mem.eql(u8, last, rel)) {
                alloc.free(try ensureDirectory(io, alloc, root, rel, true));
                last = rel;
            }
            item.skip = try exists(io, item.dest);
            if (item.skip) continue;
            const source = try Dir.cwd().statFile(io, item.src, .{ .follow_symlinks = false });
            if (source.kind != .file) return error.InvalidSourcePath;
        }
        try Dir.cwd().createDirPath(io, root);
        try checkRoot(io, root);
        last = "";
        for (self.pending.items) |item| {
            if (item.skip) {
                self.existing += 1;
                log.print("  [SKIP] 已存在，保留原文件: {s}\n", .{item.dest});
                continue;
            }
            const rel = try item.relativeParent(root);
            if (!std.mem.eql(u8, last, rel)) {
                alloc.free(try ensureDirectory(io, alloc, root, rel, false));
                last = rel;
            }
            try self.writeOne(io, alloc, item.src, item.dest);
        }
        for (self.pending.items) |item| item.deinit(alloc);
        self.pending.clearRetainingCapacity();
    }

    fn writeOne(self: *Summary, io: std.Io, alloc: std.mem.Allocator, src: []const u8, dest: []const u8) !void {
        const copied = linkOrCopy(io, alloc, src, dest) catch |err| switch (err) {
            error.PathAlreadyExists => {
                self.existing += 1;
                log.print("  [SKIP] 已存在，保留原文件: {s}\n", .{dest});
                return;
            },
            else => {
                log.err("无法输出 {s} -> {s}: {s}\n", .{ src, dest, @errorName(err) });
                return err;
            },
        };
        if (copied) self.copied += 1 else self.linked += 1;
    }
};

/// 复用已扫描的文件，按最终名称预演、暂存计划或直接写入；不覆盖已有文件。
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
    const planning = summary.dry_run or summary.defer_writes;
    errdefer if (summary.defer_writes) {
        summary.failed = true;
    };
    if (planning) try checkRoot(io, root);
    var names = try rename.buildNames(alloc, info);
    defer names.deinit();
    const target = try ensureDirectory(io, alloc, root, folder, planning);
    defer alloc.free(target);

    var prev_parent: []const u8 = "";
    var subdir: ?[]u8 = null;
    defer if (subdir) |p| alloc.free(p);

    for (files) |file| {
        const parent = Dir.path.dirname(file.rel_path) orelse "";
        if (!std.mem.eql(u8, parent, prev_parent)) {
            if (subdir) |p| alloc.free(p);
            subdir = null;
            if (parent.len != 0) subdir = try ensureDirectory(io, alloc, target, parent, planning);
            prev_parent = parent;
        }
        const name = names.get(file.rel_path) orelse Dir.path.basename(file.rel_path);
        try checkComponent(name);
        const dest = try Dir.path.join(alloc, &.{ subdir orelse target, name });
        defer alloc.free(dest);

        if (planning) {
            try summary.plan(io, alloc, root, file.full_path, dest);
        } else {
            try summary.writeOne(io, alloc, file.full_path, dest);
        }
    }
}

fn checkRoot(io: std.Io, root: []const u8) !void {
    const st = Dir.cwd().statFile(io, root, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    if (st.kind != .directory) return error.InvalidOutputPath;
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

test "deferred output owns paths, reserves directories and preserves files created before commit" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(base);
    const root = try Dir.path.join(alloc, &.{ base, "out" });
    defer alloc.free(root);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input.mkv", .data = "video" });
    var summary: Summary = .{ .defer_writes = true };
    defer summary.deinit(alloc);
    {
        const src = try Dir.path.join(alloc, &.{ base, "input.mkv" });
        defer alloc.free(src);
        const files = [_]scan.LocalFileInfo{
            .{ .rel_path = "E01.mkv", .name_only = "E01", .ext = ".mkv", .full_path = src },
            .{ .rel_path = "subs/E02.ass", .name_only = "E02", .ext = ".ass", .full_path = src },
            .{ .rel_path = "E03.mkv", .name_only = "E03", .ext = ".mkv", .full_path = src },
        };
        try writeFiles(t.io, alloc, root, "Show", &files, null, &summary);
        // 两个方向的文件/目录重名，以及另一个工作单元的同名文件。
        const conflicts = [_]scan.LocalFileInfo{
            .{ .rel_path = "E01.mkv/extra.srt", .name_only = "extra", .ext = ".srt", .full_path = src },
            .{ .rel_path = "subs", .name_only = "subs", .ext = "", .full_path = src },
            files[0],
        };
        try writeFiles(t.io, alloc, root, "Show", &conflicts, null, &summary);
    }
    try t.expectEqual(3, summary.planned);
    try t.expectEqual(3, summary.conflicts);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out", .{}));
    try t.expectEqual(1, (try tmp.dir.statFile(t.io, "input.mkv", .{})).nlink);
    try tmp.dir.createDirPath(t.io, "out/Show");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "out/Show/E03.mkv", .data = "race" });
    try summary.commit(t.io, alloc, root);
    try summary.commit(t.io, alloc, root);
    try t.expectEqual(2, summary.linked + summary.copied);
    try t.expectEqual(1, summary.existing);
    try tmp.dir.access(t.io, "out/Show/E01.mkv", .{});
    try tmp.dir.access(t.io, "out/Show/subs/E02.ass", .{});
    const kept = try tmp.dir.readFileAlloc(t.io, "out/Show/E03.mkv", alloc, .limited(32));
    defer alloc.free(kept);
    try t.expectEqualStrings("race", kept);
}

test "deferred output never starts a batch after a failed preflight or lost source" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(base);
    const root = try Dir.path.join(alloc, &.{ base, "missing", "out" });
    defer alloc.free(root);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input.mkv", .data = "video" });
    const src = try Dir.path.join(alloc, &.{ base, "input.mkv" });
    defer alloc.free(src);
    const files = [_]scan.LocalFileInfo{
        .{ .rel_path = "E01.mkv", .name_only = "E01", .ext = ".mkv", .full_path = src },
    };
    var failed: Summary = .{ .defer_writes = true };
    defer failed.deinit(alloc);
    try writeFiles(t.io, alloc, root, "Show", &files, null, &failed);
    try t.expectError(error.InvalidOutputPath, writeFiles(t.io, alloc, root, "../escape", &files, null, &failed));
    try t.expectError(error.OutputPreflightFailed, failed.commit(t.io, alloc, root));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "missing", .{}));

    var pending: Summary = .{ .defer_writes = true };
    defer pending.deinit(alloc);
    try writeFiles(t.io, alloc, root, "Show", &files, null, &pending);
    try t.expectError(error.InvalidOutputPath, pending.commit(t.io, alloc, base));
    try tmp.dir.deleteFile(t.io, "input.mkv");
    try t.expectError(error.FileNotFound, pending.commit(t.io, alloc, root));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "missing", .{}));
}
