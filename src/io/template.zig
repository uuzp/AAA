const std = @import("std");
const overrides = @import("overrides.zig");
const model = @import("cache/model.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

// 与 overrides.load 的读取上限一致；达到上限也会被拒绝。
const read_limit = 4 * 1024 * 1024;

const KeyOrder = struct {
    keys: []const []const u8,

    pub fn lessThan(self: KeyOrder, i: usize, j: usize) bool {
        return std.mem.lessThan(u8, self.keys[i], self.keys[j]);
    }
};

fn copyPath(alloc: Allocator, path: []const u8) ![]u8 {
    if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidOverridePath;
    const owned = try alloc.dupe(u8, path);
    if (Dir.path.sep != '/') std.mem.replaceScalar(u8, owned, Dir.path.sep, '/');
    return owned;
}

const Rule = struct {
    subject_id: ?i32,
    episodes: std.json.ArrayHashMap(f64) = .{},

    fn addFile(self: *Rule, alloc: Allocator, key: []const u8, number: f64) !void {
        if (!std.math.isFinite(number) or number < 0 or number >= 0x1p31) return error.InvalidEpisodeNumber;
        if (self.episodes.map.contains(key)) return error.DuplicateOverride;
        try self.episodes.map.put(alloc, key, number);
    }

    fn addSeason(self: *Rule, alloc: Allocator, season: model.CachedSeasonInfo) !void {
        var episodes = season.episodes.valueIterator();
        while (episodes.next()) |ep| {
            if (ep.video_src) |src| try self.addFile(alloc, try copyPath(alloc, src), ep.bangumi_sort);
            var subtitles = ep.subtitles.iterator();
            if (ep.subtitles.count() <= 1) {
                if (subtitles.next()) |sub| try self.addFile(alloc, try copyPath(alloc, sub.key_ptr.*), ep.bangumi_sort);
                continue;
            }
            // 自动匹配可有同目标字幕，但全部转成手动规则后会冲突。每个目标仅保留
            // 正斜杠源路径字典序最小者，大小写规则与 matcher 的手动字幕检查一致。
            var selected: std.StringHashMapUnmanaged([]const u8) = .empty;
            while (subtitles.next()) |sub| {
                const src = try copyPath(alloc, sub.key_ptr.*);
                const dst = try copyPath(alloc, sub.value_ptr.*);
                if (@import("builtin").os.tag == .windows) {
                    for (dst) |*c| c.* = std.ascii.toLower(c.*);
                }
                const winner = try selected.getOrPut(alloc, dst);
                if (!winner.found_existing or std.mem.lessThan(u8, src, winner.value_ptr.*)) winner.value_ptr.* = src;
            }
            var winners = selected.valueIterator();
            while (winners.next()) |src| try self.addFile(alloc, src.*, ep.bangumi_sort);
        }
    }
};

/// 按处理单元保存本轮匹配快照。同一 Bangumi ID 可被多个目录复用，不能在最后从季缓存反查。
pub const Template = struct {
    storage: std.heap.ArenaAllocator.State = .init,
    rules: std.json.ArrayHashMap(Rule) = .{},

    pub fn deinit(self: *Template, alloc: Allocator) void {
        self.storage.promote(alloc).deinit();
        self.* = .{};
    }

    pub fn record(
        self: *Template,
        alloc: Allocator,
        item_key: []const u8,
        subject_id: ?i32,
        regular: ?model.CachedSeasonInfo,
        specials: ?model.CachedSeasonInfo,
    ) !void {
        if (subject_id) |id| if (id <= 0) return error.InvalidSubjectId;
        var arena = self.storage.promote(alloc);
        defer self.storage = arena.state;
        const a = arena.allocator();
        var rule: Rule = .{ .subject_id = subject_id };
        if (regular) |season| try rule.addSeason(a, season);
        if (specials) |season| try rule.addSeason(a, season);
        if (subject_id == null and rule.episodes.map.count() == 0) return;
        const key = try copyPath(a, item_key);
        if (self.rules.map.contains(key)) return error.DuplicateOverride;
        rule.episodes.map.sort(KeyOrder{ .keys = rule.episodes.map.keys() });
        try self.rules.map.put(a, key, rule);
    }

    pub fn save(self: *Template, io: std.Io, alloc: Allocator, path: []const u8) !void {
        self.rules.map.sort(KeyOrder{ .keys = self.rules.map.keys() });
        const buffer = try alloc.alloc(u8, read_limit - 1);
        defer alloc.free(buffer);
        var writer = std.Io.Writer.fixed(buffer);
        std.json.Stringify.value(self.rules, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &writer) catch return error.StreamTooLong;
        writer.writeByte('\n') catch return error.StreamTooLong;
        const json = writer.buffered();

        // 用实际导入器校验完整结果；任何校验失败都不会创建目标文件。
        var checked = try overrides.parse(alloc, json);
        checked.deinit(alloc);
        var atomic = try Dir.cwd().createFileAtomic(io, path, .{ .make_path = false, .replace = false });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, json);
        try atomic.file.sync(io);
        // link 在提交瞬间保证目标不存在；不能用「先检查、再覆盖式 rename」。
        try atomic.link(io);
    }
};

fn fixture(alloc: Allocator, video: []const u8, subtitle: []const u8, number: f64) !model.CachedSeasonInfo {
    var info: model.CachedSeasonInfo = .{
        .bangumi_season_id = 42,
        .bangumi_season_name = "测试",
        .total_bangumi_episodes = 2,
        .episodes = std.StringHashMap(model.CachedEpisodeInfo).init(alloc),
    };
    var ep: model.CachedEpisodeInfo = .{
        .bangumi_sort = number,
        .bangumi_name = "开场",
        .video_src = try alloc.dupe(u8, video),
        .video_dst = "renamed.mkv",
        .subtitles = std.StringHashMap([]const u8).init(alloc),
    };
    try ep.subtitles.put(try alloc.dupe(u8, subtitle), "renamed.ass");
    try info.episodes.put("matched", ep);
    try info.episodes.put("missing", .{
        .bangumi_sort = 3,
        .bangumi_name = "空缺",
        .video_src = null,
        .video_dst = null,
        .subtitles = std.StringHashMap([]const u8).init(alloc),
    });
    return info;
}

test "export template owns its inputs, sorts source paths, and round trips through overrides.load" {
    const t = std.testing;
    const alloc = t.allocator;
    const key = "Anime" ++ Dir.path.sep_str ++ "S02";
    const extra = "SP" ++ Dir.path.sep_str;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(root);
    const path = try Dir.path.join(alloc, &.{ root, "rules.json" });
    defer alloc.free(path);

    var tpl: Template = .{};
    defer tpl.deinit(alloc);
    try tpl.record(alloc, "Zulu", 42, null, null);
    try tpl.record(alloc, "unresolved", null, null, null);
    {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const a = scratch.allocator();
        const regular = try fixture(a, "正片.mkv", "正片.ass", 2.5);
        const specials = try fixture(a, extra ++ "clip.mkv", extra ++ "clip.ass", 1);
        try tpl.record(alloc, try a.dupe(u8, key), 42, regular, specials);
    }
    try tpl.save(t.io, alloc, path);
    const bytes = try tmp.dir.readFileAlloc(t.io, "rules.json", alloc, .limited(read_limit));
    defer alloc.free(bytes);
    try t.expectEqualStrings(
        \\{
        \\  "Anime/S02": {
        \\    "subject_id": 42,
        \\    "episodes": {
        \\      "SP/clip.ass": 1,
        \\      "SP/clip.mkv": 1,
        \\      "正片.ass": 2.5,
        \\      "正片.mkv": 2.5
        \\    }
        \\  },
        \\  "Zulu": {
        \\    "subject_id": 42,
        \\    "episodes": {}
        \\  }
        \\}
        \\
    , bytes);

    var rules = try overrides.load(t.io, alloc, path);
    defer rules.deinit(alloc);
    try t.expectEqual(42, rules.subject(key));
    const paths = [_][]const u8{ "正片.mkv", "正片.ass", extra ++ "clip.mkv", extra ++ "clip.ass", "unmatched.mkv" };
    var files: [paths.len]@import("scan.zig").LocalFileInfo = undefined;
    for (&files, paths) |*file, src| {
        file.* = .{ .rel_path = src, .name_only = "", .ext = Dir.path.extension(src), .full_path = "" };
    }
    try rules.apply(key, &files);
    try t.expectEqual(2.5, files[0].manual_episode);
    try t.expectEqual(2.5, files[1].manual_episode);
    try t.expectEqual(1, files[2].manual_episode);
    try t.expectEqual(1, files[3].manual_episode);
    try t.expectEqual(null, files[4].manual_episode);
}

test "export template never replaces an existing file or creates a parent directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const path = try Dir.path.join(t.allocator, &.{ root, "rules.json" });
    defer t.allocator.free(path);
    const missing = try Dir.path.join(t.allocator, &.{ root, "missing", "rules.json" });
    defer t.allocator.free(missing);
    var tpl: Template = .{};
    defer tpl.deinit(t.allocator);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "rules.json", .data = "keep" });
    try t.expectError(error.PathAlreadyExists, tpl.save(t.io, t.allocator, path));
    const bytes = try tmp.dir.readFileAlloc(t.io, "rules.json", t.allocator, .limited(32));
    defer t.allocator.free(bytes);
    try t.expectEqualStrings("keep", bytes);
    try t.expectError(error.FileNotFound, tpl.save(t.io, t.allocator, missing));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "missing", .{}));
}

test "export template rejects invalid or oversized rules before publishing" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(root);
    const path = try Dir.path.join(alloc, &.{ root, "bad.json" });
    defer alloc.free(path);
    var tpl: Template = .{};
    defer tpl.deinit(alloc);
    try t.expectError(error.InvalidSubjectId, tpl.record(alloc, "Show", -1, null, null));
    try tpl.record(alloc, "../out", 42, null, null);
    try t.expectError(error.InvalidOverridePath, tpl.save(t.io, alloc, path));
    const oversized = try alloc.alloc(u8, read_limit / 6 + 1);
    defer alloc.free(oversized);
    @memset(oversized, 1); // 每个控制字符编码为六字节的 JSON 转义。
    try tpl.record(alloc, oversized, 1, null, null);
    try t.expectError(error.StreamTooLong, tpl.save(t.io, alloc, path));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "bad.json", .{}));
}

test "export template includes only the first subtitle per destination when replayed" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(root);
    const path = try Dir.path.join(alloc, &.{ root, "subs.json" });
    defer alloc.free(path);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var regular = try fixture(arena.allocator(), "main.mkv", "zz.ass", 1);
    const subs = &regular.episodes.getPtr("matched").?.subtitles;
    try subs.put("aa.ass", if (@import("builtin").os.tag == .windows) "RENAMED.ASS" else "renamed.ass");
    try subs.put("bb.ass", "renamed.ass");
    try subs.put("en.ass", "renamed.en.ass");
    var tpl: Template = .{};
    defer tpl.deinit(alloc);
    try tpl.record(alloc, "Show", null, regular, null);
    try tpl.save(t.io, alloc, path);
    var rules = try overrides.load(t.io, alloc, path);
    defer rules.deinit(alloc);
    const paths = [_][]const u8{ "zz.ass", "aa.ass", "bb.ass", "en.ass", "main.mkv" };
    var files: [paths.len]@import("scan.zig").LocalFileInfo = undefined;
    for (&files, paths) |*file, src| {
        file.* = .{ .rel_path = src, .name_only = "", .ext = Dir.path.extension(src), .full_path = "" };
    }
    try rules.apply("Show", &files);
    try t.expectEqual(null, files[0].manual_episode);
    try t.expectEqual(1, files[1].manual_episode);
    try t.expectEqual(null, files[2].manual_episode);
    try t.expectEqual(1, files[3].manual_episode);
    try t.expectEqual(1, files[4].manual_episode);
}
