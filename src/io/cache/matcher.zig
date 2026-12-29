const std = @import("std");

const api = @import("../../services/api.zig");
const log = @import("../log.zig");
const model = @import("model.zig");
const scan = @import("../scan.zig");
const filter = @import("../filter.zig");
const util = @import("../util.zig");

pub const CachedEpisodeInfo = model.CachedEpisodeInfo;
pub const CachedSeasonInfo = model.CachedSeasonInfo;
pub const LocalFileInfo = scan.LocalFileInfo;

pub const EpisodeMatch = struct {
    video: ?LocalFileInfo = null,
    subs: std.ArrayList(LocalFileInfo) = .empty,
    alternatives: std.ArrayList(LocalFileInfo) = .empty,
};

pub const MatchResult = struct {
    matched: std.AutoHashMap(u64, EpisodeMatch),
    status: []Status,
    has_exact_match: bool = false,

    const Status = union(enum) { unnumbered, unknown_number: f64, matched, preserve };

    /// 释放临时匹配表；文件信息本身由扫描结果持有。
    pub fn deinit(self: *MatchResult, alloc: std.mem.Allocator) void {
        var iter = self.matched.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.subs.deinit(alloc);
            entry.value_ptr.alternatives.deinit(alloc);
        }
        self.matched.deinit();
        alloc.free(self.status);
    }
};

/// 将 episode.sort 映射为可稳定哈希/比较的 key。
///
/// 说明：直接用 float 作为 hash key 容易遇到 NaN/-0 等边界；这里用 bitcast 的 u64 做精确键。
fn sortKey(sort: f64) u64 {
    return if (sort == 0) 0 else @bitCast(sort);
}

/// 逐段比较，数字先去前导零再按位数/字典序比较，避免整数溢出和每次比较分配内存。
pub fn naturalCompare(a: LocalFileInfo, b: LocalFileInfo) i32 {
    var left = a.name_only;
    var right = b.name_only;
    while (left.len != 0 and right.len != 0) {
        if (std.ascii.isDigit(left[0]) and std.ascii.isDigit(right[0])) {
            const li = std.mem.findNone(u8, left, "0123456789") orelse left.len;
            const ri = std.mem.findNone(u8, right, "0123456789") orelse right.len;
            const x = std.mem.trimStart(u8, left[0..li], "0");
            const y = std.mem.trimStart(u8, right[0..ri], "0");
            if (x.len != y.len) return if (x.len < y.len) -1 else 1;
            const cmp = std.mem.order(u8, x, y);
            if (cmp != .eq) return if (cmp == .lt) -1 else 1;
            left = left[li..];
            right = right[ri..];
        } else {
            const x = std.ascii.toLower(left[0]);
            const y = std.ascii.toLower(right[0]);
            if (x != y) return if (x < y) -1 else 1;
            left = left[1..];
            right = right[1..];
        }
    }
    if (left.len != right.len) return if (left.len == 0) -1 else 1;
    const ext = std.ascii.orderIgnoreCase(a.ext, b.ext);
    if (ext != .eq) return if (ext == .lt) -1 else 1;
    return switch (std.mem.order(u8, a.rel_path, b.rel_path)) {
        .lt => -1,
        .gt => 1,
        .eq => 0,
    };
}

/// `std.sort` 使用的 lessThan 适配器。
fn naturalLessThan(_: void, a: LocalFileInfo, b: LocalFileInfo) bool {
    return naturalCompare(a, b) < 0;
}

/// 清理文件名中的常见编码/清晰度/来源 token，并统一分隔符为 '.'。
pub fn getCleanedBaseName(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    const storage = try alloc.dupe(u8, name);
    defer alloc.free(storage);
    var buf = storage;
    const tokens = [_][]const u8{ "1080p", "720p", "2160p", "4k", "x265", "h265", "x264", "h264", "avc", "hevc", "flac", "aac", "ac3", "dts", "opus", "bdrip", "bluray", "web-dl", "webrip", "hdtv" };
    // 所有替换均为删除，在同一缓冲区内向前收缩即可。
    for (tokens) |token| {
        var read: usize = 0;
        var written: usize = 0;
        while (std.ascii.findIgnoreCasePos(buf, read, token)) |pos| {
            std.mem.copyForwards(u8, buf[written..], buf[read..pos]);
            written += pos - read;
            read = pos + token.len;
        }
        if (read == 0) continue;
        std.mem.copyForwards(u8, buf[written..], buf[read..]);
        buf = buf[0 .. written + buf.len - read];
    }

    while (true) {
        if (buf.len == 0) break;
        const last_dash = std.mem.findScalarLast(u8, buf, '-') orelse break;
        if (last_dash + 1 < buf.len and std.ascii.isAlphanumeric(buf[last_dash + 1])) {
            buf = buf[0..last_dash];
        } else break;
    }
    while (true) {
        if (buf.len == 0) break;
        const last_us = std.mem.findScalarLast(u8, buf, '_') orelse break;
        if (last_us + 1 < buf.len and std.ascii.isAlphanumeric(buf[last_us + 1])) {
            buf = buf[0..last_us];
        } else break;
    }

    var len: usize = 0;
    for (buf) |c| {
        const is_sep = c == ' ' or c == '.' or c == '_' or c == '-';
        if (is_sep and (len == 0 or buf[len - 1] == '.')) continue;
        buf[len] = if (is_sep) '.' else c;
        len += 1;
    }
    return alloc.dupe(u8, std.mem.trimEnd(u8, buf[0..len], "."));
}

/// 从文件名中尽量移除“集号/季集标记”，用于做字幕/视频的粗匹配。
pub fn getBaseNameWithoutEpisode(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    var temp = std.ArrayList(u8).empty;
    defer temp.deinit(alloc);

    var depth: usize = 0;
    for (name) |c| {
        if (c == '[' or c == '(' or c == '{') {
            depth += 1;
            continue;
        }
        if ((c == ']' or c == ')' or c == '}') and depth > 0) {
            depth -= 1;
            continue;
        }
        if (depth == 0) try temp.append(alloc, c);
    }

    const buf = try getCleanedBaseName(alloc, temp.items);
    defer alloc.free(buf);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);

    var i: usize = 0;
    while (i < buf.len) : (i += 1) {
        if ((buf[i] == 'S' or buf[i] == 's') and i + 3 < buf.len and std.ascii.isDigit(buf[i + 1])) {
            while (i < buf.len and buf[i] != 'E' and buf[i] != 'e') i += 1;
            while (i < buf.len and std.ascii.isDigit(buf[i])) i += 1;
            continue;
        }
        if ((buf[i] == 'E' or buf[i] == 'e') and i + 1 < buf.len and std.ascii.isDigit(buf[i + 1])) {
            while (i < buf.len and std.ascii.isDigit(buf[i])) i += 1;
            continue;
        }
        if (std.ascii.isDigit(buf[i])) {
            while (i < buf.len and std.ascii.isDigit(buf[i])) i += 1;
            continue;
        }
        try out.append(alloc, buf[i]);
    }

    const cleaned = try getCleanedBaseName(alloc, out.items);
    return cleaned;
}

/// 同名时完整保留后缀；异名时只提取语言和字幕标记，不能把集号或片源信息带入新文件名。
pub fn getSubtitleSuffix(sub_filename: []const u8, video_base: []const u8) []const u8 {
    if (video_base.len > 0 and sub_filename.len > video_base.len and std.ascii.startsWithIgnoreCase(sub_filename, video_base)) {
        const rest = sub_filename[video_base.len..];
        if (std.mem.findScalar(u8, "._- [", rest[0]) != null or std.mem.startsWith(u8, rest, "【")) return rest;
    }

    var start = std.mem.findScalarLast(u8, sub_filename, '.') orelse return "";
    while (std.mem.findScalarLast(u8, sub_filename[0..start], '.')) |dot| {
        const tag = sub_filename[dot + 1 .. start];
        if (!isSubtitleTag(tag)) break;
        start = dot;
    }
    return sub_filename[start..];
}

fn isSubtitleTag(tag: []const u8) bool {
    for ([_][]const u8{
        "forced", "default", "sdh", "cc", "signs", "scjp", "tcjp", "chs_jpn", "cht_jpn",
        "简体",
        "簡體",
        "繁體",
        "繁体",
        "简中",
        "簡中",
        "繁中",
        "简日",
        "簡日",
        "繁日",
        "简体中文",
        "簡體中文",
        "繁体中文",
        "繁體中文",
        "中文简体",
        "中文簡體",
        "中文繁体",
        "中文繁體",
        "简日双语",
        "簡日雙語",
        "繁日双语",
        "繁日雙語",
    }) |value| {
        if (std.ascii.eqlIgnoreCase(tag, value)) return true;
    }
    var parts = std.mem.splitAny(u8, tag, "-_&");
    const lang = parts.next().?;
    if (lang.len < 2 or lang.len > 3) return false;
    // WEB、WEB-DL、BD 等是版本信息，只有视频名也包含它们时才算同名。
    for ([_][]const u8{ "web", "bd", "dvd", "tv", "cut", "raw", "hd", "fhd", "uhd", "hdr", "sdr", "avc", "aac", "dts" }) |release| {
        if (std.ascii.eqlIgnoreCase(lang, release)) return false;
    }
    for (lang) |c| if (!std.ascii.isAlphabetic(c)) return false;
    while (parts.next()) |part| {
        if (part.len < 2 or part.len > 4) return false;
        for (part) |c| if (!std.ascii.isAlphabetic(c)) return false;
    }
    return true;
}

const EpisodeHint = union(enum) { number: f64, unnumbered, preserve };

fn digitEnd(name: []const u8, start: usize) usize {
    var end = start;
    while (end < name.len and std.ascii.isDigit(name[end])) end += 1;
    return end;
}

fn endsInWord(text: []const u8, word: []const u8) bool {
    if (!std.ascii.endsWithIgnoreCase(text, word)) return false;
    return text.len == word.len or !std.ascii.isAlphanumeric(text[text.len - word.len - 1]);
}

fn episodePrefix(prefix: []const u8) bool {
    for ([_][]const u8{ "episode", "ep", "e", "sp", "ova", "oad", "oav", "#" }) |word| {
        if (endsInWord(prefix, word)) return true;
    }
    // S02E03 中 E 的前一位是数字，不能按单词边界判断。
    if (!std.ascii.endsWithIgnoreCase(prefix, "e")) return false;
    const before_e = prefix[0 .. prefix.len - 1];
    const before_digits = std.mem.trimEnd(u8, before_e, "0123456789");
    return before_digits.len < before_e.len and std.ascii.endsWithIgnoreCase(before_digits, "s");
}

fn isMetadata(prefix: []const u8, after: []const u8, value: f64) bool {
    if (value > 500 or value == 264 or value == 265 or value == 360 or value == 420 or value == 480) return true;
    for ([_][]const u8{ "season", "part", "vol", "volume", "cd", "disc", "disk", "track", "aac", "flac", "ac", "ac3", "eac3", "dd", "ddp", "dts", "ma", "truehd", "pcm", "opus" }) |word| {
        if (endsInWord(prefix, word)) return true;
    }
    const unit = std.mem.trimStart(u8, after, " \t");
    for ([_][]const u8{ "bit", "fps", "ch", "khz", "hz", "kbps", "mbps", "季", "期", "年", "月", "声道", "聲道" }) |suffix| {
        if (std.ascii.startsWithIgnoreCase(unit, suffix)) return true;
    }
    return value == 5.1 or value == 7.1;
}

fn afterEpisodeUnit(text: []const u8) []const u8 {
    for ([_][]const u8{ "话", "話", "集", "回" }) |unit| {
        if (std.mem.startsWith(u8, text, unit)) return text[unit.len..];
    }
    return text;
}

/// 检查数字右边是否紧随另一集，例如 01-12、E01E02、[01]～[12] 或 第1话至第3话。
fn rangeFollows(after: []const u8, first: f64) bool {
    var rest = std.mem.trimStart(u8, afterEpisodeUnit(after), " \t])}");
    if (std.mem.startsWith(u8, rest, "】")) rest = std.mem.trimStart(u8, rest["】".len..], " \t");
    for ([_][]const u8{ "-", "~", "～", "〜", "–", "—", "+", "&", "至", "到", "、", "," }) |sep| {
        if (std.mem.startsWith(u8, rest, sep)) {
            rest = std.mem.trimStart(u8, rest[sep.len..], " \t[({");
            break;
        }
    } else if (!std.ascii.startsWithIgnoreCase(rest, "e")) return false;
    if (std.mem.startsWith(u8, rest, "【")) rest = rest["【".len..];
    if (std.ascii.startsWithIgnoreCase(rest, "s")) {
        const end = digitEnd(rest, 1);
        if (end == 1 or !std.ascii.startsWithIgnoreCase(rest[end..], "e")) return false;
        rest = rest[end..];
    }
    for ([_][]const u8{ "ep", "e", "第" }) |marker| {
        if (std.ascii.startsWithIgnoreCase(rest, marker)) {
            rest = std.mem.trimStart(u8, rest[marker.len..], " \t");
            break;
        }
    }
    const end = digitEnd(rest, 0);
    if (end == 0) return false;
    // 数字标题“86 - 01”“Mob Psycho 100 - 03”不构成递增的集号区间。
    if (std.mem.startsWith(u8, after, " - ")) {
        const last = std.fmt.parseFloat(f64, rest[0..end]) catch return true;
        if (last < first) return false;
    }
    // “E02 - 1080p” 和 “E02 - 10bit” 是片源说明。
    if (end < rest.len and std.ascii.isAlphabetic(rest[end]) and std.ascii.toLower(rest[end]) != 'v') return false;
    return true;
}

fn parseEpisodeHint(name: []const u8) EpisodeHint {
    for ([_][]const u8{ "合集", "合辑", "合輯", "全集", "全话", "全話", "batch", "complete series", "complete season" }) |marker| {
        if (std.ascii.findIgnoreCase(name, marker) != null) return .preserve;
    }

    var best: ?f64 = null;
    var rank: u8 = 0;
    var conflict = false;
    var saw_digits = false;
    var i: usize = 0;
    while (i < name.len) {
        if (!std.ascii.isDigit(name[i])) {
            i += 1;
            continue;
        }
        saw_digits = true;
        const start = i;
        i = digitEnd(name, i);
        if (i + 1 < name.len and name[i] == '.' and std.ascii.isDigit(name[i + 1])) {
            const end = digitEnd(name, i + 1);
            // 12.5v2 是小数集号；E12.720p、E12.10bit 的点只是分隔符。
            const fraction = name[i + 1 .. end];
            const codec_or_size = std.mem.eql(u8, fraction, "264") or std.mem.eql(u8, fraction, "265") or
                std.mem.eql(u8, fraction, "480") or std.mem.eql(u8, fraction, "720");
            if (!codec_or_size and end - i <= 4 and (end == name.len or !std.ascii.isAlphabetic(name[end]) or
                std.ascii.toLower(name[end]) == 'v' or std.ascii.startsWithIgnoreCase(name[end..], "ch") or
                std.ascii.startsWithIgnoreCase(name[end..], "fps") or std.ascii.startsWithIgnoreCase(name[end..], "khz"))) i = end;
        }
        const value = std.fmt.parseFloat(f64, name[start..i]) catch continue;
        if (!std.math.isFinite(value) or value >= 0x1p31) continue;
        const versioned = i + 1 < name.len and std.ascii.toLower(name[i]) == 'v' and std.ascii.isDigit(name[i + 1]);
        if (versioned) i = digitEnd(name, i + 1);
        const before = name[0..start];
        const prefix = std.mem.trimEnd(u8, before, " ._-\t");
        const after = name[i..];
        const explicit = episodePrefix(prefix);
        const chinese = afterEpisodeUnit(after).len != after.len;
        if (std.mem.endsWith(u8, prefix, "全") and chinese) return .preserve;
        if (!explicit and !chinese) {
            if (start > 0 and std.ascii.isAlphanumeric(name[start - 1])) continue;
            if (isMetadata(prefix, after, value)) continue;
        }
        if (rangeFollows(after, value)) return .preserve;
        if (after.len > 0 and std.ascii.isAlphabetic(after[0])) continue;
        const bracket = std.mem.endsWith(u8, before, "[") or std.mem.endsWith(u8, before, "【") or std.mem.endsWith(u8, before, "(");
        const dash = std.mem.endsWith(u8, std.mem.trimEnd(u8, before, " \t"), "-");
        // 明示集号 > 字幕组惯用的 [01v2] / “ - 03” > 裸数字。相同置信度下有歧义不猜。
        const priority: u8 = if (explicit or chinese) 4 else if (versioned or bracket or dash) 3 else if (name[start] == '0') 2 else 1;
        if (priority > rank) {
            best = value;
            rank = priority;
            conflict = false;
        } else if (priority == rank and best.? != value) conflict = true;
    }
    if (conflict) return .preserve;
    if (best) |number| return .{ .number = number };
    return if (saw_digits) .preserve else .unnumbered;
}

pub fn extractEpisodeNumber(name: []const u8) ?f64 {
    return switch (parseEpisodeHint(name)) {
        .number => |number| number,
        else => null,
    };
}

/// 直接格式化完整集号再补零，避免将 12.5 拼成 120.5 或引入浮点减法误差。
pub fn formatEpisodeNumberWithPrefix(sort: f64, total: i32, prefix: []const u8, alloc: std.mem.Allocator) ![]u8 {
    if (!std.math.isFinite(sort)) return error.InvalidEpisodeNumber;
    var buf: [48]u8 = undefined;
    const number = try std.fmt.bufPrint(&buf, "{d}", .{sort});
    const whole_len = std.mem.findScalar(u8, number, '.') orelse number.len;
    const digits: usize = if (total >= 10000) 5 else if (total >= 1000) 4 else if (total >= 100) 3 else if (total >= 10) 2 else 1;
    const zeros = if (sort < 0) 0 else digits -| whole_len;
    return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ prefix, "0000"[0..zeros], number });
}

/// 正片默认使用 E 前缀。
pub fn formatEpisodeNumber(sort: f64, total: i32, alloc: std.mem.Allocator) ![]u8 {
    return formatEpisodeNumberWithPrefix(sort, total, "E", alloc);
}

/// 两个字符串的粗相似度分数（0~1，近似 LCS 思路的线性扫描）。
pub fn similarityScore(a: []const u8, b: []const u8) f64 {
    if (a.len == 0 or b.len == 0) return 0;

    var i: usize = 0;
    var j: usize = 0;
    var lcs: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.toLower(a[i]) == std.ascii.toLower(b[j])) {
            lcs += 1;
            i += 1;
            j += 1;
        } else if (a.len - i > b.len - j) {
            i += 1;
        } else {
            j += 1;
        }
    }

    const num: f64 = @floatFromInt(lcs);
    const denom: f64 = @floatFromInt(@max(a.len, b.len));
    return num / denom;
}

/// 字幕名是否“看起来属于”该视频（基于 similarityScore 的阈值判断）。
pub fn matchSubtitleToVideo(video: []const u8, sub: []const u8) bool {
    return similarityScore(video, sub) > 0.7;
}

/// 判断扩展名是否属于视频集合（忽略大小写，兼容复合后缀）。
fn isVideoExt(ext: []const u8, video_exts: []const []const u8) bool {
    return util.isExtInListIgnoreAsciiCase(ext, video_exts);
}

/// 判断扩展名是否属于字幕集合（忽略大小写，兼容复合后缀）。
fn isSubtitleExt(ext: []const u8, subtitle_exts: []const []const u8) bool {
    return util.isExtInListIgnoreAsciiCase(ext, subtitle_exts);
}

const LocalNumbers = std.AutoHashMap(u64, ?u64);
const Numbering = enum { per_file, season, series };

/// ep=1..24 与 sort=13..36 这类重叠区间，逐文件选择会把半季误判成重复压制。
/// 只有每集恰有一个视频，且整套编号仅符合其中一种规则时，才让同目录文件共用该规则。
fn completeNumbering(
    alloc: std.mem.Allocator,
    result: *const MatchResult,
    local_numbers: *const LocalNumbers,
    files: []const LocalFileInfo,
    video_exts: []const []const u8,
    total: usize,
) !Numbering {
    if (total < 2 or files.len < total or local_numbers.count() != total or result.matched.count() != total) return .per_file;
    var numbers = local_numbers.iterator();
    while (numbers.next()) |entry| {
        if (entry.value_ptr.* != entry.key_ptr.* and result.matched.contains(entry.key_ptr.*)) break;
    } else return .per_file;

    var seen = std.AutoHashMap(u64, void).init(alloc);
    defer seen.deinit();
    var season = true;
    var series = true;
    for (files, result.status) |file, status| {
        if (!isVideoExt(file.ext, video_exts)) continue;
        const n = switch (status) {
            .unknown_number => |n| n,
            // 手选只提供原文件名作为编号方式的证据，指定值始终是 sort。
            .matched => extractEpisodeNumber(file.name_only) orelse return .per_file,
            .unnumbered => return .per_file,
            .preserve => continue,
        };
        const key = sortKey(n);
        if ((try seen.getOrPut(key)).found_existing) return .per_file;
        season = season and local_numbers.contains(key);
        series = series and result.matched.contains(key);
        if (!season and !series) return .per_file;
    }
    if (seen.count() != total or season == series) return .per_file;
    return if (season) .season else .series;
}

/// 将本地文件（视频/字幕）与 Bangumi episodes 尽量匹配。
///
/// 策略：手动指定文件优先，其次是文件名中的集号，最后才做自然排序兜底。
pub fn matchFilesToEpisodes(
    alloc: std.mem.Allocator,
    episodes: []api.Episode,
    localFiles: []LocalFileInfo,
    videoExts: []const []const u8,
    subtitleExts: []const []const u8,
) !MatchResult {
    var result = MatchResult{
        .matched = std.AutoHashMap(u64, EpisodeMatch).init(alloc),
        .status = try alloc.alloc(MatchResult.Status, localFiles.len),
    };
    errdefer result.deinit(alloc);
    @memset(result.status, .unnumbered);
    try result.matched.ensureTotalCapacity(@intCast(episodes.len));
    // 只采用能唯一指向一集的季内编号。手动规则仍用对外显示的 sort。
    var local_numbers = LocalNumbers.init(alloc);
    defer local_numbers.deinit();
    for (episodes) |ep| {
        result.matched.putAssumeCapacity(sortKey(ep.sort), .{});
        const number = ep.number orelse continue;
        if (number <= 0) continue;
        const slot = try local_numbers.getOrPut(sortKey(@floatFromInt(number)));
        if (!slot.found_existing) {
            slot.value_ptr.* = sortKey(ep.sort);
        } else if (slot.value_ptr.* != sortKey(ep.sort)) {
            slot.value_ptr.* = null;
        }
    }

    // 先占用手动指定的集号，不能让扫描顺序或文件名字典序改变手动结果。
    for (localFiles, 0..) |f, idx| {
        const num = f.manual_episode orelse continue;
        const m = result.matched.getPtr(sortKey(num)) orelse {
            log.err("手动指定的集号不存在: {s} -> {d}\n", .{ f.rel_path, num });
            return error.ManualEpisodeNotFound;
        };
        if (isVideoExt(f.ext, videoExts)) {
            if (m.video) |other| {
                log.err("两个视频手动指定了同一集 {d}: {s} 和 {s}\n", .{ num, other.rel_path, f.rel_path });
                return error.DuplicateManualVideo;
            }
            m.video = f;
        } else if (isSubtitleExt(f.ext, subtitleExts)) {
            try m.subs.append(alloc, f);
        } else return error.UnsupportedManualFile;
        result.status[idx] = .matched;
        result.has_exact_match = true;
    }

    // 解析一次文件名，同时供整季编号判定和逐文件匹配使用。
    for (localFiles, 0..) |f, idx| {
        if (f.manual_episode != null) continue;
        result.status[idx] = switch (parseEpisodeHint(f.name_only)) {
            .number => |n| .{ .unknown_number = n },
            .unnumbered => .unnumbered,
            .preserve => .preserve,
        };
    }
    const numbering = try completeNumbering(alloc, &result, &local_numbers, localFiles, videoExts, episodes.len);
    for (localFiles, 0..) |f, idx| {
        if (result.status[idx] != .unknown_number) continue;
        const num = result.status[idx].unknown_number;
        const direct = sortKey(num);
        const alias = local_numbers.get(direct) orelse null;
        // 零散文件沿用原规则，S02E01 优先季内编号，裸 E29 先看总集号。
        const use_local = alias != null and (!result.matched.contains(direct) or switch (numbering) {
            .season => true,
            .series => false,
            .per_file => alias.? != direct and filter.detectSeasonNumber(f.name_only) != null,
        });
        const m = result.matched.getPtr(if (use_local) alias.? else direct) orelse continue;
        if (isVideoExt(f.ext, videoExts)) {
            // 候选齐全后再决定采用哪一版，避免扫描顺序影响字幕归属。
            if (m.video == null) {
                m.video = f;
            } else if (m.video.?.manual_episode == null or (extractEpisodeNumber(m.video.?.name_only) orelse num) == num) {
                // 手动纠正原集号时仍允许原目标集的其它语言补入；同号手选版本则只接纳本版字幕。
                try m.alternatives.append(alloc, f);
            }
        } else if (isSubtitleExt(f.ext, subtitleExts)) {
            try m.subs.append(alloc, f);
        } else continue;
        result.status[idx] = .matched;
        result.has_exact_match = true;
    }
    if (!result.has_exact_match) try alignCompleteSeason(alloc, &result, episodes, localFiles, videoExts, subtitleExts);
    var matches = result.matched.valueIterator();
    while (matches.next()) |m| chooseEdition(m);
    return result;
}

/// 只在一侧从 1 开始、两侧都是完整连续的一季时推导全局/季内编号偏移。
/// 不能把落单的 E99 或重复压制当成缺失的第一集，也不能单独给字幕推导偏移。
fn alignCompleteSeason(
    alloc: std.mem.Allocator,
    result: *MatchResult,
    episodes: []const api.Episode,
    files: []const LocalFileInfo,
    video_exts: []const []const u8,
    subtitle_exts: []const []const u8,
) !void {
    if (episodes.len < 2 or result.matched.count() != episodes.len) return;
    const span: f64 = @floatFromInt(episodes.len - 1);
    var first = std.math.inf(f64);
    var last: f64 = 0;
    for (episodes) |ep| {
        if (@trunc(ep.sort) != ep.sort or ep.sort < 1) return;
        first = @min(first, ep.sort);
        last = @max(last, ep.sort);
    }
    if (last - first != span) return;
    var seen = std.AutoHashMap(u64, void).init(alloc);
    defer seen.deinit();
    var low = std.math.inf(f64);
    var high: f64 = 0;
    for (files, result.status) |file, status| {
        if (!isVideoExt(file.ext, video_exts)) continue;
        const n = switch (status) {
            .unknown_number => |n| n,
            .unnumbered => return,
            else => continue,
        };
        if (@trunc(n) != n or n < 1 or (try seen.getOrPut(sortKey(n))).found_existing) return;
        low = @min(low, n);
        high = @max(high, n);
    }
    if (seen.count() != episodes.len or high - low != span or (first != 1 and low != 1)) return;
    for (files, result.status) |file, *status| {
        const n = switch (status.*) {
            .unknown_number => |n| n,
            else => continue,
        };
        const match = result.matched.getPtr(sortKey(n - low + first)) orelse continue;
        if (isVideoExt(file.ext, video_exts)) {
            match.video = file;
        } else if (isSubtitleExt(file.ext, subtitle_exts)) {
            try match.subs.append(alloc, file);
        }
        status.* = .matched;
    }
}

/// 标题后只能跟语言或字幕标记。“Final - Alternate”不是 “Final” 的同名字幕。
fn hasSubtitleStem(stem: []const u8, name: []const u8) bool {
    if (stem.len == 0 or !std.ascii.startsWithIgnoreCase(name, stem)) return false;
    const rest = name[stem.len..];
    if (rest.len == 0) return true;
    const tags = std.mem.trimStart(u8, rest, " ._-");
    if (tags.len == 0 or (tags.len == rest.len and tags[0] != '[' and !std.mem.startsWith(u8, tags, "【"))) return false;
    var parts = std.mem.splitScalar(u8, tags, '.');
    while (parts.next()) |part| {
        const tag = if (std.mem.startsWith(u8, part, "[") and std.mem.endsWith(u8, part, "]"))
            part[1 .. part.len - 1]
        else if (std.mem.startsWith(u8, part, "【") and std.mem.endsWith(u8, part, "】"))
            part["【".len .. part.len - "】".len]
        else
            part;
        if (!isSubtitleTag(tag)) return false;
    }
    return true;
}

fn subtitleAffinity(video: LocalFileInfo, sub: LocalFileInfo) usize {
    const parent = std.Io.Dir.path.dirname;
    const same_dir = std.mem.eql(u8, parent(video.rel_path) orelse "", parent(sub.rel_path) orelse "");
    const stem = video.name_only;
    const matching_name = hasSubtitleStem(stem, sub.name_only);
    // 同名优于仅同目录；多个候选是相同前缀时，选完整覆盖更多版本信息的那个。
    return (if (matching_name) 2 * (stem.len + 1) else 0) + @as(usize, @intFromBool(same_dir));
}

/// 只记唯一最匹配的视频。仅同目录（得分 1）不足以决定无编号字幕的归属。
const SubtitleOwner = struct {
    index: ?usize = null,
    score: usize = 1,

    fn consider(self: *SubtitleOwner, index: ?usize, video: LocalFileInfo, sub: LocalFileInfo) void {
        const score = subtitleAffinity(video, sub);
        if (score > self.score) {
            self.* = .{ .index = index, .score = score };
        } else if (score == self.score) self.index = null;
    }
};

/// 仅在同一集有多个自动视频候选时消歧。落选视频和其专属字幕保留原名，不会再分到缺集。
fn chooseEdition(m: *EpisodeMatch) void {
    if (m.alternatives.items.len == 0) return;
    if (m.video.?.manual_episode == null) {
        var preferred = &m.video.?;
        for (m.alternatives.items) |*other| {
            if (naturalLessThan({}, other.*, preferred.*)) preferred = other;
        }
        // 每条字幕只支持一个版本。有多个各带字幕的版本时优先同目录，再按自然顺序。
        var best: usize = 0;
        for (m.subs.items) |sub| {
            var owner: SubtitleOwner = .{};
            owner.consider(0, m.video.?, sub);
            for (m.alternatives.items, 1..) |other, i| owner.consider(i, other, sub);
            const idx = owner.index orelse continue;
            const candidate = if (idx == 0) &m.video.? else &m.alternatives.items[idx - 1];
            const rank = 1 + owner.score % 2;
            if (rank > best or (rank == best and naturalLessThan({}, candidate.*, preferred.*))) {
                preferred = candidate;
                best = rank;
            }
        }
        if (preferred != &m.video.?) std.mem.swap(LocalFileInfo, &m.video.?, preferred);
    }
    var count: usize = 0;
    next_sub: for (m.subs.items) |sub| {
        if (sub.manual_episode == null) {
            const score = subtitleAffinity(m.video.?, sub);
            for (m.alternatives.items) |other| {
                if (subtitleAffinity(other, sub) >= score) continue :next_sub;
            }
        }
        m.subs.items[count] = sub;
        count += 1;
    }
    m.subs.shrinkRetainingCapacity(count);
}

fn preferSubtitle(video: ?LocalFileInfo, a: LocalFileInfo, b: LocalFileInfo) bool {
    if ((a.manual_episode != null) != (b.manual_episode != null)) return a.manual_episode != null;
    if (video) |v| {
        const left = subtitleAffinity(v, a);
        const right = subtitleAffinity(v, b);
        if (left != right) return left > right;
    }
    return naturalLessThan({}, a, b);
}

/// 字幕按词典顺序排列后，同一视频的候选项在连续区间内，无需为每集遍历所有字幕。
const UnnumberedSub = struct {
    file: LocalFileInfo,
    owner: SubtitleOwner = .{},

    fn less(_: void, a: UnnumberedSub, b: UnnumberedSub) bool {
        return order(a.file.name_only, b) == .lt;
    }

    fn order(stem: []const u8, sub: UnnumberedSub) std.math.Order {
        return std.ascii.orderIgnoreCase(stem, sub.file.name_only);
    }

    fn considerVideo(subs: []UnnumberedSub, index: ?usize, video: LocalFileInfo) void {
        const start = std.sort.lowerBound(UnnumberedSub, subs, video.name_only, order);
        for (subs[start..]) |*sub| {
            if (!std.ascii.startsWithIgnoreCase(sub.file.name_only, video.name_only)) break;
            sub.owner.consider(index, video, sub.file);
        }
    }
};

/// 无集号视频按自然顺序补缺。无集号字幕只跟随对应视频，不按语言文件的排列顺序猜集号。
fn assignRemainingFiles(
    alloc: std.mem.Allocator,
    matched: *std.AutoHashMap(u64, EpisodeMatch),
    remainingVideos: []LocalFileInfo,
    remainingSubs: []UnnumberedSub,
    episodes: []api.Episode,
) !void {
    if (remainingVideos.len == 0 and remainingSubs.len == 0) return;
    var videoIdx: usize = 0;

    const eps = try alloc.dupe(api.Episode, episodes);
    defer alloc.free(eps);

    std.sort.block(api.Episode, eps, {}, struct {
        /// 对 episode 的 sort 做一个分组排序：
        /// - >= 1 的正序号优先
        /// - (0,1) 的特典/小数 sort 其次
        /// - <= 0 的放最后
        fn less(_: void, a: api.Episode, b: api.Episode) bool {
            const group = struct {
                /// 将 sort 映射到排序分组。
                fn g(x: f64) u8 {
                    if (x >= 1.0) return 0;
                    if (x > 0.0) return 1;
                    return 2;
                }
            };
            const ga = group.g(a.sort);
            const gb = group.g(b.sort);
            if (ga != gb) return ga < gb;
            return a.sort < b.sort;
        }
    }.less);

    std.sort.block(UnnumberedSub, remainingSubs, {}, UnnumberedSub.less);
    for (eps, 0..) |ep, i| {
        const m = matched.getPtr(sortKey(ep.sort)).?;
        if (m.video == null and videoIdx < remainingVideos.len) {
            m.video = remainingVideos[videoIdx];
            videoIdx += 1;
        }
        if (remainingSubs.len != 0) {
            if (m.video) |video| UnnumberedSub.considerVideo(remainingSubs, i, video);
            for (m.alternatives.items) |other| UnnumberedSub.considerVideo(remainingSubs, null, other);
        }
    }
    if (remainingSubs.len == 0) return;
    // 未获集号的视频也可能与字幕同名，不能把它的字幕移给别的版本。
    for (remainingVideos[videoIdx..]) |other| UnnumberedSub.considerVideo(remainingSubs, null, other);
    for (remainingSubs) |sub| {
        const idx = sub.owner.index orelse continue;
        const m = matched.getPtr(sortKey(eps[idx].sort)).?;
        try m.subs.append(alloc, sub.file);
    }
}

/// 把 episode->(video/subs) 的匹配结果转成最终要写入 cache 的结构。
fn buildEpisodeCache(
    alloc: std.mem.Allocator,
    matched: *std.AutoHashMap(u64, EpisodeMatch),
    episodes: []api.Episode,
    total: i32,
    prefix: []const u8,
) !std.StringHashMap(CachedEpisodeInfo) {
    var result = std.StringHashMap(CachedEpisodeInfo).init(alloc);
    errdefer {
        var it = result.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit(alloc);
        }
        result.deinit();
    }
    try result.ensureTotalCapacity(@intCast(episodes.len));
    for (episodes) |ep| {
        const key = try formatEpisodeNumberWithPrefix(ep.sort, total, prefix, alloc);
        errdefer alloc.free(key);
        var info = CachedEpisodeInfo{
            .bangumi_sort = ep.sort,
            .bangumi_ep = ep.number,
            .bangumi_name = try alloc.dupe(u8, ep.name),
            .video_src = null,
            .video_dst = null,
            .subtitles = std.StringHashMap([]const u8).init(alloc),
        };
        errdefer info.deinit(alloc);
        const m = matched.get(sortKey(ep.sort)).?;
        if (m.video != null or m.subs.items.len > 0) {
            const clean = try util.sanitizeFilename(alloc, ep.name);
            defer alloc.free(clean);
            const base = try std.fmt.allocPrint(alloc, "{s} - {s}", .{ key, clean });
            defer alloc.free(base);

            if (m.video) |video| {
                info.video_src = try alloc.dupe(u8, video.rel_path);
                info.video_dst = try destination(alloc, video.rel_path, base, video.ext);
            }
            std.mem.sort(LocalFileInfo, m.subs.items, m.video, preferSubtitle);
            for (m.subs.items) |sub| {
                const filename = std.Io.Dir.path.basename(sub.rel_path);
                const stem = if (m.video) |video| video.name_only else "";
                const suffix = getSubtitleSuffix(filename, stem);
                const dst = try destination(alloc, sub.rel_path, base, suffix);
                errdefer alloc.free(dst);
                // 手动字幕排在自动字幕之前。仅在最终文件名冲突时保留手动项，
                // 其他语言、格式或子目录下的字幕仍可同时匹配。
                if (subtitleClaimed(&info, dst)) {
                    if (sub.manual_episode != null) {
                        log.err("手动指定的字幕目标重名: {s} -> {s}\n", .{ sub.rel_path, dst });
                        return error.DuplicateManualSubtitle;
                    }
                    alloc.free(dst);
                    continue;
                }
                const src = try alloc.dupe(u8, sub.rel_path);
                errdefer alloc.free(src);
                if (info.subtitles.contains(src)) return error.DuplicateSubtitle;
                try info.subtitles.put(src, dst);
            }
        }

        if (result.getPtr(key)) |old| {
            alloc.free(key);
            old.deinit(alloc);
            old.* = info;
        } else {
            result.putAssumeCapacityNoClobber(key, info);
        }
    }
    return result;
}

fn subtitleClaimed(info: *const CachedEpisodeInfo, dst: []const u8) bool {
    var names = info.subtitles.valueIterator();
    while (names.next()) |path| {
        const earlier = path.*;
        if (@import("builtin").os.tag == .windows) {
            if (std.ascii.eqlIgnoreCase(earlier, dst)) return true;
        } else if (std.mem.eql(u8, earlier, dst)) return true;
    }
    return false;
}

fn destination(alloc: std.mem.Allocator, src: []const u8, base: []const u8, suffix: []const u8) ![]u8 {
    const file = try std.fmt.allocPrint(alloc, "{s}{s}", .{ base, suffix });
    if (std.Io.Dir.path.dirname(src)) |dir| {
        defer alloc.free(file);
        return std.Io.Dir.path.join(alloc, &.{ dir, file });
    }
    return file;
}

/// 从本地扫描文件构建 episodes cache：匹配 + 兜底分配 + 生成 dst 相对路径。
pub fn buildEpisodeCacheFromLocalFiles(
    alloc: std.mem.Allocator,
    episodes: []api.Episode,
    localFiles: []LocalFileInfo,
    videoExts: []const []const u8,
    subtitleExts: []const []const u8,
    total: i32,
) !std.StringHashMap(CachedEpisodeInfo) {
    return buildEpisodeCacheFromLocalFilesWithPrefix(alloc, episodes, localFiles, videoExts, subtitleExts, total, "E");
}

/// 与 buildEpisodeCacheFromLocalFiles 相同，但允许自定义前缀（如 "SP"）。
fn buildEpisodeCacheFromLocalFilesWithPrefix(
    alloc: std.mem.Allocator,
    episodes: []api.Episode,
    localFiles: []LocalFileInfo,
    videoExts: []const []const u8,
    subtitleExts: []const []const u8,
    total: i32,
    prefix: []const u8,
) !std.StringHashMap(CachedEpisodeInfo) {
    var matched_used = try matchFilesToEpisodes(alloc, episodes, localFiles, videoExts, subtitleExts);
    defer matched_used.deinit(alloc);

    var remainingVideos = std.ArrayList(LocalFileInfo).empty;
    defer remainingVideos.deinit(alloc);
    var remainingSubs = std.ArrayList(UnnumberedSub).empty;
    defer remainingSubs.deinit(alloc);

    for (localFiles, 0..) |f, idx| {
        // 只对真正无集号的文件顺序兜底；合集、歧义和未能验证的越界编号保留原名。
        if (matched_used.status[idx] != .unnumbered) continue;
        if (isVideoExt(f.ext, videoExts)) {
            try remainingVideos.append(alloc, f);
        } else if (isSubtitleExt(f.ext, subtitleExts)) {
            try remainingSubs.append(alloc, .{ .file = f });
        }
    }

    std.sort.block(LocalFileInfo, remainingVideos.items, {}, naturalLessThan);

    try assignRemainingFiles(alloc, &matched_used.matched, remainingVideos.items, remainingSubs.items, episodes);

    return try buildEpisodeCache(alloc, &matched_used.matched, episodes, total, prefix);
}

/// 为“单次重命名”构造一个临时的 CachedSeasonInfo（不写入 cache）。
///
/// 主要用于特典/附加内容目录：
/// - episodes：从 Bangumi 拉取（例如 type=1）
/// - local_files：扫描该目录下的视频/字幕
/// - prefix：输出编号前缀（建议 "SP"）
pub fn buildTempSeasonInfoForRename(
    alloc: std.mem.Allocator,
    season_id: i32,
    season_name: []const u8,
    episodes: api.EpisodeList,
    local_files: []scan.LocalFileInfo,
    videoExts: []const []const u8,
    subtitleExts: []const []const u8,
    prefix: []const u8,
) !CachedSeasonInfo {
    const name = try alloc.dupe(u8, season_name);
    errdefer alloc.free(name);
    const eps_cache = try buildEpisodeCacheFromLocalFilesWithPrefix(
        alloc,
        episodes.items,
        local_files,
        videoExts,
        subtitleExts,
        @intCast(episodes.items.len),
        prefix,
    );

    return .{
        .bangumi_season_id = season_id,
        .bangumi_season_name = name,
        .total_bangumi_episodes = @intCast(episodes.items.len),
        .episodes = eps_cache,
    };
}

test "episode parser and formatter preserve fractional numbers" {
    const t = std.testing;
    const cleaned = try getCleanedBaseName(t.allocator, ".Example...104.X264.1080P.Web-DL.AAC");
    defer t.allocator.free(cleaned);
    try t.expectEqualStrings("Example.104", cleaned);
    try t.expectEqual(@as(?f64, 12.5), extractEpisodeNumber("Title.S01E12.5.1080p"));
    try t.expectEqual(@as(?f64, 12.5), extractEpisodeNumber("第12.5话"));
    try t.expectEqual(@as(?f64, 12.5), extractEpisodeNumber("Title - [12.5]"));
    try t.expectEqual(@as(?f64, 12), extractEpisodeNumber("Title.Ep12.720p"));
    try t.expectEqual(@as(?f64, 1), extractEpisodeNumber("SP1"));
    try t.expectEqualStrings(".ass", getSubtitleSuffix("Anime.S01E01.ass", ""));
    try t.expectEqualStrings(".en.forced.ass", getSubtitleSuffix("Anime.S01E01.en.forced.ass", "anime.s01e01"));
    try t.expectEqual(@as(?f64, 264), extractEpisodeNumber("S01E264"));
    try t.expectEqual(null, extractEpisodeNumber("NaN.9999999999999999999999.1080p.x264"));
    const number = try formatEpisodeNumberWithPrefix(2.5, 12, "SP", t.allocator);
    defer t.allocator.free(number);
    try t.expectEqualStrings("SP02.5", number);
}

fn testFile(name: []const u8) LocalFileInfo {
    return .{
        .name_only = std.Io.Dir.path.stem(name),
        .rel_path = name,
        .full_path = name,
        .ext = std.Io.Dir.path.extension(name),
    };
}

test "natural ordering compares arbitrarily long numbers without parsing integers" {
    const t = std.testing;
    try t.expect(naturalCompare(testFile("Show 2.mkv"), testFile("Show 10.mkv")) < 0);
    try t.expect(naturalCompare(testFile("show 99999999999.mkv"), testFile("Show 100000000000.mkv")) < 0);
}

fn testMatchAllocations(alloc: std.mem.Allocator) !void {
    var episodes = [_]api.Episode{
        .{ .sort = 1, .name = "第一话" },
        .{ .sort = 1.5, .name = "番外" },
        .{ .sort = 2, .name = "第二话" },
    };
    var files = [_]LocalFileInfo{
        testFile("Other.S01E01.mkv"),
        testFile("Anime.S01E01.mkv"),
        testFile("Anime.S01E01.sc.ass"),
        testFile("Anime.S01E01.tc.ass"),
        testFile("Anime.S01E01.5.mkv"),
        testFile("Anime.S01E04.mkv"),
        testFile("Anime.S01E04.ass"),
    };
    var result = try buildEpisodeCacheFromLocalFiles(alloc, &episodes, &files, &util.default_video_exts, &util.default_subtitle_exts, 3);
    defer {
        var it = result.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit(alloc);
        }
        result.deinit();
    }
    const first = result.get("E1").?;
    try std.testing.expectEqualStrings("Anime.S01E01.mkv", first.video_src.?);
    try std.testing.expectEqual(2, first.subtitles.count());
    try std.testing.expectEqualStrings("E1.5 - 番外.mkv", result.get("E1.5").?.video_dst.?);
    try std.testing.expectEqual(null, result.get("E2").?.video_src);
    try std.testing.expectEqual(0, result.get("E2").?.subtitles.count());
}

test "duplicate encodes never fill another episode and matching handles allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testMatchAllocations, .{});
}

fn manualFile(name: []const u8, num: f64) LocalFileInfo {
    var file = testFile(name);
    file.manual_episode = num;
    return file;
}

test "manual video and subtitles win over automatic candidates in either scan order" {
    const alloc = std.testing.allocator;
    var episodes: api.EpisodeList = .empty;
    defer episodes.deinit(alloc);
    try episodes.appendSlice(alloc, &.{
        .{ .sort = 1, .name = "开场" },
        .{ .sort = 1.5, .name = "插曲" },
        .{ .sort = 2, .name = "终章" },
    });
    var files = [_]LocalFileInfo{
        testFile("Auto.E1.5.mkv"),
        testFile("Auto.E1.5.zh.ass"),
        testFile("Auto.E1.5.ja.ass"),
        manualFile("Wrong.E02.mkv", 1.5),
        manualFile("Wrong.E02.zh.ass", 1.5),
        manualFile("Wrong.E02.en.srt", 1.5),
        testFile("Unnumbered.mp4"),
    };
    for (0..2) |_| {
        std.mem.reverse(LocalFileInfo, &files);
        var info = try buildTempSeasonInfoForRename(alloc, 1, "测试", episodes, &files, &util.default_video_exts, &util.default_subtitle_exts, "E");
        defer info.deinit(alloc);
        const ep = info.episodes.get("E1.5").?;
        try std.testing.expectEqualStrings("Wrong.E02.mkv", ep.video_src.?);
        try std.testing.expectEqualStrings("E1.5 - 插曲.mkv", ep.video_dst.?);
        try std.testing.expectEqualStrings("E1.5 - 插曲.zh.ass", ep.subtitles.get("Wrong.E02.zh.ass").?);
        try std.testing.expectEqualStrings("E1.5 - 插曲.en.srt", ep.subtitles.get("Wrong.E02.en.srt").?);
        try std.testing.expectEqualStrings("E1.5 - 插曲.ja.ass", ep.subtitles.get("Auto.E1.5.ja.ass").?);
        try std.testing.expect(!ep.subtitles.contains("Auto.E1.5.zh.ass"));
        try std.testing.expectEqualStrings("Unnumbered.mp4", info.episodes.get("E1").?.video_src.?);
        try std.testing.expectEqual(null, info.episodes.get("E2").?.video_src);
        try std.testing.expectEqual(0, info.episodes.get("E2").?.subtitles.count());
    }
}

test "manual episode conflicts and unknown numbers fail without discarding the assignment" {
    const alloc = std.testing.allocator;
    var episodes = [_]api.Episode{.{ .sort = 1, .name = "第一话" }};
    var files = [_]LocalFileInfo{ manualFile("first.mkv", 1), manualFile("second.mp4", 1) };
    try std.testing.expectError(error.DuplicateManualVideo, matchFilesToEpisodes(alloc, &episodes, &files, &util.default_video_exts, &util.default_subtitle_exts));
    for ([_][]const u8{ "other.mkv", "other.srt" }) |name| {
        files[1] = manualFile(name, 1.5);
        try std.testing.expectError(error.ManualEpisodeNotFound, matchFilesToEpisodes(alloc, &episodes, &files, &util.default_video_exts, &util.default_subtitle_exts));
    }
    files = .{ manualFile("first.zh.ass", 1), manualFile("second.zh.ass", 1) };
    try std.testing.expectError(error.DuplicateManualSubtitle, buildEpisodeCacheFromLocalFiles(alloc, &episodes, &files, &util.default_video_exts, &util.default_subtitle_exts, 1));
}

test "episode hints ignore release metadata and prioritize explicit and versioned numbers" {
    const cases = [_]struct { []const u8, f64 }{
        .{ "[桜都字幕组][少女 2024][01v2][1920x1080][HEVC-10bit][AAC 2.0][5A2D3B40]", 1 },
        .{ "【喵萌奶茶屋】 新番 第2季 第03话 [1080p][H.265][FLAC 2.0]", 3 },
        .{ "Title Season 2 - 04v3 [10 bit] [DDP 5.1] [23.976fps]", 4 },
        .{ "Title.S02E12.5v2.1080p.WEB-DL.AAC.2.0", 12.5 },
        .{ "[Group 2] Show (2024) [07.5] [720p] [x264] [DTS-HD MA 7.1]", 7.5 },
        .{ "Show [03] [AVC Hi10P] [FLAC 5.1ch]", 3 },
        .{ "Title - 08 [E-AC-3] [1280x720]", 8 },
        .{ "Show.S01E05 - 1080p", 5 },
        .{ "Title Episode 003 [10bit x265]", 3 },
        .{ "86 - 01 [1080p]", 1 },
        .{ "Show.S01E04.720", 4 },
        .{ "Show - OVA03", 3 },
        .{ "第2季 · 第11.5話", 11.5 },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed episode hint: {s}\n", .{case[0]});
        try std.testing.expectEqual(@as(?f64, case[1]), extractEpisodeNumber(case[0]));
    }
}

test "collections and conflicting or metadata-only names stay out of fallback matching" {
    const alloc = std.testing.allocator;
    const names = [_][]const u8{
        "[Group] Anime [01-12] [1080p].mkv",
        "Show S01E01-E12.zh.ass",
        "Show [01]～[12].mp4",
        "Show E01E02.mkv",
        "Show 第01话至第03话.mkv",
        "Show 第1-12集.mkv",
        "Show [全12集].mkv",
        "Show 合集.mkv",
        "Show [Batch].mkv",
        "Title [01] [02].mkv",
        "Show (2024) [1920x1080] [H.264] [10bit] [DDP 5.1].mkv",
        "Title 第2季 [AAC 2.0] [FLAC 5.1ch].ass",
    };
    var files: [names.len]LocalFileInfo = undefined;
    for (&files, names) |*file, name| {
        file.* = testFile(name);
        errdefer std.debug.print("misread episode hint: {s}\n", .{name});
        try std.testing.expectEqual(null, extractEpisodeNumber(file.name_only));
    }
    var episodes: api.EpisodeList = .empty;
    defer episodes.deinit(alloc);
    try episodes.append(alloc, .{ .sort = 1, .name = "开始" });
    var info = try buildTempSeasonInfoForRename(alloc, 1, "Show", episodes, &files, &util.default_video_exts, &util.default_subtitle_exts, "E");
    defer info.deinit(alloc);
    const first = info.episodes.get("E1").?;
    try std.testing.expectEqual(null, first.video_src);
    try std.testing.expectEqual(0, first.subtitles.count());

    files[0].manual_episode = 1;
    var chosen = try buildTempSeasonInfoForRename(alloc, 1, "Show", episodes, &files, &util.default_video_exts, &util.default_subtitle_exts, "E");
    defer chosen.deinit(alloc);
    try std.testing.expectEqualStrings(names[0], chosen.episodes.get("E1").?.video_src.?);
}

test "episode versions bind only their own subtitles and preserve language suffixes" {
    const alloc = std.testing.allocator;
    var episodes: api.EpisodeList = .empty;
    defer episodes.deinit(alloc);
    try episodes.appendSlice(alloc, &.{
        .{ .sort = 1, .name = "开始" },
        .{ .sort = 2, .name = "后续" },
        .{ .sort = 3, .name = "终章" },
    });
    var files = [_]LocalFileInfo{
        testFile("[A] Show [01].mkv"),
        testFile("[B] Show [01].mkv"),
        testFile("[A] Show [01].zh-Hans.forced.ass"),
        testFile("[B] Show [01].ja.ass"),
        testFile("Show [01].sc.ass"),
        testFile("a/Show.E02.mkv"),
        testFile("b/Show.E02.mkv"),
        testFile("b/Show.E02.zh-TW.srt"),
        testFile("a/Other.E02.ja.ass"),
        testFile("A.E03.mkv"),
        testFile("B.E03.mp4"),
        testFile("subs/B.E03.zh-Hans.forced.ass"),
    };
    for (0..2) |_| {
        std.mem.reverse(LocalFileInfo, &files);
        var info = try buildTempSeasonInfoForRename(alloc, 1, "Show", episodes, &files, &util.default_video_exts, &util.default_subtitle_exts, "E");
        defer info.deinit(alloc);
        const first = info.episodes.get("E1").?;
        try std.testing.expectEqualStrings("[A] Show [01].mkv", first.video_src.?);
        try std.testing.expectEqual(1, first.subtitles.count());
        try std.testing.expectEqualStrings("E1 - 开始.zh-Hans.forced.ass", first.subtitles.get("[A] Show [01].zh-Hans.forced.ass").?);
        const second = info.episodes.get("E2").?;
        try std.testing.expectEqualStrings("b/Show.E02.mkv", second.video_src.?);
        try std.testing.expectEqual(1, second.subtitles.count());
        try std.testing.expect(second.subtitles.contains("b/Show.E02.zh-TW.srt"));
        const third = info.episodes.get("E3").?;
        try std.testing.expectEqualStrings("B.E03.mp4", third.video_src.?);
        try std.testing.expect(third.subtitles.contains("subs/B.E03.zh-Hans.forced.ass"));
    }
    try std.testing.expectEqualStrings(".zh-Hans.forced.ass", getSubtitleSuffix("Other.E01.zh-Hans.forced.ass", "Title.E01"));
}

test "unnumbered subtitles follow the matching video together instead of filling missing episodes" {
    const t = std.testing;
    const alloc = t.allocator;
    var episodes: api.EpisodeList = .empty;
    defer episodes.deinit(alloc);
    try episodes.appendSlice(alloc, &.{
        .{ .sort = 1, .name = "First" },
        .{ .sort = 2, .name = "Final" },
        .{ .sort = 3, .name = "Extra" },
    });
    var files = [_]LocalFileInfo{
        testFile("E01.mkv"),
        testFile("Final.mkv"),
        testFile("Final.en.ass"),
        testFile("Final.zh-Hans.forced.srt"),
        testFile("subs/final.ja.ass"),
        testFile("Final【简体】.ass"),
        testFile("Another.ass"),
        testFile("Unrelated.srt"),
        testFile("Final - Alternate.ass"),
    };
    for (0..2) |_| {
        std.mem.reverse(LocalFileInfo, &files);
        var info = try buildTempSeasonInfoForRename(alloc, 1, "Show", episodes, &files, &util.default_video_exts, &util.default_subtitle_exts, "E");
        defer info.deinit(alloc);
        try t.expectEqual(0, info.episodes.get("E1").?.subtitles.count());
        const second = info.episodes.get("E2").?;
        try t.expectEqualStrings("Final.mkv", second.video_src.?);
        try t.expectEqual(4, second.subtitles.count());
        try t.expectEqualStrings("E2 - Final.en.ass", second.subtitles.get("Final.en.ass").?);
        try t.expectEqualStrings("E2 - Final.zh-Hans.forced.srt", second.subtitles.get("Final.zh-Hans.forced.srt").?);
        try t.expect(second.subtitles.contains("subs/final.ja.ass"));
        try t.expectEqualStrings("E2 - Final【简体】.ass", second.subtitles.get("Final【简体】.ass").?);
        try t.expectEqual(0, info.episodes.get("E3").?.subtitles.count());
    }
}

test "unnumbered subtitles with ambiguous stems stay unchanged and same-folder matches win" {
    const alloc = std.testing.allocator;
    var episodes: api.EpisodeList = .empty;
    defer episodes.deinit(alloc);
    try episodes.appendSlice(alloc, &.{ .{ .sort = 1, .name = "First" }, .{ .sort = 2, .name = "Next" } });
    var files = [_]LocalFileInfo{
        testFile("a/Clip.mkv"),
        manualFile("b/Clip.mkv", 2),
        testFile("b/Clip.zh.ass"),
        testFile("subs/Clip.en.ass"),
    };
    var info = try buildTempSeasonInfoForRename(alloc, 1, "Show", episodes, &files, &util.default_video_exts, &util.default_subtitle_exts, "E");
    defer info.deinit(alloc);
    try std.testing.expectEqual(0, info.episodes.get("E1").?.subtitles.count());
    const second = info.episodes.get("E2").?;
    try std.testing.expectEqual(1, second.subtitles.count());
    try std.testing.expect(second.subtitles.contains("b/Clip.zh.ass"));
}

test "unnumbered subtitle tags distinguish release labels from written Chinese and language variants" {
    const t = std.testing;
    var episodes: api.EpisodeList = .empty;
    defer episodes.deinit(t.allocator);
    try episodes.append(t.allocator, .{ .sort = 1, .name = "Final" });
    var files = [_]LocalFileInfo{
        testFile("Final.mkv"),
        testFile("Final.WEB.en.ass"),
        testFile("Final.BD.zh.ass"),
        testFile("Final.Cut.de.ass"),
        testFile("Final.web-DL.fr.srt"),
        testFile("Final【簡體】.ass"),
        testFile("Final.简体中文.ass"),
        testFile("Final.繁體中文.srt"),
    };
    var info = try buildTempSeasonInfoForRename(t.allocator, 1, "Show", episodes, &files, &util.default_video_exts, &util.default_subtitle_exts, "E");
    defer info.deinit(t.allocator);
    const subs = info.episodes.get("E1").?.subtitles;
    try t.expectEqual(3, subs.count());
    try t.expectEqualStrings("E1 - Final【簡體】.ass", subs.get("Final【簡體】.ass").?);
    try t.expectEqualStrings("E1 - Final.简体中文.ass", subs.get("Final.简体中文.ass").?);
    try t.expectEqualStrings("E1 - Final.繁體中文.srt", subs.get("Final.繁體中文.srt").?);
    try t.expect(hasSubtitleStem("Final.WEB", "Final.WEB.en"));
}

test "only the best matching encode gets credit for a shared subtitle prefix" {
    const t = std.testing;
    var episodes = [_]api.Episode{ .{ .sort = 1, .name = "First" }, .{ .sort = 2, .name = "Next" }, .{ .sort = 3, .name = "Last" } };
    var files = [_]LocalFileInfo{
        testFile("Show.E01.mkv"),
        testFile("Show.E01 - Remux.mkv"),
        testFile("Show.E01 - Remux.zh.srt"),
        testFile("Show.E02.mkv"),
        testFile("Show.E02.BD.mkv"),
        testFile("subs/Show.E02.BD.en.ass"),
        testFile("Show.E03.mkv"),
        testFile("Show.E03.en.mkv"),
        testFile("Show.E03.en.forced.ass"),
    };
    for (0..2) |_| {
        std.mem.reverse(LocalFileInfo, &files);
        var result = try matchFilesToEpisodes(t.allocator, &episodes, &files, &util.default_video_exts, &util.default_subtitle_exts);
        defer result.deinit(t.allocator);
        const first = result.matched.get(sortKey(1)).?;
        try t.expectEqualStrings("Show.E01 - Remux.mkv", first.video.?.rel_path);
        try t.expectEqual(1, first.subs.items.len);
        const second = result.matched.get(sortKey(2)).?;
        try t.expectEqualStrings("Show.E02.BD.mkv", second.video.?.rel_path);
        try t.expectEqual(1, second.subs.items.len);
        const third = result.matched.get(sortKey(3)).?;
        try t.expectEqualStrings("Show.E03.en.mkv", third.video.?.rel_path);
        try t.expectEqual(1, third.subs.items.len);
    }
}

test "only a complete contiguous season permits an automatic number offset" {
    const alloc = std.testing.allocator;
    var episodes = [_]api.Episode{ .{ .sort = 2, .name = "二" }, .{ .sort = 1, .name = "一" } };
    var files = [_]LocalFileInfo{ testFile("A.E14.mkv"), testFile("A.E13.mkv"), testFile("A.E14.fr.ass") };
    var complete = try matchFilesToEpisodes(alloc, &episodes, &files, &util.default_video_exts, &util.default_subtitle_exts);
    defer complete.deinit(alloc);
    try std.testing.expectEqualStrings("A.E13.mkv", complete.matched.get(sortKey(1)).?.video.?.rel_path);
    try std.testing.expectEqualStrings("A.E14.fr.ass", complete.matched.get(sortKey(2)).?.subs.items[0].rel_path);

    files[0] = testFile("A.E99.mkv");
    for ([_]usize{ 1, 3 }) |len| {
        var partial = try matchFilesToEpisodes(alloc, &episodes, files[0..len], &util.default_video_exts, &util.default_subtitle_exts);
        defer partial.deinit(alloc);
        try std.testing.expectEqual(null, partial.matched.get(sortKey(1)).?.video);
        try std.testing.expectEqual(null, partial.matched.get(sortKey(2)).?.video);
    }
}

test "manually selecting an edition protects its video and its own subtitles" {
    const alloc = std.testing.allocator;
    var episodes = [_]api.Episode{.{ .sort = 1, .name = "测试" }};
    var files = [_]LocalFileInfo{
        testFile("A.E01.mkv"),
        testFile("A.E01.zh.ass"),
        manualFile("B.E01.mkv", 1),
        testFile("B.E01.en.ass"),
        manualFile("A.E01.ja.ass", 1),
    };
    var result = try matchFilesToEpisodes(alloc, &episodes, &files, &util.default_video_exts, &util.default_subtitle_exts);
    defer result.deinit(alloc);
    const ep = result.matched.get(sortKey(1)).?;
    try std.testing.expectEqualStrings("B.E01.mkv", ep.video.?.rel_path);
    try std.testing.expectEqual(2, ep.subs.items.len);
    try std.testing.expectEqualStrings("A.E01.ja.ass", ep.subs.items[0].rel_path);
    try std.testing.expectEqualStrings("B.E01.en.ass", ep.subs.items[1].rel_path);
}

test "a complete set of overlapping episode numbers uses one convention for videos and subtitles" {
    const t = std.testing;
    var episodes = [_]api.Episode{
        .{ .sort = 3, .number = 1, .name = "Start" },
        .{ .sort = 4, .number = 2, .name = "Next" },
        .{ .sort = 5, .number = 3, .name = "More" },
        .{ .sort = 6, .number = 4, .name = "End" },
    };
    var local = [_]LocalFileInfo{
        testFile("E01.mkv"), testFile("E02.mkv"), testFile("E03.mkv"), testFile("E04.mkv"), testFile("E03.zh.ass"),
    };
    var global = [_]LocalFileInfo{
        testFile("S02E03.mkv"), testFile("S02E04.mkv"), testFile("S02E05.mkv"), testFile("S02E06.mkv"), testFile("S02E03.en.ass"),
    };
    for (0..2) |_| {
        std.mem.reverse(LocalFileInfo, &local);
        std.mem.reverse(LocalFileInfo, &global);
        var by_ep = try matchFilesToEpisodes(t.allocator, &episodes, &local, &util.default_video_exts, &util.default_subtitle_exts);
        defer by_ep.deinit(t.allocator);
        var by_sort = try matchFilesToEpisodes(t.allocator, &episodes, &global, &util.default_video_exts, &util.default_subtitle_exts);
        defer by_sort.deinit(t.allocator);
        for (episodes) |ep| {
            try t.expect(by_ep.matched.get(sortKey(ep.sort)).?.video != null);
            try t.expect(by_sort.matched.get(sortKey(ep.sort)).?.video != null);
        }
        const fifth = by_ep.matched.get(sortKey(5)).?;
        try t.expectEqualStrings("E03.mkv", fifth.video.?.rel_path);
        try t.expectEqualStrings("E03.zh.ass", fifth.subs.items[0].rel_path);
        const third = by_sort.matched.get(sortKey(3)).?;
        try t.expectEqualStrings("S02E03.mkv", third.video.?.rel_path);
        try t.expectEqualStrings("S02E03.en.ass", third.subs.items[0].rel_path);
    }

    // Sparse lists keep the per-file rule. Explicit corrections always refer to sort.
    var sparse = [_]LocalFileInfo{ testFile("E03.mkv"), testFile("S02E04.mkv") };
    var partial = try matchFilesToEpisodes(t.allocator, &episodes, &sparse, &util.default_video_exts, &util.default_subtitle_exts);
    defer partial.deinit(t.allocator);
    try t.expectEqualStrings("E03.mkv", partial.matched.get(sortKey(3)).?.video.?.rel_path);
    try t.expectEqualStrings("S02E04.mkv", partial.matched.get(sortKey(6)).?.video.?.rel_path);
    local[2].manual_episode = 3;
    var manual = try matchFilesToEpisodes(t.allocator, &episodes, &local, &util.default_video_exts, &util.default_subtitle_exts);
    defer manual.deinit(t.allocator);
    try t.expectEqualStrings("E03.mkv", manual.matched.get(sortKey(3)).?.video.?.rel_path);
    try t.expectEqualStrings("E04.mkv", manual.matched.get(sortKey(6)).?.video.?.rel_path);
}

test "Bangumi season numbering maps incomplete sequels and fractional OVAs without inventing offsets" {
    const t = std.testing;
    const alloc = t.allocator;
    var episodes = [_]api.Episode{
        .{ .sort = 29, .number = 1, .name = "Start" },
        .{ .sort = 30, .number = 2, .name = "Next" },
        .{ .sort = 31, .number = 3, .name = "End" },
    };
    var files = [_]LocalFileInfo{ testFile("作品S02E01.mkv"), testFile("S02E01.zh.ass"), testFile("Show E31.en.ass") };
    var result = try matchFilesToEpisodes(alloc, &episodes, &files, &util.default_video_exts, &util.default_subtitle_exts);
    defer result.deinit(alloc);
    try t.expectEqualStrings("作品S02E01.mkv", result.matched.get(sortKey(29)).?.video.?.rel_path);
    try t.expectEqual(1, result.matched.get(sortKey(29)).?.subs.items.len);
    try t.expectEqual(null, result.matched.get(sortKey(30)).?.video);
    try t.expectEqual(1, result.matched.get(sortKey(31)).?.subs.items.len);

    episodes[0].sort = 11.5;
    files[0] = testFile("冰菓 OVA 01.mkv");
    var ova = try matchFilesToEpisodes(alloc, episodes[0..1], files[0..1], &util.default_video_exts, &util.default_subtitle_exts);
    defer ova.deinit(alloc);
    try t.expect(ova.matched.get(sortKey(11.5)).?.video != null);
    episodes[1].number = 1;
    var ambiguous = try matchFilesToEpisodes(alloc, &episodes, files[0..1], &util.default_video_exts, &util.default_subtitle_exts);
    defer ambiguous.deinit(alloc);
    try t.expect(ambiguous.matched.get(sortKey(11.5)).?.video == null);
    files[0].manual_episode = 1;
    try t.expectError(error.ManualEpisodeNotFound, matchFilesToEpisodes(alloc, &episodes, files[0..1], &util.default_video_exts, &util.default_subtitle_exts));
}
