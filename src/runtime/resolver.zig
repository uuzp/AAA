const std = @import("std");

const api = @import("../services/api.zig");
const cache = @import("../io/cache.zig");
const config = @import("../io/config.zig");
const filter = @import("../io/filter.zig");
const media = @import("../io/media_kind.zig");
const log = @import("../io/log.zig");
const scan = @import("../io/scan.zig");

pub const WorkItem = scan.WorkItem;
pub const LlmNameMap = std.StringHashMap([]const u8);

pub const ResolveSource = enum {
    manual,
    cache,
    api,
    api_llm_override,
    llm_fallback,
};

pub const ResolveFailure = enum {
    offline_cache_miss,
    empty_search_term,
    llm_extract_failed,
    unresolved,
};

pub const ResolveResult = struct {
    season: ?api.Season = null,
    source: ?ResolveSource = null,
    failure: ?ResolveFailure = null,
    used_llm: bool = false,
    cache_updated: bool = false,

    pub fn deinit(self: *ResolveResult, alloc: std.mem.Allocator) void {
        if (self.season) |season| {
            api.deinitSeason(alloc, season);
            self.season = null;
        }
    }
};

pub const RunSummary = struct {
    total: usize = 0,
    resolved: usize = 0,
    skipped: usize = 0,
    manual_hits: usize = 0,
    cache_hits: usize = 0,
    api_hits: usize = 0,
    api_llm_overrides: usize = 0,
    llm_fallback_hits: usize = 0,
    offline_cache_misses: usize = 0,
    empty_search_term_skips: usize = 0,
    llm_extract_failed_skips: usize = 0,
    unresolved_skips: usize = 0,

    pub fn record(self: *RunSummary, result: ResolveResult) void {
        self.total += 1;
        if (result.season != null) {
            self.resolved += 1;
            switch (result.source.?) {
                .manual => self.manual_hits += 1,
                .cache => self.cache_hits += 1,
                .api => self.api_hits += 1,
                .api_llm_override => self.api_llm_overrides += 1,
                .llm_fallback => self.llm_fallback_hits += 1,
            }
            return;
        }

        self.skipped += 1;
        switch (result.failure orelse .unresolved) {
            .offline_cache_miss => self.offline_cache_misses += 1,
            .empty_search_term => self.empty_search_term_skips += 1,
            .llm_extract_failed => self.llm_extract_failed_skips += 1,
            .unresolved => self.unresolved_skips += 1,
        }
    }

    pub fn print(self: RunSummary) void {
        log.print("\n[SUMMARY] 条目总数: {}，成功解析: {}，跳过: {}\n", .{ self.total, self.resolved, self.skipped });
        log.print("[SUMMARY] 解析来源: 手动指定={}，cache={}，api={}，api+llm纠偏={}，llm兜底={}\n", .{ self.manual_hits, self.cache_hits, self.api_hits, self.api_llm_overrides, self.llm_fallback_hits });
        log.print("[SUMMARY] 跳过原因: 离线缓存未命中={}，空查询={}，LLM提取失败={}，其他未命中={}\n", .{ self.offline_cache_misses, self.empty_search_term_skips, self.llm_extract_failed_skips, self.unresolved_skips });
    }
};

pub fn deinitLlmNameMap(alloc: std.mem.Allocator, map: *LlmNameMap) void {
    var it = map.iterator();
    while (it.next()) |entry| {
        alloc.free(entry.key_ptr.*);
        alloc.free(entry.value_ptr.*);
    }
    map.deinit();
}

fn upsertWorkItemCacheEntry(
    alloc: std.mem.Allocator,
    cache_data: *cache.CacheData,
    wi: WorkItem,
    bangumi_id: i32,
    bangumi_name: []const u8,
    use_cn: bool,
) !void {
    const source = try alloc.dupe(u8, wi.input_rel);
    errdefer alloc.free(source);
    const target = try alloc.dupe(u8, wi.output_rel);
    errdefer alloc.free(target);
    const term = try alloc.dupe(u8, wi.search_term);
    errdefer alloc.free(term);
    const name = try alloc.dupe(u8, bangumi_name);
    errdefer alloc.free(name);
    const entry: cache.WorkItemCacheEntry = .{
        .source_rel = source,
        .target_rel = target,
        .search_term = term,
        .bangumi_season_id = bangumi_id,
        .bangumi_season_name = name,
        .use_cn = use_cn,
    };
    if (cache_data.work_items.getPtr(wi.key)) |old| {
        old.deinit(alloc);
        old.* = entry;
    } else {
        const key = try alloc.dupe(u8, wi.key);
        errdefer alloc.free(key);
        try cache_data.work_items.put(key, entry);
    }
}

fn seasonFromCache(alloc: std.mem.Allocator, id: i32, title: []const u8) !api.Season {
    const name = try alloc.dupe(u8, title);
    errdefer alloc.free(name);
    return .{
        .id = id,
        .name = name,
        .platform = try alloc.dupe(u8, "Unknown"),
        .eps = 0,
        .score = 0.0,
    };
}

/// 只借用已确认 ID 和语言的标题。旧缓存语言未知时不能将它当作指定语言。
fn cachedManualTitle(data: *const cache.CacheData, key: []const u8, id: i32, use_cn: bool) ?[]const u8 {
    var buf: [16]u8 = undefined;
    const id_str = std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable;
    if (data.seasons.get(id_str)) |s| {
        if (s.bangumi_season_id == id and s.use_cn == use_cn and s.bangumi_season_name.len != 0)
            return s.bangumi_season_name;
    }
    if (data.work_items.get(key)) |entry| {
        if (entry.bangumi_season_id == id and entry.use_cn == use_cn and entry.bangumi_season_name.len != 0)
            return entry.bangumi_season_name;
    }
    return null;
}

fn llmLookupLabel(wi: WorkItem) []const u8 {
    if (wi.season_filter != null or std.mem.eql(u8, wi.input_rel, ".")) return wi.search_term;
    return wi.input_rel;
}

/// 辅助识别可修正标题，但不能把第二季、电影或 OVA 悄悄改成另一部。
fn constrainedTitle(alloc: std.mem.Allocator, wi: WorkItem, suggested: []const u8) !?[]const u8 {
    const wanted = wi.season_filter orelse filter.detectSeasonNumber(wi.search_term);
    const guessed = filter.detectSeasonNumber(suggested);
    if (wanted != null and guessed != null and wanted != guessed) return null;
    const kind = media.detect(wi.search_term);
    const guessed_kind = media.detect(suggested);
    if (kind != null and guessed_kind != null and kind != guessed_kind) return null;
    var title: std.ArrayList(u8) = .empty;
    defer title.deinit(alloc);
    try title.appendSlice(alloc, suggested);
    if (wanted != null and guessed == null) try title.print(alloc, " Season {d}", .{wanted.?});
    if (kind != null and guessed_kind == null) try title.appendSlice(alloc, switch (kind.?) {
        .movie => " Movie",
        .ova => " OVA",
        .tv => " TV",
    });
    return try title.toOwnedSlice(alloc);
}

fn getOrExtractLlmName(
    io: std.Io,
    alloc: std.mem.Allocator,
    wi: WorkItem,
    llm_name_map: *LlmNameMap,
    comptime remote: type,
) !?[]const u8 {
    if (llm_name_map.get(wi.key)) |cached| return cached;

    const label = llmLookupLabel(wi);
    const suggestion = (try remote.llm.extractAnimeNameWithLLM(io, alloc, label)) orelse return null;
    defer alloc.free(suggestion);
    const name = (try constrainedTitle(alloc, wi, suggestion)) orelse {
        log.warn("LLM 建议与目录的季度或片种冲突，忽略该建议。\n", .{});
        return null;
    };
    errdefer alloc.free(name);
    const key = try alloc.dupe(u8, wi.key);
    errdefer alloc.free(key);
    try llm_name_map.put(key, name);
    return name;
}

pub fn resolveSeasonForWorkItem(
    io: std.Io,
    alloc: std.mem.Allocator,
    cfg: config.AppConfig,
    wi: WorkItem,
    cache_data: *cache.CacheData,
    llm_name_map: *LlmNameMap,
) !ResolveResult {
    return resolveWithApi(io, alloc, cfg, wi, cache_data, llm_name_map, api);
}

fn resolveWithApi(
    io: std.Io,
    alloc: std.mem.Allocator,
    cfg: config.AppConfig,
    wi: WorkItem,
    cache_data: *cache.CacheData,
    llm_name_map: *LlmNameMap,
    comptime remote: type,
) !ResolveResult {
    // 规则只覆盖本次解析，不更新自动匹配映射。移除规则后仍可使用原映射。
    if (cfg.overrides.subject(wi.key)) |id| {
        const season = if (cachedManualTitle(cache_data, wi.key, id, cfg.use_cn)) |title|
            try seasonFromCache(alloc, id, title)
        else if (cfg.offline) {
            log.err("离线模式下没有手动指定条目的同语言标题缓存: {s} → ID={d}，请先联网获取条目信息\n", .{ wi.key, id });
            return error.OfflineSubjectNotCached;
        } else remote.getSeasonById(io, alloc, id, cfg.use_cn) catch |err| {
            const reason = switch (err) {
                error.SubjectNotAnime => "该条目不是动画",
                error.SubjectIdMismatch => "返回的条目 ID 不符",
                error.InvalidBangumiSubject => "条目信息不完整",
                else => @errorName(err),
            };
            log.err("手动指定的 Bangumi 条目无法使用: {s} → ID={d} ({s})，未回退自动匹配\n", .{ wi.key, id, reason });
            return err;
        };
        log.print("  [MANUAL] 手动指定: ID={d}，名称={s}\n", .{ id, season.name });
        return .{ .season = season, .source = .manual };
    }

    if (if (cfg.rematch) null else cache_data.work_items.get(wi.key)) |entry| {
        if ((entry.use_cn == null or entry.use_cn == cfg.use_cn) and
            (entry.search_term.len == 0 or std.mem.eql(u8, wi.search_term, entry.search_term)))
        {
            log.print("  [CACHE] 从缓存获取: ID={}, 名称={s}\n", .{ entry.bangumi_season_id, entry.bangumi_season_name });
            return .{
                .season = try seasonFromCache(alloc, entry.bangumi_season_id, entry.bangumi_season_name),
                .source = .cache,
            };
        }
    }

    // 所有按名称搜索、LLM 校验及其二次查询都在这个离线出口之后。
    if (cfg.offline) {
        log.warn("离线模式下没有匹配的条目缓存，跳过: {s}\n", .{wi.key});
        return .{ .failure = .offline_cache_miss };
    }

    log.print("  [INFO] 查询关键词: {s}\n", .{wi.search_term});
    if (wi.search_term.len == 0) {
        log.print("  [WARN] 无法提取动画名称，跳过: {s}\n", .{wi.key});
        return .{ .failure = .empty_search_term };
    }

    log.print("  [INFO] 正在调用 Bangumi API 查询: {s}\n", .{wi.search_term});
    const season_from_api = remote.getSeason(io, alloc, wi.search_term, cfg.use_cn) catch |err| blk: {
        log.print("  [WARN] Bangumi API 调用失败: {s}\n", .{@errorName(err)});
        break :blk null;
    };

    if (season_from_api) |s| {
        log.print("  [SUCCESS] API 返回: ID={}, 名称={s}\n", .{ s.id, s.name });

        errdefer api.deinitSeason(alloc, s);
        const verify = cfg.llm_api_key.len != 0 and filter.needVerifySeason(wi.key, s.name);
        if (verify) {
            log.print("  [VERIFY] API结果可能不匹配，使用LLM验证...\n", .{});
            if (try getOrExtractLlmName(io, alloc, wi, llm_name_map, remote)) |llm_name| {
                log.print("  [LLM] LLM提取: {s}，与API对比: {s}\n", .{ llm_name, s.name });

                if (!filter.namesRoughlyMatch(s.name, llm_name)) {
                    log.print("  [LLM] LLM与API不一致，使用LLM重新查询...\n", .{});
                    const season_from_llm = remote.getSeason(io, alloc, llm_name, cfg.use_cn) catch |err| blk_llm: {
                        log.print("  [WARN] Bangumi API (LLM关键字) 调用失败: {s}\n", .{@errorName(err)});
                        break :blk_llm null;
                    };
                    if (season_from_llm) |ls| {
                        log.print("  [LLM] 采用LLM结果: ID={}, 名称={s}\n", .{ ls.id, ls.name });
                        errdefer api.deinitSeason(alloc, ls);
                        try upsertWorkItemCacheEntry(alloc, cache_data, wi, ls.id, ls.name, cfg.use_cn);
                        api.deinitSeason(alloc, s);
                        return .{
                            .season = ls,
                            .source = .api_llm_override,
                            .used_llm = true,
                            .cache_updated = true,
                        };
                    }
                }
            } else {
                log.print("  [VERIFY] LLM提取失败，保留API结果\n", .{});
            }
        }

        try upsertWorkItemCacheEntry(alloc, cache_data, wi, s.id, s.name, cfg.use_cn);
        return .{
            .season = s,
            .source = .api,
            .used_llm = verify,
            .cache_updated = true,
        };
    }

    if (cfg.llm_api_key.len == 0) return .{ .failure = .unresolved };
    log.print("  [WARN] 规则/API 提取失败，尝试使用 LLM 提取番剧名称...\n", .{});
    if (try getOrExtractLlmName(io, alloc, wi, llm_name_map, remote)) |llm_name| {
        log.print("  [LLM] LLM 提取成功，重新调用 Bangumi API 查询: {s}\n", .{llm_name});
        const season_from_llm = remote.getSeason(io, alloc, llm_name, cfg.use_cn) catch |err| blk2: {
            log.print("  [WARN] Bangumi API (LLM关键字) 调用失败: {s}\n", .{@errorName(err)});
            break :blk2 null;
        };
        if (season_from_llm) |ls| {
            errdefer api.deinitSeason(alloc, ls);
            log.print("  [SUCCESS] LLM 辅助成功！API 返回: ID={}, 名称={s}\n", .{ ls.id, ls.name });
            try upsertWorkItemCacheEntry(alloc, cache_data, wi, ls.id, ls.name, cfg.use_cn);
            return .{
                .season = ls,
                .source = .llm_fallback,
                .used_llm = true,
                .cache_updated = true,
            };
        }
        log.print("  [ERROR] LLM 辅助后 API 仍未返回结果，跳过: {s}\n", .{wi.key});
        return .{
            .failure = .unresolved,
            .used_llm = true,
        };
    }

    log.print("  [ERROR] LLM 提取失败，跳过: {s}\n", .{wi.key});
    return .{
        .failure = .llm_extract_failed,
        .used_llm = true,
    };
}

fn testConfig() config.AppConfig {
    return .{
        .base = ".",
        .anime = "./anime",
        .cache_dir = "./cache",
        .log_dir = "./cache/logs",
        .use_cn = true,
        .debug = false,
        .llm_url = "",
        .llm_api_key = "",
        .llm_model = "",
        .llm_prompt_template = "",
        .bangumi_user_agent = "",
        .filter_custom_rules = &[_][]const u8{},
        .special_folders = &[_][]const u8{},
    };
}

fn makeWorkItem(alloc: std.mem.Allocator, search_term: []const u8) !WorkItem {
    return .{
        .key = try alloc.dupe(u8, "demo-key"),
        .input_rel = try alloc.dupe(u8, "Demo/Input"),
        .output_rel = try alloc.dupe(u8, "Demo/Output"),
        .search_term = try alloc.dupe(u8, search_term),
        .season_filter = null,
        .include_unmarked = false,
        .series_hint = null,
    };
}

/// 模拟在线指定 ID 失败；任何名称搜索或 LLM 请求都表示缓存/离线分支失效。
const StubApi = struct {
    fn getSeasonById(_: std.Io, _: std.mem.Allocator, id: i32, use_cn: bool) anyerror!api.Season {
        try std.testing.expectEqual(42, id);
        try std.testing.expect(use_cn);
        return error.NetworkDown;
    }

    fn getSeason(_: std.Io, _: std.mem.Allocator, _: []const u8, _: bool) anyerror!?api.Season {
        @panic("unexpected Bangumi search");
    }

    const llm = struct {
        fn extractAnimeNameWithLLM(_: std.Io, _: std.mem.Allocator, _: []const u8) anyerror!?[]const u8 {
            @panic("unexpected LLM request");
        }
    };
};

test "offline resolver skips missing or mismatched cache without a search or LLM request" {
    const t = std.testing;
    const alloc = t.allocator;
    var data = cache.CacheData.init(alloc);
    defer data.deinit(alloc);
    var llm_names = LlmNameMap.init(alloc);
    defer deinitLlmNameMap(alloc, &llm_names);
    const wi = try makeWorkItem(alloc, "Demo Search");
    defer wi.deinit(alloc);
    var cfg = testConfig();
    cfg.offline = true;
    cfg.llm_api_key = "test-only";

    var miss = try resolveWithApi(t.io, alloc, cfg, wi, &data, &llm_names, StubApi);
    defer miss.deinit(alloc);
    try t.expectEqual(ResolveFailure.offline_cache_miss, miss.failure.?);
    try t.expect(miss.season == null and !miss.used_llm and !miss.cache_updated);
    try t.expectEqual(0, data.work_items.count());
    try t.expectEqual(0, llm_names.count());
    var summary: RunSummary = .{};
    summary.record(miss);
    try t.expectEqual(1, summary.offline_cache_misses);
    try t.expectEqual(1, summary.skipped);
    try t.expectEqual(0, summary.unresolved_skips);

    try upsertWorkItemCacheEntry(alloc, &data, wi, 7, "原名", false);
    var wrong_language = try resolveWithApi(t.io, alloc, cfg, wi, &data, &llm_names, StubApi);
    defer wrong_language.deinit(alloc);
    try t.expectEqual(ResolveFailure.offline_cache_miss, wrong_language.failure.?);

    cfg.use_cn = false;
    var hit = try resolveWithApi(t.io, alloc, cfg, wi, &data, &llm_names, StubApi);
    defer hit.deinit(alloc);
    try t.expectEqual(ResolveSource.cache, hit.source.?);
    try t.expectEqualStrings("原名", hit.season.?.name);
    try t.expect(!hit.used_llm and !hit.cache_updated);
}

test "RunSummary records resolver sources and failure buckets" {
    var summary = RunSummary{};

    summary.record(.{ .season = .{ .id = 1, .name = "A", .platform = "TV", .eps = 12, .score = 8.0 }, .source = .cache });
    summary.record(.{ .season = .{ .id = 2, .name = "B", .platform = "TV", .eps = 12, .score = 8.1 }, .source = .api });
    summary.record(.{ .season = .{ .id = 3, .name = "C", .platform = "TV", .eps = 12, .score = 8.2 }, .source = .api_llm_override });
    summary.record(.{ .season = .{ .id = 4, .name = "D", .platform = "TV", .eps = 12, .score = 8.3 }, .source = .llm_fallback });
    summary.record(.{ .failure = .empty_search_term });
    summary.record(.{ .failure = .llm_extract_failed });
    summary.record(.{ .failure = .unresolved });

    try std.testing.expectEqual(@as(usize, 7), summary.total);
    try std.testing.expectEqual(@as(usize, 4), summary.resolved);
    try std.testing.expectEqual(@as(usize, 3), summary.skipped);
    try std.testing.expectEqual(@as(usize, 1), summary.cache_hits);
    try std.testing.expectEqual(@as(usize, 1), summary.api_hits);
    try std.testing.expectEqual(@as(usize, 1), summary.api_llm_overrides);
    try std.testing.expectEqual(@as(usize, 1), summary.llm_fallback_hits);
    try std.testing.expectEqual(@as(usize, 1), summary.empty_search_term_skips);
    try std.testing.expectEqual(@as(usize, 1), summary.llm_extract_failed_skips);
    try std.testing.expectEqual(@as(usize, 1), summary.unresolved_skips);
}

test "resolveSeasonForWorkItem skips empty search term before any external lookup" {
    const alloc = std.testing.allocator;

    var cache_data = cache.CacheData.init(alloc);
    defer cache_data.deinit(alloc);

    var llm_name_map = LlmNameMap.init(alloc);
    defer deinitLlmNameMap(alloc, &llm_name_map);

    const wi = try makeWorkItem(alloc, "");
    defer wi.deinit(alloc);

    var result = try resolveSeasonForWorkItem(std.testing.io, alloc, testConfig(), wi, &cache_data, &llm_name_map);
    defer result.deinit(alloc);

    try std.testing.expect(result.season == null);
    try std.testing.expectEqual(ResolveFailure.empty_search_term, result.failure.?);
    try std.testing.expectEqual(@as(usize, 0), cache_data.work_items.count());
}

test "resolveSeasonForWorkItem returns cached season without touching network" {
    const alloc = std.testing.allocator;

    var cache_data = cache.CacheData.init(alloc);
    defer cache_data.deinit(alloc);

    var llm_name_map = LlmNameMap.init(alloc);
    defer deinitLlmNameMap(alloc, &llm_name_map);

    const wi = try makeWorkItem(alloc, "Demo Search");
    defer wi.deinit(alloc);

    const key = try alloc.dupe(u8, wi.key);
    try cache_data.work_items.put(key, .{
        .source_rel = try alloc.dupe(u8, wi.input_rel),
        .target_rel = try alloc.dupe(u8, wi.output_rel),
        .search_term = try alloc.dupe(u8, wi.search_term),
        .bangumi_season_id = 42,
        .bangumi_season_name = try alloc.dupe(u8, "缓存命中番剧"),
    });

    var result = try resolveSeasonForWorkItem(std.testing.io, alloc, testConfig(), wi, &cache_data, &llm_name_map);
    defer result.deinit(alloc);

    try std.testing.expect(result.season != null);
    try std.testing.expectEqual(ResolveSource.cache, result.source.?);
    try std.testing.expectEqual(@as(i32, 42), result.season.?.id);
    try std.testing.expectEqualStrings("缓存命中番剧", result.season.?.name);
}

test "manual subject ID overrides a stale match without replacing the automatic mapping" {
    const t = std.testing;
    const alloc = t.allocator;
    var data = cache.CacheData.init(alloc);
    defer data.deinit(alloc);
    var llm_names = LlmNameMap.init(alloc);
    defer deinitLlmNameMap(alloc, &llm_names);
    const wi = try makeWorkItem(alloc, "");
    defer wi.deinit(alloc);
    try upsertWorkItemCacheEntry(alloc, &data, wi, 7, "旧名称", true);
    try data.seasons.put(try alloc.dupe(u8, "42"), .{
        .bangumi_season_id = 42,
        .bangumi_season_name = try alloc.dupe(u8, "指定名称"),
        .use_cn = true,
        .total_bangumi_episodes = 0,
        .episodes = std.StringHashMap(cache.CachedEpisodeInfo).init(alloc),
    });
    var rules = try @import("../io/overrides.zig").parse(alloc,
        \\{"demo-key":{"subject_id":42}}
    );
    defer rules.deinit(alloc);
    var cfg = testConfig();
    cfg.overrides = rules;
    cfg.offline = true;
    var chosen = try resolveWithApi(t.io, alloc, cfg, wi, &data, &llm_names, StubApi);
    defer chosen.deinit(alloc);
    try t.expectEqual(ResolveSource.manual, chosen.source.?);
    try t.expectEqual(42, chosen.season.?.id);
    try t.expectEqualStrings("指定名称", chosen.season.?.name);
    try t.expect(!chosen.cache_updated and !chosen.used_llm);
    var summary: RunSummary = .{};
    summary.record(chosen);
    try t.expectEqual(1, summary.manual_hits);
    try t.expectEqual(0, summary.cache_hits);
    try t.expectEqual(1, summary.resolved);

    try t.expect(cachedManualTitle(&data, wi.key, 42, false) == null);
    try t.expectEqualStrings("旧名称", cachedManualTitle(&data, wi.key, 7, true).?);
    data.seasons.getPtr("42").?.use_cn = null;
    try t.expect(cachedManualTitle(&data, wi.key, 42, true) == null);
    // 断网且无同语言缓存时必须报错，不能悄悄回到旧条目 7。
    try t.expectError(error.OfflineSubjectNotCached, resolveWithApi(t.io, alloc, cfg, wi, &data, &llm_names, StubApi));
    cfg.offline = false;
    try t.expectError(error.NetworkDown, resolveWithApi(t.io, alloc, cfg, wi, &data, &llm_names, StubApi));
    cfg.overrides = .{};
    var restored = try resolveWithApi(t.io, alloc, cfg, wi, &data, &llm_names, StubApi);
    defer restored.deinit(alloc);
    try t.expectEqual(ResolveSource.cache, restored.source.?);
    try t.expectEqual(7, restored.season.?.id);
    try t.expectEqualStrings("旧名称", restored.season.?.name);
}

test "LLM aliases cannot silently drop or change an explicit sequel or media kind" {
    const t = std.testing;
    const wi = try makeWorkItem(t.allocator, "星之旅 Season 2 OVA");
    defer wi.deinit(t.allocator);
    const term = (try constrainedTitle(t.allocator, wi, "Star Journey")).?;
    defer t.allocator.free(term);
    try t.expectEqualStrings("Star Journey Season 2 OVA", term);
    try t.expect(try constrainedTitle(t.allocator, wi, "Star Journey Season 3") == null);
    try t.expect(try constrainedTitle(t.allocator, wi, "Star Journey Movie") == null);
}

test "rematch bypasses a stale automatic mapping without losing it on a miss" {
    const t = std.testing;
    const alloc = t.allocator;
    var cfg = testConfig();
    cfg.rematch = true;
    var data = cache.CacheData.init(alloc);
    defer data.deinit(alloc);
    var llm_names = LlmNameMap.init(alloc);
    defer deinitLlmNameMap(alloc, &llm_names);
    const item = try makeWorkItem(alloc, "Rematch");
    defer item.deinit(alloc);
    try upsertWorkItemCacheEntry(alloc, &data, item, 7, "Old", true);
    const NoMatch = struct {
        const getSeasonById = StubApi.getSeasonById;
        const llm = StubApi.llm;
        fn getSeason(_: std.Io, _: std.mem.Allocator, _: []const u8, _: bool) anyerror!?api.Season {
            return null;
        }
    };
    var result = try resolveWithApi(t.io, alloc, cfg, item, &data, &llm_names, NoMatch);
    defer result.deinit(alloc);
    try t.expectEqual(ResolveFailure.unresolved, result.failure.?);
    try t.expectEqual(7, data.work_items.get(item.key).?.bangumi_season_id);
}
