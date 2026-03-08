const std = @import("std");

const config = @import("io/config.zig");
const log = @import("io/log.zig");
const api = @import("api.zig");
const cache = @import("io/cache.zig");
const filter = @import("io/filter.zig");
const scan = @import("io/scan.zig");
const link_ops = @import("io/link.zig");
const rename_ops = @import("io/rename.zig");
const resolver = @import("resolver.zig");
const util = @import("io/util.zig");
const builtin = @import("builtin");

const WorkItem = scan.WorkItem;

/// 默认视频/字幕扩展名列表（集中定义，避免各处重复/不一致）。
const videoExts = util.default_video_exts;
const subtitleExts = util.default_subtitle_exts;

/// 程序入口。
///
/// 只负责：解析参数、初始化日志、执行一次完整流程。
pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    const cli = config.parseCliOptions(args) catch |err| switch (err) {
        error.ShowUsage => {
            printUsage();
            return;
        },
        error.MissingConfigPath => {
            std.debug.print("[ERROR] --config/-c 后面必须提供配置文件路径\n", .{});
            printUsage();
            return err;
        },
        error.UnexpectedArgument => {
            std.debug.print("[ERROR] 只支持一个配置文件路径参数\n", .{});
            printUsage();
            return err;
        },
        else => return err,
    };

    var cfg = config.loadFromFile(alloc, cli.config_path) catch |err| {
        if (err == error.FileNotFound) {
            std.debug.print("[ERROR] 配置文件不存在: {s}\n", .{cli.config_path});
            printUsage();
        }
        return err;
    };
    defer config.deinit(&cfg, alloc);

    try log.init(alloc, cfg.debug, cfg.log_dir);
    defer log.deinit();

    try runOnce(alloc, cfg);
}

fn printUsage() void {
    std.debug.print(
        "用法:\n" ++
            "  aaa\n" ++
            "  aaa <config-path>\n" ++
            "  aaa --config <config-path>\n" ++
            "  aaa -c <config-path>\n",
        .{},
    );
}

// ============================================================
// 主流程编排（单文件、按阶段分区）
//
// 目标：
// - main 里直接按“模块名”调用（cache/scan/api/link/rename），符合 Zig 直白的风格
// - 不引入额外中间层文件，通过分区注释 + 小函数保持可读性
// ============================================================

/// 执行一次完整处理流程（扫描 -> API/LLM -> 更新缓存 -> 链接/重命名）。
fn runOnce(alloc: std.mem.Allocator, cfg: config.AppConfig) !void {
    // -----------------------------
    // 阶段 0：运行环境 + LLM 配置
    // -----------------------------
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

    // -----------------------------
    // 阶段 1：加载/创建缓存
    // -----------------------------
    log.print("[INFO] 正在加载缓存...\n", .{});
    var cache_data = cache.loadCache(alloc, cache_file) catch blk: {
        log.print("[WARN] 缓存不存在或加载失败，将创建新缓存\n", .{});
        break :blk cache.CacheData.init(alloc);
    };
    defer cache_data.deinit(alloc);

    // 当前运行路径写回缓存顶层（用于跨机器/换盘符时定位）
    try syncCacheRoots(alloc, cfg, &cache_data);
    log.print("[INFO] 缓存加载完成 (WorkItems: {} 条, Seasons: {} 条)\n", .{ cache_data.work_items.count(), cache_data.seasons.count() });

    // -----------------------------
    // 阶段 2：扫描目录 -> 构建 WorkItem 列表
    // -----------------------------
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

    // -----------------------------
    // 阶段 3：按需 LLM（仅在 API/规则不确定时触发）
    // -----------------------------
    var llm_name_map = resolver.LlmNameMap.init(alloc);
    defer resolver.deinitLlmNameMap(alloc, &llm_name_map);
    var resolve_summary = resolver.RunSummary{};

    // -----------------------------
    // 阶段 4：逐个 WorkItem（API/episodes/local scan/cache 更新）
    // -----------------------------
    log.print("\n[INFO] 开始处理文件夹...\n", .{});
    for (work_items, 0..) |wi, idx| {
        log.print("\n[{}/{}] 处理: {s}\n", .{ idx + 1, work_items.len, wi.key });
        try processOneWorkItem(alloc, cfg, wi, &cache_data, &llm_name_map, &resolve_summary);
    }
    resolve_summary.print();

    // -----------------------------
    // 阶段 5：写回缓存 + 链接/重命名输出
    // -----------------------------
    try cache.saveCache(cache_file, &cache_data);
    _ = cwd.makePath(cfg.anime) catch {};
    for (work_items) |wi| {
        try linkAndRenameForWorkItem(alloc, cfg, wi, &cache_data);
    }
}

// ============================================================
// 工具函数：基础内存/结构释放
// ============================================================

/// 将本次运行的输入/输出根目录写回缓存头部。
///
/// 目的：让 cache.json 自带来源/目标根路径，便于跨机器/换盘符时定位。
fn syncCacheRoots(alloc: std.mem.Allocator, cfg: config.AppConfig, cache_data: *cache.CacheData) !void {
    if (cache_data.source_root.len > 0) alloc.free(cache_data.source_root);
    if (cache_data.target_root.len > 0) alloc.free(cache_data.target_root);
    cache_data.source_root = try alloc.dupe(u8, cfg.base);
    cache_data.target_root = try alloc.dupe(u8, cfg.anime);
}

fn cacheFilePath(alloc: std.mem.Allocator, cfg: config.AppConfig) ![]u8 {
    return try std.fs.path.join(alloc, &[_][]const u8{ cfg.cache_dir, "cache.json" });
}

/// 释放 `[]const []const u8`：先 free 每个字符串，再 free 容器。
fn freeStringSlice(alloc: std.mem.Allocator, items: []const []const u8) void {
    for (items) |s| alloc.free(s);
    alloc.free(items);
}

/// 释放 WorkItem 列表中每个条目的字符串字段。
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

// ============================================================
// 阶段 4：Bangumi/episodes 解析 + cache 更新
// ============================================================

/// 获取番剧的 episodes 列表：优先使用缓存（若存在），否则请求 Bangumi。
///
/// - 若命中缓存，会把 `used_cached_eps` 置为 true。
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

    // 兼容旧版本 cache：优先拉取最新 episodes（避免旧缓存混入特典导致 E01/E02 名称错误）。
    // 如果网络/接口失败，再回退使用缓存。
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
                /// 按 sort 升序排序，保证缓存回放的 episode 列表稳定。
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

/// 处理单个 WorkItem：
/// - resolve season（cache/API/LLM）
/// - load episodes（cache/API）
/// - 扫描本地文件
/// - 更新 YAML cache（seasons/episodes/files）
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

// ============================================================
// 阶段 5：link + rename 输出
// ============================================================

/// 基于 yaml_cache 的结果，把源目录硬链接到目标目录，并按缓存规则重命名。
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

    // 特典/附加内容：在输出番剧目录下创建同名子目录，并按 type=1 重命名。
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

/// 处理用户配置的“特典文件夹名列表”：
/// - 若源目录内存在同名子目录，则硬链接到输出番剧目录下
/// - 使用 Bangumi episodes(type=1) 在该子目录内执行重命名（默认前缀 SP）
fn handleSpecialFolders(
    alloc: std.mem.Allocator,
    cfg: config.AppConfig,
    wi: WorkItem,
    source_dir: []const u8,
    target_anime_dir: []const u8,
    season_id: i32,
) !void {
    // 先探测是否存在任何一个特典目录；没有就直接返回，避免无谓 API 请求。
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

        // 源目录不存在则跳过。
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

        // 扫描该特典目录本地文件，并仅保留“看起来像特别篇/SP”的条目参与映射与重命名。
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
