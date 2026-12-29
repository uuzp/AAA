const std = @import("std");
const testing = std.testing;

const api = @import("../services/api.zig");
const cache = @import("../io/cache.zig");
const link = @import("../io/link.zig");
const scan = @import("../io/scan.zig");
const util = @import("../io/util.zig");

fn appendEpisode(list: *api.EpisodeList, alloc: std.mem.Allocator, sort: f64, name: []const u8) !void {
    try list.append(alloc, .{
        .sort = sort,
        .name = try alloc.dupe(u8, name),
    });
}

fn makeLocalFileInfo(alloc: std.mem.Allocator, rel_path: []const u8) !scan.LocalFileInfo {
    const basename = std.Io.Dir.path.basename(rel_path);
    const stem = std.Io.Dir.path.stem(basename);
    const ext = std.Io.Dir.path.extension(basename);
    const full_path = try std.Io.Dir.path.join(alloc, &[_][]const u8{ "fixtures", rel_path });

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
    const ep1_sub_dst = try std.Io.Dir.path.join(alloc, &[_][]const u8{ "subs", "E1 - 开端.sc.ass" });
    defer alloc.free(ep1_sub_dst);
    try testing.expectEqualStrings(ep1_sub_dst, ep1.subtitles.get("subs/Show.S01E01.sc.ass").?);

    const ep2 = season_info.episodes.get("E2") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("结尾", ep2.bangumi_name);
    try testing.expectEqualStrings("Show.S01E02.mkv", ep2.video_src.?);
    try testing.expectEqualStrings("E2 - 结尾.mkv", ep2.video_dst.?);
    try testing.expectEqualStrings("E2 - 结尾.zh-Hans.ass", ep2.subtitles.get("Show.S01E02.zh-Hans.ass").?);
}

test "direct output creates real hard links, preserves conflicts and is repeatable" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);
    try tmp.dir.createDirPath(io, "source/subs");
    try tmp.dir.createDirPath(io, "out/测试动画");
    try tmp.dir.writeFile(io, .{ .sub_path = "out/测试动画/E2 - 结尾.mkv", .data = "keep" });
    for ([_][]const u8{ "source/Show.S01E01.mkv", "source/Show.S01E02.mkv", "source/Show.S01E02.zh-Hans.ass", "source/subs/Show.S01E01.sc.ass" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "source" });
    }
    var files = try scan.scanLocalFiles(io, alloc, base, "source", null, false, null);
    defer {
        for (files.items) |f| f.deinit(alloc);
        files.deinit(alloc);
    }
    // 真实扫描会使用平台分隔符；按本机路径重新构建映射。
    var eps = api.EpisodeList.empty;
    defer api.deinitEpisodeList(alloc, &eps);
    try appendEpisode(&eps, alloc, 1, "开端");
    try appendEpisode(&eps, alloc, 2, "结尾");
    var info = try cache.buildTempSeasonInfoForRename(alloc, 1001, "测试动画", eps, files.items, &util.default_video_exts, &util.default_subtitle_exts, "E");
    defer info.deinit(alloc);
    var summary: link.Summary = .{};
    try link.writeFiles(io, alloc, base, "out/测试动画", files.items, info, &summary);
    try testing.expectEqual(3, summary.linked);
    try testing.expectEqual(1, summary.existing);
    try link.writeFiles(io, alloc, base, "out/测试动画", files.items, info, &summary);
    try testing.expectEqual(5, summary.existing);
    try testing.expectEqual(0, summary.copied);
    const original = try tmp.dir.statFile(io, "source/Show.S01E01.mkv", .{});
    const target = try tmp.dir.statFile(io, "out/测试动画/E1 - 开端.mkv", .{});
    try testing.expectEqual(original.inode, target.inode);
    try testing.expectEqual(2, original.nlink);
    try tmp.dir.access(io, "out/测试动画/subs/E1 - 开端.sc.ass", .{});
    try tmp.dir.access(io, "out/测试动画/E2 - 结尾.zh-Hans.ass", .{});
    const kept = try tmp.dir.readFileAlloc(io, "out/测试动画/E2 - 结尾.mkv", alloc, .limited(32));
    defer alloc.free(kept);
    try testing.expectEqualStrings("keep", kept);
    try testing.expectError(error.InvalidOutputPath, link.writeFiles(io, alloc, base, "../escape", files.items, info, &summary));
}
