const std = @import("std");
const testing = std.testing;

const api = @import("../services/api.zig");
const cache = @import("../io/cache.zig");
const rename_ops = @import("../io/rename.zig");
const scan = @import("../io/scan.zig");
const util = @import("../io/util.zig");

fn appendEpisode(list: *api.EpisodeList, alloc: std.mem.Allocator, sort: f64, name: []const u8) !void {
    try list.append(alloc, .{
        .sort = sort,
        .name = try alloc.dupe(u8, name),
    });
}

fn makeLocalFileInfo(alloc: std.mem.Allocator, rel_path: []const u8) !scan.LocalFileInfo {
    const basename = std.fs.path.basename(rel_path);
    const stem = std.fs.path.stem(basename);
    const ext = std.fs.path.extension(basename);
    const full_path = try std.fs.path.join(alloc, &[_][]const u8{ "fixtures", rel_path });

    return .{
        .rel_path = try alloc.dupe(u8, rel_path),
        .name_only = try alloc.dupe(u8, stem),
        .ext = try alloc.dupe(u8, ext),
        .full_path = full_path,
    };
}

fn appendLocalFile(list: *std.ArrayList(scan.LocalFileInfo), alloc: std.mem.Allocator, rel_path: []const u8) !void {
    try list.append(alloc, try makeLocalFileInfo(alloc, rel_path));
}

fn deinitLocalFiles(alloc: std.mem.Allocator, items: *std.ArrayList(scan.LocalFileInfo)) void {
    for (items.items) |item| item.deinit(alloc);
    items.deinit(alloc);
}

fn buildSeasonCache(alloc: std.mem.Allocator) !cache.CacheData {
    var cache_data = cache.CacheData.init(alloc);
    errdefer cache_data.deinit(alloc);

    const season = api.Season{
        .id = 1001,
        .name = try alloc.dupe(u8, "测试动画"),
        .platform = try alloc.dupe(u8, "TV"),
        .eps = 2,
        .score = 8.5,
    };
    defer api.deinitSeason(alloc, season);

    var episodes = api.EpisodeList.empty;
    defer api.deinitEpisodeList(alloc, &episodes);
    try appendEpisode(&episodes, alloc, 1.0, "开端");
    try appendEpisode(&episodes, alloc, 2.0, "结尾");

    var local_files = std.ArrayList(scan.LocalFileInfo).empty;
    defer deinitLocalFiles(alloc, &local_files);
    try appendLocalFile(&local_files, alloc, "Show.S01E02.mkv");
    try appendLocalFile(&local_files, alloc, "Show.S01E02.zh-Hans.ass");
    try appendLocalFile(&local_files, alloc, "Show.S01E01.mkv");
    try appendLocalFile(&local_files, alloc, "subs/Show.S01E01.sc.ass");

    try cache.updateCache(
        alloc,
        &cache_data.seasons,
        season,
        episodes,
        local_files.items,
        util.default_video_exts[0..],
        util.default_subtitle_exts[0..],
    );

    return cache_data;
}

fn makeTestDir(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    const base = try std.fmt.allocPrint(alloc, "zig-out/test-artifacts/{s}", .{name});
    errdefer alloc.free(base);

    std.fs.cwd().deleteTree(base) catch {};
    try std.fs.cwd().makePath(base);
    return base;
}

fn writeFileWithParents(path: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        try std.fs.cwd().makePath(parent);
    }
    var file = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    try file.writeAll("test");
}

fn writeRelativeFile(alloc: std.mem.Allocator, base_dir: []const u8, rel_path: []const u8) !void {
    const path = try std.fs.path.join(alloc, &[_][]const u8{ base_dir, rel_path });
    defer alloc.free(path);
    try writeFileWithParents(path);
}

fn expectRelativeExists(alloc: std.mem.Allocator, base_dir: []const u8, rel_path: []const u8) !void {
    const path = try std.fs.path.join(alloc, &[_][]const u8{ base_dir, rel_path });
    defer alloc.free(path);
    _ = try std.fs.cwd().statFile(path);
}

fn expectRelativeMissing(alloc: std.mem.Allocator, base_dir: []const u8, rel_path: []const u8) !void {
    const path = try std.fs.path.join(alloc, &[_][]const u8{ base_dir, rel_path });
    defer alloc.free(path);
    try testing.expectError(error.FileNotFound, std.fs.cwd().statFile(path));
}

test "cache mapping keeps deterministic video and subtitle destinations" {
    const alloc = testing.allocator;

    var cache_data = try buildSeasonCache(alloc);
    defer cache_data.deinit(alloc);

    const season_info = cache_data.seasons.get("1001") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(i32, 2), season_info.total_bangumi_episodes);
    try testing.expectEqual(@as(usize, 2), season_info.episodes.count());

    const ep1 = season_info.episodes.get("E1") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("开端", ep1.bangumi_name);
    try testing.expectEqualStrings("Show.S01E01.mkv", ep1.video_src.?);
    try testing.expectEqualStrings("E1 - 开端.mkv", ep1.video_dst.?);
    const ep1_sub_dst = try std.fs.path.join(alloc, &[_][]const u8{ "subs", "E1 - 开端.sc.ass" });
    defer alloc.free(ep1_sub_dst);
    try testing.expectEqualStrings(ep1_sub_dst, ep1.subtitles.get("subs/Show.S01E01.sc.ass").?);

    const ep2 = season_info.episodes.get("E2") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("结尾", ep2.bangumi_name);
    try testing.expectEqualStrings("Show.S01E02.mkv", ep2.video_src.?);
    try testing.expectEqualStrings("E2 - 结尾.mkv", ep2.video_dst.?);
    try testing.expectEqualStrings("E2 - 结尾.zh-Hans.ass", ep2.subtitles.get("Show.S01E02.zh-Hans.ass").?);
}

test "rename applies cached mapping to real files" {
    const alloc = testing.allocator;

    var cache_data = try buildSeasonCache(alloc);
    defer cache_data.deinit(alloc);

    const target_dir = try makeTestDir(alloc, "cache-rename");
    defer {
        std.fs.cwd().deleteTree(target_dir) catch {};
        alloc.free(target_dir);
    }

    try writeRelativeFile(alloc, target_dir, "Show.S01E01.mkv");
    try writeRelativeFile(alloc, target_dir, "Show.S01E02.mkv");
    try writeRelativeFile(alloc, target_dir, "Show.S01E02.zh-Hans.ass");
    try writeRelativeFile(alloc, target_dir, "subs/Show.S01E01.sc.ass");

    const season_info = cache_data.seasons.get("1001") orelse return error.TestUnexpectedResult;
    try rename_ops.renameFilesBasedOnCache(alloc, target_dir, season_info);

    try expectRelativeMissing(alloc, target_dir, "Show.S01E01.mkv");
    try expectRelativeExists(alloc, target_dir, "E1 - 开端.mkv");
    try expectRelativeExists(alloc, target_dir, "E2 - 结尾.mkv");
    try expectRelativeExists(alloc, target_dir, "E2 - 结尾.zh-Hans.ass");
    try expectRelativeExists(alloc, target_dir, "subs/E1 - 开端.sc.ass");
}
