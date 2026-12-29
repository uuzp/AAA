const std = @import("std");

/// 当前代码支持写出的 cache schema 版本。
///
/// v2：修复 episodes 解析逻辑后，旧缓存可能混入特典(type=1)导致 E01/E02 名称被覆盖；
///     主流程会对旧版本缓存优先刷新 episodes 并写回新版本。
pub const current_cache_version: u32 = 2;

/// 单集缓存信息（来自 Bangumi + 本地文件匹配结果）。
///
/// `video_src/video_dst` 用于“确定性重命名”：
/// - src：目标目录内当前相对路径
/// - dst：目标目录内期望相对路径
pub const CachedEpisodeInfo = struct {
    bangumi_sort: f64,
    bangumi_ep: ?i32 = null,
    bangumi_name: []const u8,
    video_src: ?[]const u8,
    video_dst: ?[]const u8,
    subtitles: std.StringHashMap([]const u8),

    /// 释放本集条目中的 owned 字符串与字幕映射。
    pub fn deinit(self: *CachedEpisodeInfo, alloc: std.mem.Allocator) void {
        alloc.free(self.bangumi_name);
        if (self.video_src) |v| alloc.free(v);
        if (self.video_dst) |v| alloc.free(v);

        var it = self.subtitles.iterator();
        while (it.next()) |e| {
            alloc.free(e.key_ptr.*);
            alloc.free(e.value_ptr.*);
        }
        self.subtitles.deinit();
    }
};

/// 单季缓存信息。
pub const CachedSeasonInfo = struct {
    bangumi_season_id: i32,
    bangumi_season_name: []const u8,
    total_bangumi_episodes: i32,
    // 可选，旧缓存或离线回退的结果下次仍会尝试刷新。
    fetched_at: ?i64 = null,
    use_cn: ?bool = null,
    episodes: std.StringHashMap(CachedEpisodeInfo),

    /// 释放本季条目中的 owned 字符串与 episode 映射。
    pub fn deinit(self: *CachedSeasonInfo, alloc: std.mem.Allocator) void {
        alloc.free(self.bangumi_season_name);

        var iter = self.episodes.iterator();
        while (iter.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit(alloc);
        }
        self.episodes.deinit();
    }
};

/// WorkItem 的缓存映射条目。
pub const WorkItemCacheEntry = struct {
    source_rel: []const u8,
    target_rel: []const u8,
    search_term: []const u8,
    use_cn: ?bool = null,
    bangumi_season_id: i32,
    bangumi_season_name: []const u8,

    /// 释放 work item 映射条目中的 owned 字符串。
    pub fn deinit(self: *WorkItemCacheEntry, alloc: std.mem.Allocator) void {
        alloc.free(self.source_rel);
        alloc.free(self.target_rel);
        alloc.free(self.search_term);
        alloc.free(self.bangumi_season_name);
    }
};

/// 缓存根对象。
pub const CacheData = struct {
    /// cache 文件的 schema 版本。
    ///
    /// 规则：
    /// - 读取时若版本高于当前实现支持的版本，返回 UnsupportedCacheVersion
    /// - 写回时总是写入当前版本
    version: u32,
    source_root: []const u8,
    target_root: []const u8,
    work_items: std.StringHashMap(WorkItemCacheEntry),
    seasons: std.StringHashMap(CachedSeasonInfo),

    /// 创建空的 cache 容器。
    pub fn init(alloc: std.mem.Allocator) CacheData {
        return .{
            .version = current_cache_version,
            .source_root = &[_]u8{},
            .target_root = &[_]u8{},
            .work_items = std.StringHashMap(WorkItemCacheEntry).init(alloc),
            .seasons = std.StringHashMap(CachedSeasonInfo).init(alloc),
        };
    }

    /// 释放 cache 内所有 owned 字符串与集合。
    pub fn deinit(self: *CacheData, alloc: std.mem.Allocator) void {
        if (self.source_root.len > 0) alloc.free(self.source_root);
        if (self.target_root.len > 0) alloc.free(self.target_root);

        self.clearWorkItems(alloc);
        self.work_items.deinit();

        var s_it = self.seasons.iterator();
        while (s_it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit(alloc);
        }
        self.seasons.deinit();
    }

    /// Folder keys are local to a library. Bangumi metadata is keyed by ID and can survive a move.
    pub fn clearWorkItems(self: *CacheData, alloc: std.mem.Allocator) void {
        var wi_it = self.work_items.iterator();
        while (wi_it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit(alloc);
        }
        self.work_items.clearRetainingCapacity();
    }
};

pub const YamlCache = CacheData;
