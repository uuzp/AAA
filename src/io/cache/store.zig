const std = @import("std");

const model = @import("model.zig");

pub const CachedEpisodeInfo = model.CachedEpisodeInfo;
pub const CachedSeasonInfo = model.CachedSeasonInfo;
pub const WorkItemCacheEntry = model.WorkItemCacheEntry;
pub const CacheData = model.CacheData;
pub const YamlCache = model.YamlCache;

fn sortedStringKeys(comptime V: type, alloc: std.mem.Allocator, map: *const std.StringHashMap(V)) !std.ArrayList([]const u8) {
    var keys = try std.ArrayList([]const u8).initCapacity(alloc, map.count());
    errdefer keys.deinit(alloc);

    var it = map.iterator();
    while (it.next()) |entry| keys.appendAssumeCapacity(entry.key_ptr.*);

    std.sort.block([]const u8, keys.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return keys;
}

fn writeJsonCache(jw: *std.json.Stringify, cache: *const CacheData) !void {
    const alloc = cache.seasons.allocator;
    try jw.beginObject();
    try jw.objectField("version");
    try jw.write(model.current_cache_version);
    try jw.objectField("source_root");
    try jw.write(cache.source_root);
    try jw.objectField("target_root");
    try jw.write(cache.target_root);

    try jw.objectField("work_items");
    try jw.beginObject();
    var wi_keys = try sortedStringKeys(WorkItemCacheEntry, alloc, &cache.work_items);
    defer wi_keys.deinit(alloc);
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
        try jw.objectField("use_cn");
        try jw.write(entry.use_cn);
        try jw.objectField("bangumi_season_id");
        try jw.write(entry.bangumi_season_id);
        try jw.objectField("bangumi_season_name");
        try jw.write(entry.bangumi_season_name);
        try jw.endObject();
    }
    try jw.endObject();

    try jw.objectField("seasons");
    try jw.beginObject();
    var season_keys = try sortedStringKeys(CachedSeasonInfo, alloc, &cache.seasons);
    defer season_keys.deinit(alloc);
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
        try jw.objectField("fetched_at");
        try jw.write(season.fetched_at);
        try jw.objectField("use_cn");
        try jw.write(season.use_cn);
        try jw.objectField("episodes");
        try jw.beginObject();

        var episode_keys = try sortedStringKeys(CachedEpisodeInfo, alloc, &season.episodes);
        defer episode_keys.deinit(alloc);
        for (episode_keys.items) |episode_key| {
            const episode = season.episodes.get(episode_key) orelse continue;
            try jw.objectField(episode_key);
            try jw.beginObject();
            try jw.objectField("bangumi_sort");
            try jw.write(episode.bangumi_sort);
            if (episode.bangumi_ep) |ep| {
                try jw.objectField("bangumi_ep");
                try jw.write(ep);
            }
            try jw.objectField("bangumi_name");
            try jw.write(episode.bangumi_name);
            try jw.objectField("video_src");
            if (episode.video_src) |v| try jw.write(v) else try jw.write(null);
            try jw.objectField("video_dst");
            if (episode.video_dst) |v| try jw.write(v) else try jw.write(null);
            try jw.objectField("subtitles");
            try jw.beginObject();

            var subtitle_keys = try sortedStringKeys([]const u8, alloc, &episode.subtitles);
            defer subtitle_keys.deinit(alloc);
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

/// Reuse an edited web preview without fetching the same subjects again or writing a cache file.
pub fn clone(alloc: std.mem.Allocator, data: *const CacheData) !CacheData {
    var writer = std.Io.Writer.Allocating.init(alloc);
    defer writer.deinit();
    var jw: std.json.Stringify = .{ .writer = &writer.writer };
    try writeJsonCache(&jw, data);
    return parseJsonCache(alloc, writer.written());
}

/// Detect a newer CLI or console run while a scan or review was in progress.
/// Even a missing file is a meaningful snapshot on the first run.
pub const Snapshot = struct {
    const Stamp = struct {
        inode: std.Io.File.INode,
        size: u64,
        modified: std.Io.Timestamp,
        changed: std.Io.Timestamp,
    };
    json: ?Stamp,
    legacy: ?Stamp,

    fn stamp(io: std.Io, path: []const u8) !?Stamp {
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
            if (err == error.FileNotFound) return null;
            return err;
        };
        return .{ .inode = st.inode, .size = st.size, .modified = st.mtime, .changed = st.ctime };
    }

    pub fn capture(io: std.Io, path: []const u8) !Snapshot {
        const json = try stamp(io, path);
        if (json != null or !std.mem.endsWith(u8, path, ".json")) return .{ .json = json, .legacy = null };
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const yaml_path = try std.fmt.bufPrint(&buf, "{s}.yaml", .{path[0 .. path.len - 5]});
        return .{ .json = null, .legacy = try stamp(io, yaml_path) };
    }
};

pub fn saveCache(io: std.Io, path: []const u8, cache: *CacheData) !void {
    return saveIfCurrent(io, path, cache, null);
}

/// 先写同目录临时文件，完整落盘后再核对缓存是否仍为扫描时的版本。
pub fn saveIfCurrent(io: std.Io, path: []const u8, cache: *CacheData, expected: ?Snapshot) !void {
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer atomic.deinit(io);
    var buffer: [16 * 1024]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    var jw = std.json.Stringify{ .writer = &writer.interface, .options = .{ .whitespace = .indent_2 } };
    try writeJsonCache(&jw, cache);
    try writer.interface.flush();
    try atomic.file.sync(io);
    if (expected) |snapshot| {
        if (!std.meta.eql(snapshot, try Snapshot.capture(io, path))) return error.CacheChanged;
    }
    try atomic.replace(io);
    cache.version = model.current_cache_version;
}

const JsonEpisode = struct {
    bangumi_sort: f64,
    bangumi_ep: ?i32 = null,
    bangumi_name: []const u8,
    video_src: ?[]const u8 = null,
    video_dst: ?[]const u8 = null,
    subtitles: std.json.ArrayHashMap([]const u8) = .{},
};

const JsonSeason = struct {
    bangumi_season_id: i32,
    bangumi_season_name: []const u8,
    total_bangumi_episodes: i32,
    fetched_at: ?i64 = null,
    use_cn: ?bool = null,
    episodes: std.json.ArrayHashMap(JsonEpisode),
};

const JsonCache = struct {
    version: u32 = model.current_cache_version,
    source_root: []const u8 = "",
    target_root: []const u8 = "",
    work_items: ?std.json.ArrayHashMap(WorkItemCacheEntry) = null,
    seasons: ?std.json.ArrayHashMap(JsonSeason) = null,
};

fn parseJsonCache(alloc: std.mem.Allocator, data: []const u8) !CacheData {
    if (data.len == 0) return error.InvalidCacheFile;
    const parsed = try std.json.parseFromSlice(JsonCache, alloc, data, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const root = parsed.value;
    if (root.version > model.current_cache_version) return error.UnsupportedCacheVersion;
    const work_items = root.work_items orelse return error.InvalidCacheFile;
    const seasons = root.seasons orelse return error.InvalidCacheFile;

    var cache = CacheData.init(alloc);
    errdefer cache.deinit(alloc);
    if (root.version != 0) cache.version = root.version;
    cache.source_root = try alloc.dupe(u8, root.source_root);
    cache.target_root = try alloc.dupe(u8, root.target_root);

    try cache.work_items.ensureTotalCapacity(@intCast(work_items.map.count()));
    var wi_it = work_items.map.iterator();
    while (wi_it.next()) |entry| {
        const value = entry.value_ptr.*;
        const key = try alloc.dupe(u8, entry.key_ptr.*);
        errdefer alloc.free(key);
        const source = try alloc.dupe(u8, value.source_rel);
        errdefer alloc.free(source);
        const target = try alloc.dupe(u8, value.target_rel);
        errdefer alloc.free(target);
        const term = try alloc.dupe(u8, value.search_term);
        errdefer alloc.free(term);
        cache.work_items.putAssumeCapacityNoClobber(key, .{
            .source_rel = source,
            .target_rel = target,
            .search_term = term,
            .use_cn = value.use_cn,
            .bangumi_season_id = value.bangumi_season_id,
            .bangumi_season_name = try alloc.dupe(u8, value.bangumi_season_name),
        });
    }

    try cache.seasons.ensureTotalCapacity(@intCast(seasons.map.count()));
    var season_it = seasons.map.iterator();
    while (season_it.next()) |entry| {
        const value = entry.value_ptr.*;
        var season = CachedSeasonInfo{
            .bangumi_season_id = value.bangumi_season_id,
            .bangumi_season_name = try alloc.dupe(u8, value.bangumi_season_name),
            .total_bangumi_episodes = value.total_bangumi_episodes,
            .fetched_at = value.fetched_at,
            .use_cn = value.use_cn,
            .episodes = std.StringHashMap(CachedEpisodeInfo).init(alloc),
        };
        errdefer season.deinit(alloc);
        try season.episodes.ensureTotalCapacity(@intCast(value.episodes.map.count()));
        var episode_it = value.episodes.map.iterator();
        while (episode_it.next()) |ep_entry| {
            const ep = ep_entry.value_ptr.*;
            if (!std.math.isFinite(ep.bangumi_sort)) return error.InvalidCacheFile;
            var episode = CachedEpisodeInfo{
                .bangumi_sort = ep.bangumi_sort,
                .bangumi_ep = ep.bangumi_ep,
                .bangumi_name = try alloc.dupe(u8, ep.bangumi_name),
                .video_src = null,
                .video_dst = null,
                .subtitles = std.StringHashMap([]const u8).init(alloc),
            };
            errdefer episode.deinit(alloc);
            if (ep.video_src) |src| episode.video_src = try alloc.dupe(u8, src);
            if (ep.video_dst) |dst| episode.video_dst = try alloc.dupe(u8, dst);

            try episode.subtitles.ensureTotalCapacity(@intCast(ep.subtitles.map.count()));
            var sub_it = ep.subtitles.map.iterator();
            while (sub_it.next()) |sub| {
                const key = try alloc.dupe(u8, sub.key_ptr.*);
                errdefer alloc.free(key);
                episode.subtitles.putAssumeCapacityNoClobber(key, try alloc.dupe(u8, sub.value_ptr.*));
            }
            season.episodes.putAssumeCapacityNoClobber(try alloc.dupe(u8, ep_entry.key_ptr.*), episode);
        }
        cache.seasons.putAssumeCapacityNoClobber(try alloc.dupe(u8, entry.key_ptr.*), season);
    }
    return cache;
}

// 大型媒体库的缓存可能超出旧的 4 MiB 限制；读失败时绝不回退到空缓存。
const cache_limit: std.Io.Limit = .limited(128 * 1024 * 1024);

pub fn loadCache(io: std.Io, alloc: std.mem.Allocator, path: []const u8) !CacheData {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, cache_limit) catch |err| {
        if (err != error.FileNotFound) return err;
        if (!std.mem.endsWith(u8, path, ".json")) return CacheData.init(alloc);
        const legacy_path = try std.fmt.allocPrint(alloc, "{s}.yaml", .{path[0 .. path.len - ".json".len]});
        defer alloc.free(legacy_path);
        return loadLegacyYamlCache(io, alloc, legacy_path);
    };
    defer alloc.free(data);
    return parseJsonCache(alloc, data);
}

pub const saveYamlCache = saveCache;
pub const loadYamlCache = loadCache;

const yaml = struct {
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

    fn setString(alloc: std.mem.Allocator, dest: *[]const u8, raw: []const u8) !void {
        const value = try unquote(alloc, raw);
        alloc.free(dest.*);
        dest.* = value;
    }

    /// 键可能含有冒号（例如分季键 “Show::S2”）。缩进、引号遵循旧写入器的格式。
    fn beginEntry(comptime T: type, alloc: std.mem.Allocator, map: *std.StringHashMap(T), line: []const u8, initial: T) !*T {
        if (!std.mem.endsWith(u8, line, ":")) return error.InvalidCacheFile;
        const key = try unquote(alloc, std.mem.trim(u8, line[0 .. line.len - 1], &std.ascii.whitespace));
        errdefer alloc.free(key);
        const result = try map.getOrPut(key);
        if (result.found_existing) return error.InvalidCacheFile;
        result.value_ptr.* = initial;
        return result.value_ptr;
    }
};

/// 只在 JSON 不存在时导入旧版 AAA 写出的 YAML。
fn loadLegacyYamlCache(io: std.Io, alloc: std.mem.Allocator, path: []const u8) !YamlCache {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, cache_limit) catch |err| {
        if (err == error.FileNotFound) return YamlCache.init(alloc);
        return err;
    };
    defer alloc.free(data);

    var cache = YamlCache.init(alloc);
    errdefer cache.deinit(alloc);
    var mode: enum { root, work_items, seasons, episodes, subtitles } = .root;
    var wi: ?*WorkItemCacheEntry = null;
    var season: ?*CachedSeasonInfo = null;
    var episode: ?*CachedEpisodeInfo = null;
    var found_section = false;

    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, &std.ascii.whitespace);
        if (line.len == 0 or line[0] == '#') continue;
        const indent = raw_line.len - std.mem.trimStart(u8, raw_line, &std.ascii.whitespace).len;
        if (indent == 2 and mode == .work_items) {
            wi = try yaml.beginEntry(WorkItemCacheEntry, alloc, &cache.work_items, line, .{
                .source_rel = "",
                .target_rel = "",
                .search_term = "",
                .bangumi_season_id = 0,
                .bangumi_season_name = "",
            });
            continue;
        }
        if (indent == 2 and mode != .root) {
            season = try yaml.beginEntry(CachedSeasonInfo, alloc, &cache.seasons, line, .{
                .bangumi_season_id = 0,
                .bangumi_season_name = "",
                .total_bangumi_episodes = 0,
                .episodes = std.StringHashMap(CachedEpisodeInfo).init(alloc),
            });
            mode = .seasons;
            episode = null;
            continue;
        }
        if (indent == 6 and (mode == .episodes or mode == .subtitles)) {
            episode = try yaml.beginEntry(CachedEpisodeInfo, alloc, &season.?.episodes, line, .{
                .bangumi_sort = 0,
                .bangumi_name = "",
                .video_src = null,
                .video_dst = null,
                .subtitles = std.StringHashMap([]const u8).init(alloc),
            });
            mode = .episodes;
            continue;
        }

        const colon = std.mem.findScalar(u8, line, ':') orelse return error.InvalidCacheFile;
        const key = std.mem.trim(u8, line[0..colon], &std.ascii.whitespace);
        const value = std.mem.trim(u8, line[colon + 1 ..], &std.ascii.whitespace);
        if (indent == 0) {
            mode = .root;
            wi = null;
            season = null;
            episode = null;
            if (std.mem.eql(u8, key, "work_items")) {
                mode = .work_items;
                found_section = true;
            } else if (std.mem.eql(u8, key, "seasons")) {
                mode = .seasons;
                found_section = true;
            } else if (std.mem.eql(u8, key, "source_root")) {
                try yaml.setString(alloc, &cache.source_root, value);
            } else if (std.mem.eql(u8, key, "target_root")) {
                try yaml.setString(alloc, &cache.target_root, value);
            } else if (std.mem.eql(u8, key, "version")) {
                const parsed = std.fmt.parseInt(u32, value, 10) catch return error.InvalidCacheVersion;
                if (parsed > model.current_cache_version) return error.UnsupportedCacheVersion;
                cache.version = if (parsed == 0) model.current_cache_version else parsed;
            }
        } else if (indent == 4 and wi != null) {
            const item = wi.?;
            if (std.mem.eql(u8, key, "source_rel")) {
                try yaml.setString(alloc, &item.source_rel, value);
            } else if (std.mem.eql(u8, key, "target_rel")) {
                try yaml.setString(alloc, &item.target_rel, value);
            } else if (std.mem.eql(u8, key, "search_term")) {
                try yaml.setString(alloc, &item.search_term, value);
            } else if (std.mem.eql(u8, key, "bangumi_season_id")) {
                item.bangumi_season_id = try std.fmt.parseInt(i32, value, 10);
            } else if (std.mem.eql(u8, key, "bangumi_season_name")) {
                try yaml.setString(alloc, &item.bangumi_season_name, value);
            }
        } else if (indent == 4 and season != null) {
            const s = season.?;
            if (std.mem.eql(u8, key, "episodes")) {
                mode = .episodes;
            } else if (std.mem.eql(u8, key, "bangumi_season_id")) {
                s.bangumi_season_id = try std.fmt.parseInt(i32, value, 10);
            } else if (std.mem.eql(u8, key, "bangumi_season_name")) {
                try yaml.setString(alloc, &s.bangumi_season_name, value);
            } else if (std.mem.eql(u8, key, "total_bangumi_episodes")) {
                s.total_bangumi_episodes = try std.fmt.parseInt(i32, value, 10);
            }
        } else if (indent == 8 and episode != null) {
            const ep = episode.?;
            if (std.mem.eql(u8, key, "subtitles")) {
                mode = .subtitles;
            } else if (std.mem.eql(u8, key, "bangumi_sort")) {
                ep.bangumi_sort = try std.fmt.parseFloat(f64, value);
                if (!std.math.isFinite(ep.bangumi_sort)) return error.InvalidCacheFile;
            } else if (std.mem.eql(u8, key, "bangumi_name")) {
                try yaml.setString(alloc, &ep.bangumi_name, value);
            } else if (std.mem.eql(u8, key, "video_src")) {
                if (ep.video_src != null) return error.InvalidCacheFile;
                ep.video_src = try yaml.unquote(alloc, value);
            } else if (std.mem.eql(u8, key, "video_dst")) {
                if (ep.video_dst != null) return error.InvalidCacheFile;
                ep.video_dst = try yaml.unquote(alloc, value);
            }
        } else if (indent == 10 and mode == .subtitles and episode != null) {
            const k = try yaml.unquote(alloc, key);
            errdefer alloc.free(k);
            const v = try yaml.unquote(alloc, value);
            errdefer alloc.free(v);
            if (episode.?.subtitles.contains(k)) return error.InvalidCacheFile;
            try episode.?.subtitles.put(k, v);
        } else return error.InvalidCacheFile;
    }
    if (!found_section) return error.InvalidCacheFile;
    return cache;
}

test "cache imports all legacy episodes then atomically replaces JSON" {
    const t = std.testing;
    const io = t.io;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(path);
    const json_path = try std.Io.Dir.path.join(alloc, &.{ path, "cache.json" });
    defer alloc.free(json_path);

    var empty = try loadCache(io, alloc, json_path);
    defer empty.deinit(alloc);
    try t.expectEqual(0, empty.seasons.count());

    try tmp.dir.writeFile(io, .{ .sub_path = "cache.yaml", .data =
        \\version: 1
        \\source_root: "D:\\input"
        \\work_items:
        \\  "Show::S2":
        \\    source_rel: "Show"
        \\    bangumi_season_id: 42
        \\seasons:
        \\  "42":
        \\    bangumi_season_id: 42
        \\    bangumi_season_name: "测试"
        \\    total_bangumi_episodes: 2
        \\    episodes:
        \\      "E1":
        \\        bangumi_sort: 1
        \\        bangumi_name: "第一话"
        \\        video_src: "01.mkv"
        \\        video_dst: "E1.mkv"
        \\        subtitles:
        \\          "01.ass": "E1.ass"
        \\      "E2":
        \\        bangumi_sort: 2
        \\        bangumi_name: "第二话"
        \\        subtitles:
    });
    var failing = std.testing.FailingAllocator.init(alloc, .{});
    var loaded = try loadCache(io, failing.allocator(), json_path);
    defer loaded.deinit(failing.allocator());
    try t.expectEqual(1, loaded.version);
    try saveCache(io, json_path, &empty);
    failing.fail_index = failing.alloc_index;
    try t.expectError(error.OutOfMemory, saveCache(io, json_path, &loaded));
    try t.expectEqual(1, loaded.version);
    var preserved = try loadCache(io, alloc, json_path);
    defer preserved.deinit(alloc);
    try t.expectEqual(0, preserved.seasons.count());
    failing.fail_index = std.math.maxInt(usize);
    try saveCache(io, json_path, &loaded);
    var reloaded = try loadCache(io, alloc, json_path);
    defer reloaded.deinit(alloc);
    try t.expectEqual(model.current_cache_version, reloaded.version);
    try t.expectEqualStrings("D:\\input", reloaded.source_root);
    try t.expectEqualStrings("Show", reloaded.work_items.get("Show::S2").?.source_rel);
    const episodes = reloaded.seasons.get("42").?.episodes;
    try t.expectEqual(2, episodes.count());
    try t.expectEqualStrings("E1.ass", episodes.get("E1").?.subtitles.get("01.ass").?);
    try t.expectEqualStrings("第二话", episodes.get("E2").?.bangumi_name);
    try tmp.dir.writeFile(io, .{ .sub_path = "cache.json", .data = "" });
    try t.expectError(error.InvalidCacheFile, loadCache(io, alloc, json_path));
}

test "cache save preserves new files and changes made during review" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const path = try std.Io.Dir.path.join(t.allocator, &.{ dir, "cache.json" });
    defer t.allocator.free(path);
    var data = CacheData.init(t.allocator);
    defer data.deinit(t.allocator);
    const initial = try Snapshot.capture(t.io, path);
    try saveIfCurrent(t.io, path, &data, initial);
    try t.expectError(error.CacheChanged, saveIfCurrent(t.io, path, &data, initial));
    const before = try Snapshot.capture(t.io, path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cache.json", .data = "newer" });
    try t.expectError(error.CacheChanged, saveIfCurrent(t.io, path, &data, before));
    const actual = try tmp.dir.readFileAlloc(t.io, "cache.json", t.allocator, .limited(256));
    defer t.allocator.free(actual);
    try t.expectEqualStrings("newer", actual);
}

test "bad cache versions and invalid maps do not become empty caches" {
    const t = std.testing;
    try t.expectError(error.UnsupportedCacheVersion, parseJsonCache(t.allocator, "{\"version\":3}"));
    try t.expectError(error.InvalidCacheFile, parseJsonCache(t.allocator, "{}"));
    try t.expectError(error.InvalidCacheFile, parseJsonCache(t.allocator, "{\"work_items\":{},\"seasons\":null}"));
    try t.expectError(error.UnexpectedToken, parseJsonCache(t.allocator, "{\"work_items\":[],\"seasons\":{}}"));
}
