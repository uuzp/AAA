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

pub fn saveCache(path: []const u8, cache: *CacheData) !void {
    return store.saveCache(path, cache);
}

pub fn loadCache(alloc: std.mem.Allocator, path: []const u8) !CacheData {
    return store.loadCache(alloc, path);
}

pub fn saveYamlCache(path: []const u8, cache: *YamlCache) !void {
    return store.saveYamlCache(path, cache);
}

pub fn loadYamlCache(alloc: std.mem.Allocator, path: []const u8) !YamlCache {
    return store.loadYamlCache(alloc, path);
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
    const eps_cache = try matcher.buildEpisodeCacheFromLocalFiles(
        alloc,
        episodes.items,
        localFiles,
        videoExts,
        subtitleExts,
        @intCast(episodes.items.len),
    );

    var key_buf: [32]u8 = undefined;
    const key_slice = try std.fmt.bufPrint(&key_buf, "{d}", .{season.id});

    if (seasons_cache.getPtr(key_slice)) |old_entry| {
        old_entry.deinit(alloc);
        old_entry.* = .{
            .bangumi_season_id = season.id,
            .bangumi_season_name = try alloc.dupe(u8, season.name),
            .total_bangumi_episodes = @intCast(episodes.items.len),
            .episodes = eps_cache,
        };
    } else {
        const key_owned = try alloc.dupe(u8, key_slice);
        try seasons_cache.put(key_owned, .{
            .bangumi_season_id = season.id,
            .bangumi_season_name = try alloc.dupe(u8, season.name),
            .total_bangumi_episodes = @intCast(episodes.items.len),
            .episodes = eps_cache,
        });
    }
}
