//! One web preview owns its display data and its exact, uncommitted filesystem plan.
const std = @import("std");
const cache = @import("../io/cache.zig");
const link = @import("../io/link.zig");
const scan = @import("../io/scan.zig");
const resolver = @import("resolver.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Review = @This();

pub const File = struct {
    index: usize,
    src: []const u8,
    dest: []const u8,
    status: @FieldType(link.Entry, "status"),
    episode: ?f64,
    special: bool,
};
pub const Episode = struct {
    number: f64,
    title: []const u8,
    special: bool,
    fn less(_: void, a: Episode, b: Episode) bool {
        if (a.special != b.special) return !a.special;
        return a.number < b.number;
    }
};
pub const Item = struct {
    key: []const u8,
    input: []const u8,
    search: []const u8,
    subject_id: ?i32,
    title: []const u8,
    platform: []const u8,
    source: []const u8,
    episodes: []const Episode,
    files: []const File,
    missing: []const f64 = &.{},
};

arena: std.heap.ArenaAllocator,
items: std.ArrayList(Item) = .empty,
output: link.Summary = .{ .defer_writes = true, .collect = true },
data: ?cache.CacheData = null,
cache_path: []const u8 = "",
cache_snapshot: ?cache.store.Snapshot = null,
base: []const u8,
anime: []const u8,
offline: bool,
use_cn: bool,
token: [32]u8,

pub fn init(io: std.Io, gpa: Allocator, base: []const u8, anime: []const u8, offline: bool, use_cn: bool) !Review {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var random: [16]u8 = undefined;
    io.random(&random);
    const src = try arena.allocator().dupe(u8, base);
    const dst = try arena.allocator().dupe(u8, anime);
    return .{ .arena = arena, .base = src, .anime = dst, .offline = offline, .use_cn = use_cn, .token = std.fmt.bytesToHex(random, .lower) };
}

pub fn deinit(self: *Review, gpa: Allocator) void {
    if (self.data) |*data| data.deinit(gpa);
    self.output.deinit(gpa);
    self.arena.deinit();
}

fn portable(a: Allocator, name: []const u8) ![]const u8 {
    const path = try a.dupe(u8, name);
    if (Dir.path.sep != '/') std.mem.replaceScalar(u8, path, Dir.path.sep, '/');
    return path;
}

fn relative(root: []const u8, path: []const u8) ![]const u8 {
    if (root.len >= path.len or !std.mem.startsWith(u8, path, root)) return error.InvalidOutputPath;
    const tail = path[root.len..];
    if (Dir.path.isSep(tail[0])) return tail[1..];
    if (root.len != 0 and Dir.path.isSep(root[root.len - 1])) return tail;
    return error.InvalidOutputPath;
}

pub fn capture(self: *Review, wi: scan.WorkItem, result: resolver.ResolveResult, first: usize, regular: ?cache.CachedSeasonInfo, special: ?cache.CachedSeasonInfo, special_folders: []const []const u8) !void {
    const a = self.arena.allocator();
    const input = try Dir.path.join(a, &.{ self.base, wi.input_rel });
    var episodes: std.ArrayList(Episode) = .empty;
    var mapping: std.StringHashMapUnmanaged(usize) = .empty;
    defer mapping.deinit(a);
    for ([_]?cache.CachedSeasonInfo{ regular, special }, 0..) |info, index| {
        const season = info orelse continue;
        var it = season.episodes.valueIterator();
        while (it.next()) |ep| {
            if (ep.video_src) |src| try mapping.put(a, src, episodes.items.len);
            var subs = ep.subtitles.keyIterator();
            while (subs.next()) |src| try mapping.put(a, src.*, episodes.items.len);
            try episodes.append(a, .{ .number = ep.bangumi_sort, .title = try a.dupe(u8, ep.bangumi_name), .special = index == 1 });
        }
    }
    const entries = self.output.entries.items[first..];
    const files = try a.alloc(File, entries.len);
    for (entries, files, first..) |entry, *file, i| {
        const rel = try relative(input, entry.src);
        const ep = if (mapping.get(rel)) |slot| episodes.items[slot] else null;
        file.* = .{
            .index = i,
            .src = try portable(a, rel),
            .dest = try portable(a, try relative(self.anime, entry.dest)),
            .status = entry.status,
            .episode = if (ep) |match| match.number else null,
            .special = if (ep) |match| match.special else scan.inSpecialFolder(rel, special_folders),
        };
    }
    std.mem.sort(Episode, episodes.items, {}, Episode.less);
    const season = result.season;
    try self.items.append(a, .{
        .key = try portable(a, wi.key),
        .input = try portable(a, wi.input_rel),
        .search = try a.dupe(u8, wi.search_term),
        .subject_id = if (season) |s| s.id else null,
        .title = try a.dupe(u8, if (season) |s| s.name else if (wi.search_term.len > 0) wi.search_term else wi.key),
        .platform = try a.dupe(u8, if (season) |s| s.platform else ""),
        .source = if (result.source) |src| @tagName(src) else "unresolved",
        .episodes = episodes.items,
        .files = files,
    });
}
