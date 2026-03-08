const std = @import("std");

const config = @import("../io/config.zig");
const log = @import("../io/log.zig");
const api = @import("../services/api.zig");
const cache = @import("../io/cache.zig");
const scan = @import("../io/scan.zig");
const link_ops = @import("../io/link.zig");
const rename_ops = @import("../io/rename.zig");
const resolver = @import("resolver.zig");
const util = @import("../io/util.zig");
const builtin = @import("builtin");

const WorkItem = scan.WorkItem;
const videoExts = util.default_video_exts;
const subtitleExts = util.default_subtitle_exts;

pub fn run(alloc: std.mem.Allocator, cfg: config.AppConfig) !void {
    api.llm.configure(.{
        .url = cfg.llm_url,
        .api_key = cfg.llm_api_key,
        .model = cfg.llm_model,
        .prompt_template = cfg.llm_prompt_template,
    });
    api.configureBangumi(.{ .user_agent = cfg.bangumi_user_agent });

    const checked_paths = try validateRuntimePaths(alloc, cfg);
    defer {
        alloc.free(checked_paths.base_abs);
        alloc.free(checked_paths.anime_abs);
    }

    const cwd = std.fs.cwd();
    _ = cwd.makePath(cfg.cache_dir) catch {};
    _ = cwd.makePath(cfg.log_dir) catch {};

    const cache_file = try cacheFilePath(alloc, cfg);
    defer alloc.free(cache_file);

    log.print("[INFO] 正在加载缓存...\n", .{});
    var cache_data = cache.loadCache(alloc, cache_file) catch blk: {
        log.print("[WARN] 缓存不存在或加载失败，将创建新缓存\n", .{});
        break :blk cache.CacheData.init(alloc);
    };
    defer cache_data.deinit(alloc);

    try syncCacheRoots(alloc, cfg, &cache_data);
    log.print("[INFO] 缓存加载完成 (WorkItems: {} 条, Seasons: {} 条)\n", .{ cache_data.work_items.count(), cache_data.seasons.count() });

    log.print("[INFO] 正在扫描目录: {s}\n", .{cfg.base});
    const top_folders = try scan.readTopFolders(alloc, cfg.base);
    defer freeStringSlice(alloc, top_folders);
    if (top_folders.len == 0) {
        log.print("[ERROR] 目录下没有找到任何文件夹: {s}\n", .{cfg.base});
        return;
    }

    const work_items = try scan.buildWorkItems(alloc, cfg.base, top_folders, cfg.filter_custom_rules);
    defer freeWorkItems(alloc, work_items);
    log.print("[INFO] 找到 {} 个处理单元（含季子目录拆分）\n", .{work_items.len});

    var llm_name_map = resolver.LlmNameMap.init(alloc);
    defer resolver.deinitLlmNameMap(alloc, &llm_name_map);
    var resolve_summary = resolver.RunSummary{};

    log.print("\n[INFO] 开始处理文件夹...\n", .{});
    for (work_items, 0..) |wi, idx| {
        log.print("\n[{}/{}] 处理: {s}\n", .{ idx + 1, work_items.len, wi.key });
        try processOneWorkItem(alloc, cfg, wi, &cache_data, &llm_name_map, &resolve_summary);
    }
    resolve_summary.print();

    try cache.saveCache(cache_file, &cache_data);
    _ = cwd.makePath(cfg.anime) catch {};
    for (work_items) |wi| {
        try linkAndRenameForWorkItem(alloc, cfg, wi, &cache_data);
    }
}

fn syncCacheRoots(alloc: std.mem.Allocator, cfg: config.AppConfig, cache_data: *cache.CacheData) !void {
    if (cache_data.source_root.len > 0) alloc.free(cache_data.source_root);
    if (cache_data.target_root.len > 0) alloc.free(cache_data.target_root);
    cache_data.source_root = try alloc.dupe(u8, cfg.base);
    cache_data.target_root = try alloc.dupe(u8, cfg.anime);
}

fn cacheFilePath(alloc: std.mem.Allocator, cfg: config.AppConfig) ![]u8 {
    return try std.fs.path.join(alloc, &[_][]const u8{ cfg.cache_dir, "cache.json" });
}

fn freeStringSlice(alloc: std.mem.Allocator, items: []const []const u8) void {
    for (items) |s| alloc.free(s);
    alloc.free(items);
}

fn freeWorkItems(alloc: std.mem.Allocator, work_items: []WorkItem) void {
    for (work_items) |wi| {
        alloc.free(wi.key);
        alloc.free(wi.input_rel);
        alloc.free(wi.output_rel);
        alloc.free(wi.search_term);
        if (wi.series_hint) |h| alloc.free(h);
    }
    alloc.free(work_items);
}

fn loadEpisodeList(
    alloc: std.mem.Allocator,
    cfg: config.AppConfig,
    cache_data: *cache.CacheData,
    season_id: i32,
    used_cached_eps: *bool,
) !std.ArrayList(api.Episode) {
    var episode_list = std.ArrayList(api.Episode).empty;
    errdefer api.deinitEpisodeList(alloc, &episode_list);

    var season_id_buf: [32]u8 = undefined;
    const season_id_str = try std.fmt.bufPrint(&season_id_buf, "{d}", .{season_id});

    const prefer_refresh = cache_data.version < 2;

    const eps_opt = api.getEpisodes(alloc, season_id, cfg.use_cn) catch |err| blk_api: {
        if (!prefer_refresh) return err;
        log.print("  [WARN] Bangumi episodes 刷新失败，将回退缓存: {s}\n", .{@errorName(err)});
        break :blk_api null;
    };
    if (eps_opt) |eps| {
        episode_list = eps;
        return episode_list;
    }

    if (cache_data.seasons.get(season_id_str)) |cached| {
        if (cached.episodes.count() > 0) {
            var it = cached.episodes.iterator();
            while (it.next()) |ep_entry| {
                const epv = ep_entry.value_ptr.*;
                try episode_list.append(alloc, .{ .sort = epv.bangumi_sort, .name = try alloc.dupe(u8, epv.bangumi_name) });
            }
            std.sort.block(api.Episode, episode_list.items, {}, struct {
                fn less(_: void, a: api.Episode, b: api.Episode) bool {
                    return a.sort < b.sort;
                }
            }.less);
            used_cached_eps.* = true;
            return episode_list;
        }
    }

    log.print("Failed episodes {d}\n", .{season_id});
    return error.EpisodesNotFound;
}

fn processOneWorkItem(
    alloc: std.mem.Allocator,
    cfg: config.AppConfig,
    wi: WorkItem,
    cache_data: *cache.CacheData,
    llm_name_map: *resolver.LlmNameMap,
    resolve_summary: *resolver.RunSummary,
) !void {
    var used_cached_eps: bool = false;

    var resolve_result = try resolver.resolveSeasonForWorkItem(alloc, cfg, wi, cache_data, llm_name_map);
    defer resolve_result.deinit(alloc);
    resolve_summary.record(resolve_result);

    if (resolve_result.season == null) return;
    const season = resolve_result.season.?;

    var episode_list = try loadEpisodeList(alloc, cfg, cache_data, season.id, &used_cached_eps);
    defer api.deinitEpisodeList(alloc, &episode_list);

    var local_files = try scan.scanLocalFiles(
        alloc,
        cfg.base,
        wi.input_rel,
        wi.season_filter,
        wi.treat_unmarked_as_s1,
        wi.series_hint,
    );
    defer {
        for (local_files.items) |f| f.deinit(alloc);
        local_files.deinit(alloc);
    }

    if (used_cached_eps and episode_list.items.len <= 1 and local_files.items.len > 1) {
        const eps_opt = api.getEpisodes(alloc, season.id, cfg.use_cn) catch |err| blk: {
            log.print("  [WARN] 刷新 Bangumi episodes 失败: {s}\n", .{@errorName(err)});
            break :blk null;
        };
        if (eps_opt) |fresh| {
            api.deinitEpisodeList(alloc, &episode_list);
            episode_list = fresh;
            used_cached_eps = false;
        }
    }

    try cache.updateCache(alloc, &cache_data.seasons, season, episode_list, local_files.items, videoExts[0..], subtitleExts[0..]);
}

fn linkAndRenameForWorkItem(
    alloc: std.mem.Allocator,
    cfg: config.AppConfig,
    wi: WorkItem,
    cache_data: *cache.CacheData,
) !void {
    const source_dir = try std.fs.path.join(alloc, &[_][]const u8{ cfg.base, wi.input_rel });
    defer alloc.free(source_dir);
    const target_dir = try std.fs.path.join(alloc, &[_][]const u8{ cfg.anime, wi.output_rel });
    defer alloc.free(target_dir);

    std.fs.cwd().deleteTree(target_dir) catch |e| {
        log.print("  [WARN] 清理旧输出目录失败: {s} ({s})\n", .{ target_dir, @errorName(e) });
    };

    link_ops.createDirectoryHardLinkFiltered(alloc, source_dir, target_dir, wi.season_filter, wi.treat_unmarked_as_s1, wi.series_hint) catch |e| {
        log.print("link error {s}: {s}\n", .{ wi.key, @errorName(e) });
        return;
    };

    const wi_entry = cache_data.work_items.get(wi.key) orelse return;
    var id_buf: [32]u8 = undefined;
    const id_str = try std.fmt.bufPrint(&id_buf, "{d}", .{wi_entry.bangumi_season_id});
    const info = cache_data.seasons.get(id_str) orelse return;

    rename_ops.renameFilesBasedOnCache(alloc, target_dir, info) catch |err| {
        log.print("  [WARN] 重命名文件失败: {}\n", .{err});
    };

    const desired_name = try util.sanitizeFilename(alloc, info.bangumi_season_name);
    defer alloc.free(desired_name);

    const original_name = std.fs.path.basename(wi.output_rel);
    var final_target_dir: []const u8 = target_dir;
    var final_target_dir_owned: ?[]u8 = null;
    defer if (final_target_dir_owned) |p| alloc.free(p);
    if (!std.mem.eql(u8, original_name, desired_name)) {
        const new_path = try std.fs.path.join(alloc, &[_][]const u8{ cfg.anime, desired_name });
        final_target_dir_owned = new_path;
        final_target_dir = new_path;

        std.fs.cwd().rename(target_dir, new_path) catch {
            std.fs.cwd().deleteTree(new_path) catch |e| {
                log.print("  [WARN] 删除已存在目标目录失败: {s} ({s})\n", .{ new_path, @errorName(e) });
            };
            std.fs.cwd().rename(target_dir, new_path) catch {
                link_ops.mergeDirectoryOverwrite(std.fs.cwd(), alloc, target_dir, new_path) catch {};
            };
        };
    }

    if (cfg.special_folders.len > 0) {
        handleSpecialFolders(alloc, cfg, wi, source_dir, final_target_dir, wi_entry.bangumi_season_id) catch |e| {
            log.print("  [WARN] 处理特典目录失败: {s}\n", .{@errorName(e)});
        };
    }

    if (std.fs.path.dirname(wi.output_rel)) |parent_rel| {
        if (parent_rel.len > 0) {
            const parent_abs = std.fs.path.join(alloc, &[_][]const u8{ cfg.anime, parent_rel }) catch null;
            if (parent_abs) |p| {
                defer alloc.free(p);
                std.fs.cwd().deleteDir(p) catch {};
            }
        }
    }
}

const CheckedPaths = struct {
    base_abs: []const u8,
    anime_abs: []const u8,
};

fn validateRuntimePaths(alloc: std.mem.Allocator, cfg: config.AppConfig) !CheckedPaths {
    const base_abs = try resolveAbsolutePath(alloc, cfg.base, true);
    errdefer alloc.free(base_abs);
    const anime_abs = try resolveAbsolutePath(alloc, cfg.anime, false);
    errdefer alloc.free(anime_abs);

    if (pathEquals(base_abs, anime_abs) or isPathNested(base_abs, anime_abs) or isPathNested(anime_abs, base_abs)) {
        log.print("[ERROR] 输入目录与输出目录不能相同，也不能互相嵌套\n", .{});
        log.print("[ERROR] 输入: {s}\n", .{base_abs});
        log.print("[ERROR] 输出: {s}\n", .{anime_abs});
        return error.InvalidPathConfiguration;
    }

    return .{ .base_abs = base_abs, .anime_abs = anime_abs };
}

fn resolveAbsolutePath(alloc: std.mem.Allocator, path: []const u8, must_exist: bool) ![]u8 {
    const cwd = std.fs.cwd();
    return cwd.realpathAlloc(alloc, path) catch |err| switch (err) {
        error.FileNotFound => blk: {
            if (must_exist) return err;
            const cwd_path = try std.process.getCwdAlloc(alloc);
            defer alloc.free(cwd_path);
            break :blk try std.fs.path.resolve(alloc, &[_][]const u8{ cwd_path, path });
        },
        else => err,
    };
}

fn pathEquals(a: []const u8, b: []const u8) bool {
    if (builtin.os.tag == .windows) return std.ascii.eqlIgnoreCase(a, b);
    return std.mem.eql(u8, a, b);
}

fn pathStartsWith(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    if (builtin.os.tag == .windows) return std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
    return std.mem.eql(u8, haystack[0..needle.len], needle);
}

fn isPathSeparator(c: u8) bool {
    return c == '/' or c == '\\';
}

fn isPathNested(parent: []const u8, child: []const u8) bool {
    if (!pathStartsWith(child, parent)) return false;
    if (child.len == parent.len) return false;
    if (isPathSeparator(parent[parent.len - 1])) return true;
    return isPathSeparator(child[parent.len]);
}

fn handleSpecialFolders(
    alloc: std.mem.Allocator,
    cfg: config.AppConfig,
    wi: WorkItem,
    source_dir: []const u8,
    target_anime_dir: []const u8,
    season_id: i32,
) !void {
    if (!scan.anyNamedSubfolderExists(alloc, source_dir, cfg.special_folders)) return;

    const eps_opt = api.getEpisodesByType(alloc, season_id, cfg.use_cn, 1) catch |err| {
        log.print("  [WARN] Bangumi 特典 episodes 获取失败，跳过特典重命名: {s}\n", .{@errorName(err)});
        return;
    };
    if (eps_opt == null) return;
    var special_eps = eps_opt.?;
    defer api.deinitEpisodeList(alloc, &special_eps);
    if (special_eps.items.len == 0) return;

    for (cfg.special_folders) |folder_name| {
        const src_special = try std.fs.path.join(alloc, &[_][]const u8{ source_dir, folder_name });
        defer alloc.free(src_special);

        if (std.fs.cwd().openDir(src_special, .{ .iterate = true }) catch null) |dir_val| {
            var d = dir_val;
            d.close();
        } else {
            continue;
        }

        const tgt_special = try std.fs.path.join(alloc, &[_][]const u8{ target_anime_dir, folder_name });
        defer alloc.free(tgt_special);

        std.fs.cwd().deleteTree(tgt_special) catch {};
        link_ops.createDirectoryHardLink(alloc, src_special, tgt_special) catch |e| {
            log.print("  [WARN] 特典硬链接失败({s}): {s}\n", .{ folder_name, @errorName(e) });
            continue;
        };

        var sp_only = try scan.scanLikelySpecialEpisodeFilesInSubfolder(
            alloc,
            cfg.base,
            wi.input_rel,
            folder_name,
            wi.series_hint,
        );
        defer {
            for (sp_only.items) |f| f.deinit(alloc);
            sp_only.deinit(alloc);
        }
        if (sp_only.items.len == 0) continue;

        var temp = try cache.buildTempSeasonInfoForRename(
            alloc,
            season_id,
            folder_name,
            special_eps,
            sp_only.items,
            videoExts[0..],
            subtitleExts[0..],
            "SP",
        );
        defer temp.deinit(alloc);

        rename_ops.renameFilesBasedOnCache(alloc, tgt_special, temp) catch |e| {
            log.print("  [WARN] 特典重命名失败({s}): {s}\n", .{ folder_name, @errorName(e) });
        };
    }
}
