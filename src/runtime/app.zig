const std = @import("std");
const builtin = @import("builtin");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

const config = @import("../io/config.zig");
const log = @import("../io/log.zig");
const api = @import("../services/api.zig");
const cache = @import("../io/cache.zig");
const scan = @import("../io/scan.zig");
const media = @import("../io/media_kind.zig");
const filter = @import("../io/filter.zig");
const link = @import("../io/link.zig");
const Template = @import("../io/template.zig").Template;
const rename = @import("../io/rename.zig");
const Review = @import("review.zig");
const resolver = @import("resolver.zig");
const util = @import("../io/util.zig");

pub fn run(io: std.Io, alloc: Allocator, cfg: config.AppConfig) !void {
    return prepare(io, alloc, cfg, null, null);
}

/// The browser runs the same resolver and preflight, retaining a plan instead of writing it.
pub fn prepare(io: std.Io, alloc: Allocator, cfg: config.AppConfig, review: ?*Review, previous: ?*const Review) !void {
    const preview = review != null or cfg.dry_run or cfg.export_path != null;
    api.llm.configure(.{
        .url = cfg.llm_url,
        .api_key = if (cfg.offline) "" else cfg.llm_api_key,
        .model = cfg.llm_model,
        .prompt_template = cfg.llm_prompt_template,
    });
    defer api.llm.configure(.{});
    api.configureBangumi(.{ .user_agent = cfg.bangumi_user_agent });
    defer api.configureBangumi(.{});

    if (preview) log.info("仅预览：不会写入媒体目录、缓存或日志。\n", .{});
    if (cfg.offline) log.info("离线模式：仅使用本地缓存，不访问 Bangumi 或 OpenRouter。\n", .{});
    try validateRuntimePaths(io, alloc, cfg.base, cfg.anime);
    const cache_file = try Dir.path.join(alloc, &.{ cfg.cache_dir, "cache.json" });
    defer alloc.free(cache_file);
    if (cfg.export_path) |path| try validateTemplatePath(io, alloc, path, cache_file);
    const snapshot = if (previous) |old| old.cache_snapshot else if (cfg.offline or (preview and review == null)) null else try cache.store.Snapshot.capture(io, cache_file);
    var data = if (previous) |old| try cache.store.clone(alloc, &old.data.?) else cache.loadCache(io, alloc, cache_file) catch |err| {
        log.err("缓存读取失败，已保留原文件: {s} ({s})\n", .{ cache_file, @errorName(err) });
        return err;
    };
    var retained = false;
    defer if (!retained) data.deinit(alloc);
    try syncCacheRoots(io, alloc, cfg, &data);
    log.info("缓存加载完成 (WorkItems: {} 条, Seasons: {} 条)\n", .{ data.work_items.count(), data.seasons.count() });

    const top_folders = try scan.readTopFolders(io, alloc, cfg.base);
    defer {
        for (top_folders) |folder| alloc.free(folder);
        alloc.free(top_folders);
    }
    if (top_folders.len == 0) log.warn("目录下没有找到任何文件夹: {s}\n", .{cfg.base});
    const items = try scan.buildWorkItems(io, alloc, cfg.base, top_folders, cfg.filter_custom_rules, cfg.special_folders);
    defer {
        for (items) |wi| wi.deinit(alloc);
        alloc.free(items);
    }

    try cfg.overrides.validateItems(alloc, items);
    std.mem.sort(scan.WorkItem, items, {}, struct {
        fn less(_: void, a: scan.WorkItem, b: scan.WorkItem) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.less);
    var tpl: Template = .{};
    defer tpl.deinit(alloc);
    var llm_names = resolver.LlmNameMap.init(alloc);
    defer resolver.deinitLlmNameMap(alloc, &llm_names);
    var resolved: resolver.RunSummary = .{};
    var local_output: link.Summary = .{ .dry_run = preview, .defer_writes = !preview };
    defer local_output.deinit(alloc);
    const output = if (review) |view| &view.output else &local_output;
    var missing: MissingSummary = .{};
    defer missing.deinit(alloc);
    for (items, 0..) |wi, idx| {
        log.print("\n[{}/{}] 处理: {s}\n", .{ idx + 1, items.len, wi.key });
        var result = try resolver.resolveSeasonForWorkItem(io, alloc, cfg, wi, &data, &llm_names);
        defer result.deinit(alloc);
        resolved.record(result);
        try processOneWorkItem(io, alloc, cfg, wi, result, &data, output, &missing, if (cfg.export_path != null) &tpl else null, review);
    }

    try missing.report(alloc, &data);
    if (review) |view| {
        const a = view.arena.allocator();
        for (view.items.items) |*item| {
            if (item.subject_id) |id| {
                if (missing.groups.get(id)) |numbers| item.missing = try a.dupe(f64, numbers.items);
            }
        }
        view.cache_path = try a.dupe(u8, cache_file);
        view.cache_snapshot = snapshot;
        view.data = data;
        retained = true;
        return;
    }
    // 整批规则、目标路径均已检查；不重复联网或重新匹配。
    if (cfg.export_path) |path| {
        tpl.save(io, alloc, path) catch |err| {
            log.err("无法创建纠错模板: {s} ({s})\n", .{ path, @errorName(err) });
            return err;
        };
        log.info("纠错模板已保存：{s}\n", .{path});
    }
    if (!preview and items.len > 0) {
        try validateRuntimePaths(io, alloc, cfg.base, cfg.anime);
        try output.commit(io, alloc, cfg.anime);
        if (!cfg.offline) cache.store.saveIfCurrent(io, cache_file, &data, snapshot) catch |err| switch (err) {
            error.CacheChanged => log.warn("整理期间缓存已被其他进程更新，已保留较新缓存。\n", .{}),
            else => return err,
        };
    }
    resolved.print();
    log.print("[SUMMARY] 正片核对={} 部，缺集={} 部，缺少视频={} 集，未核对={} 个处理单元\n", .{ missing.groups.count(), missing.incomplete, missing.count, items.len - missing.checked });
    if (preview) {
        log.print("[DRY-RUN] 计划创建={}，已有跳过={}，本轮目标冲突={}。未写入媒体。\n", .{ output.planned, output.existing, output.conflicts });
        return;
    }
    log.print("[SUMMARY] 新建硬链接={}，复制={}，保留已有文件={}，本轮目标冲突={}\n", .{ output.linked, output.copied, output.existing, output.conflicts });
}

fn syncCacheRoots(io: std.Io, alloc: Allocator, cfg: config.AppConfig, data: *cache.CacheData) !void {
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const source = buf[0..try Dir.cwd().realPathFile(io, cfg.base, &buf)];
    // Older caches may omit the root or store a path relative to the working directory.
    if (data.source_root.len != 0 and !pathEquals(source, data.source_root)) {
        const old = Dir.cwd().realPathFileAlloc(io, data.source_root, alloc) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        defer if (old) |path| alloc.free(path);
        if (old == null or !pathEquals(source, old.?)) {
            log.warn("输入目录已变化，忽略旧目录的自动匹配记录，保留按 ID 缓存的剧集信息。\n", .{});
            data.clearWorkItems(alloc);
        }
    }
    const owned_source = try alloc.dupe(u8, source);
    errdefer alloc.free(owned_source);
    const target = try alloc.dupe(u8, cfg.anime);
    alloc.free(data.source_root);
    alloc.free(data.target_root);
    data.source_root = owned_source;
    data.target_root = target;
}

/// 新旧版本缓存都可在网络失败时兜底。只复用元数据，文件映射由当次扫描重新生成。
fn cachedEpisodes(alloc: Allocator, season: cache.CachedSeasonInfo) !api.EpisodeList {
    var list = try api.EpisodeList.initCapacity(alloc, season.episodes.count());
    errdefer api.deinitEpisodeList(alloc, &list);
    var it = season.episodes.valueIterator();
    while (it.next()) |ep| {
        list.appendAssumeCapacity(.{ .sort = ep.bangumi_sort, .number = ep.bangumi_ep, .name = try alloc.dupe(u8, ep.bangumi_name) });
    }
    std.sort.block(api.Episode, list.items, {}, struct {
        fn less(_: void, a: api.Episode, b: api.Episode) bool {
            return a.sort < b.sort;
        }
    }.less);
    return list;
}

/// 一小时内且本地文件都已匹配时，重复运行无需逐季访问 Bangumi。
/// 添加视频/字幕、切换语言或时间戳异常时立即刷新。离线回退不延长有效期。
fn reusable(alloc: Allocator, cached: cache.CachedSeasonInfo, files: []const scan.LocalFileInfo, use_cn: bool, now: i64) !bool {
    const timestamp = cached.fetched_at orelse return false;
    if (cached.use_cn != use_cn or timestamp > now or now -| timestamp >= 3600) return false;
    var names = try rename.buildNames(alloc, cached);
    defer names.deinit();
    if (names.count() != files.len) return false;
    for (files) |file| if (!names.contains(file.rel_path)) return false;
    return true;
}

const EpisodeResult = struct {
    list: api.EpisodeList,
    fetched_at: ?i64,
};

fn offlineEpisodes(alloc: Allocator, use_cn: bool, id: i32, cached: ?cache.CachedSeasonInfo) !?EpisodeResult {
    if (cached) |season| {
        if (season.bangumi_season_id == id and (season.use_cn == null or season.use_cn == use_cn) and season.episodes.count() != 0) {
            return .{ .list = try cachedEpisodes(alloc, season), .fetched_at = season.fetched_at };
        }
    }
    log.warn("离线缓存中无可用剧集信息 (ID={d})，跳过正片。\n", .{id});
    return null;
}

fn loadEpisodeList(io: std.Io, alloc: Allocator, use_cn: bool, id: i32, cached: ?cache.CachedSeasonInfo, files: []const scan.LocalFileInfo, refresh: bool, comptime fetch: anytype) !?EpisodeResult {
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    if (cached) |season| {
        if (season.bangumi_season_id == id and !refresh and try reusable(alloc, season, files, use_cn, now)) {
            log.info("本地文件未变，复用近期剧集信息 (ID={d})\n", .{id});
            return .{ .list = try cachedEpisodes(alloc, season), .fetched_at = season.fetched_at };
        }
    }
    const fresh = fetch(io, alloc, id, use_cn) catch |err| blk: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        log.warn("Bangumi 剧集查询失败 (ID={d}): {s}\n", .{ id, @errorName(err) });
        break :blk null;
    };
    if (fresh) |list| return .{ .list = list, .fetched_at = now };
    if (cached) |season| {
        if (season.bangumi_season_id == id and (season.use_cn == null or season.use_cn == use_cn) and season.episodes.count() > 0) {
            log.info("使用缓存中的剧集信息 (ID={d})\n", .{id});
            return .{ .list = try cachedEpisodes(alloc, season), .fetched_at = null };
        }
    }
    log.warn("无可用剧集信息 (ID={d})，保留原文件名\n", .{id});
    return null;
}

fn processOneWorkItem(
    io: std.Io,
    alloc: Allocator,
    cfg: config.AppConfig,
    wi: scan.WorkItem,
    result: resolver.ResolveResult,
    data: *cache.CacheData,
    summary: *link.Summary,
    missing: *MissingSummary,
    tpl: ?*Template,
    review: ?*Review,
) !void {
    const first = summary.entries.items.len;
    var files = try scan.scanWorkItem(io, alloc, cfg.base, wi, cfg.special_folders);
    defer {
        for (files.items) |f| f.deinit(alloc);
        files.deinit(alloc);
    }
    try cfg.overrides.apply(wi.key, files.items);
    std.mem.sort(scan.LocalFileInfo, files.items, {}, struct {
        fn less(_: void, a: scan.LocalFileInfo, b: scan.LocalFileInfo) bool {
            if ((a.manual_episode != null) != (b.manual_episode != null)) return a.manual_episode != null;
            return std.mem.lessThan(u8, a.rel_path, b.rel_path);
        }
    }.less);
    const season = result.season orelse {
        try requireNoManualEpisodes(files.items);
        if (!cfg.offline and !cfg.rematch) try link.writeFiles(io, alloc, cfg.anime, wi.output_rel, files.items, null, summary);
        if (review) |view| try view.capture(wi, result, first, null, null, cfg.special_folders);
        return;
    };
    const folder = try util.sanitizeFilename(alloc, season.name);
    defer alloc.free(folder);

    // 特典目录按配置走 SP 流程。混在正片里的花絮、片头和其它片种只原名链接，
    // 不能抢占正片的集号，也不能参加按顺序补缺。
    var regular: std.ArrayList(scan.LocalFileInfo) = .empty;
    defer regular.deinit(alloc);
    var extras: std.ArrayList(scan.LocalFileInfo) = .empty;
    defer extras.deinit(alloc);
    var unchanged: std.ArrayList(scan.LocalFileInfo) = .empty;
    defer unchanged.deinit(alloc);
    const kind = media.detect(wi.search_term) orelse media.detect(season.platform) orelse media.detect(season.name) orelse .tv;
    for (files.items) |file| {
        if (scan.inSpecialFolder(file.rel_path, cfg.special_folders)) {
            try extras.append(alloc, file);
        } else if (keepOriginal(file, kind, wi.season_filter)) {
            try unchanged.append(alloc, file);
        } else try regular.append(alloc, file);
    }
    const main_files = regular.items;
    var info: ?cache.CachedSeasonInfo = null;
    if (main_files.len > 0) {
        var buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "{d}", .{season.id});
        const cached = data.seasons.get(id);
        // 同一番剧的不同来源共享本轮剧集清单，但各自匹配文件。
        const list: ?EpisodeResult = if (missing.groups.contains(season.id) and cached != null)
            .{ .list = try cachedEpisodes(alloc, cached.?), .fetched_at = cached.?.fetched_at }
        else if (cfg.offline)
            try offlineEpisodes(alloc, cfg.use_cn, season.id, cached)
        else
            try loadEpisodeList(io, alloc, cfg.use_cn, season.id, cached, main_files, cfg.rematch, api.getEpisodes);
        if (list) |eps| {
            var episodes = eps.list;
            defer api.deinitEpisodeList(alloc, &episodes);
            try cache.updateCache(alloc, &data.seasons, season, episodes, main_files, &util.default_video_exts, &util.default_subtitle_exts);
            const updated = data.seasons.getPtr(id).?;
            updated.fetched_at = eps.fetched_at;
            updated.use_cn = if (cfg.offline or eps.fetched_at != null) cfg.use_cn else null;
            info = updated.*;
            try missing.record(alloc, updated.*);
        } else try requireNoManualEpisodes(main_files);
        // 在同一 ID 的下一条映射替换缓存前，把本条的最终路径加入计划。
        if (info != null or !cfg.offline) try link.writeFiles(io, alloc, cfg.anime, folder, main_files, info, summary);
    }
    var special: ?cache.CachedSeasonInfo = null;
    defer if (special) |*value| value.deinit(alloc);
    if (extras.items.len > 0) {
        if (cfg.offline) {
            try requireNoManualEpisodes(extras.items);
            log.warn("离线模式没有特典元数据，已跳过 {d} 个特典目录文件。\n", .{extras.items.len});
        } else {
            special = try matchSpecials(io, alloc, cfg, season.id, folder, extras.items);
            try link.writeFiles(io, alloc, cfg.anime, folder, extras.items, special, summary);
        }
    }
    if (unchanged.items.len != 0) {
        log.info("保留 {d} 个附加文件或季号不明文件的原名，不参与正片匹配。\n", .{unchanged.items.len});
        try link.writeFiles(io, alloc, cfg.anime, folder, unchanged.items, null, summary);
    }
    if (review) |view| try view.capture(wi, result, first, info, special, cfg.special_folders);
    if (tpl) |template| try template.record(alloc, wi.key, season.id, info, special);
}

fn keepOriginal(file: scan.LocalFileInfo, kind: media.Kind, season_filter: ?u8) bool {
    if (file.manual_episode != null) return false;
    if ((season_filter orelse 1) > 1 and filter.detectSeasonNumber(Dir.path.basename(file.rel_path)) == null) return true;
    if (media.isBonus(file.rel_path) or media.isSpecial(file.rel_path)) return true;
    if (media.detect(file.rel_path)) |local_kind| return local_kind != kind;
    return false;
}

fn matchSpecials(io: std.Io, alloc: Allocator, cfg: config.AppConfig, id: i32, folder: []const u8, files: []scan.LocalFileInfo) !?cache.CachedSeasonInfo {
    var candidates: std.ArrayList(scan.LocalFileInfo) = .empty;
    defer candidates.deinit(alloc);
    for (files) |file| {
        if (file.manual_episode != null or scan.isLikelySpecialEpisodeName(file.name_only)) try candidates.append(alloc, file);
    }
    var info: ?cache.CachedSeasonInfo = null;
    errdefer if (info) |*value| value.deinit(alloc);
    if (candidates.items.len != 0) {
        const result = api.getEpisodesByType(io, alloc, id, cfg.use_cn, 1) catch |err| blk: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.warn("特典信息获取失败，保留原文件名: {s}\n", .{@errorName(err)});
            break :blk null;
        };
        if (result) |eps| {
            var episodes = eps;
            defer api.deinitEpisodeList(alloc, &episodes);
            info = try cache.buildTempSeasonInfoForRename(alloc, id, folder, episodes, candidates.items, &util.default_video_exts, &util.default_subtitle_exts, "SP");
        }
    }
    if (info == null) try requireNoManualEpisodes(files);
    return info;
}

fn requireNoManualEpisodes(files: []const scan.LocalFileInfo) !void {
    for (files) |file| {
        if (file.manual_episode) |n| {
            log.err("缺少对应剧集信息，无法执行手动指定: {s} -> {d}\n", .{ file.rel_path, n });
            return error.MissingEpisodeMetadata;
        }
    }
}

const MissingSummary = struct {
    groups: std.array_hash_map.Auto(i32, std.ArrayList(f64)) = .empty,
    checked: usize = 0,
    incomplete: usize = 0,
    count: usize = 0,

    fn deinit(self: *MissingSummary, alloc: Allocator) void {
        for (self.groups.values()) |*group| group.deinit(alloc);
        self.groups.deinit(alloc);
    }

    fn record(self: *MissingSummary, alloc: Allocator, info: cache.CachedSeasonInfo) !void {
        const numbers = try cache.missingEpisodes(alloc, info);
        errdefer alloc.free(numbers);
        const slot = try self.groups.getOrPut(alloc, info.bangumi_season_id);
        self.checked += 1;
        if (!slot.found_existing) {
            slot.value_ptr.* = .fromOwnedSlice(numbers);
            return;
        }
        defer alloc.free(numbers);
        // 同一条目在每个来源都缺少的集号才算缺集。两列已升序，原位求交集。
        const previous = slot.value_ptr;
        var write: usize = 0;
        var i: usize = 0;
        for (previous.items) |n| {
            while (i < numbers.len and numbers[i] < n) i += 1;
            if (i == numbers.len) break;
            if (numbers[i] == n) {
                previous.items[write] = n;
                write += 1;
            }
        }
        previous.shrinkRetainingCapacity(write);
    }

    fn report(self: *MissingSummary, alloc: Allocator, data: *const cache.CacheData) !void {
        for (self.groups.keys(), self.groups.values()) |id, group| {
            var buf: [32]u8 = undefined;
            const info = data.seasons.get(try std.fmt.bufPrint(&buf, "{d}", .{id})).?;
            if (group.items.len == 0) {
                log.print("  [正片] {s} (ID={d})：已匹配全部 {} 集视频\n", .{ info.bangumi_season_name, id, info.episodes.count() });
                continue;
            }
            self.incomplete += 1;
            self.count += group.items.len;
            const ranges = try formatMissing(alloc, group.items);
            defer alloc.free(ranges);
            log.print("  [缺集] {s} (ID={d})：{} 集未匹配到视频（{s}）\n", .{ info.bangumi_season_name, id, group.items.len, ranges });
        }
    }
};

fn formatMissing(alloc: Allocator, numbers: []const f64) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    var i: usize = 0;
    while (i < numbers.len) {
        if (i > 0) try buf.appendSlice(alloc, ", ");
        const start = numbers[i];
        try buf.print(alloc, "E{d}", .{start});
        if (@trunc(start) == start) {
            while (i + 1 < numbers.len and numbers[i + 1] == numbers[i] + 1) i += 1;
            if (numbers[i] != start) try buf.print(alloc, "–E{d}", .{numbers[i]});
        }
        i += 1;
    }
    return buf.toOwnedSlice(alloc);
}

fn validateTemplatePath(io: std.Io, alloc: Allocator, path: []const u8, cache_file: []const u8) !void {
    const target = try resolvePath(io, alloc, path);
    defer alloc.free(target);
    const reserved = try resolvePath(io, alloc, cache_file);
    defer alloc.free(reserved);
    const legacy = try Dir.path.join(alloc, &.{ Dir.path.dirname(reserved).?, "cache.yaml" });
    defer alloc.free(legacy);
    if (pathEquals(target, reserved) or pathEquals(target, legacy)) {
        log.err("不能把纠错模板写到缓存文件: {s}\n", .{path});
        return error.InvalidTemplatePath;
    }
    if (Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |_| {
        log.err("纠错模板已存在，请指定新文件: {s}\n", .{path});
        return error.PathAlreadyExists;
    } else |err| if (err != error.FileNotFound) return err;
}

pub fn validateRuntimePaths(io: std.Io, alloc: Allocator, base: []const u8, anime: []const u8) !void {
    const source = try Dir.cwd().realPathFileAlloc(io, base, alloc);
    defer alloc.free(source);
    const target = try resolveOutputPath(io, alloc, anime);
    defer alloc.free(target);
    if (pathEquals(source, target) or isPathNested(source, target) or isPathNested(target, source)) {
        log.err("输入目录与输出目录不能相同，也不能互相嵌套: {s} / {s}\n", .{ source, target });
        return error.InvalidPathConfiguration;
    }
}

/// 尚不存在的输出目录也要解析已存在的上级目录（可能是符号链接）。
pub fn resolveOutputPath(io: std.Io, alloc: Allocator, path: []const u8) ![]u8 {
    // Check the original root before resolving it. Web previews must reject the
    // same symlinks, junctions and regular files as the CLI preflight.
    if (Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |st| {
        if (st.kind != .directory) return error.InvalidOutputPath;
    } else |err| if (err != error.FileNotFound) return err;
    return resolvePath(io, alloc, path);
}

fn resolvePath(io: std.Io, alloc: Allocator, path: []const u8) ![]u8 {
    const cwd = try std.process.currentPathAlloc(io, alloc);
    defer alloc.free(cwd);
    const absolute = try Dir.path.resolveAlloc(alloc, &.{ cwd, path });
    defer alloc.free(absolute);
    var parent: []const u8 = absolute;
    while (true) {
        const real = Dir.cwd().realPathFileAlloc(io, parent, alloc) catch |err| switch (err) {
            error.FileNotFound => {
                parent = Dir.path.dirname(parent) orelse return err;
                continue;
            },
            else => return err,
        };
        defer alloc.free(real);
        return Dir.path.join(alloc, &.{ real, absolute[parent.len..] });
    }
}

fn pathEquals(a: []const u8, b: []const u8) bool {
    if (builtin.os.tag == .windows) return std.ascii.eqlIgnoreCase(a, b);
    return std.mem.eql(u8, a, b);
}

fn isPathNested(parent: []const u8, child: []const u8) bool {
    if (parent.len == 0 or child.len <= parent.len or !pathEquals(parent, child[0..parent.len])) return false;
    return parent[parent.len - 1] == Dir.path.sep or child[parent.len] == Dir.path.sep;
}

test "input and output must be separate even before output exists" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "input");
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(root);
    const base = try Dir.path.join(alloc, &.{ root, "input" });
    defer alloc.free(base);
    const nested = try Dir.path.join(alloc, &.{ base, "not-yet", "created" });
    defer alloc.free(nested);
    const sibling = try Dir.path.join(alloc, &.{ root, "input-2" });
    defer alloc.free(sibling);
    try t.expectError(error.InvalidPathConfiguration, validateRuntimePaths(t.io, alloc, base, base));
    try t.expectError(error.InvalidPathConfiguration, validateRuntimePaths(t.io, alloc, base, nested));
    try t.expectError(error.InvalidPathConfiguration, validateRuntimePaths(t.io, alloc, base, root));
    try validateRuntimePaths(t.io, alloc, base, sibling);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "input/not-yet", .{}));
}

test "network failure falls back to sorted episode metadata without borrowing cache strings" {
    const t = std.testing;
    const alloc = t.allocator;
    const offline = struct {
        fn fetch(_: std.Io, _: Allocator, _: i32, _: bool) anyerror!?api.EpisodeList {
            return error.NetworkUnreachable;
        }
    };
    var eps = api.EpisodeList.empty;
    defer eps.deinit(alloc);
    try eps.append(alloc, .{ .sort = 2, .name = "two" });
    try eps.append(alloc, .{ .sort = 1, .name = "one" });
    var cached = try cache.buildTempSeasonInfoForRename(alloc, 99, "Show", eps, &.{}, &util.default_video_exts, &util.default_subtitle_exts, "E");
    defer cached.deinit(alloc);
    var list = (try loadEpisodeList(t.io, alloc, true, 99, cached, &.{}, false, offline.fetch)).?.list;
    defer api.deinitEpisodeList(alloc, &list);
    try t.expectEqualStrings("one", list.items[0].name);
    try t.expectEqualStrings("two", list.items[1].name);
    try t.expect((try loadEpisodeList(t.io, alloc, true, 99, null, &.{}, false, offline.fetch)) == null);
    try t.expect((try loadEpisodeList(t.io, alloc, true, 100, cached, &.{}, false, offline.fetch)) == null);
    cached.use_cn = false;
    try t.expect((try loadEpisodeList(t.io, alloc, true, 99, cached, &.{}, false, offline.fetch)) == null);
}

test "episode reuse requires identical files, language and a recent successful refresh" {
    const t = std.testing;
    const alloc = t.allocator;
    var eps = api.EpisodeList.empty;
    defer eps.deinit(alloc);
    try eps.append(alloc, .{ .sort = 1, .name = "Pilot" });
    var files = [_]scan.LocalFileInfo{.{ .rel_path = "E01.mkv", .name_only = "E01", .ext = ".mkv", .full_path = "E01.mkv" }};
    var info = try cache.buildTempSeasonInfoForRename(alloc, 1, "Demo", eps, &files, &util.default_video_exts, &util.default_subtitle_exts, "E");
    defer info.deinit(alloc);
    try t.expect(!try reusable(alloc, info, &files, true, 100));
    info.fetched_at = 100;
    info.use_cn = true;
    try t.expect(try reusable(alloc, info, &files, true, 150));
    try t.expect(!try reusable(alloc, info, &files, false, 150));
    try t.expect(!try reusable(alloc, info, &files, true, 3700));
    try t.expect(!try reusable(alloc, info, &files, true, 50));
    files[0].rel_path = "E02.mkv";
    try t.expect(!try reusable(alloc, info, &files, true, 150));
}

test "missing ranges preserve gaps and fractional episodes" {
    const t = std.testing;
    const ranges = try formatMissing(t.allocator, &.{ 1, 2, 3, 4.5, 5.5, 7, 10, 11 });
    defer t.allocator.free(ranges);
    try t.expectEqualStrings("E1–E3, E4.5, E5.5, E7, E10–E11", ranges);
}

test "offline dry run never creates the output tree or rewrites cache" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "input/Demo");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input/Demo/A.mkv", .data = "A" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input/Demo/B.mkv", .data = "B" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "test.toml", .data =
        \\[paths]
        \\base = "input"
        \\anime = "out"
        \\[options]
        \\debug = true
    });
    const path = try tmp.dir.realPathFileAlloc(t.io, "test.toml", alloc);
    defer alloc.free(path);
    var cfg = try config.loadFromFile(t.io, alloc, path, "");
    defer config.deinit(&cfg, alloc);
    cfg.dry_run = true;
    cfg.overrides = try @import("../io/overrides.zig").parse(alloc,
        \\{"Demo":{"subject_id":42,"episodes":{"A.mkv":3,"B.mkv":1}}}
    );
    const json = try std.fmt.allocPrint(alloc,
        \\{{"version":2,"work_items":{{}},"seasons":{{"42":{{
        \\  "bangumi_season_id":42,"bangumi_season_name":"Show","total_bangumi_episodes":3,
        \\  "use_cn":true,"fetched_at":{d},"episodes":{{
        \\    "E1":{{"bangumi_sort":1,"bangumi_name":"first","video_src":"A.mkv","video_dst":"one.mkv"}},
        \\    "E2":{{"bangumi_sort":2,"bangumi_name":"second","video_src":"B.mkv","video_dst":"two.mkv"}},
        \\    "E3":{{"bangumi_sort":3,"bangumi_name":"third"}}
        \\  }}
        \\}}}}}}
    , .{std.Io.Timestamp.now(t.io, .real).toSeconds()});
    defer alloc.free(json);
    try tmp.dir.createDirPath(t.io, "cache");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cache/cache.json", .data = json });
    try run(t.io, alloc, cfg);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out", .{}));
    const preserved = try tmp.dir.readFileAlloc(t.io, "cache/cache.json", alloc, .limited(65536));
    defer alloc.free(preserved);
    try t.expectEqualStrings(json, preserved);
    cfg.dry_run = false;
    try run(t.io, alloc, cfg);
    const result = try tmp.dir.readFileAlloc(t.io, "out/Show/E3 - third.mkv", alloc, .limited(32));
    defer alloc.free(result);
    try t.expectEqualStrings("A", result);
    try tmp.dir.access(t.io, "out/Show/E1 - first.mkv", .{});
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out/Show/E2 - second.mkv", .{}));
}

test "offline preflight rejects a late correction before creating any media, and exports reusable rules" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "input/A", "input/Z", "cache" }) |dir| try tmp.dir.createDirPath(t.io, dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input/A/first.mkv", .data = "a" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input/Z/second.mkv", .data = "z" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "test.toml", .data = "[paths]\nbase=\"input\"\nanime=\"out\"" });
    const path = try tmp.dir.realPathFileAlloc(t.io, "test.toml", alloc);
    defer alloc.free(path);
    var cfg = try config.loadFromFile(t.io, alloc, path, "");
    defer config.deinit(&cfg, alloc);
    cfg.offline = true;
    const rules = @import("../io/overrides.zig");
    const cache_json =
        \\{"version":2,"work_items":{},"seasons":{"42":{
        \\  "bangumi_season_id":42,"bangumi_season_name":"Show","total_bangumi_episodes":2,
        \\  "use_cn":true,"fetched_at":1,"episodes":{
        \\    "E1":{"bangumi_sort":1,"bangumi_name":"first"},
        \\    "E2":{"bangumi_sort":2,"bangumi_name":"second"}
        \\  }
        \\}}}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cache/cache.json", .data = cache_json });
    cfg.overrides = try rules.parse(alloc,
        \\{"A":{"subject_id":42,"episodes":{"first.mkv":1}},"Z":{"subject_id":42,"episodes":{"second.mkv":99}}}
    );
    try t.expectError(error.ManualEpisodeNotFound, run(t.io, alloc, cfg));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out", .{}));
    cfg.overrides.deinit(alloc);
    cfg.overrides = try rules.parse(alloc,
        \\{"A":{"subject_id":42,"episodes":{"first.mkv":1}},"Z":{"subject_id":42,"episodes":{"second.mkv":2}}}
    );
    const export_path = try Dir.path.join(alloc, &.{ Dir.path.dirname(path).?, "review.json" });
    defer alloc.free(export_path);
    cfg.export_path = export_path;
    try run(t.io, alloc, cfg);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out", .{}));
    try t.expectError(error.PathAlreadyExists, run(t.io, alloc, cfg));
    cfg.overrides.deinit(alloc);
    cfg.overrides = try rules.load(t.io, alloc, export_path);
    cfg.export_path = null;
    try run(t.io, alloc, cfg);
    try tmp.dir.access(t.io, "out/Show/E1 - first.mkv", .{});
    try tmp.dir.access(t.io, "out/Show/E2 - second.mkv", .{});
    const after = try tmp.dir.readFileAlloc(t.io, "cache/cache.json", alloc, .limited(4096));
    defer alloc.free(after);
    try t.expectEqualStrings(cache_json, after);
}

test "offline episode matching accepts stale data but not another language or subject" {
    const t = std.testing;
    var episodes: api.EpisodeList = .empty;
    defer episodes.deinit(t.allocator);
    try episodes.append(t.allocator, .{ .sort = 1, .name = "pilot" });
    var season = try cache.buildTempSeasonInfoForRename(t.allocator, 1, "Title", episodes, &.{}, &util.default_video_exts, &util.default_subtitle_exts, "E");
    defer season.deinit(t.allocator);
    season.use_cn = true;
    season.fetched_at = 1;
    try t.expect(try offlineEpisodes(t.allocator, true, 1, null) == null);
    try t.expect(try offlineEpisodes(t.allocator, true, 2, season) == null);
    try t.expect(try offlineEpisodes(t.allocator, false, 1, season) == null);
    var old = (try offlineEpisodes(t.allocator, true, 1, season)).?;
    defer api.deinitEpisodeList(t.allocator, &old.list);
    try t.expectEqual(1, old.fetched_at);
    try t.expectEqualStrings("pilot", old.list.items[0].name);
}

test "a template cannot occupy either cache filename when the cache is absent" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const json = try Dir.path.join(t.allocator, &.{ root, "cache.json" });
    defer t.allocator.free(json);
    const legacy = try Dir.path.join(t.allocator, &.{ root, "cache.yaml" });
    defer t.allocator.free(legacy);
    try t.expectError(error.InvalidTemplatePath, validateTemplatePath(t.io, t.allocator, json, json));
    try t.expectError(error.InvalidTemplatePath, validateTemplatePath(t.io, t.allocator, legacy, json));
}

test "split sources only report episodes missing from every folder of the same subject" {
    const t = std.testing;
    const a = t.allocator;
    var summary: MissingSummary = .{};
    defer summary.deinit(a);
    var episodes: api.EpisodeList = .empty;
    defer episodes.deinit(a);
    for ([_]f64{ 1, 2, 2.5, 3, 4 }) |n| try episodes.append(a, .{ .sort = n, .name = "episode" });
    var files = [_]scan.LocalFileInfo{.{ .name_only = "clip", .ext = ".mkv", .full_path = "clip.mkv", .rel_path = "clip.mkv" }};
    for ([_]f64{ 1, 4, 1 }) |n| {
        files[0].manual_episode = n;
        var info = try cache.buildTempSeasonInfoForRename(a, 42, "Show", episodes, &files, &util.default_video_exts, &util.default_subtitle_exts, "E");
        defer info.deinit(a);
        try summary.record(a, info);
    }
    try t.expectEqual(3, summary.checked);
    try t.expectEqual(1, summary.groups.count());
    try t.expectEqualSlices(f64, &.{ 2, 2.5, 3 }, summary.groups.get(42).?.items);
}

test "bonus clips and mixed-in films cannot occupy regular episodes" {
    const t = std.testing;
    for ([_][]const u8{ "NCED01.mkv", "Show OP 2.mp4", "Show.PV01.mp4", "SP02.mkv", "Show.S00E01.mkv", "Show OVA 1.mkv", "剧场版 作品.mp4" }) |name| {
        var file: scan.LocalFileInfo = .{ .name_only = Dir.path.stem(name), .rel_path = name, .full_path = name, .ext = Dir.path.extension(name) };
        try t.expect(keepOriginal(file, .tv, null));
        file.manual_episode = 1;
        try t.expect(!keepOriginal(file, .tv, null));
    }
    const regular: scan.LocalFileInfo = .{ .name_only = "S02E01", .rel_path = "S02E01.mkv", .full_path = "", .ext = ".mkv" };
    try t.expect(!keepOriginal(regular, .tv, 2));
}

test "switching libraries invalidates same-named folders but keeps metadata for explicit IDs" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "old/Demo");
    try tmp.dir.createDirPath(t.io, "new/Demo");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "new/Demo/E01.mkv", .data = "new" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "app.toml", .data = "[paths]\nbase=\"new\"\nanime=\"out\"" });
    const path = try tmp.dir.realPathFileAlloc(t.io, "app.toml", alloc);
    defer alloc.free(path);
    var cfg = try config.loadFromFile(t.io, alloc, path, "");
    defer config.deinit(&cfg, alloc);
    cfg.offline = true;
    try tmp.dir.createDirPath(t.io, "cache");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cache/cache.json", .data =
        \\{"work_items":{"Demo":{"source_rel":"Demo","target_rel":"Demo","search_term":"Demo","bangumi_season_id":42,"bangumi_season_name":"OldShow","use_cn":true}},
        \\"seasons":{"42":{"bangumi_season_id":42,"bangumi_season_name":"OldShow","total_bangumi_episodes":1,"use_cn":true,
        \\"episodes":{"E1":{"bangumi_sort":1,"bangumi_name":"first"}}}}}
    });
    const cache_file = try tmp.dir.realPathFileAlloc(t.io, "cache/cache.json", alloc);
    defer alloc.free(cache_file);
    var data = try cache.loadCache(t.io, alloc, cache_file);
    defer data.deinit(alloc);
    try syncCacheRoots(t.io, alloc, cfg, &data);
    try syncCacheRoots(t.io, alloc, cfg, &data);
    try t.expectEqual(1, data.work_items.count());
    const old = try tmp.dir.realPathFileAlloc(t.io, "old", alloc);
    defer alloc.free(old);
    const owned_old = try alloc.dupe(u8, old);
    alloc.free(data.source_root);
    data.source_root = owned_old;
    try cache.saveCache(t.io, cache_file, &data);
    try run(t.io, alloc, cfg);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out", .{}));
    cfg.overrides = try @import("../io/overrides.zig").parse(alloc,
        \\{"Demo":{"subject_id":42}}
    );
    try run(t.io, alloc, cfg);
    try tmp.dir.access(t.io, "out/OldShow/E1 - first.mkv", .{});
}
