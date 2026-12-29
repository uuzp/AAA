const std = @import("std");
const scan = @import("scan.zig");
const log = @import("log.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

const JsonRule = struct {
    subject_id: ?i32 = null,
    episodes: std.json.ArrayHashMap(f64) = .{},
};

const Rule = struct {
    subject_id: ?i32,
    episodes: std.StringHashMapUnmanaged(f64) = .empty,
};

/// 只将规则键与已扫描的相对路径比较，不用 JSON 里的路径打开文件。
pub const Overrides = struct {
    storage: std.heap.ArenaAllocator.State = .init,
    rules: std.StringHashMapUnmanaged(Rule) = .empty,

    pub fn deinit(self: *Overrides, alloc: Allocator) void {
        self.storage.promote(alloc).deinit();
        self.* = .{};
    }

    pub fn subject(self: Overrides, key: []const u8) ?i32 {
        const rule = self.rules.get(key) orelse return null;
        return rule.subject_id;
    }

    pub fn validateItems(self: Overrides, alloc: Allocator, items: []const scan.WorkItem) !void {
        if (self.rules.count() == 0) return;
        // 整库模板通常每部都有规则，避免为每个键重复线性查找。
        var available = std.StringHashMap(void).init(alloc);
        defer available.deinit();
        for (items) |item| {
            if (!self.rules.contains(item.key)) continue;
            if ((try available.getOrPut(item.key)).found_existing) {
                log.err("多个处理单元共用同一纠错键: {s}\n", .{item.key});
                return error.AmbiguousOverrideItem;
            }
        }
        var keys = self.rules.keyIterator();
        while (keys.next()) |key| {
            if (!available.contains(key.*)) {
                log.err("纠错条目不存在，请核对预览中的条目键: {s}\n", .{key.*});
                return error.UnknownOverrideItem;
            }
        }
    }

    pub fn apply(self: Overrides, key: []const u8, files: []scan.LocalFileInfo) !void {
        const rule = self.rules.get(key) orelse return;
        if (rule.episodes.count() == 0) return;
        var hits: usize = 0;
        for (files) |*file| {
            const n = rule.episodes.get(file.rel_path) orelse continue;
            file.manual_episode = n;
            hits += 1;
            log.print("  [手动] {s} -> 第 {d} 集\n", .{ file.rel_path, n });
        }
        if (hits == rule.episodes.count()) return;
        var paths = rule.episodes.keyIterator();
        while (paths.next()) |path| {
            for (files) |file| {
                if (std.mem.eql(u8, file.rel_path, path.*)) break;
            } else log.err("纠错文件不存在或不属于此季: {s} / {s}\n", .{ key, path.* });
        }
        return error.UnknownOverrideFile;
    }
};

/// 统一 JSON 中的正斜杠和 Windows 原生分隔符，拒绝含糊的路径。
fn keyPath(alloc: Allocator, key: []const u8) ![]const u8 {
    if (Dir.path.isAbsolute(key) or std.mem.findScalar(u8, key, 0) != null) return error.InvalidOverridePath;
    const result = try alloc.dupe(u8, key);
    if (Dir.path.sep == '\\') std.mem.replaceScalar(u8, result, '/', '\\');
    var parts = std.mem.splitScalar(u8, result, Dir.path.sep);
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidOverridePath;
    }
    return result;
}

pub fn parse(alloc: Allocator, bytes: []const u8) !Overrides {
    const json = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
    const parsed = try std.json.parseFromSlice(std.json.ArrayHashMap(JsonRule), alloc, json, .{});
    defer parsed.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    var result: Overrides = .{};
    var entries = parsed.value.map.iterator();
    while (entries.next()) |entry| {
        const key = try keyPath(a, entry.key_ptr.*);
        const input = entry.value_ptr;
        if (input.subject_id) |id| {
            if (id <= 0) return error.InvalidSubjectId;
        } else if (input.episodes.map.count() == 0) return error.EmptyOverride;
        var rule: Rule = .{ .subject_id = input.subject_id };
        var episodes = input.episodes.map.iterator();
        while (episodes.next()) |ep| {
            const number = ep.value_ptr.*;
            if (!std.math.isFinite(number) or number < 0 or number >= 0x1p31) return error.InvalidEpisodeNumber;
            const path = try keyPath(a, ep.key_ptr.*);
            if (rule.episodes.contains(path)) return error.DuplicateOverride;
            try rule.episodes.put(a, path, number);
        }
        if (result.rules.contains(key)) return error.DuplicateOverride;
        try result.rules.put(a, key, rule);
    }
    result.storage = arena.state;
    return result;
}

pub fn load(io: std.Io, alloc: Allocator, path: []const u8) !Overrides {
    const bytes = try Dir.cwd().readFileAlloc(io, path, alloc, .limited(4 * 1024 * 1024));
    defer alloc.free(bytes);
    return parse(alloc, bytes);
}

test "manual subject and episode corrections use exact, relative source paths" {
    const t = std.testing;
    var rules = try parse(t.allocator,
        \\{"Show/S02":{"subject_id":42,"episodes":{"subs/ep.ass":2.5}}}
    );
    defer rules.deinit(t.allocator);
    const key = "Show" ++ Dir.path.sep_str ++ "S02";
    try t.expectEqual(42, rules.subject(key));
    try t.expectEqual(null, rules.subject("Other"));
    try t.expectError(error.UnknownOverrideItem, rules.validateItems(t.allocator, &.{}));
    try t.expectError(error.UnknownOverrideFile, rules.apply(key, &.{}));
    var files = [_]scan.LocalFileInfo{.{ .rel_path = "subs" ++ Dir.path.sep_str ++ "ep.ass", .ext = ".ass", .name_only = "ep", .full_path = "" }};
    try rules.apply(key, &files);
    try t.expectEqual(2.5, files[0].manual_episode);
    try t.expectError(error.InvalidOverridePath, parse(t.allocator,
        \\{"Show":{"episodes":{"../ep.ass":1}}}
    ));
    try t.expectError(error.InvalidSubjectId, parse(t.allocator,
        \\{"Show":{"subject_id":0}}
    ));
    try t.expectError(error.InvalidEpisodeNumber, parse(t.allocator,
        \\{"Show":{"episodes":{"bad.mkv":-1}}}
    ));
}
