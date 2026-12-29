const std = @import("std");
const builtin = @import("builtin");
const log = @import("log.zig");
const rename = @import("rename.zig");
const scan = @import("scan.zig");
const cache = @import("cache.zig");
const Dir = std.Io.Dir;

/// 网页只提交此数组的零基索引，不接受客户端传回的源路径或目标路径。
pub const Entry = struct {
    src: []const u8,
    dest: []const u8,
    status: enum { planned, existing, conflict },
};

const SourceIdentity = struct {
    inode: std.Io.File.INode,
    size: u64,
    modified: std.Io.Timestamp,
    changed: std.Io.Timestamp,

    fn read(io: std.Io, path: []const u8) !SourceIdentity {
        const stat = try Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
        if (stat.kind != .file) return error.InvalidSourcePath;
        return .{ .inode = stat.inode, .size = stat.size, .modified = stat.mtime, .changed = stat.ctime };
    }

    fn verify(self: SourceIdentity, io: std.Io, path: []const u8) !void {
        const current = read(io, path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.InvalidSourcePath => return error.SourceChanged,
            else => return err,
        };
        if (!std.meta.eql(self, current)) return error.SourceChanged;
    }
};

const PlannedFile = struct {
    src: []const u8,
    dest: []const u8,
    root_len: usize,
    preview: ?struct { index: usize, source: SourceIdentity } = null,
    skip: bool = false,

    fn relativeParent(self: PlannedFile, root: []const u8) ![]const u8 {
        if (!std.mem.eql(u8, self.dest[0..self.root_len], root)) return error.InvalidOutputPath;
        var rel = self.dest[self.root_len..];
        if (Dir.path.isSep(rel[0])) rel = rel[1..];
        return Dir.path.dirname(rel) orelse error.InvalidOutputPath;
    }

    fn deinit(self: PlannedFile, alloc: std.mem.Allocator) void {
        if (self.preview != null) return; // 网页模式下由 entries 持有这两份路径。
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
    collect: bool = false,
    entries: std.ArrayList(Entry) = .empty,
    planned: usize = 0,
    conflicts: usize = 0,
    destinations: std.StringHashMapUnmanaged(enum { file, directory }) = .empty,
    pending: std.ArrayList(PlannedFile) = .empty,
    failed: bool = false,

    pub fn deinit(self: *Summary, alloc: std.mem.Allocator) void {
        for (self.entries.items) |entry| {
            alloc.free(entry.src);
            alloc.free(entry.dest);
        }
        self.entries.deinit(alloc);
        var destinations = self.destinations.iterator();
        while (destinations.next()) |entry| {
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
        const status: @FieldType(Entry, "status") = if (try exists(io, dest)) blk: {
            self.existing += 1;
            break :blk .existing;
        } else if (!try self.reserveDestination(alloc, dest)) blk: {
            self.conflicts += 1;
            break :blk .conflict;
        } else blk: {
            self.planned += 1;
            break :blk .planned;
        };

        const queue = status == .planned and !self.dry_run;
        if (queue or self.collect) {
            if (queue) try self.pending.ensureUnusedCapacity(alloc, 1);
            if (self.collect) try self.entries.ensureUnusedCapacity(alloc, 1);
            const source = try alloc.dupe(u8, src);
            errdefer alloc.free(source);
            const target = try alloc.dupe(u8, dest);
            errdefer alloc.free(target);
            if (queue) self.pending.appendAssumeCapacity(.{
                .src = source,
                .dest = target,
                .root_len = root.len,
                .preview = if (self.collect) .{ .index = self.entries.items.len, .source = try SourceIdentity.read(io, src) } else null,
            });
            if (self.collect) self.entries.appendAssumeCapacity(.{ .src = source, .dest = target, .status = status });
        }
        if (queue) return;
        const label: []const u8 = switch (status) {
            .planned => "计划创建",
            .existing => "已有跳过",
            .conflict => "本轮目标重名",
        };
        if (self.dry_run) {
            log.print("  [DRY-RUN] {s}: {s} -> {s}\n", .{ label, src, dest });
        } else {
            log.print("  [SKIP] {s}: {s} -> {s}\n", .{ label, src, dest });
        }
    }

    pub fn commit(self: *Summary, io: std.Io, alloc: std.mem.Allocator, root: []const u8) !void {
        if (self.dry_run or !self.defer_writes) return;
        if (self.collect) return error.SelectionRequired;
        if (self.failed) return error.OutputPreflightFailed;
        if (self.pending.items.len == 0) return;
        try self.commitBatch(io, alloc, root, self.pending.items);
        for (self.pending.items) |item| item.deinit(alloc);
        self.pending.clearRetainingCapacity();
    }

    /// 只从本地暂存的计划取路径；选择顺序不影响原计划的优先级。
    pub fn commitSelected(self: *Summary, io: std.Io, alloc: std.mem.Allocator, root: []const u8, indices: []const usize) !void {
        if (!self.collect or self.dry_run or !self.defer_writes) return error.SelectionRequired;
        if (self.failed) return error.OutputPreflightFailed;
        if (indices.len == 0 or indices.len > self.pending.items.len) return error.InvalidSelection;
        var selected = try std.DynamicBitSetUnmanaged.initEmpty(alloc, self.entries.items.len);
        defer selected.deinit(alloc);
        for (indices) |index| {
            if (index >= self.entries.items.len or self.entries.items[index].status != .planned or selected.isSet(index))
                return error.InvalidSelection;
            selected.set(index);
        }
        var batch = try std.ArrayList(PlannedFile).initCapacity(alloc, indices.len);
        defer batch.deinit(alloc);
        for (self.pending.items) |item| {
            const preview = item.preview orelse return error.InvalidSelection;
            if (selected.isSet(preview.index)) batch.appendAssumeCapacity(item);
        }
        if (batch.items.len != indices.len) return error.InvalidSelection;
        try self.commitBatch(io, alloc, root, batch.items);
    }

    /// 批量预检通过后才允许落盘。先只读复查整批，再按创建时的实际状态执行。
    fn commitBatch(self: *Summary, io: std.Io, alloc: std.mem.Allocator, root: []const u8, batch: []PlannedFile) !void {
        try checkRoot(io, root);
        var last: []const u8 = "";
        for (batch) |*item| {
            const rel = try item.relativeParent(root);
            if (!std.mem.eql(u8, last, rel)) {
                alloc.free(try ensureDirectory(io, alloc, root, rel, true));
                last = rel;
            }
            item.skip = try exists(io, item.dest);
            if (item.preview) |preview| {
                try preview.source.verify(io, item.src);
            } else if (!item.skip) {
                _ = try SourceIdentity.read(io, item.src);
            }
        }
        try Dir.cwd().createDirPath(io, root);
        try checkRoot(io, root);
        last = "";
        for (batch) |item| {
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
            try self.writeOne(io, item.src, item.dest);
        }
    }

    fn writeOne(self: *Summary, io: std.Io, src: []const u8, dest: []const u8) !void {
        const copied = linkOrCopy(io, src, dest) catch |err| switch (err) {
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
    if (summary.collect and !planning) return error.SelectionRequired;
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
            try summary.writeOne(io, file.full_path, dest);
        }
    }
}

fn checkRoot(io: std.Io, root: []const u8) !void {
    // 即使整个根目录还不存在，也要先检查每一级，避免 createDirPath 只创建一半。
    const path = if (builtin.os.tag == .windows and Dir.path.getWin32PathType(u8, root) == .local_device) root[4..] else root;
    var components = Dir.path.componentIterator(path);
    while (components.next()) |part| {
        if (std.mem.eql(u8, part.name, ".") or std.mem.eql(u8, part.name, "..")) continue;
        try checkComponent(part.name);
    }
    const st = Dir.cwd().statFile(io, root, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    if (st.kind != .directory) return error.InvalidOutputPath;
}

fn checkComponent(name: []const u8) !void {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
        std.mem.findScalar(u8, name, 0) != null or std.mem.findScalar(u8, name, '/') != null or
        (builtin.os.tag == .windows and (std.mem.findAny(u8, name, "\\:*?\"<>|") != null or
            name[name.len - 1] == '.' or name[name.len - 1] == ' ')))
        return error.InvalidOutputPath;
    // 目标目录尚不存在时，stat 无法发现末级文件名过长。按拼完集号、标题和字幕后缀的全名检查。
    switch (builtin.os.tag) {
        .windows, .macos => {
            const units = std.unicode.calcWtf16LeLen(name) catch return error.InvalidOutputPath;
            if (units > 255) return error.NameTooLong;
        },
        else => if (name.len > Dir.max_name_bytes) return error.NameTooLong,
    }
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

fn linkOrCopy(io: std.Io, src: []const u8, dst: []const u8) !bool {
    const cwd = Dir.cwd();
    const result = if (builtin.os.tag == .windows)
        windowsHardLink(src, dst)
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

// 与 Zig 扫描/预检共用路径解析。把绝对 NT 前缀 \??\ 换成 Win32 长路径前缀 \\?\，
// 同时保留盘符、UNC 或已带前缀的路径。普通相对路径也不能直接加前缀。
fn windowsLinkPath(path: []const u8) Dir.HardLinkError!std.Io.Threaded.WindowsPathSpace {
    var result = try std.Io.Threaded.sliceToPrefixedFileW(null, path, .{ .allow_relative = false });
    std.debug.assert(std.os.windows.hasCommonNtPrefix(u16, result.span()));
    result.data[1] = '\\';
    return result;
}

fn windowsHardLink(src: []const u8, dst: []const u8) Dir.HardLinkError!void {
    const src_w = try windowsLinkPath(src);
    const dst_w = try windowsLinkPath(dst);
    if (CreateHardLinkW(dst_w.span().ptr, src_w.span().ptr, null) != 0) return;
    return switch (std.os.windows.GetLastError()) {
        .FILE_EXISTS, .ALREADY_EXISTS => error.PathAlreadyExists,
        .NOT_SAME_DEVICE => error.CrossDevice,
        .INVALID_FUNCTION, .NOT_SUPPORTED => error.OperationUnsupported,
        .TOO_MANY_LINKS => error.LinkQuotaExceeded,
        .ACCESS_DENIED => error.AccessDenied,
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        .FILENAME_EXCED_RANGE => error.NameTooLong,
        .BAD_PATHNAME, .INVALID_NAME => error.BadPathName,
        else => error.Unexpected,
    };
}

test "overlong output components fail before any part of the batch is written" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(base);
    const root = try Dir.path.join(alloc, &.{ base, "out" });
    defer alloc.free(root);
    const src = try Dir.path.join(alloc, &.{ base, "input.mkv" });
    defer alloc.free(src);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input.mkv", .data = "video" });
    const name = @as([252]u8, @splat('a')) ++ ".mkv";
    try checkComponent(name[0..255]);
    const bad_root = try Dir.path.join(alloc, &.{ root, name });
    defer alloc.free(bad_root);
    try t.expectError(error.NameTooLong, checkRoot(t.io, bad_root));
    if (builtin.os.tag == .windows) try t.expectError(error.InvalidOutputPath, checkRoot(t.io, "ambiguous./out"));
    if (builtin.os.tag == .windows or builtin.os.tag == .macos) {
        const valid: [255][3]u8 = @splat("猫".*);
        const overlong: [128][4]u8 = @splat("🌟".*);
        try checkComponent(std.mem.asBytes(&valid));
        try t.expectError(error.NameTooLong, checkComponent(std.mem.asBytes(&overlong)));
    }
    for ([_]bool{ true, false }) |preview| {
        var summary: Summary = .{ .dry_run = preview, .defer_writes = !preview };
        defer summary.deinit(alloc);
        try t.expectError(error.NameTooLong, writeFiles(t.io, alloc, root, "Show", &.{
            previewInput(src, "short.mkv"),
            previewInput(src, name),
        }, null, &summary));
        if (!preview) try t.expectError(error.OutputPreflightFailed, summary.commit(t.io, alloc, root));
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out", .{}));
    }
}

test "Windows hard links support long source and target paths and preserve UNC prefixes" {
    if (builtin.os.tag != .windows) return;
    const t = std.testing;
    const alloc = t.allocator;
    const unc = try windowsLinkPath("\\\\server\\share\\dir\\file");
    try t.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\UNC\\server\\share\\dir\\file"), unc.span());
    const drive = try windowsLinkPath("\\\\?\\C:\\example");
    try t.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\C:\\example"), drive.span());
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = @as([140]u8, @splat('a')) ++ "/" ++ @as([124]u8, @splat('b'));
    try tmp.dir.createDirPath(t.io, dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = dir ++ "/original.mkv", .data = "test" });
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(base);
    const src = try Dir.path.join(alloc, &.{ base, dir, "original.mkv" });
    defer alloc.free(src);
    const dst = try Dir.path.join(alloc, &.{ base, dir, "linked.mkv" });
    defer alloc.free(dst);
    try windowsHardLink(src, dst);
    try t.expectEqual(2, (try tmp.dir.statFile(t.io, dir ++ "/original.mkv", .{})).nlink);
    try t.expectError(error.PathAlreadyExists, windowsHardLink(src, dst));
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

fn previewInput(src: []const u8, rel: []const u8) scan.LocalFileInfo {
    return .{ .rel_path = rel, .full_path = src, .name_only = Dir.path.stem(rel), .ext = Dir.path.extension(rel) };
}

test "web preview collects every result and only commits selected planned indices" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(base);
    const root = try Dir.path.join(alloc, &.{ base, "out" });
    defer alloc.free(root);
    try tmp.dir.createDirPath(t.io, "out/Show");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "out/Show/old.mkv", .data = "keep" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.mkv", .data = "source-a" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b.mkv", .data = "source-b" });
    var summary: Summary = .{ .collect = true, .defer_writes = true };
    defer summary.deinit(alloc);
    {
        const a = try Dir.path.join(alloc, &.{ base, "a.mkv" });
        defer alloc.free(a);
        const b = try Dir.path.join(alloc, &.{ base, "b.mkv" });
        defer alloc.free(b);
        try writeFiles(t.io, alloc, root, "Show", &.{
            previewInput(a, "old.mkv"),
            previewInput(a, "unselected/a.mkv"),
            previewInput(b, "unselected/a.mkv"),
        }, null, &summary);
        try writeFiles(t.io, alloc, root, "Show", &.{
            previewInput(b, "selected/b.mkv"),
            previewInput(b, "race.mkv"),
        }, null, &summary);
    }
    const entries = summary.entries.items;
    try t.expectEqual(5, entries.len);
    try t.expectEqual(.existing, entries[0].status);
    try t.expectEqual(.planned, entries[1].status);
    try t.expectEqual(.conflict, entries[2].status);
    try t.expectEqual(.planned, entries[3].status);
    try t.expectEqual(.planned, entries[4].status);
    try t.expectEqualStrings("a.mkv", Dir.path.basename(entries[0].src));
    try t.expectEqualStrings("b.mkv", Dir.path.basename(entries[2].src));
    try t.expectEqualStrings(entries[1].dest, entries[2].dest);
    try t.expectEqualStrings("b.mkv", Dir.path.basename(entries[3].dest));

    try t.expectError(error.SelectionRequired, summary.commit(t.io, alloc, root));
    for ([_][]const usize{ &.{}, &.{0}, &.{ 3, 2 }, &.{ 3, 3 }, &.{ 3, 5 }, &.{std.math.maxInt(usize)} }) |indices| {
        try t.expectError(error.InvalidSelection, summary.commitSelected(t.io, alloc, root, indices));
    }
    try t.expectError(error.InvalidOutputPath, summary.commitSelected(t.io, alloc, base, &.{3}));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out/Show/selected", .{}));

    // 未勾选的源文件已被移走，不能妨碍勾选项；刚刚出现的目标文件也不能覆盖。
    try tmp.dir.deleteFile(t.io, "a.mkv");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "out/Show/race.mkv", .data = "other" });
    try summary.commitSelected(t.io, alloc, root, &.{ 4, 3 });
    try t.expectEqual(1, summary.linked + summary.copied);
    try t.expectEqual(2, summary.existing);
    try t.expectEqual(1, summary.conflicts);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out/Show/unselected", .{}));
    const contents = try tmp.dir.readFileAlloc(t.io, "out/Show/selected/b.mkv", alloc, .limited(64));
    defer alloc.free(contents);
    try t.expectEqualStrings("source-b", contents);
    const kept = try tmp.dir.readFileAlloc(t.io, "out/Show/race.mkv", alloc, .limited(64));
    defer alloc.free(kept);
    try t.expectEqualStrings("other", kept);
}

test "web selection revalidates all chosen source identities before creating any output" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(base);
    const root = try Dir.path.join(alloc, &.{ base, "out" });
    defer alloc.free(root);
    const a = try Dir.path.join(alloc, &.{ base, "a.mkv" });
    defer alloc.free(a);
    const b = try Dir.path.join(alloc, &.{ base, "b.mkv" });
    defer alloc.free(b);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.mkv", .data = "first" });
    const files = [_]scan.LocalFileInfo{ previewInput(a, "first.mkv"), previewInput(b, "last.mkv") };
    for ([_]enum { replace, resize, remove }{ .replace, .resize, .remove }) |change| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "b.mkv", .data = "before" });
        var summary: Summary = .{ .collect = true, .defer_writes = true };
        defer summary.deinit(alloc);
        try writeFiles(t.io, alloc, root, "Show", &files, null, &summary);
        switch (change) {
            .replace => {
                try tmp.dir.rename("b.mkv", tmp.dir, "backup.mkv", t.io);
                try tmp.dir.writeFile(t.io, .{ .sub_path = "b.mkv", .data = "change" });
            },
            .resize => try tmp.dir.writeFile(t.io, .{ .sub_path = "b.mkv", .data = "resized" }),
            .remove => try tmp.dir.deleteFile(t.io, "b.mkv"),
        }
        try t.expectError(error.SourceChanged, summary.commitSelected(t.io, alloc, root, &.{ 0, 1 }));
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out", .{}));
        try t.expectEqual(1, (try tmp.dir.statFile(t.io, "a.mkv", .{})).nlink);
    }

    var failed: Summary = .{ .collect = true, .defer_writes = true };
    defer failed.deinit(alloc);
    try t.expectError(error.FileNotFound, writeFiles(t.io, alloc, root, "Show", &files, null, &failed));
    try t.expectError(error.OutputPreflightFailed, failed.commitSelected(t.io, alloc, root, &.{0}));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out", .{}));
}
