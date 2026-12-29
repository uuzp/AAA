const std = @import("std");
const builtin = @import("builtin");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

const config = @import("../io/config.zig");
const log = @import("../io/log.zig");
const api = @import("../services/api.zig");
const cache = @import("../io/cache.zig");
const scan = @import("../io/scan.zig");
const link = @import("../io/link.zig");
const rename = @import("../io/rename.zig");
const resolver = @import("resolver.zig");
const util = @import("../io/util.zig");

pub fn run(io: std.Io, alloc: Allocator, cfg: config.AppConfig) !void {
    api.llm.configure(.{
        .url = cfg.llm_url,
        .api_key = cfg.llm_api_key,
        .model = cfg.llm_model,
        .prompt_template = cfg.llm_prompt_template,
    });
    defer api.llm.configure(.{});
    api.configureBangumi(.{ .user_agent = cfg.bangumi_user_agent });
    defer api.configureBangumi(.{});

    if (cfg.dry_run) log.info("仅预览：不会写入输出、缓存或日志。\n", .{});
    try validateRuntimePaths(io, alloc, cfg.base, cfg.anime);
    const cache_file = try Dir.path.join(alloc, &.{ cfg.cache_dir, "cache.json" });
    defer alloc.free(cache_file);
    var data = cache.loadCache(io, alloc, cache_file) catch |err| {
        log.err("缓存读取失败，已保留原文件: {s} ({s})\n", .{ cache_file, @errorName(err) });
        return err;
    };
    defer data.deinit(alloc);
    try syncCacheRoots(alloc, cfg, &data);
    log.info("缓存加载完成 (WorkItems: {} 条, Seasons: {} 条)\n", .{ data.work_items.count(), data.seasons.count() });

    const top_folders = try scan.readTopFolders(io, alloc, cfg.base);
    defer {
        for (top_folders) |folder| alloc.free(folder);
        alloc.free(top_folders);
    }
    if (top_folders.len == 0) {
        try cfg.overrides.validateItems(&.{});
        log.warn("目录下没有找到任何文件夹: {s}\n", .{cfg.base});
        return;
    }
    const items = try scan.buildWorkItems(io, alloc, cfg.base, top_folders, cfg.filter_custom_rules);
    defer {
        for (items) |wi| wi.deinit(alloc);
        alloc.free(items);
    }

    try cfg.overrides.validateItems(items);
    std.mem.sort(scan.WorkItem, items, {}, struct {
        fn less(_: void, a: scan.WorkItem, b: scan.WorkItem) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.less);
    if (!cfg.dry_run) try Dir.cwd().createDirPath(io, cfg.anime);
    var llm_names = resolver.LlmNameMap.init(alloc);
    defer resolver.deinitLlmNameMap(alloc, &llm_names);
    var resolved: resolver.RunSummary = .{};
    var output: link.Summary = .{ .dry_run = cfg.dry_run };
    defer output.deinit(alloc);
    var missing: MissingSummary = .{};
    for (items, 0..) |wi, idx| {
        log.print("\n[{}/{}] 处理: {s}\n", .{ idx + 1, items.len, wi.key });
        var result = try resolver.resolveSeasonForWorkItem(io, alloc, cfg, wi, &data, &llm_names);
        defer result.deinit(alloc);
        resolved.record(result);
        try processOneWorkItem(io, alloc, cfg, wi, result.season, &data, &output, &missing);
    }

    if (!cfg.dry_run) try cache.saveCache(io, cache_file, &data);
    resolved.print();
    log.print("[SUMMARY] 正片核对={} 个条目，缺集条目={}，缺少视频={} 集，未核对={} 个条目\n", .{ missing.checked, missing.incomplete, missing.count, items.len - missing.checked });
    if (cfg.dry_run) {
        log.print("[DRY-RUN] 计划创建={}，已有跳过={}，本轮目标重名={}。未写入文件。\n", .{ output.planned, output.existing, output.conflicts });
        return;
    }
    log.print("[SUMMARY] 新建硬链接={}，复制={}，保留已有文件={}\n", .{ output.linked, output.copied, output.existing });
}

fn syncCacheRoots(alloc: Allocator, cfg: config.AppConfig, data: *cache.CacheData) !void {
    const source = try alloc.dupe(u8, cfg.base);
    errdefer alloc.free(source);
    const target = try alloc.dupe(u8, cfg.anime);
    alloc.free(data.source_root);
    alloc.free(data.target_root);
    data.source_root = source;
    data.target_root = target;
}

/// 新旧版本缓存都可在网络失败时兜底。只复用元数据，文件映射由当次扫描重新生成。
fn cachedEpisodes(alloc: Allocator, season: cache.CachedSeasonInfo) !api.EpisodeList {
    var list = try api.EpisodeList.initCapacity(alloc, season.episodes.count());
    errdefer api.deinitEpisodeList(alloc, &list);
    var it = season.episodes.valueIterator();
    while (it.next()) |ep| {
        list.appendAssumeCapacity(.{ .sort = ep.bangumi_sort, .name = try alloc.dupe(u8, ep.bangumi_name) });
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

fn loadEpisodeList(io: std.Io, alloc: Allocator, use_cn: bool, id: i32, cached: ?cache.CachedSeasonInfo, files: []const scan.LocalFileInfo, comptime fetch: anytype) !?EpisodeResult {
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    if (cached) |season| {
        if (try reusable(alloc, season, files, use_cn, now)) {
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
        if (season.episodes.count() > 0) {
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
    resolved: ?api.Season,
    data: *cache.CacheData,
    summary: *link.Summary,
    missing: *MissingSummary,
) !void {
    var files = try scan.scanLocalFiles(io, alloc, cfg.base, wi.input_rel, wi.season_filter, wi.treat_unmarked_as_s1, wi.series_hint);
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
    const season = resolved orelse {
        try requireNoManualEpisodes(files.items);
        return link.writeFiles(io, alloc, cfg.anime, wi.output_rel, files.items, null, summary);
    };
    const folder = try util.sanitizeFilename(alloc, season.name);
    defer alloc.free(folder);

    // 同一份扫描结果按用途分组；特典目录中的 OP/ED/PV 只原名链接，不能占正片集号。
    var regular: std.ArrayList(scan.LocalFileInfo) = .empty;
    defer regular.deinit(alloc);
    var extras: std.ArrayList(scan.LocalFileInfo) = .empty;
    defer extras.deinit(alloc);
    const main_files = if (cfg.special_folders.len == 0) files.items else blk: {
        for (files.items) |file| {
            if (inSpecialFolder(file.rel_path, cfg.special_folders)) {
                try extras.append(alloc, file);
            } else try regular.append(alloc, file);
        }
        break :blk regular.items;
    };

    if (main_files.len > 0) {
        var buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "{d}", .{season.id});
        var info: ?cache.CachedSeasonInfo = null;
        if (try loadEpisodeList(io, alloc, cfg.use_cn, season.id, data.seasons.get(id), main_files, api.getEpisodes)) |eps| {
            var episodes = eps.list;
            defer api.deinitEpisodeList(alloc, &episodes);
            try cache.updateCache(alloc, &data.seasons, season, episodes, main_files, &util.default_video_exts, &util.default_subtitle_exts);
            const updated = data.seasons.getPtr(id).?;
            updated.fetched_at = eps.fetched_at;
            updated.use_cn = if (eps.fetched_at != null) cfg.use_cn else null;
            info = updated.*;
            try missing.record(alloc, updated.*);
        } else try requireNoManualEpisodes(main_files);
        // 先输出本条结果，避免下一条同 Bangumi ID 的映射覆盖本条。
        try link.writeFiles(io, alloc, cfg.anime, folder, main_files, info, summary);
    }
    if (extras.items.len > 0) try writeSpecials(io, alloc, cfg, season.id, folder, extras.items, summary);
}

fn inSpecialFolder(rel: []const u8, folders: []const []const u8) bool {
    const end = std.mem.findScalar(u8, rel, Dir.path.sep) orelse return false;
    for (folders) |name| if (pathEquals(rel[0..end], name)) return true;
    return false;
}

fn writeSpecials(io: std.Io, alloc: Allocator, cfg: config.AppConfig, id: i32, folder: []const u8, files: []scan.LocalFileInfo, summary: *link.Summary) !void {
    var candidates: std.ArrayList(scan.LocalFileInfo) = .empty;
    defer candidates.deinit(alloc);
    for (files) |file| {
        if (file.manual_episode != null or scan.isLikelySpecialEpisodeName(file.name_only)) try candidates.append(alloc, file);
    }
    var info: ?cache.CachedSeasonInfo = null;
    defer if (info) |*value| value.deinit(alloc);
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
    try link.writeFiles(io, alloc, cfg.anime, folder, files, info, summary);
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
    checked: usize = 0,
    incomplete: usize = 0,
    count: usize = 0,

    fn record(self: *MissingSummary, alloc: Allocator, info: cache.CachedSeasonInfo) !void {
        const numbers = try cache.missingEpisodes(alloc, info);
        defer alloc.free(numbers);
        self.checked += 1;
        if (numbers.len == 0) {
            log.print("  [正片] {s}：已匹配全部 {} 集视频\n", .{ info.bangumi_season_name, info.episodes.count() });
            return;
        }
        self.incomplete += 1;
        self.count += numbers.len;
        const ranges = try formatMissing(alloc, numbers);
        defer alloc.free(ranges);
        log.print("  [缺集] {s}：{} 集未匹配到视频（{s}）\n", .{ info.bangumi_season_name, numbers.len, ranges });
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

fn validateRuntimePaths(io: std.Io, alloc: Allocator, base: []const u8, anime: []const u8) !void {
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
fn resolveOutputPath(io: std.Io, alloc: Allocator, path: []const u8) ![]u8 {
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
    var list = (try loadEpisodeList(t.io, alloc, true, 99, cached, &.{}, offline.fetch)).?.list;
    defer api.deinitEpisodeList(alloc, &list);
    try t.expectEqualStrings("one", list.items[0].name);
    try t.expectEqualStrings("two", list.items[1].name);
    try t.expect((try loadEpisodeList(t.io, alloc, true, 99, null, &.{}, offline.fetch)) == null);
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
