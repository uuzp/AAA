const std = @import("std");
const cache = @import("cache.zig");

/// 借用本次匹配结果中的字符串。只用目标文件名，目录始终由实际扫描结果决定。
pub const Names = std.StringHashMap([]const u8);

pub fn buildNames(alloc: std.mem.Allocator, info: ?cache.CachedSeasonInfo) !Names {
    var names = Names.init(alloc);
    errdefer names.deinit();
    const season = info orelse return names;
    var episodes = season.episodes.valueIterator();
    while (episodes.next()) |ep| {
        if (ep.video_src) |src| {
            if (ep.video_dst) |dst| try names.put(src, std.Io.Dir.path.basename(dst));
        }
        var subtitles = ep.subtitles.iterator();
        while (subtitles.next()) |sub| {
            try names.put(sub.key_ptr.*, std.Io.Dir.path.basename(sub.value_ptr.*));
        }
    }
    return names;
}
