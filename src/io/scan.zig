const std = @import("std");

const filter = @import("filter.zig");
const util = @import("util.zig");

/// scan 模块：负责扫描目录、读取文件夹名字、构建处理单元（WorkItem）。
/// 本地扫描到的文件信息。
/// - `rel_path`：相对“扫描目录”的路径（可能包含子目录）
/// - `name_only`：不含扩展名的文件名
/// - `ext`：扩展名（包含点，例如 ".mkv"）
/// - `full_path`：用于直接访问文件系统的完整路径
pub const LocalFileInfo = struct {
    rel_path: []const u8,
    name_only: []const u8,
    ext: []const u8,
    full_path: []const u8,
    manual_episode: ?f64 = null,

    /// 释放 LocalFileInfo 内部的 owned 字符串。
    pub fn deinit(self: LocalFileInfo, alloc: std.mem.Allocator) void {
        alloc.free(self.rel_path);
        alloc.free(self.name_only);
        alloc.free(self.ext);
        alloc.free(self.full_path);
    }
};

/// 读取目录下的一级子目录名称列表。
///
/// 返回的每个字符串都由 `alloc` 分配，调用方负责释放。
pub fn readTopFolders(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![][]const u8 {
    var out = std.ArrayList([]const u8).empty;
    errdefer {
        for (out.items) |name| alloc.free(name);
        out.deinit(alloc);
    }

    const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        try out.ensureUnusedCapacity(alloc, 1);
        out.appendAssumeCapacity(try alloc.dupe(u8, entry.name));
    }
    return out.toOwnedSlice(alloc);
}

pub fn matchesMediaFile(
    basename: []const u8,
    season_filter: ?u8,
    treat_unmarked_as_s1: bool,
    series_hint: ?[]const u8,
) bool {
    if (!util.isVideoFile(basename) and !util.isSubtitleFile(basename)) return false;
    if (series_hint) |hint| {
        if (std.ascii.findIgnoreCase(basename, hint) == null) return false;
    }
    const sn = season_filter orelse return true;
    const detected = filter.detectSeasonNumber(basename) orelse return treat_unmarked_as_s1 and sn == 1;
    return detected == sn;
}

/// 递归扫描媒体文件；目录不可访问时不能假装扫描成功、返回空列表。
pub fn scanLocalFiles(
    io: std.Io,
    alloc: std.mem.Allocator,
    base_dir: []const u8,
    input_rel: []const u8,
    season_filter: ?u8,
    treat_unmarked_as_s1: bool,
    series_hint: ?[]const u8,
) !std.ArrayList(LocalFileInfo) {
    var files = std.ArrayList(LocalFileInfo).empty;
    errdefer {
        for (files.items) |file| file.deinit(alloc);
        files.deinit(alloc);
    }
    const path = try std.Io.Dir.path.join(alloc, &.{ base_dir, input_rel });
    defer alloc.free(path);
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !matchesMediaFile(entry.basename, season_filter, treat_unmarked_as_s1, series_hint)) continue;
        try files.ensureUnusedCapacity(alloc, 1);
        const rel = try alloc.dupe(u8, entry.path);
        errdefer alloc.free(rel);
        const stem = try alloc.dupe(u8, std.Io.Dir.path.stem(entry.basename));
        errdefer alloc.free(stem);
        const ext = try alloc.dupe(u8, std.Io.Dir.path.extension(entry.basename));
        errdefer alloc.free(ext);
        files.appendAssumeCapacity(.{
            .rel_path = rel,
            .name_only = stem,
            .ext = ext,
            .full_path = try std.Io.Dir.path.join(alloc, &.{ path, rel }),
        });
    }
    return files;
}

/// 一个“处理单元”。
pub const WorkItem = struct {
    key: []const u8,
    input_rel: []const u8,
    output_rel: []const u8,
    search_term: []const u8,
    season_filter: ?u8,
    treat_unmarked_as_s1: bool,
    series_hint: ?[]const u8,

    pub fn deinit(self: WorkItem, alloc: std.mem.Allocator) void {
        alloc.free(self.key);
        alloc.free(self.input_rel);
        alloc.free(self.output_rel);
        alloc.free(self.search_term);
        if (self.series_hint) |hint| alloc.free(hint);
    }
};

fn makeWorkItem(
    alloc: std.mem.Allocator,
    folder: []const u8,
    base_name: []const u8,
    season: ?u8,
    season_dir: ?[]const u8,
) !WorkItem {
    const mixed = season != null and season_dir == null;
    const input_rel = if (season_dir) |dir|
        try std.Io.Dir.path.join(alloc, &.{ folder, dir })
    else
        try alloc.dupe(u8, folder);
    errdefer alloc.free(input_rel);
    const key = if (mixed)
        try std.fmt.allocPrint(alloc, "{s}::S{d}", .{ folder, season.? })
    else
        try alloc.dupe(u8, input_rel);
    errdefer alloc.free(key);
    const output_rel = if (mixed)
        try std.fmt.allocPrint(alloc, "{s}{c}Season {d}", .{ folder, std.Io.Dir.path.sep, season.? })
    else
        try alloc.dupe(u8, input_rel);
    errdefer alloc.free(output_rel);
    const term = if ((season orelse 1) > 1)
        try std.fmt.allocPrint(alloc, "{s} Season {d}", .{ base_name, season.? })
    else
        try alloc.dupe(u8, base_name);
    return .{
        .key = key,
        .input_rel = input_rel,
        .output_rel = output_rel,
        .search_term = term,
        .season_filter = if (mixed) season else null,
        .treat_unmarked_as_s1 = mixed and season.? == 1,
        // 文件名可能只有 S01E01；清洗后的目录名不一定出现在文件名中。
        .series_hint = null,
    };
}

/// 明确的季目录优先；否则从同目录混放的媒体文件识别全部季号。
pub fn buildWorkItems(
    io: std.Io,
    alloc: std.mem.Allocator,
    base_dir: []const u8,
    top_folders: []const []const u8,
    custom_rules: []const []const u8,
) ![]WorkItem {
    var out = std.ArrayList(WorkItem).empty;
    errdefer {
        for (out.items) |item| item.deinit(alloc);
        out.deinit(alloc);
    }

    for (top_folders) |folder| {
        const path = try std.Io.Dir.path.join(alloc, &.{ base_dir, folder });
        defer alloc.free(path);
        const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);

        const raw_name = try filter.extractAnimeName(alloc, folder);
        defer alloc.free(raw_name);
        const base_name = try filter.applyCustomRules(alloc, raw_name, custom_rules);
        defer alloc.free(base_name);

        var has_season_dirs = false;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            const season = filter.parseSeasonFromDirName(entry.name) orelse continue;
            try out.ensureUnusedCapacity(alloc, 1);
            out.appendAssumeCapacity(try makeWorkItem(alloc, folder, base_name, season, entry.name));
            has_season_dirs = true;
        }
        if (has_season_dirs) continue;

        // 不在第 3 季或第 600 个文件处提前结束，否则后续季会被过滤掉。
        var found: std.StaticBitSet(256) = .empty;
        var walker = try dir.walk(alloc);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !matchesMediaFile(entry.basename, null, false, null)) continue;
            if (filter.detectSeasonNumber(entry.basename)) |sn| found.set(sn);
        }

        // 兼容目录上直接标记 S01+S02 的合集。
        for (folder, 0..) |c, i| {
            if (c != 'S' and c != 's') continue;
            var end = i + 1;
            while (end < folder.len and std.ascii.isDigit(folder[end])) : (end += 1) {}
            if (end == i + 1) continue;
            const sn = std.fmt.parseInt(u8, folder[i + 1 .. end], 10) catch continue;
            if (sn > 0) found.set(sn);
        }

        if (found.count() < 2) {
            try out.ensureUnusedCapacity(alloc, 1);
            out.appendAssumeCapacity(try makeWorkItem(alloc, folder, base_name, null, null));
        } else {
            try out.ensureUnusedCapacity(alloc, found.count());
            var seasons = found.iterator(.{});
            while (seasons.next()) |sn| {
                out.appendAssumeCapacity(try makeWorkItem(alloc, folder, base_name, @intCast(sn), null));
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

/// 判断一个文件名（不含扩展名）是否“像是”特别篇/特典正片条目。
///
/// 目标：只命中真正的特别篇(例如 特别篇1/2、SP01)，避免 OP/ED/PV/MENU/CM 等素材误伤。
pub fn isLikelySpecialEpisodeName(name_only: []const u8) bool {
    if (name_only.len == 0) return false;

    // 明确关键词：特别篇/特別篇
    if (util.containsIgnoreCase(name_only, "特别篇") or util.containsIgnoreCase(name_only, "特別篇")) return true;

    // SPxx：允许大小写。
    // 用简单规则避免把 "...S1..." 之类误判：必须包含 "SP" 连在一起且后面跟数字。
    if (util.containsIgnoreCase(name_only, "SP")) {
        var i: usize = 0;
        while (i + 2 < name_only.len) : (i += 1) {
            const c0 = name_only[i];
            const c1 = name_only[i + 1];
            if (!((c0 == 'S' or c0 == 's') and (c1 == 'P' or c1 == 'p'))) continue;
            if (std.ascii.isDigit(name_only[i + 2])) return true;
        }
    }

    return false;
}

test "mixed folders include every season, bare filenames and nested subtitles" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Show/subs");
    for ([_][]const u8{ "Show/S01E01.mkv", "Show/S02E01.mkv", "Show/S03E01.mkv", "Show/S04E01.mkv", "Show/subs/S04E01.sc.ass", "Show/S09E01.nfo" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);
    const folders = try readTopFolders(io, alloc, base);
    defer {
        for (folders) |name| alloc.free(name);
        alloc.free(folders);
    }
    const items = try buildWorkItems(io, alloc, base, folders, &.{});
    defer {
        for (items) |item| item.deinit(alloc);
        alloc.free(items);
    }
    try std.testing.expectEqual(4, items.len);
    const last = items[3];
    try std.testing.expectEqualStrings("Show Season 4", last.search_term);
    var files = try scanLocalFiles(io, alloc, base, last.input_rel, last.season_filter, last.treat_unmarked_as_s1, last.series_hint);
    defer {
        for (files.items) |file| file.deinit(alloc);
        files.deinit(alloc);
    }
    try std.testing.expectEqual(2, files.items.len);
    try std.testing.expectError(error.FileNotFound, scanLocalFiles(io, alloc, base, "missing", null, false, null));
}

test "season subdirectories and special episode filtering" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Show/第2季/Bonus");
    for ([_][]const u8{ "Show/第2季/Bonus/ED01.mkv", "Show/第2季/Bonus/SP01.mkv", "Show/第2季/Bonus/特別篇2.srt" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);
    const items = try buildWorkItems(io, alloc, base, &.{"Show"}, &.{});
    defer {
        for (items) |item| item.deinit(alloc);
        alloc.free(items);
    }
    try std.testing.expectEqual(1, items.len);
    try std.testing.expectEqualStrings("Show Season 2", items[0].search_term);
    var files = try scanLocalFiles(io, alloc, base, items[0].input_rel, null, false, null);
    defer {
        for (files.items) |file| file.deinit(alloc);
        files.deinit(alloc);
    }
    var count: usize = 0;
    for (files.items) |file| {
        if (isLikelySpecialEpisodeName(file.name_only)) count += 1;
    }
    try std.testing.expectEqual(3, files.items.len);
    try std.testing.expectEqual(2, count);
}
