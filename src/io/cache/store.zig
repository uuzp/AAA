const std = @import("std");

const model = @import("model.zig");

pub const CachedEpisodeInfo = model.CachedEpisodeInfo;
pub const CachedSeasonInfo = model.CachedSeasonInfo;
pub const WorkItemCacheEntry = model.WorkItemCacheEntry;
pub const CacheData = model.CacheData;
pub const YamlCache = model.YamlCache;

fn jsonValueAsString(v: std.json.Value) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn jsonValueAsI32(v: std.json.Value) ?i32 {
    return switch (v) {
        .integer => |i| @intCast(i),
        .float => |f| @intFromFloat(f),
        .number_string => |s| std.fmt.parseInt(i32, s, 10) catch null,
        else => null,
    };
}

fn jsonValueAsU32(v: std.json.Value) ?u32 {
    return switch (v) {
        .integer => |i| @intCast(i),
        .float => |f| @intFromFloat(f),
        .number_string => |s| std.fmt.parseInt(u32, s, 10) catch null,
        else => null,
    };
}

fn jsonValueAsF64(v: std.json.Value) ?f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn sortedStringKeys(comptime V: type, alloc: std.mem.Allocator, map: *const std.StringHashMap(V)) !std.ArrayList([]const u8) {
    var keys = std.ArrayList([]const u8).empty;
    errdefer keys.deinit(alloc);

    var it = map.iterator();
    while (it.next()) |entry| try keys.append(alloc, entry.key_ptr.*);

    std.sort.block([]const u8, keys.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return keys;
}

fn writeJsonCache(jw: *std.json.Stringify, cache: *CacheData) !void {
    try jw.beginObject();

    cache.version = model.current_cache_version;

    try jw.objectField("version");
    try jw.write(cache.version);
    try jw.objectField("source_root");
    try jw.write(cache.source_root);
    try jw.objectField("target_root");
    try jw.write(cache.target_root);

    try jw.objectField("work_items");
    try jw.beginObject();
    var wi_keys = try sortedStringKeys(WorkItemCacheEntry, std.heap.page_allocator, &cache.work_items);
    defer wi_keys.deinit(std.heap.page_allocator);
    for (wi_keys.items) |key| {
        const entry = cache.work_items.get(key) orelse continue;
        try jw.objectField(key);
        try jw.beginObject();
        try jw.objectField("source_rel");
        try jw.write(entry.source_rel);
        try jw.objectField("target_rel");
        try jw.write(entry.target_rel);
        try jw.objectField("search_term");
        try jw.write(entry.search_term);
        try jw.objectField("bangumi_season_id");
        try jw.write(entry.bangumi_season_id);
        try jw.objectField("bangumi_season_name");
        try jw.write(entry.bangumi_season_name);
        try jw.endObject();
    }
    try jw.endObject();

    try jw.objectField("seasons");
    try jw.beginObject();
    var season_keys = try sortedStringKeys(CachedSeasonInfo, std.heap.page_allocator, &cache.seasons);
    defer season_keys.deinit(std.heap.page_allocator);
    for (season_keys.items) |season_key| {
        const season = cache.seasons.get(season_key) orelse continue;
        try jw.objectField(season_key);
        try jw.beginObject();
        try jw.objectField("bangumi_season_id");
        try jw.write(season.bangumi_season_id);
        try jw.objectField("bangumi_season_name");
        try jw.write(season.bangumi_season_name);
        try jw.objectField("total_bangumi_episodes");
        try jw.write(season.total_bangumi_episodes);
        try jw.objectField("episodes");
        try jw.beginObject();

        var episode_keys = try sortedStringKeys(CachedEpisodeInfo, std.heap.page_allocator, &season.episodes);
        defer episode_keys.deinit(std.heap.page_allocator);
        for (episode_keys.items) |episode_key| {
            const episode = season.episodes.get(episode_key) orelse continue;
            try jw.objectField(episode_key);
            try jw.beginObject();
            try jw.objectField("bangumi_sort");
            try jw.write(episode.bangumi_sort);
            try jw.objectField("bangumi_name");
            try jw.write(episode.bangumi_name);
            try jw.objectField("video_src");
            if (episode.video_src) |v| try jw.write(v) else try jw.write(null);
            try jw.objectField("video_dst");
            if (episode.video_dst) |v| try jw.write(v) else try jw.write(null);
            try jw.objectField("subtitles");
            try jw.beginObject();

            var subtitle_keys = try sortedStringKeys([]const u8, std.heap.page_allocator, &episode.subtitles);
            defer subtitle_keys.deinit(std.heap.page_allocator);
            for (subtitle_keys.items) |subtitle_key| {
                const subtitle_val = episode.subtitles.get(subtitle_key) orelse continue;
                try jw.objectField(subtitle_key);
                try jw.write(subtitle_val);
            }

            try jw.endObject();
            try jw.endObject();
        }

        try jw.endObject();
        try jw.endObject();
    }
    try jw.endObject();

    try jw.endObject();
}

fn atomicReplaceFile(path: []const u8, data: []const u8) !void {
    const cwd = std.fs.cwd();
    if (std.fs.path.dirname(path)) |dirp| _ = cwd.makePath(dirp) catch {};

    const temp_path = try std.fmt.allocPrint(std.heap.page_allocator, "{s}.tmp", .{path});
    defer std.heap.page_allocator.free(temp_path);
    errdefer cwd.deleteFile(temp_path) catch {};

    var file = try cwd.createFile(temp_path, .{ .truncate = true });
    defer file.close();
    try file.writeAll(data);

    cwd.rename(temp_path, path) catch {
        cwd.deleteFile(path) catch {};
        try cwd.rename(temp_path, path);
    };
}

pub fn saveCache(path: []const u8, cache: *CacheData) !void {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.heap.page_allocator);

    var writer = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    defer writer.deinit();

    var jw = std.json.Stringify{ .writer = &writer.writer, .options = .{ .whitespace = .indent_2 } };
    try writeJsonCache(&jw, cache);

    const data = try writer.toOwnedSlice();
    defer std.heap.page_allocator.free(data);

    try atomicReplaceFile(path, data);
}

fn parseWorkItemsFromJson(alloc: std.mem.Allocator, cache: *CacheData, work_items_v: std.json.Value) !void {
    const work_items = switch (work_items_v) {
        .object => |o| o,
        else => return,
    };

    var it = work_items.iterator();
    while (it.next()) |entry| {
        const obj = switch (entry.value_ptr.*) {
            .object => |o| o,
            else => continue,
        };

        const key = try alloc.dupe(u8, entry.key_ptr.*);
        errdefer alloc.free(key);

        const item = WorkItemCacheEntry{
            .source_rel = try alloc.dupe(u8, jsonValueAsString(obj.get("source_rel") orelse .null) orelse ""),
            .target_rel = try alloc.dupe(u8, jsonValueAsString(obj.get("target_rel") orelse .null) orelse ""),
            .search_term = try alloc.dupe(u8, jsonValueAsString(obj.get("search_term") orelse .null) orelse ""),
            .bangumi_season_id = jsonValueAsI32(obj.get("bangumi_season_id") orelse .null) orelse 0,
            .bangumi_season_name = try alloc.dupe(u8, jsonValueAsString(obj.get("bangumi_season_name") orelse .null) orelse ""),
        };
        errdefer {
            var temp = item;
            temp.deinit(alloc);
        }

        try cache.work_items.put(key, item);
    }
}

fn parseSubtitlesFromJson(alloc: std.mem.Allocator, subtitles: *std.StringHashMap([]const u8), subtitles_v: std.json.Value) !void {
    const subtitle_obj = switch (subtitles_v) {
        .object => |o| o,
        else => return,
    };

    var it = subtitle_obj.iterator();
    while (it.next()) |entry| {
        const key = try alloc.dupe(u8, entry.key_ptr.*);
        errdefer alloc.free(key);
        const value = try alloc.dupe(u8, jsonValueAsString(entry.value_ptr.*) orelse "");
        errdefer alloc.free(value);
        try subtitles.put(key, value);
    }
}

fn parseSeasonsFromJson(alloc: std.mem.Allocator, cache: *CacheData, seasons_v: std.json.Value) !void {
    const seasons = switch (seasons_v) {
        .object => |o| o,
        else => return,
    };

    var season_it = seasons.iterator();
    while (season_it.next()) |season_entry| {
        const season_obj = switch (season_entry.value_ptr.*) {
            .object => |o| o,
            else => continue,
        };

        var season = CachedSeasonInfo{
            .bangumi_season_id = jsonValueAsI32(season_obj.get("bangumi_season_id") orelse .null) orelse 0,
            .bangumi_season_name = try alloc.dupe(u8, jsonValueAsString(season_obj.get("bangumi_season_name") orelse .null) orelse ""),
            .total_bangumi_episodes = jsonValueAsI32(season_obj.get("total_bangumi_episodes") orelse .null) orelse 0,
            .episodes = std.StringHashMap(CachedEpisodeInfo).init(alloc),
        };
        errdefer season.deinit(alloc);

        if (season_obj.get("episodes")) |episodes_v| {
            const episodes = switch (episodes_v) {
                .object => |o| o,
                else => continue,
            };
            var episode_it = episodes.iterator();
            while (episode_it.next()) |episode_entry| {
                const episode_obj = switch (episode_entry.value_ptr.*) {
                    .object => |o| o,
                    else => continue,
                };

                var episode = CachedEpisodeInfo{
                    .bangumi_sort = jsonValueAsF64(episode_obj.get("bangumi_sort") orelse .null) orelse 0,
                    .bangumi_name = try alloc.dupe(u8, jsonValueAsString(episode_obj.get("bangumi_name") orelse .null) orelse ""),
                    .video_src = null,
                    .video_dst = null,
                    .subtitles = std.StringHashMap([]const u8).init(alloc),
                };
                errdefer episode.deinit(alloc);

                if (episode_obj.get("video_src")) |video_src_v| {
                    if (video_src_v != .null) episode.video_src = try alloc.dupe(u8, jsonValueAsString(video_src_v) orelse "");
                }
                if (episode_obj.get("video_dst")) |video_dst_v| {
                    if (video_dst_v != .null) episode.video_dst = try alloc.dupe(u8, jsonValueAsString(video_dst_v) orelse "");
                }
                if (episode_obj.get("subtitles")) |subtitles_v| {
                    try parseSubtitlesFromJson(alloc, &episode.subtitles, subtitles_v);
                }

                const episode_key = try alloc.dupe(u8, episode_entry.key_ptr.*);
                errdefer alloc.free(episode_key);
                try season.episodes.put(episode_key, episode);
            }
        }

        const season_key = try alloc.dupe(u8, season_entry.key_ptr.*);
        errdefer alloc.free(season_key);
        try cache.seasons.put(season_key, season);
    }
}

fn parseJsonCache(alloc: std.mem.Allocator, data: []const u8) !CacheData {
    var cache = CacheData.init(alloc);
    errdefer cache.deinit(alloc);

    if (data.len == 0) return cache;

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidCacheFile,
    };

    if (root.get("version")) |version_v| {
        const version = jsonValueAsU32(version_v) orelse return error.InvalidCacheVersion;
        if (version > model.current_cache_version) return error.UnsupportedCacheVersion;
        cache.version = if (version == 0) model.current_cache_version else version;
    }
    if (root.get("source_root")) |src_v| {
        cache.source_root = try alloc.dupe(u8, jsonValueAsString(src_v) orelse "");
    }
    if (root.get("target_root")) |dst_v| {
        cache.target_root = try alloc.dupe(u8, jsonValueAsString(dst_v) orelse "");
    }
    if (root.get("work_items")) |work_items_v| try parseWorkItemsFromJson(alloc, &cache, work_items_v);
    if (root.get("seasons")) |seasons_v| try parseSeasonsFromJson(alloc, &cache, seasons_v);

    return cache;
}

fn legacyYamlPathFor(path: []const u8) ?[]u8 {
    if (!std.mem.endsWith(u8, path, ".json")) return null;
    const prefix = path[0 .. path.len - ".json".len];
    return std.fmt.allocPrint(std.heap.page_allocator, "{s}.yaml", .{prefix}) catch null;
}

pub fn loadCache(alloc: std.mem.Allocator, path: []const u8) !CacheData {
    const file = std.fs.cwd().openFile(path, .{}) catch |err| {
        if (err != error.FileNotFound) return err;

        const legacy_path_opt = legacyYamlPathFor(path);
        defer if (legacy_path_opt) |legacy_path| std.heap.page_allocator.free(legacy_path);
        if (legacy_path_opt) |legacy_path| {
            return loadLegacyYamlCache(alloc, legacy_path) catch |legacy_err| {
                if (legacy_err == error.FileNotFound) return CacheData.init(alloc);
                return legacy_err;
            };
        }
        return CacheData.init(alloc);
    };
    defer file.close();

    const data = try file.readToEndAlloc(alloc, 1 << 22);
    defer alloc.free(data);

    return try parseJsonCache(alloc, data);
}

pub fn saveYamlCache(path: []const u8, cache: *YamlCache) !void {
    try saveCache(path, cache);
}

pub fn loadYamlCache(alloc: std.mem.Allocator, path: []const u8) !YamlCache {
    return try loadCache(alloc, path);
}

const yaml = struct {
    /// 生成 YAML 双引号字符串（对反斜杠、引号和换行做转义）。
    fn quoted(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
        var out = std.ArrayList(u8).empty;
        defer out.deinit(alloc);

        try out.append(alloc, '"');
        for (s) |c| {
            switch (c) {
                '\\' => try out.appendSlice(alloc, "\\\\"),
                '"' => try out.appendSlice(alloc, "\\\""),
                '\n' => try out.appendSlice(alloc, "\\n"),
                '\r' => try out.appendSlice(alloc, "\\r"),
                '\t' => try out.appendSlice(alloc, "\\t"),
                else => try out.append(alloc, c),
            }
        }
        try out.append(alloc, '"');
        return out.toOwnedSlice(alloc);
    }

    /// 解析 YAML 双引号字符串（支持常见转义）。
    fn unquote(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
        if (s.len < 2 or s[0] != '"' or s[s.len - 1] != '"') {
            return try alloc.dupe(u8, std.mem.trim(u8, s, &std.ascii.whitespace));
        }

        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(alloc);

        var i: usize = 1;
        while (i + 1 < s.len) : (i += 1) {
            const c = s[i];
            if (c != '\\') {
                try out.append(alloc, c);
                continue;
            }
            if (i + 1 >= s.len - 1) break;
            const n = s[i + 1];
            switch (n) {
                'n' => try out.append(alloc, '\n'),
                'r' => try out.append(alloc, '\r'),
                't' => try out.append(alloc, '\t'),
                '\\' => try out.append(alloc, '\\'),
                '"' => try out.append(alloc, '"'),
                else => try out.append(alloc, n),
            }
            i += 1;
        }

        return out.toOwnedSlice(alloc);
    }

    /// 写入 n 个空格缩进。
    fn indent(writer: anytype, n: usize) !void {
        var i: usize = 0;
        while (i < n) : (i += 1) try writer.writeByte(' ');
    }
};

/// 旧版 YAML cache 写入实现。
///
/// 仅保留作兼容参考；当前主路径已经迁移到 JSON。
fn saveLegacyYamlCache(path: []const u8, cache: *YamlCache) !void {
    var file = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();

    var buf: [4096]u8 = undefined;
    var w = file.writer(&buf);
    const wr = &w.interface;

    const src_q = try yaml.quoted(std.heap.page_allocator, cache.source_root);
    defer std.heap.page_allocator.free(src_q);
    const dst_q = try yaml.quoted(std.heap.page_allocator, cache.target_root);
    defer std.heap.page_allocator.free(dst_q);

    // 写回时固定输出当前版本，确保 cache.yaml 可自描述、可迁移。
    cache.version = model.current_cache_version;
    try wr.print("version: {d}\n", .{cache.version});
    try wr.print("source_root: {s}\n", .{src_q});
    try wr.print("target_root: {s}\n", .{dst_q});

    const lessStr = struct {
        /// 按字典序对字符串 key 排序（用于让 YAML 输出稳定、便于 diff）。
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    };

    try wr.print("work_items:\n", .{});
    var wi_keys: std.ArrayList([]const u8) = .empty;
    defer wi_keys.deinit(std.heap.page_allocator);
    var wi_it0 = cache.work_items.iterator();
    while (wi_it0.next()) |e| try wi_keys.append(std.heap.page_allocator, e.key_ptr.*);
    std.sort.block([]const u8, wi_keys.items, {}, lessStr.less);
    for (wi_keys.items) |k| {
        const entry = cache.work_items.get(k) orelse continue;
        const key_q = try yaml.quoted(std.heap.page_allocator, k);
        defer std.heap.page_allocator.free(key_q);
        try yaml.indent(wr, 2);
        try wr.print("{s}:\n", .{key_q});

        const srel_q = try yaml.quoted(std.heap.page_allocator, entry.source_rel);
        defer std.heap.page_allocator.free(srel_q);
        const trel_q = try yaml.quoted(std.heap.page_allocator, entry.target_rel);
        defer std.heap.page_allocator.free(trel_q);
        const term_q = try yaml.quoted(std.heap.page_allocator, entry.search_term);
        defer std.heap.page_allocator.free(term_q);
        const sname_q = try yaml.quoted(std.heap.page_allocator, entry.bangumi_season_name);
        defer std.heap.page_allocator.free(sname_q);

        try yaml.indent(wr, 4);
        try wr.print("source_rel: {s}\n", .{srel_q});
        try yaml.indent(wr, 4);
        try wr.print("target_rel: {s}\n", .{trel_q});
        try yaml.indent(wr, 4);
        try wr.print("search_term: {s}\n", .{term_q});
        try yaml.indent(wr, 4);
        try wr.print("bangumi_season_id: {d}\n", .{entry.bangumi_season_id});
        try yaml.indent(wr, 4);
        try wr.print("bangumi_season_name: {s}\n", .{sname_q});
    }

    try wr.print("seasons:\n", .{});
    var s_keys: std.ArrayList([]const u8) = .empty;
    defer s_keys.deinit(std.heap.page_allocator);
    var s_it0 = cache.seasons.iterator();
    while (s_it0.next()) |e| try s_keys.append(std.heap.page_allocator, e.key_ptr.*);
    std.sort.block([]const u8, s_keys.items, {}, lessStr.less);
    for (s_keys.items) |k| {
        const s = cache.seasons.get(k) orelse continue;
        const kq = try yaml.quoted(std.heap.page_allocator, k);
        defer std.heap.page_allocator.free(kq);
        try yaml.indent(wr, 2);
        try wr.print("{s}:\n", .{kq});

        const name_q = try yaml.quoted(std.heap.page_allocator, s.bangumi_season_name);
        defer std.heap.page_allocator.free(name_q);

        try yaml.indent(wr, 4);
        try wr.print("bangumi_season_id: {d}\n", .{s.bangumi_season_id});
        try yaml.indent(wr, 4);
        try wr.print("bangumi_season_name: {s}\n", .{name_q});
        try yaml.indent(wr, 4);
        try wr.print("total_bangumi_episodes: {d}\n", .{s.total_bangumi_episodes});

        try yaml.indent(wr, 4);
        try wr.print("episodes:\n", .{});

        var ep_keys: std.ArrayList([]const u8) = .empty;
        defer ep_keys.deinit(std.heap.page_allocator);
        var ep_it0 = s.episodes.iterator();
        while (ep_it0.next()) |e| try ep_keys.append(std.heap.page_allocator, e.key_ptr.*);
        std.sort.block([]const u8, ep_keys.items, {}, lessStr.less);

        for (ep_keys.items) |ek| {
            const ep = s.episodes.get(ek) orelse continue;
            const ekq = try yaml.quoted(std.heap.page_allocator, ek);
            defer std.heap.page_allocator.free(ekq);
            try yaml.indent(wr, 6);
            try wr.print("{s}:\n", .{ekq});

            const epname_q = try yaml.quoted(std.heap.page_allocator, ep.bangumi_name);
            defer std.heap.page_allocator.free(epname_q);
            try yaml.indent(wr, 8);
            try wr.print("bangumi_sort: {d}\n", .{ep.bangumi_sort});
            try yaml.indent(wr, 8);
            try wr.print("bangumi_name: {s}\n", .{epname_q});

            if (ep.video_src) |v| {
                const vq = try yaml.quoted(std.heap.page_allocator, v);
                defer std.heap.page_allocator.free(vq);
                try yaml.indent(wr, 8);
                try wr.print("video_src: {s}\n", .{vq});
            }
            if (ep.video_dst) |v| {
                const vq = try yaml.quoted(std.heap.page_allocator, v);
                defer std.heap.page_allocator.free(vq);
                try yaml.indent(wr, 8);
                try wr.print("video_dst: {s}\n", .{vq});
            }

            try yaml.indent(wr, 8);
            try wr.print("subtitles:\n", .{});

            var sub_keys: std.ArrayList([]const u8) = .empty;
            defer sub_keys.deinit(std.heap.page_allocator);
            var sub_it = ep.subtitles.iterator();
            while (sub_it.next()) |e| try sub_keys.append(std.heap.page_allocator, e.key_ptr.*);
            std.sort.block([]const u8, sub_keys.items, {}, lessStr.less);
            for (sub_keys.items) |sk| {
                const v = ep.subtitles.get(sk) orelse continue;
                const skq = try yaml.quoted(std.heap.page_allocator, sk);
                defer std.heap.page_allocator.free(skq);
                const vq = try yaml.quoted(std.heap.page_allocator, v);
                defer std.heap.page_allocator.free(vq);
                try yaml.indent(wr, 10);
                try wr.print("{s}: {s}\n", .{ skq, vq });
            }
        }
    }

    try wr.flush();
}

/// 从 path 读取并解析旧版 YAML cache。
///
/// - 文件不存在时返回空 cache（不报错）
/// - 返回的所有字符串与集合均使用 alloc 分配，需调用 `YamlCache.deinit`
fn loadLegacyYamlCache(alloc: std.mem.Allocator, path: []const u8) !YamlCache {
    var cache = YamlCache.init(alloc);
    errdefer cache.deinit(alloc);

    const file = std.fs.cwd().openFile(path, .{}) catch |err| {
        if (err == error.FileNotFound) return cache;
        return err;
    };
    defer file.close();

    const data = try file.readToEndAlloc(alloc, 1 << 22);
    defer alloc.free(data);
    if (data.len == 0) return cache;

    var mode: enum { root, work_items, seasons, season_entry, episode_entry, subtitles } = .root;
    var current_wi_key: ?[]u8 = null;
    var current_season_key: ?[]u8 = null;
    var current_ep_key: ?[]u8 = null;

    var current_season: ?CachedSeasonInfo = null;
    var current_episode: ?CachedEpisodeInfo = null;

    const commitEpisode = struct {
        /// 提交一集到当前 season；失败则负责释放 key/entry，避免泄漏。
        fn run(alloc_: std.mem.Allocator, season: *CachedSeasonInfo, ep_key: []u8, ep: *CachedEpisodeInfo) void {
            season.episodes.put(ep_key, ep.*) catch {
                alloc_.free(ep_key);
                ep.deinit(alloc_);
            };
        }
    };
    const commitSeason = struct {
        /// 提交一季到 seasons map；失败则负责释放 key/entry，避免泄漏。
        fn run(alloc_: std.mem.Allocator, seasons: *std.StringHashMap(CachedSeasonInfo), skey: []u8, s: *CachedSeasonInfo) void {
            seasons.put(skey, s.*) catch {
                alloc_.free(skey);
                s.deinit(alloc_);
            };
        }
    };

    // work_items 的 key 只用于“定位 map 条目”，并不作为 map 的 owned key；解析完成后必须释放。
    defer if (current_wi_key) |k| alloc.free(k);

    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw_line| {
        const line0 = std.mem.trimRight(u8, raw_line, "\r");
        const line = std.mem.trim(u8, line0, &std.ascii.whitespace);
        if (line.len == 0) continue;
        if (line[0] == '#') continue;

        const indent = line0.len - std.mem.trimLeft(u8, line0, &std.ascii.whitespace).len;

        if (indent == 0) {
            if (current_episode) |*ep| {
                if (current_ep_key) |k| {
                    if (current_season) |*s| commitEpisode.run(alloc, s, k, ep);
                }
                current_episode = null;
                current_ep_key = null;
            }
            if (current_season) |*s| {
                if (current_season_key) |k| commitSeason.run(alloc, &cache.seasons, k, s);
                current_season = null;
                current_season_key = null;
            }
            mode = .root;

            if (std.mem.eql(u8, line, "work_items:")) {
                mode = .work_items;
                continue;
            }
            if (std.mem.eql(u8, line, "seasons:")) {
                mode = .seasons;
                continue;
            }
            if (std.mem.startsWith(u8, line, "source_root:")) {
                const v = std.mem.trim(u8, line["source_root:".len..], &std.ascii.whitespace);
                cache.source_root = try yaml.unquote(alloc, v);
                continue;
            }
            if (std.mem.startsWith(u8, line, "target_root:")) {
                const v = std.mem.trim(u8, line["target_root:".len..], &std.ascii.whitespace);
                cache.target_root = try yaml.unquote(alloc, v);
                continue;
            }
            if (std.mem.startsWith(u8, line, "version:")) {
                const v = std.mem.trim(u8, line["version:".len..], &std.ascii.whitespace);
                const parsed = std.fmt.parseInt(u32, v, 10) catch return error.InvalidCacheVersion;
                if (parsed > model.current_cache_version) return error.UnsupportedCacheVersion;
                cache.version = if (parsed == 0) model.current_cache_version else parsed;
                continue;
            }
            continue;
        }

        if (mode == .work_items) {
            if (indent == 2 and std.mem.endsWith(u8, line, ":")) {
                if (current_wi_key) |k| {
                    alloc.free(k);
                    current_wi_key = null;
                }
                const key_txt = std.mem.trim(u8, line[0 .. line.len - 1], &std.ascii.whitespace);
                current_wi_key = try yaml.unquote(alloc, key_txt);

                const key_owned = try alloc.dupe(u8, current_wi_key.?);
                const empty = WorkItemCacheEntry{
                    .source_rel = try alloc.dupe(u8, ""),
                    .target_rel = try alloc.dupe(u8, ""),
                    .search_term = try alloc.dupe(u8, ""),
                    .bangumi_season_id = 0,
                    .bangumi_season_name = try alloc.dupe(u8, ""),
                };

                if (cache.work_items.getPtr(key_owned)) |old| {
                    old.deinit(alloc);
                    alloc.free(key_owned);
                    old.* = empty;
                } else {
                    cache.work_items.put(key_owned, empty) catch {
                        alloc.free(key_owned);
                        var tmp = empty;
                        tmp.deinit(alloc);
                    };
                }
                continue;
            }
            if (indent == 4 and current_wi_key != null) {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const k = std.mem.trim(u8, line[0..colon], &std.ascii.whitespace);
                const v_raw = std.mem.trim(u8, line[colon + 1 ..], &std.ascii.whitespace);
                const wi = cache.work_items.getPtr(current_wi_key.?) orelse continue;
                if (std.mem.eql(u8, k, "source_rel")) {
                    alloc.free(wi.source_rel);
                    wi.source_rel = try yaml.unquote(alloc, v_raw);
                } else if (std.mem.eql(u8, k, "target_rel")) {
                    alloc.free(wi.target_rel);
                    wi.target_rel = try yaml.unquote(alloc, v_raw);
                } else if (std.mem.eql(u8, k, "search_term")) {
                    alloc.free(wi.search_term);
                    wi.search_term = try yaml.unquote(alloc, v_raw);
                } else if (std.mem.eql(u8, k, "bangumi_season_id")) {
                    wi.bangumi_season_id = std.fmt.parseInt(i32, v_raw, 10) catch wi.bangumi_season_id;
                } else if (std.mem.eql(u8, k, "bangumi_season_name")) {
                    alloc.free(wi.bangumi_season_name);
                    wi.bangumi_season_name = try yaml.unquote(alloc, v_raw);
                }
                continue;
            }
        }

        if (mode == .seasons or mode == .season_entry or mode == .episode_entry or mode == .subtitles) {
            if (indent == 2 and std.mem.endsWith(u8, line, ":")) {
                if (current_episode) |*ep| {
                    if (current_ep_key) |k| {
                        if (current_season) |*s| commitEpisode.run(alloc, s, k, ep);
                    }
                    current_episode = null;
                    current_ep_key = null;
                }
                if (current_season) |*s| {
                    if (current_season_key) |k| commitSeason.run(alloc, &cache.seasons, k, s);
                    current_season = null;
                    current_season_key = null;
                }

                const season_key_txt = std.mem.trim(u8, line[0 .. line.len - 1], &std.ascii.whitespace);
                const season_key = try yaml.unquote(alloc, season_key_txt);
                current_season_key = season_key;
                current_season = CachedSeasonInfo{
                    .bangumi_season_id = 0,
                    .bangumi_season_name = try alloc.dupe(u8, ""),
                    .total_bangumi_episodes = 0,
                    .episodes = std.StringHashMap(CachedEpisodeInfo).init(alloc),
                };
                mode = .season_entry;
                continue;
            }

            if (mode == .season_entry and indent == 4 and current_season != null) {
                if (std.mem.eql(u8, line, "episodes:")) {
                    mode = .episode_entry;
                    continue;
                }
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const k = std.mem.trim(u8, line[0..colon], &std.ascii.whitespace);
                const v_raw = std.mem.trim(u8, line[colon + 1 ..], &std.ascii.whitespace);
                var s = &current_season.?;
                if (std.mem.eql(u8, k, "bangumi_season_id")) {
                    s.bangumi_season_id = std.fmt.parseInt(i32, v_raw, 10) catch s.bangumi_season_id;
                } else if (std.mem.eql(u8, k, "bangumi_season_name")) {
                    alloc.free(s.bangumi_season_name);
                    s.bangumi_season_name = try yaml.unquote(alloc, v_raw);
                } else if (std.mem.eql(u8, k, "total_bangumi_episodes")) {
                    s.total_bangumi_episodes = std.fmt.parseInt(i32, v_raw, 10) catch s.total_bangumi_episodes;
                }
                continue;
            }

            if (mode == .episode_entry and indent == 6 and std.mem.endsWith(u8, line, ":")) {
                if (current_episode) |*ep| {
                    if (current_ep_key) |k| {
                        if (current_season) |*s| commitEpisode.run(alloc, s, k, ep);
                    }
                    current_episode = null;
                    current_ep_key = null;
                }
                const ep_key_txt = std.mem.trim(u8, line[0 .. line.len - 1], &std.ascii.whitespace);
                current_ep_key = try yaml.unquote(alloc, ep_key_txt);
                current_episode = CachedEpisodeInfo{
                    .bangumi_sort = 0,
                    .bangumi_name = try alloc.dupe(u8, ""),
                    .video_src = null,
                    .video_dst = null,
                    .subtitles = std.StringHashMap([]const u8).init(alloc),
                };
                mode = .episode_entry;
                continue;
            }

            if (current_episode != null and indent == 8) {
                if (std.mem.eql(u8, line, "subtitles:")) {
                    mode = .subtitles;
                    continue;
                }
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const k = std.mem.trim(u8, line[0..colon], &std.ascii.whitespace);
                const v_raw = std.mem.trim(u8, line[colon + 1 ..], &std.ascii.whitespace);
                var ep = &current_episode.?;
                if (std.mem.eql(u8, k, "bangumi_sort")) {
                    ep.bangumi_sort = std.fmt.parseFloat(f64, v_raw) catch ep.bangumi_sort;
                } else if (std.mem.eql(u8, k, "bangumi_name")) {
                    alloc.free(ep.bangumi_name);
                    ep.bangumi_name = try yaml.unquote(alloc, v_raw);
                } else if (std.mem.eql(u8, k, "video_src")) {
                    if (ep.video_src) |p| alloc.free(p);
                    ep.video_src = try yaml.unquote(alloc, v_raw);
                } else if (std.mem.eql(u8, k, "video_dst")) {
                    if (ep.video_dst) |p| alloc.free(p);
                    ep.video_dst = try yaml.unquote(alloc, v_raw);
                }
                continue;
            }

            if (mode == .subtitles and current_episode != null and indent == 10) {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const k_raw = std.mem.trim(u8, line[0..colon], &std.ascii.whitespace);
                const v_raw = std.mem.trim(u8, line[colon + 1 ..], &std.ascii.whitespace);
                const k = try yaml.unquote(alloc, k_raw);
                const v = try yaml.unquote(alloc, v_raw);
                current_episode.?.subtitles.put(k, v) catch {
                    alloc.free(k);
                    alloc.free(v);
                };
                continue;
            }
        }
    }

    if (current_episode) |*ep| {
        if (current_ep_key) |k| {
            if (current_season) |*s| commitEpisode.run(alloc, s, k, ep);
        }
        current_episode = null;
        current_ep_key = null;
    }
    if (current_season) |*s| {
        if (current_season_key) |k| commitSeason.run(alloc, &cache.seasons, k, s);
        current_season = null;
        current_season_key = null;
    }

    return cache;
}
