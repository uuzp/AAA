const std = @import("std");
const regex = @import("regex.zig");
const util = @import("util.zig");

/// filter 模块：负责“文本解析/命名推断/规则应用”。
///
/// 主要职责：
/// - 从目录名/文件名中解析季号、集号等信息
/// - 从复杂文件夹名中提取用于 Bangumi 搜索的番剧关键词
/// - 应用用户自定义规则（类正则/正则），对关键词做清洗
// 大小写无关的字符串判断统一放在 io/util.zig。

/// “第2季”和“第二季”都按完整标记匹配，避免把“第一集 … 第二季”解析成 1。
fn chineseSeasonToInt(text: []const u8) ?u8 {
    var rest = text;
    while (std.mem.find(u8, rest, "第")) |start| {
        rest = rest[start + "第".len ..];
        const end = std.mem.find(u8, rest, "季") orelse return null;
        const number = rest[0..end];
        for ([_][]const u8{ "一", "二", "三", "四", "五", "六", "七", "八", "九", "十" }, 1..) |numeral, n| {
            if (std.mem.eql(u8, number, numeral)) return @intCast(n);
        }
        if (number.len == 0 or std.mem.findNone(u8, number, "0123456789") != null) continue;
        const season = std.fmt.parseInt(u8, number, 10) catch continue;
        if (season > 0) return season;
    }
    return null;
}

fn parseSeasonDigits(text: []const u8) ?u8 {
    const end = std.mem.findNone(u8, text, "0123456789") orelse text.len;
    if (end == 0) return null;
    const season = std.fmt.parseInt(u8, text[0..end], 10) catch return null;
    return if (season == 0) null else season;
}

fn parseSeasonLabel(text: []const u8) ?u8 {
    if (std.ascii.findIgnoreCase(text, "season")) |idx| {
        const number = std.mem.trimStart(u8, text[idx + "season".len ..], " _-");
        if (parseSeasonDigits(number)) |sn| return sn;
    }
    return chineseSeasonToInt(text);
}

/// 支持 S02 / S2E03、Season 2、第二季 / 第2季。
pub fn detectSeasonNumber(text: []const u8) ?u8 {
    for (text, 0..) |c, i| {
        if (c != 'S' and c != 's') continue;
        if (parseSeasonDigits(text[i + 1 ..])) |sn| return sn;
    }
    return parseSeasonLabel(text);
}

/// 目录中的 Sxx 简写仅在开头识别。
pub fn parseSeasonFromDirName(name: []const u8) ?u8 {
    if (name.len > 1 and (name[0] == 'S' or name[0] == 's')) {
        if (parseSeasonDigits(name[1..])) |sn| return sn;
    }
    return parseSeasonLabel(name);
}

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

/// 清理常见画质/编码/字幕组标签等噪音信息。
///
/// 这是一个“偏保守”的启发式清洗：目标是让搜索词更接近番剧标题。
fn cleanVideoQualityInfo(alloc: std.mem.Allocator, input: []const u8) ![]const u8 {
    const quality_patterns = [_][]const u8{
        " 1080p",  " 1080P",  " 720p",   " 720P",    " 480p",   " 480P",   " 2160p",   " 4K",
        " HEVC",   " H.265",  " H265",   " AVC",     " H.264",  " H264",   " x264",    " x265",
        " 10-bit", " 10bit",  " 8-bit",  " 8bit",    "--10bit", " -10bit", " BDRip",   " BDrip",
        " WEB-DL", " WEBDL",  " BluRay", " Blu-ray", " AAC",    " FLAC",   " DTS",     " AC3",
        " CHT",    " CHS",    " GB",     " BIG5",    "[Baha]",  "[Bdrip]", "[WEB-DL]", "[BDRip]",
        " Baha",   " WEB-DL", " BDRip",  "[Fin]",    " [Fin]",
    };

    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(alloc);
    try result.appendSlice(alloc, input);
    for (quality_patterns) |pattern| {
        if (std.mem.find(u8, result.items, pattern)) |idx| {
            result.replaceRangeAssumeCapacity(idx, pattern.len, "");
        }
    }
    if (std.mem.find(u8, result.items, "【")) |start| {
        if (std.mem.find(u8, result.items[start..], "】")) |end| {
            result.replaceRangeAssumeCapacity(start, end + "】".len, "");
        }
    }
    return alloc.dupe(u8, std.mem.trim(u8, result.items, &std.ascii.whitespace));
}

fn isEpisodeToken(token: []const u8) bool {
    if (token.len == 0) return false;
    const number = if (token[0] == 'E' or token[0] == 'e') token[1..] else token;
    return number.len > 0 and number.len <= 6 and std.ascii.isDigit(number[0]) and
        std.mem.findNone(u8, number, "0123456789.") == null;
}

/// 从文件夹名中提取番剧关键词。先在原始切片上去掉集号，再转换季号，
/// 避免把 Season 2 末尾的 2 当集号，或在释放后读取裁剪出的切片。
pub fn extractAnimeName(alloc: std.mem.Allocator, line: []const u8) ![]const u8 {
    var result = std.mem.trim(u8, line, &std.ascii.whitespace);
    if (result.len == 0) return alloc.dupe(u8, "");

    if (result[0] == '[') {
        var parts = std.mem.tokenizeAny(u8, result, "[]");
        var index: usize = 0;
        while (parts.next()) |part| {
            const text = std.mem.trim(u8, part, &std.ascii.whitespace);
            if (text.len == 0) continue;
            if (index > 0 and !std.ascii.eqlIgnoreCase(text, "rev")) {
                result = text;
                break;
            }
            index += 1;
        }
    } else if (std.mem.findScalar(u8, result, '_')) |idx| {
        result = std.mem.trimEnd(u8, result[0..idx], &std.ascii.whitespace);
    }

    if (std.mem.findScalarLast(u8, result, '-')) |dash| {
        const suffix = std.mem.trimStart(u8, result[dash + 1 ..], &std.ascii.whitespace);
        const first = suffix[0 .. std.mem.findScalar(u8, suffix, ' ') orelse suffix.len];
        if (isEpisodeToken(first)) result = std.mem.trimEnd(u8, result[0..dash], &std.ascii.whitespace);
    }
    if (std.mem.findScalarLast(u8, result, ' ')) |space| {
        const token = result[space + 1 ..];
        const prefix = std.mem.trimEnd(u8, result[0..space], &std.ascii.whitespace);
        if (token.len <= 4 and isEpisodeToken(token) and !util.endsWithIgnoreAsciiCase(prefix, "season")) {
            result = prefix;
        }
    }

    // 只转换独立的 Sxx 标记，保留标题和其它词中的 s。
    if (std.mem.findLastAny(u8, result, "Ss")) |idx| {
        if (idx > 0 and (result[idx - 1] == ' ' or result[idx - 1] == '.')) {
            const suffix = result[idx + 1 ..];
            const end = std.mem.findAny(u8, suffix, " -") orelse suffix.len;
            if (end > 0 and end <= 3 and std.mem.findNone(u8, suffix[0..end], "0123456789") == null) {
                if (parseSeasonDigits(suffix[0..end])) |season| {
                    const converted = try std.fmt.allocPrint(alloc, "{s} Season {d}{s}", .{ result[0 .. idx - 1], season, suffix[end..] });
                    defer alloc.free(converted);
                    return cleanVideoQualityInfo(alloc, converted);
                }
            }
        }
    }
    return cleanVideoQualityInfo(alloc, result);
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

/// 清理名称，移除常见的字幕组标签、分辨率等信息（简化版）。
///
/// 主要用于对展示名/搜索名做二次去噪。
pub fn cleanAnimeName(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(alloc);

    // 移除方括号内容 [XXX]
    var in_bracket = false;
    for (name) |c| {
        if (c == '[') {
            in_bracket = true;
            continue;
        }
        if (c == ']') {
            in_bracket = false;
            continue;
        }
        if (!in_bracket) {
            try result.append(alloc, c);
        }
    }

    // 移除常见分辨率标记

    const patterns = [_][]const u8{
        "1080p", "720p",   "2160p",  "4K",
        "x264",  "x265",   "HEVC",   "AVC",
        "BDRip", "WEBRip", "BluRay",
    };

    for (patterns) |pattern| {
        if (std.ascii.findIgnoreCase(result.items, pattern)) |idx| {
            result.replaceRangeAssumeCapacity(idx, pattern.len, "");
        }
    }

    const trimmed = std.mem.trim(u8, result.items, &std.ascii.whitespace);
    return alloc.dupe(u8, trimmed);
}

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
