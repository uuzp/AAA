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
