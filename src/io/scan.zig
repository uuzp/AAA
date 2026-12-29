const std = @import("std");

const filter = @import("filter.zig");
const util = @import("util.zig");
const media = @import("media_kind.zig");
const Dir = std.Io.Dir;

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

fn isMedia(basename: []const u8, series_hint: ?[]const u8) bool {
    if (!util.isVideoFile(basename) and !util.isSubtitleFile(basename)) return false;
    if (series_hint) |hint| {
        if (std.ascii.findIgnoreCase(basename, hint) == null) return false;
    }
    return true;
}

/// 递归扫描媒体文件；目录不可访问时不能假装扫描成功、返回空列表。
pub fn scanLocalFiles(
    io: std.Io,
    alloc: std.mem.Allocator,
    base_dir: []const u8,
    input_rel: []const u8,
    season_filter: ?u8,
    include_unmarked: bool,
    series_hint: ?[]const u8,
) !std.ArrayList(LocalFileInfo) {
    return scanFiles(io, alloc, base_dir, input_rel, .{ .season = season_filter, .include_unmarked = include_unmarked, .series_hint = series_hint });
}

/// 显式季目录与电影/OVA 目录各自单独整理，父目录仍需处理散放的正片和字幕。
pub fn scanWorkItem(io: std.Io, alloc: std.mem.Allocator, base: []const u8, wi: WorkItem, specials: []const []const u8) !std.ArrayList(LocalFileInfo) {
    return scanFiles(io, alloc, base, wi.input_rel, .{
        .season = wi.season_filter,
        .include_unmarked = wi.include_unmarked,
        .series_hint = wi.series_hint,
        .skip_units = if (Dir.path.dirname(wi.input_rel) == null) specials else null,
        .known_seasons = wi.known_seasons,
    });
}

const ScanOptions = struct {
    season: ?u8,
    include_unmarked: bool,
    series_hint: ?[]const u8,
    skip_units: ?[]const []const u8 = null,
    known_seasons: std.StaticBitSet(256) = .empty,

    fn accepts(self: ScanOptions, entry: Dir.Walker.Entry) bool {
        if (entry.kind != .file or !isMedia(entry.basename, self.series_hint)) return false;
        const sn = self.season orelse return true;
        const detected = filter.detectSeasonNumber(entry.basename) orelse return self.include_unmarked;
        if (detected == sn) return true;
        // 花絮可能标有未收录的季号。只在首个处理单元保留一次，不另建空季。
        return self.include_unmarked and !self.known_seasons.isSet(detected) and
            (media.isBonus(entry.path) or media.isSpecial(entry.path));
    }
};

fn scanFiles(
    io: std.Io,
    alloc: std.mem.Allocator,
    base_dir: []const u8,
    input_rel: []const u8,
    options: ScanOptions,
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
    var walker = try dir.walkSelectively(alloc);
    defer {
        while (walker.stack.items.len > 1) walker.leave(io);
        walker.deinit();
    }
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (options.skip_units != null and entry.depth() == 1 and separateUnit(entry.basename, options.skip_units.?)) continue;
            try walker.enter(io, entry);
            continue;
        }
        if (!options.accepts(entry)) continue;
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
    include_unmarked: bool,
    series_hint: ?[]const u8,
    known_seasons: std.StaticBitSet(256) = .empty,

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
    const term = if (season) |sn| try seasonTerm(alloc, base_name, sn) else try alloc.dupe(u8, base_name);
    return .{
        .key = key,
        .input_rel = input_rel,
        .output_rel = output_rel,
        .search_term = term,
        .season_filter = if (mixed) season else null,
        .include_unmarked = mixed and season.? == 1,
        // 文件名可能只有 S01E01；清洗后的目录名不一定出现在文件名中。
        .series_hint = null,
    };
}

fn seasonTerm(alloc: std.mem.Allocator, title: []const u8, sn: u8) ![]u8 {
    const base = try filter.seasonBase(alloc, title);
    if (base.len == 0) return base;
    defer alloc.free(base);
    return std.fmt.allocPrint(alloc, "{s} Season {d}", .{ base, sn });
}

pub fn inSpecialFolder(rel: []const u8, specials: []const []const u8) bool {
    const end = std.mem.findScalar(u8, rel, Dir.path.sep) orelse return false;
    return isConfiguredSpecial(rel[0..end], specials);
}

fn isConfiguredSpecial(name: []const u8, specials: []const []const u8) bool {
    for (specials) |special| {
        if (@import("builtin").os.tag == .windows) {
            if (std.ascii.eqlIgnoreCase(name, special)) return true;
        } else if (std.mem.eql(u8, name, special)) return true;
    }
    return false;
}

fn separateUnit(name: []const u8, specials: []const []const u8) bool {
    if (isConfiguredSpecial(name, specials)) return false;
    const kind = media.detect(name);
    return kind == .movie or kind == .ova or filter.parseSeasonFromDirName(name) != null;
}

fn kindTerm(alloc: std.mem.Allocator, title: []const u8, kind: media.Kind, child: ?[]const u8) ![]u8 {
    const base = try media.base(alloc, title);
    defer alloc.free(base);
    const label = if (kind == .movie) "Movie" else "OVA";
    if (child) |dir| {
        const text = try filter.extractAnimeName(alloc, dir);
        defer alloc.free(text);
        if (base.len == 0 or std.ascii.findIgnoreCase(text, base) != null) return alloc.dupe(u8, text);
        if (media.detect(text) == kind) return std.fmt.allocPrint(alloc, "{s} {s}", .{ base, text });
    }
    if (base.len == 0) return alloc.dupe(u8, "");
    return std.fmt.allocPrint(alloc, "{s} {s}", .{ base, label });
}

/// 同一目录无独立季标记时保留原键；不为仅在合集标签出现、没有文件的季创建空任务。
pub fn buildWorkItems(
    io: std.Io,
    alloc: std.mem.Allocator,
    base_dir: []const u8,
    top_folders: []const []const u8,
    custom_rules: []const []const u8,
    specials: []const []const u8,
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

        var found: std.StaticBitSet(256) = .empty;
        var declared: std.StaticBitSet(256) = .empty;
        filter.collectSeasons(folder, &declared);
        var has_media = false;
        var unmarked = false;
        var video_kind: ?media.Kind = null;
        var mixed_kinds = false;
        var walker = try dir.walkSelectively(alloc);
        defer {
            while (walker.stack.items.len > 1) walker.leave(io);
            walker.deinit();
        }
        while (try walker.next(io)) |entry| {
            if (entry.kind == .directory) {
                if (entry.depth() != 1 or !separateUnit(entry.basename, specials)) {
                    try walker.enter(io, entry);
                    continue;
                }
                try out.ensureUnusedCapacity(alloc, 1);
                const kind = media.detect(entry.basename);
                if (kind == .movie or kind == .ova) {
                    const term = try kindTerm(alloc, base_name, kind.?, entry.basename);
                    defer alloc.free(term);
                    out.appendAssumeCapacity(try makeWorkItem(alloc, folder, term, null, entry.basename));
                } else {
                    const sn = filter.parseSeasonFromDirName(entry.basename).?;
                    out.appendAssumeCapacity(try makeWorkItem(alloc, folder, base_name, sn, entry.basename));
                }
                continue;
            }
            if (entry.kind != .file or !isMedia(entry.basename, null)) continue;
            has_media = true;
            if (inSpecialFolder(entry.path, specials) or media.isBonus(entry.path) or media.isSpecial(entry.path)) continue;
            if (util.isVideoFile(entry.basename)) {
                const kind = media.detect(entry.basename) orelse .tv;
                if (video_kind != null and video_kind != kind) mixed_kinds = true;
                video_kind = kind;
            }
            if (filter.detectSeasonNumber(entry.basename)) |sn| found.set(sn) else unmarked = true;
        }
        if (!has_media) continue;
        if (unmarked and declared.isSet(1) and declared.count() > 1) found.set(1);

        if (found.count() < 2) {
            var adjusted: ?[]u8 = null;
            defer if (adjusted) |text| alloc.free(text);
            if (!mixed_kinds and (video_kind == .movie or video_kind == .ova) and media.detect(base_name) == null) {
                adjusted = try kindTerm(alloc, base_name, video_kind.?, null);
            } else if (found.findFirstSet()) |sn| {
                // 单独的 Season 2 文件夹或仅带 S02E 标记的一季，不能丢失季号。
                if (sn > 1 and filter.detectSeasonNumber(base_name) == null)
                    adjusted = try seasonTerm(alloc, base_name, @intCast(sn));
            }
            try out.ensureUnusedCapacity(alloc, 1);
            out.appendAssumeCapacity(try makeWorkItem(alloc, folder, adjusted orelse base_name, null, null));
        } else {
            try out.ensureUnusedCapacity(alloc, found.count());
            var seasons = found.iterator(.{});
            while (seasons.next()) |sn| {
                var item = try makeWorkItem(alloc, folder, base_name, @intCast(sn), null);
                item.include_unmarked = sn == found.findFirstSet().?;
                item.known_seasons = found;
                out.appendAssumeCapacity(item);
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

/// 判断一个文件名（不含扩展名）是否“像是”特别篇/特典正片条目。
///
/// 目标：只命中真正的特别篇(例如 特别篇1/2、SP01)，避免 OP/ED/PV/MENU/CM 等素材误伤。
pub fn isLikelySpecialEpisodeName(name_only: []const u8) bool {
    return media.isSpecial(name_only) and !media.isBonus(name_only);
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
    const items = try buildWorkItems(io, alloc, base, folders, &.{}, &.{});
    defer {
        for (items) |item| item.deinit(alloc);
        alloc.free(items);
    }
    try std.testing.expectEqual(4, items.len);
    const last = items[3];
    try std.testing.expectEqualStrings("Show Season 4", last.search_term);
    var files = try scanLocalFiles(io, alloc, base, last.input_rel, last.season_filter, last.include_unmarked, last.series_hint);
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
    const items = try buildWorkItems(io, alloc, base, &.{"Show"}, &.{}, &.{});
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

test "season directories, film and OVA are distinct while loose files stay with the parent" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const title = "[Group] Demo S01+S02 [1080p]";
    for ([_][]const u8{ "Demo - 01.mkv", "subs/Demo - 01.zh.ass", "S02/S02E01.mkv", "剧场版/movie.mkv", "OVA/OVA01.mkv" }) |path| {
        const source = try Dir.path.join(alloc, &.{ title, path });
        defer alloc.free(source);
        try tmp.dir.createDirPath(t.io, Dir.path.dirname(source).?);
        try tmp.dir.writeFile(t.io, .{ .sub_path = source, .data = "" });
    }
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(root);
    const items = try buildWorkItems(t.io, alloc, root, &.{title}, &.{}, &.{});
    defer {
        for (items) |item| item.deinit(alloc);
        alloc.free(items);
    }
    try t.expectEqual(4, items.len);
    var total: usize = 0;
    for (items) |wi| {
        var files = try scanWorkItem(t.io, alloc, root, wi, &.{});
        defer {
            for (files.items) |file| file.deinit(alloc);
            files.deinit(alloc);
        }
        total += files.items.len;
        const dir = Dir.path.basename(wi.input_rel);
        if (std.mem.eql(u8, dir, title)) {
            try t.expectEqualStrings("Demo", wi.search_term);
            try t.expectEqual(2, files.items.len);
        } else {
            try t.expectEqual(1, files.items.len);
            const expected: []const u8 = if (std.mem.eql(u8, dir, "S02")) "Demo Season 2" else if (std.mem.eql(u8, dir, "OVA")) "Demo OVA" else "Demo 剧场版";
            try t.expectEqualStrings(expected, wi.search_term);
        }
    }
    try t.expectEqual(5, total);
}

test "only seasons backed by media are queried; bare S02 files still select season two" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "Show S01-S04");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "Show S01-S04/S02E03.mkv", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(root);
    const items = try buildWorkItems(t.io, alloc, root, &.{"Show S01-S04"}, &.{}, &.{});
    defer {
        for (items) |item| item.deinit(alloc);
        alloc.free(items);
    }
    try t.expectEqual(1, items.len);
    try t.expectEqualStrings("Show Season 2", items[0].search_term);
}

test "a configured OVA directory is kept in the owner's special workflow" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "Show/OVA");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "Show/OVA/OVA01.mkv", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(root);
    const items = try buildWorkItems(t.io, alloc, root, &.{"Show"}, &.{}, &.{"OVA"});
    defer {
        for (items) |item| item.deinit(alloc);
        alloc.free(items);
    }
    try t.expectEqual(1, items.len);
    try t.expectEqualStrings("Show", items[0].search_term);
    var files = try scanWorkItem(t.io, alloc, root, items[0], &.{"OVA"});
    defer {
        for (files.items) |file| file.deinit(alloc);
        files.deinit(alloc);
    }
    try t.expectEqual(1, files.items.len);
    try t.expect(inSpecialFolder(files.items[0].rel_path, &.{"OVA"}));
}

test "mixed folders retain auxiliary files once without creating an extra season" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "Demo");
    for ([_][]const u8{ "Demo/S02E01.mkv", "Demo/S03E01.mkv", "Demo/S04 NCOP01.mkv", "Demo/Extra.ass" }) |path|
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(root);
    const items = try buildWorkItems(t.io, alloc, root, &.{"Demo"}, &.{}, &.{});
    defer {
        for (items) |item| item.deinit(alloc);
        alloc.free(items);
    }
    try t.expectEqual(2, items.len);
    for (items, 0..) |wi, i| {
        var files = try scanWorkItem(t.io, alloc, root, wi, &.{});
        defer {
            for (files.items) |file| file.deinit(alloc);
            files.deinit(alloc);
        }
        try t.expectEqual(if (i == 0) @as(usize, 3) else 1, files.items.len);
    }
}
