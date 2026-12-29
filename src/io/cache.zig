const std = @import("std");

const api = @import("../services/api.zig");
const scan = @import("scan.zig");

pub const model = @import("cache/model.zig");
pub const matcher = @import("cache/matcher.zig");
pub const store = @import("cache/store.zig");

pub const current_cache_version = model.current_cache_version;
pub const CachedEpisodeInfo = model.CachedEpisodeInfo;
pub const CachedSeasonInfo = model.CachedSeasonInfo;
pub const WorkItemCacheEntry = model.WorkItemCacheEntry;
pub const CacheData = model.CacheData;
pub const YamlCache = model.YamlCache;

pub fn buildTempSeasonInfoForRename(
    alloc: std.mem.Allocator,
    season_id: i32,
    season_name: []const u8,
    episodes: api.EpisodeList,
    local_files: []scan.LocalFileInfo,
    videoExts: []const []const u8,
    subtitleExts: []const []const u8,
    prefix: []const u8,
) !CachedSeasonInfo {
    return matcher.buildTempSeasonInfoForRename(
        alloc,
        season_id,
        season_name,
        episodes,
        local_files,
        videoExts,
        subtitleExts,
        prefix,
    );
}

pub const saveCache = store.saveCache;
pub const loadCache = store.loadCache;
pub const saveYamlCache = store.saveYamlCache;
pub const loadYamlCache = store.loadYamlCache;

/// 只报告 Bangumi 正片列表中没有对应视频的集号，不根据总数猜测未播集数。
/// 只有字幕也算缺集。调用方负责释放返回的切片。
pub fn missingEpisodes(alloc: std.mem.Allocator, info: CachedSeasonInfo) ![]f64 {
    var missing: std.ArrayList(f64) = .empty;
    errdefer missing.deinit(alloc);
    var it = info.episodes.iterator();
    while (it.next()) |entry| {
        if (!std.mem.startsWith(u8, entry.key_ptr.*, "E")) continue;
        const episode = entry.value_ptr;
        if (episode.video_src == null) try missing.append(alloc, episode.bangumi_sort);
    }
    std.mem.sort(f64, missing.items, {}, std.sort.asc(f64));
    return missing.toOwnedSlice(alloc);
}

/// 用一季的 Bangumi 数据 + 本地扫描结果更新 seasons_cache。
///
/// 行为：
/// - 构建该季的 episodes 映射（含 video_src/video_dst/subtitles）
/// - 若该 season 已存在则释放旧数据并覆盖
pub fn updateCache(
    alloc: std.mem.Allocator,
    seasons_cache: *std.StringHashMap(CachedSeasonInfo),
    season: api.Season,
    episodes: api.EpisodeList,
    localFiles: []scan.LocalFileInfo,
    videoExts: []const []const u8,
    subtitleExts: []const []const u8,
) !void {
    var replacement = try matcher.buildTempSeasonInfoForRename(
        alloc,
        season.id,
        season.name,
        episodes,
        localFiles,
        videoExts,
        subtitleExts,
        "E",
    );
    errdefer replacement.deinit(alloc);

    var key_buf: [32]u8 = undefined;
    const key_slice = try std.fmt.bufPrint(&key_buf, "{d}", .{season.id});
    if (seasons_cache.getPtr(key_slice)) |old_entry| {
        old_entry.deinit(alloc);
        old_entry.* = replacement;
    } else {
        const key_owned = try alloc.dupe(u8, key_slice);
        errdefer alloc.free(key_owned);
        try seasons_cache.put(key_owned, replacement);
    }
}

test {
    _ = store;
    _ = matcher;
}

test "missing episodes are sorted, include subtitle-only entries and exclude specials" {
    const alloc = std.testing.allocator;
    var episodes: api.EpisodeList = .empty;
    defer episodes.deinit(alloc);
    try episodes.appendSlice(alloc, &.{
        .{ .sort = 10, .name = "十" },
        .{ .sort = 2, .name = "二" },
        .{ .sort = 1.5, .name = "一点五" },
        .{ .sort = 1, .name = "一" },
    });
    var files = [_]scan.LocalFileInfo{
        .{ .rel_path = "video.mkv", .full_path = "video.mkv", .name_only = "video", .ext = ".mkv", .manual_episode = 2 },
        .{ .rel_path = "sub.ass", .full_path = "sub.ass", .name_only = "sub", .ext = ".ass", .manual_episode = 1.5 },
    };
    var main = try buildTempSeasonInfoForRename(alloc, 1, "测试", episodes, &files, &.{".mkv"}, &.{".ass"}, "E");
    defer main.deinit(alloc);
    const missing = try missingEpisodes(alloc, main);
    defer alloc.free(missing);
    try std.testing.expectEqualSlices(f64, &.{ 1, 1.5, 10 }, missing);

    var specials = try buildTempSeasonInfoForRename(alloc, 1, "测试", episodes, &.{}, &.{".mkv"}, &.{".ass"}, "SP");
    defer specials.deinit(alloc);
    const skipped = try missingEpisodes(alloc, specials);
    defer alloc.free(skipped);
    try std.testing.expectEqual(0, skipped.len);
}
