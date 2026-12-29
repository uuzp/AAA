const std = @import("std");

const api = @import("../../services/api.zig");
const log = @import("../log.zig");
const model = @import("model.zig");
const scan = @import("../scan.zig");
const util = @import("../util.zig");

pub const CachedEpisodeInfo = model.CachedEpisodeInfo;
pub const CachedSeasonInfo = model.CachedSeasonInfo;
pub const LocalFileInfo = scan.LocalFileInfo;

pub const EpisodeMatch = struct {
    video: ?LocalFileInfo = null,
    subs: std.ArrayList(LocalFileInfo) = .empty,
};

pub const MatchResult = struct {
    matched: std.AutoHashMap(u64, EpisodeMatch),
    status: []Status,
    has_exact_match: bool = false,

    const Status = enum { unnumbered, unknown_number, matched };

    /// 释放临时匹配表；文件信息本身由扫描结果持有。
    pub fn deinit(self: *MatchResult, alloc: std.mem.Allocator) void {
        var iter = self.matched.iterator();
        while (iter.next()) |entry| entry.value_ptr.subs.deinit(alloc);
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

/// 计算字幕文件相对视频 base 的“后缀部分”（保留语言/版本等信息）。
pub fn getSubtitleSuffix(sub_filename: []const u8, video_base: []const u8) []const u8 {
    if (video_base.len > 0 and std.ascii.startsWithIgnoreCase(sub_filename, video_base)) {
        const boundary_ok = sub_filename.len == video_base.len or sub_filename[video_base.len] == '.';
        if (boundary_ok) return sub_filename[video_base.len..];
    }

    const last_dot = std.mem.findScalarLast(u8, sub_filename, '.') orelse return "";
    if (last_dot == 0) return sub_filename[last_dot..];

    if (std.mem.findScalarLast(u8, sub_filename[0..last_dot], '.')) |previous| {
        const tag = sub_filename[previous + 1 .. last_dot];
        // 没有同名视频时，不要把原始集号误当作语言后缀。
        if (extractEpisodeNumber(tag) == null) return sub_filename[previous..];
    }
    return sub_filename[last_dot..];
}

/// 例如 E12.5 是小数集号，E12.1080p 的点则只是分隔符。
fn episodeDigits(name: []const u8, start: usize) ?struct { value: f64, end: usize } {
    if (start >= name.len or !std.ascii.isDigit(name[start])) return null;
    var end = start + 1;
    while (end < name.len and std.ascii.isDigit(name[end])) end += 1;
    if (end + 1 < name.len and name[end] == '.' and std.ascii.isDigit(name[end + 1])) {
        var frac_end = end + 2;
        while (frac_end < name.len and std.ascii.isDigit(name[frac_end])) frac_end += 1;
        if (frac_end - end <= 4 and (frac_end == name.len or !std.ascii.isAlphabetic(name[frac_end]))) end = frac_end;
    }
    const number = std.fmt.parseFloat(f64, name[start..end]) catch return null;
    if (!std.math.isFinite(number) or number > std.math.maxInt(i32)) return null;
    return .{ .value = number, .end = end };
}

/// 显式的季集号优先，再匹配第 xx 话、Ep12、SP1，最后才采用独立的数字段。
pub fn extractEpisodeNumber(name: []const u8) ?f64 {
    for (name, 0..) |c, i| {
        if (std.ascii.toLower(c) != 's') continue;
        var j = i + 1;
        while (j < name.len and std.ascii.isDigit(name[j])) j += 1;
        if (j == i + 1 or j == name.len or std.ascii.toLower(name[j]) != 'e') continue;
        if (episodeDigits(name, j + 1)) |ep| return ep.value;
    }
    if (std.mem.find(u8, name, "第")) |p| {
        if (episodeDigits(name, p + "第".len)) |ep| {
            for ([_][]const u8{ "话", "話", "集", "回" }) |suffix| {
                if (std.mem.startsWith(u8, name[ep.end..], suffix)) return ep.value;
            }
        }
    }
    for (name, 0..) |c, i| {
        const lower = std.ascii.toLower(c);
        if (lower == 'e') {
            if (episodeDigits(name, i + 1)) |ep| return ep.value;
        } else if (lower == 'p' and i > 0) {
            const prev = std.ascii.toLower(name[i - 1]);
            if (prev != 'e' and prev != 's') continue;
            if (episodeDigits(name, i + 1)) |ep| return ep.value;
        }
    }
    var it = std.mem.tokenizeAny(u8, name, " []-_.(){}");
    while (it.next()) |tok| {
        if (std.mem.findNone(u8, tok, "0123456789") != null) continue;
        const start = it.index - tok.len;
        const ep = episodeDigits(name, start) orelse continue;
        if (ep.value <= 0 or ep.value > 500) continue;
        if (ep.value == 264 or ep.value == 265 or ep.value == 420 or ep.value == 480) continue;
        return ep.value;
    }
    return null;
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
    for (episodes) |ep| result.matched.putAssumeCapacity(sortKey(ep.sort), .{});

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

    // 按集号直接查询；文件名只解析一次，不再为每集扫描整份文件列表。
    for (localFiles, 0..) |f, idx| {
        if (f.manual_episode != null) continue;
        const num = extractEpisodeNumber(f.name_only) orelse continue;
        const m = result.matched.getPtr(sortKey(num)) orelse {
            result.status[idx] = .unknown_number;
            continue;
        };
        if (isVideoExt(f.ext, videoExts)) {
            // 相同集号的不同压制版本不可兜底分到其它集。稳定选一个，其余保留原名。
            if (m.video == null or (m.video.?.manual_episode == null and naturalLessThan({}, f, m.video.?))) m.video = f;
        } else if (isSubtitleExt(f.ext, subtitleExts)) {
            try m.subs.append(alloc, f);
        } else continue;
        result.status[idx] = .matched;
        result.has_exact_match = true;
    }
    return result;
}

/// 对剩余未匹配文件做“顺序兜底分配”：按自然排序把视频/字幕依次分配给 episode。
fn assignRemainingFiles(
    alloc: std.mem.Allocator,
    matched: *std.AutoHashMap(u64, EpisodeMatch),
    remainingVideos: []LocalFileInfo,
    remainingSubs: []LocalFileInfo,
    episodes: []api.Episode,
) !void {
    if (remainingVideos.len == 0 and remainingSubs.len == 0) return;
    var videoIdx: usize = 0;
    var subIdx: usize = 0;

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

    for (eps) |ep| {
        const ep_key = sortKey(ep.sort);

        if (matched.getPtr(ep_key)) |m| {
            if (m.video == null and videoIdx < remainingVideos.len) {
                m.video = remainingVideos[videoIdx];
                videoIdx += 1;
            }
            if (m.subs.items.len == 0 and subIdx < remainingSubs.len) {
                try m.subs.append(alloc, remainingSubs[subIdx]);
                subIdx += 1;
            }
        }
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
            for (m.subs.items, 0..) |sub, index| {
                const filename = std.Io.Dir.path.basename(sub.rel_path);
                const stem = if (m.video) |video| video.name_only else "";
                const suffix = getSubtitleSuffix(filename, stem);
                const dst = try destination(alloc, sub.rel_path, base, suffix);
                errdefer alloc.free(dst);
                // 手动字幕排在自动字幕之前。仅在最终文件名冲突时保留手动项，
                // 其他语言、格式或子目录下的字幕仍可同时匹配。
                if (manualSubtitleClaims(m.subs.items[0..index], &info, dst)) {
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

fn manualSubtitleClaims(previous: []const LocalFileInfo, info: *const CachedEpisodeInfo, dst: []const u8) bool {
    for (previous) |other| {
        if (other.manual_episode == null) break;
        const earlier = info.subtitles.get(other.rel_path).?;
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
    var remainingSubs = std.ArrayList(LocalFileInfo).empty;
    defer remainingSubs.deinit(alloc);

    for (localFiles, 0..) |f, idx| {
        // 整季编号偏移时保留顺序兜底；已有同号命中时，不把 E04 填入缺失的 E02。
        switch (matched_used.status[idx]) {
            .matched => continue,
            .unknown_number => if (matched_used.has_exact_match) continue,
            .unnumbered => {},
        }
        if (isVideoExt(f.ext, videoExts)) {
            try remainingVideos.append(alloc, f);
        } else if (isSubtitleExt(f.ext, subtitleExts)) {
            try remainingSubs.append(alloc, f);
        }
    }

    std.sort.block(LocalFileInfo, remainingVideos.items, {}, naturalLessThan);
    std.sort.block(LocalFileInfo, remainingSubs.items, {}, naturalLessThan);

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
