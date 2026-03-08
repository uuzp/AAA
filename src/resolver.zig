const std = @import("std");

const api = @import("api.zig");
const cache = @import("io/cache.zig");
const config = @import("io/config.zig");
const filter = @import("io/filter.zig");
const log = @import("io/log.zig");
const scan = @import("io/scan.zig");

pub const WorkItem = scan.WorkItem;
pub const LlmNameMap = std.StringHashMap([]const u8);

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
) !void {
    if (cache_data.work_items.getPtr(wi.key)) |old| {
        old.deinit(alloc);
        old.* = .{
            .source_rel = try alloc.dupe(u8, wi.input_rel),
            .target_rel = try alloc.dupe(u8, wi.output_rel),
            .search_term = try alloc.dupe(u8, wi.search_term),
            .bangumi_season_id = bangumi_id,
            .bangumi_season_name = try alloc.dupe(u8, bangumi_name),
        };
        return;
    }

    const key = try alloc.dupe(u8, wi.key);
    try cache_data.work_items.put(key, .{
        .source_rel = try alloc.dupe(u8, wi.input_rel),
        .target_rel = try alloc.dupe(u8, wi.output_rel),
        .search_term = try alloc.dupe(u8, wi.search_term),
        .bangumi_season_id = bangumi_id,
        .bangumi_season_name = try alloc.dupe(u8, bangumi_name),
    });
}

fn seasonFromCacheEntry(alloc: std.mem.Allocator, entry: cache.WorkItemCacheEntry) !api.Season {
    return .{
        .id = entry.bangumi_season_id,
        .name = try alloc.dupe(u8, entry.bangumi_season_name),
        .platform = try alloc.dupe(u8, "Unknown"),
        .eps = 0,
        .score = 0.0,
    };
}

fn llmLookupLabel(wi: WorkItem) []const u8 {
    if (std.mem.eql(u8, wi.input_rel, ".")) return wi.search_term;
    return wi.input_rel;
}

fn getOrExtractLlmName(
    alloc: std.mem.Allocator,
    wi: WorkItem,
    llm_name_map: *LlmNameMap,
) !?[]const u8 {
    if (llm_name_map.get(wi.key)) |cached| return cached;

    const label = llmLookupLabel(wi);
    const llm_name = try api.llm.extractAnimeNameWithLLM(alloc, label);
    if (llm_name == null) return null;

    const key = try alloc.dupe(u8, wi.key);
    errdefer alloc.free(key);
    llm_name_map.put(key, llm_name.?) catch {
        alloc.free(key);
        alloc.free(llm_name.?);
        return error.OutOfMemory;
    };
    return llm_name.?;
}

pub fn resolveSeasonForWorkItem(
    alloc: std.mem.Allocator,
    cfg: config.AppConfig,
    wi: WorkItem,
    cache_data: *cache.CacheData,
    llm_name_map: *LlmNameMap,
) !?api.Season {
    if (cache_data.work_items.get(wi.key)) |entry| {
        log.print("  [CACHE] 从缓存获取: ID={}, 名称={s}\n", .{ entry.bangumi_season_id, entry.bangumi_season_name });
        return try seasonFromCacheEntry(alloc, entry);
    }

    log.print("  [INFO] 查询关键词: {s}\n", .{wi.search_term});
    if (wi.search_term.len == 0) {
        log.print("  [WARN] 无法提取动画名称，跳过: {s}\n", .{wi.key});
        return null;
    }

    log.print("  [INFO] 正在调用 Bangumi API 查询: {s}\n", .{wi.search_term});
    const season_from_api = api.getSeason(alloc, wi.search_term, cfg.use_cn) catch |err| blk: {
        log.print("  [WARN] Bangumi API 调用失败: {s}\n", .{@errorName(err)});
        break :blk null;
    };

    if (season_from_api) |s| {
        log.print("  [SUCCESS] API 返回: ID={}, 名称={s}\n", .{ s.id, s.name });

        if (filter.needVerifySeason(wi.key, s.name)) {
            log.print("  [VERIFY] API结果可能不匹配，使用LLM验证...\n", .{});
            if (try getOrExtractLlmName(alloc, wi, llm_name_map)) |llm_name| {
                log.print("  [LLM] LLM提取: {s}，与API对比: {s}\n", .{ llm_name, s.name });

                if (!filter.namesRoughlyMatch(s.name, llm_name)) {
                    log.print("  [LLM] LLM与API不一致，使用LLM重新查询...\n", .{});
                    const season_from_llm = api.getSeason(alloc, llm_name, cfg.use_cn) catch |err| blk_llm: {
                        log.print("  [WARN] Bangumi API (LLM关键字) 调用失败: {s}\n", .{@errorName(err)});
                        break :blk_llm null;
                    };
                    if (season_from_llm) |ls| {
                        log.print("  [LLM] 采用LLM结果: ID={}, 名称={s}\n", .{ ls.id, ls.name });
                        api.deinitSeason(alloc, s);
                        try upsertWorkItemCacheEntry(alloc, cache_data, wi, ls.id, ls.name);
                        return ls;
                    }
                }
            } else {
                log.print("  [VERIFY] LLM提取失败，保留API结果\n", .{});
            }
        }

        try upsertWorkItemCacheEntry(alloc, cache_data, wi, s.id, s.name);
        return s;
    }

    log.print("  [WARN] 规则/API 提取失败，尝试使用 LLM 提取番剧名称...\n", .{});
    if (try getOrExtractLlmName(alloc, wi, llm_name_map)) |llm_name| {
        log.print("  [LLM] LLM 提取成功，重新调用 Bangumi API 查询: {s}\n", .{llm_name});
        const season_from_llm = api.getSeason(alloc, llm_name, cfg.use_cn) catch |err| blk2: {
            log.print("  [WARN] Bangumi API (LLM关键字) 调用失败: {s}\n", .{@errorName(err)});
            break :blk2 null;
        };
        if (season_from_llm) |ls| {
            log.print("  [SUCCESS] LLM 辅助成功！API 返回: ID={}, 名称={s}\n", .{ ls.id, ls.name });
            try upsertWorkItemCacheEntry(alloc, cache_data, wi, ls.id, ls.name);
            return ls;
        }
        log.print("  [ERROR] LLM 辅助后 API 仍未返回结果，跳过: {s}\n", .{wi.key});
        return null;
    }

    log.print("  [ERROR] LLM 提取失败，跳过: {s}\n", .{wi.key});
    return null;
}