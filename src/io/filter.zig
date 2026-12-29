const std = @import("std");
const regex = @import("regex.zig");
const title = @import("title.zig");

/// filter 模块：负责“文本解析/命名推断/规则应用”。
///
/// 主要职责：
/// - 从目录名/文件名中解析季号、集号等信息
/// - 从复杂文件夹名中提取用于 Bangumi 搜索的番剧关键词
/// - 应用用户自定义规则（类正则/正则），对关键词做清洗
// 大小写无关的字符串判断统一放在 io/util.zig。

pub const collectSeasons = title.collectSeasons;
pub const detectSeasonNumber = title.detectSeasonNumber;
pub const parseSeasonFromDirName = title.parseSeasonFromDirName;
pub const extractAnimeName = title.extractAnimeName;
pub const seasonBase = title.seasonBase;

/// 用于判断“文件夹看起来是 S1，但 API 名称可能是续作”的情况。
///
/// 这个判定属于“从命名/文本解析推断”的职责，因此放在 filter 模块。
pub fn needVerifySeason(folder_key: []const u8, api_name: []const u8) bool {
    if (detectSeasonNumber(folder_key) != 1) return false;
    if (detectSeasonNumber(api_name)) |sn| return sn > 1;
    // 只把独立的续作标记视为疑点，避免 Show、2024 等触发额外 LLM 请求。
    var tokens = std.mem.tokenizeAny(u8, api_name, " ._-()[]");
    while (tokens.next()) |token| {
        if (std.ascii.eqlIgnoreCase(token, "W") or std.ascii.eqlIgnoreCase(token, "II") or std.mem.eql(u8, token, "2")) return true;
    }
    return false;
}

/// 一个宽松的名称匹配，用于“解析/校验”场景。
pub fn namesRoughlyMatch(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    return (std.ascii.findIgnoreCase(a, b) != null) or (std.ascii.findIgnoreCase(b, a) != null);
}

/// 从文件名中提取集号（非常简化的实现）。
///
/// 当前策略：找到 1~4 位连续数字就认为是集号。
/// 注意：可能会误判年份/分辨率等数字，这里更适合“粗筛”。
pub fn extractEpisodeNumber(filename: []const u8) ?i32 {
    // 简单实现：查找连续的数字
    var i: usize = 0;
    while (i < filename.len) : (i += 1) {
        if (std.ascii.isDigit(filename[i])) {
            var num_end = i;
            while (num_end < filename.len and std.ascii.isDigit(filename[num_end])) {
                num_end += 1;
            }
            const num_str = filename[i..num_end];
            if (num_str.len > 0 and num_str.len <= 4) {
                return std.fmt.parseInt(i32, num_str, 10) catch null;
            }
            i = num_end;
        }
    }
    return null;
}

/// 与搜索词共用相同的发布标签清洗规则。
pub const cleanAnimeName = extractAnimeName;

/// 应用自定义规则（从 config 读取）。
///
/// 规则语义：
/// - 优先按正则做“全局替换为空”
/// - 若正则编译失败，则回退到“忽略大小写的字面量删除”
pub fn applyCustomRules(alloc: std.mem.Allocator, name: []const u8, rules: []const []const u8) ![]const u8 {
    var result = try alloc.dupe(u8, name);
    errdefer alloc.free(result);

    for (rules) |rule_raw| {
        const rule_trimmed = std.mem.trim(u8, rule_raw, &std.ascii.whitespace);
        if (rule_trimmed.len == 0) continue;

        // 正则：全局替换为空
        var re = regex.Regex.init(alloc, rule_trimmed) catch |err| {
            if (err == error.OutOfMemory) return err;
            // 正则编译失败时，回退到字面量删除（忽略大小写）
            const fallback = try removeAllIgnoreCase(alloc, result, rule_trimmed);
            alloc.free(result);
            result = fallback;
            continue;
        };
        defer re.deinit(alloc);

        const replaced = try re.replaceAll(alloc, result, "");
        alloc.free(result);
        result = replaced;
    }

    const trimmed = std.mem.trim(u8, result, &std.ascii.whitespace);
    if (trimmed.len == result.len) return result;
    const out = try alloc.dupe(u8, trimmed);
    alloc.free(result);
    return out;
}

/// 从 input 中删除所有 needle（忽略大小写），返回新字符串。
fn removeAllIgnoreCase(alloc: std.mem.Allocator, input: []const u8, needle: []const u8) ![]u8 {
    if (needle.len == 0) return try alloc.dupe(u8, input);

    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(alloc);

    var i: usize = 0;
    while (i < input.len) {
        if (std.ascii.findIgnoreCase(input[i..], needle)) |rel| {
            const idx = i + rel;
            try buf.appendSlice(alloc, input[i..idx]);
            i = idx + needle.len;
        } else {
            try buf.appendSlice(alloc, input[i..]);
            break;
        }
    }

    return buf.toOwnedSlice(alloc);
}

test "season labels require the actual Season or 季 suffix" {
    try std.testing.expectEqual(2, detectSeasonNumber("第一集 第2季"));
    try std.testing.expectEqual(3, parseSeasonFromDirName("第三季"));
    try std.testing.expectEqual(4, parseSeasonFromDirName("Season_04"));
    try std.testing.expectEqual(7, detectSeasonNumber("S07E01.mkv"));
    try std.testing.expectEqual(null, detectSeasonNumber("春季番 第一集"));
    try std.testing.expect(!needVerifySeason("Show S10", "Show 2"));
    try std.testing.expect(needVerifySeason("Show S01", "Show 2"));
    try std.testing.expect(needVerifySeason("Show S01", "Show 第二季"));
    try std.testing.expect(!needVerifySeason("Show S01", "Show (2024)"));
}

test "extractAnimeName keeps season numbers and drops episode tokens" {
    const alloc = std.testing.allocator;
    const pairs = [_][2][]const u8{
        .{ "Show S02 - E03", "Show Season 2" },
        .{ "AnimeB.S02", "AnimeB Season 2" },
        .{ "Show Season 12", "Show Season 12" },
        .{ "[Group] [Show S02] [1080p]", "Show Season 2" },
        .{ "Show - 03 1080p", "Show" },
        .{ "Show S2 1080p", "Show Season 2" },
    };
    for (pairs) |pair| {
        const name = try extractAnimeName(alloc, pair[0]);
        defer alloc.free(name);
        try std.testing.expectEqualStrings(pair[1], name);
    }
    const cleaned = try cleanAnimeName(alloc, "[Group] Show 1080p");
    defer alloc.free(cleaned);
    try std.testing.expectEqualStrings("Show", cleaned);
}
