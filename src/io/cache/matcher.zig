const std = @import("std");

const api = @import("../../services/api.zig");
const model = @import("model.zig");
const scan = @import("../scan.zig");
const util = @import("../util.zig");

pub const CachedEpisodeInfo = model.CachedEpisodeInfo;
pub const CachedSeasonInfo = model.CachedSeasonInfo;
pub const LocalFileInfo = scan.LocalFileInfo;

pub const EpisodeMatch = struct {
    video: ?LocalFileInfo,
    subs: []LocalFileInfo,
};

pub const MatchResult = struct {
    matched: std.AutoHashMap(u64, EpisodeMatch),
    used: std.AutoHashMap(usize, void),

    /// 释放匹配结果中的临时分配（key、subs slice、hashmap）。
    pub fn deinit(self: *MatchResult, alloc: std.mem.Allocator) void {
        var iter = self.matched.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.subs.len > 0) {
                alloc.free(entry.value_ptr.subs);
            }
        }
        self.matched.deinit();
        self.used.deinit();
    }
};

/// 将 episode.sort 映射为可稳定哈希/比较的 key。
///
/// 说明：直接用 float 作为 hash key 容易遇到 NaN/-0 等边界；这里用 bitcast 的 u64 做精确键。
fn sortKey(sort: f64) u64 {
    return @bitCast(sort);
}

/// 将字符串按“数字段/非数字段”切分，用于自然排序（e.g. 2 < 10）。
pub fn splitAlphaNumeric(alloc: std.mem.Allocator, s: []const u8) ![][]const u8 {
    if (s.len == 0) return &[_][]const u8{};
    var parts = std.ArrayList([]const u8).empty;
    errdefer parts.deinit(alloc);

    var start: usize = 0;
    var is_digit = std.ascii.isDigit(s[0]);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const d = std.ascii.isDigit(s[i]);
        if (d != is_digit) {
            try parts.append(alloc, s[start..i]);
            start = i;
            is_digit = d;
        }
    }
    if (start < s.len) try parts.append(alloc, s[start..]);
    return parts.toOwnedSlice(alloc);
}

/// 对本地文件做自然排序比较：先按 name_only 的数字段，再按扩展名。
pub fn naturalCompare(a: LocalFileInfo, b: LocalFileInfo) i32 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const lowerA = util.asciiLowerCopy(alloc, a.name_only) catch return 0;
    const lowerB = util.asciiLowerCopy(alloc, b.name_only) catch return 0;

    const partsA = splitAlphaNumeric(alloc, lowerA) catch return 0;
    const partsB = splitAlphaNumeric(alloc, lowerB) catch return 0;

    const min_len = @min(partsA.len, partsB.len);
    var i: usize = 0;
    while (i < min_len) : (i += 1) {
        const pa = partsA[i];
        const pb = partsB[i];
        const pa_num = std.fmt.parseInt(i32, pa, 10) catch null;
        const pb_num = std.fmt.parseInt(i32, pb, 10) catch null;
        if (pa_num != null and pb_num != null) {
            if (pa_num.? < pb_num.?) return -1;
            if (pa_num.? > pb_num.?) return 1;
        } else {
            const cmp = std.mem.order(u8, pa, pb);
            if (cmp == .lt) return -1;
            if (cmp == .gt) return 1;
        }
    }

    if (partsA.len < partsB.len) return -1;
    if (partsA.len > partsB.len) return 1;

    const lowerExtA = util.asciiLowerCopy(alloc, a.ext) catch return 0;
    const lowerExtB = util.asciiLowerCopy(alloc, b.ext) catch return 0;
    const ext_cmp = std.mem.order(u8, lowerExtA, lowerExtB);
    return switch (ext_cmp) {
        .lt => -1,
        .gt => 1,
        else => 0,
    };
}

/// `std.sort` 使用的 lessThan 适配器。
fn naturalLessThan(_: void, a: LocalFileInfo, b: LocalFileInfo) bool {
    return naturalCompare(a, b) < 0;
}

/// ASCII 忽略大小写的全量替换（返回 owned slice）。
fn replaceCaseInsensitiveAll(alloc: std.mem.Allocator, input: []const u8, token: []const u8, replacement: []const u8) ![]u8 {
    var lower_in = try util.asciiLowerCopy(alloc, input);
    defer alloc.free(lower_in);
    const lower_tok = try util.asciiLowerCopy(alloc, token);
    defer alloc.free(lower_tok);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);

    var i: usize = 0;
    while (i < input.len) {
        if (i + token.len <= input.len and std.mem.eql(u8, lower_in[i .. i + token.len], lower_tok)) {
            try out.appendSlice(alloc, replacement);
            i += token.len;
        } else {
            try out.append(alloc, input[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

/// 清理文件名中的常见编码/清晰度/来源 token，并统一分隔符为 '.'。
pub fn getCleanedBaseName(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    var buf = try alloc.dupe(u8, name);
    const tokens = [_][]const u8{ "1080p", "720p", "2160p", "4k", "x265", "h265", "x264", "h264", "avc", "hevc", "flac", "aac", "ac3", "dts", "opus", "bdrip", "bluray", "web-dl", "webrip", "hdtv" };
    for (tokens) |tok| {
        const tmp = try replaceCaseInsensitiveAll(alloc, buf, tok, "");
        alloc.free(buf);
        buf = tmp;
    }

    const buf_to_free = buf;
    defer alloc.free(buf_to_free);

    while (true) {
        if (buf.len == 0) break;
        const last_dash = std.mem.lastIndexOfScalar(u8, buf, '-') orelse break;
        if (last_dash + 1 < buf.len and std.ascii.isAlphanumeric(buf[last_dash + 1])) {
            buf = buf[0..last_dash];
        } else break;
    }
    while (true) {
        if (buf.len == 0) break;
        const last_us = std.mem.lastIndexOfScalar(u8, buf, '_') orelse break;
        if (last_us + 1 < buf.len and std.ascii.isAlphanumeric(buf[last_us + 1])) {
            buf = buf[0..last_us];
        } else break;
    }

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    var last_is_sep = false;
    for (buf) |c| {
        const is_sep = c == ' ' or c == '.' or c == '_' or c == '-';
        if (is_sep) {
            if (!last_is_sep) try out.append(alloc, '.');
            last_is_sep = true;
        } else {
            try out.append(alloc, c);
            last_is_sep = false;
        }
    }

    while (out.items.len > 0 and out.items[0] == '.') {
        const items = try out.toOwnedSlice(alloc);
        defer alloc.free(items);
        try out.appendSlice(alloc, items[1..]);
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '.') _ = out.pop();
    return out.toOwnedSlice(alloc);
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
    if (std.mem.startsWith(u8, sub_filename, video_base)) {
        const boundary_ok = sub_filename.len == video_base.len or sub_filename[video_base.len] == '.';
        if (boundary_ok) return sub_filename[video_base.len..];
    }

    const last_dot = std.mem.lastIndexOfScalar(u8, sub_filename, '.') orelse return "";
    if (last_dot == 0) return sub_filename[last_dot..];

    var i: isize = @as(isize, @intCast(last_dot)) - 1;
    while (i >= 0) : (i -= 1) {
        if (sub_filename[@intCast(i)] == '.') return sub_filename[@intCast(i)..];
    }
    return sub_filename[last_dot..];
}

/// 从文件名里抽取“可能的集号”（支持 SxxEyy/第xx话/Ep12/纯数字等）。
pub fn extractEpisodeNumber(name: []const u8) ?f64 {
    if (name.len == 0) return null;

    const is_noise_number = struct {
        /// 过滤常见“噪声数字”（分辨率/编码号等），避免误识别为集号。
        fn run(n: i32) bool {
            return n == 1920 or n == 1080 or n == 720 or n == 2160 or n == 480 or n == 1440 or n == 1280 or n == 265 or n == 264 or n == 420;
        }
    };

    const parseDigits = struct {
        /// 从 start 起解析连续数字，返回值与结束位置；失败返回 null。
        fn run(s: []const u8, start: usize) ?struct { val: i32, end: usize } {
            if (start >= s.len or !std.ascii.isDigit(s[start])) return null;
            var i: usize = start;
            while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
            const v = std.fmt.parseInt(i32, s[start..i], 10) catch return null;
            return .{ .val = v, .end = i };
        }
    };

    var i: usize = 0;
    while (i + 3 < name.len) : (i += 1) {
        const c = name[i];
        if (c != 'S' and c != 's') continue;
        const sdigits = parseDigits.run(name, i + 1) orelse continue;
        const j = sdigits.end;
        if (j >= name.len) continue;
        if (name[j] != 'E' and name[j] != 'e') continue;
        const edigits = parseDigits.run(name, j + 1) orelse continue;
        if (edigits.val > 0 and edigits.val <= 500 and !is_noise_number.run(edigits.val)) return @floatFromInt(edigits.val);
    }

    if (std.mem.indexOf(u8, name, "第")) |p| {
        const d = parseDigits.run(name, p + "第".len);
        if (d) |dd| {
            if (dd.end < name.len and (std.mem.startsWith(u8, name[dd.end..], "话") or std.mem.startsWith(u8, name[dd.end..], "話") or std.mem.startsWith(u8, name[dd.end..], "集") or std.mem.startsWith(u8, name[dd.end..], "回"))) {
                if (dd.val > 0 and dd.val <= 500 and !is_noise_number.run(dd.val)) return @floatFromInt(dd.val);
            }
        }
    }

    i = 0;
    while (i + 1 < name.len) : (i += 1) {
        const c = name[i];
        if (c == 'E' or c == 'e') {
            const d = parseDigits.run(name, i + 1) orelse continue;
            if (d.val > 0 and d.val <= 500 and !is_noise_number.run(d.val)) return @floatFromInt(d.val);
        }
        if ((c == 'P' or c == 'p') and i > 0 and (name[i - 1] == 'E' or name[i - 1] == 'e')) {
            const d = parseDigits.run(name, i + 1) orelse continue;
            if (d.val > 0 and d.val <= 500 and !is_noise_number.run(d.val)) return @floatFromInt(d.val);
        }
    }

    var it = std.mem.tokenizeAny(u8, name, " []-_.(){}");
    while (it.next()) |tok| {
        if (tok.len == 0) continue;
        var num_tok = tok;
        if (num_tok.len > 2 and (num_tok[0] == 'E' or num_tok[0] == 'e') and std.ascii.isDigit(num_tok[1])) {
            num_tok = num_tok[1..];
        } else if (num_tok.len > 3 and (num_tok[0] == 'S' or num_tok[0] == 's') and (num_tok[1] == 'P' or num_tok[1] == 'p') and std.ascii.isDigit(num_tok[2])) {
            // 支持 SP01 / sp1 之类的特典集号。
            num_tok = num_tok[2..];
        }
        const val = std.fmt.parseFloat(f64, num_tok) catch continue;
        if (val == 0) continue;
        const iv: i32 = @intFromFloat(val);
        if (iv <= 0 or iv > 500) continue;
        if (is_noise_number.run(iv)) continue;
        return val;
    }

    return null;
}

/// 把 Bangumi 的 sort 格式化成“前缀 + 数字”：如 E01 / SP01。
///
/// - prefix：建议使用 "E"（正片）或 "SP"（特典）
/// - 位数由 total 推断
pub fn formatEpisodeNumberWithPrefix(sort: f64, total: i32, prefix: []const u8, alloc: std.mem.Allocator) ![]u8 {
    const sort_int: i32 = @intFromFloat(sort);
    const sort_int_f: f64 = @floatFromInt(sort_int);
    const has_frac = @abs(sort - sort_int_f) >= 0.0001;

    var digits: usize = 1;
    if (total >= 10000) digits = 5 else if (total >= 1000) digits = 4 else if (total >= 100) digits = 3 else if (total >= 10) digits = 2;

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    try buf.appendSlice(alloc, prefix);
    const num_text = std.fmt.allocPrint(alloc, "{d}", .{sort_int}) catch return error.OutOfMemory;
    defer alloc.free(num_text);

    const need_zero = if (digits > num_text.len) digits - num_text.len else 0;
    var zi: usize = 0;
    while (zi < need_zero) : (zi += 1) try buf.append(alloc, '0');
    try buf.appendSlice(alloc, num_text);

    if (has_frac) try buf.print(alloc, "{d}", .{sort - sort_int_f});
    return buf.toOwnedSlice(alloc);
}

/// 正片默认使用 E 前缀。
pub fn formatEpisodeNumber(sort: f64, total: i32, alloc: std.mem.Allocator) ![]u8 {
    return formatEpisodeNumberWithPrefix(sort, total, "E", alloc);
}

/// 两个字符串的粗相似度分数（0~1，近似 LCS 思路的线性扫描）。
pub fn similarityScore(a: []const u8, b: []const u8) f64 {
    if (a.len == 0 or b.len == 0) return 0;

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const la = util.asciiLowerCopy(alloc, a) catch return 0;
    const lb = util.asciiLowerCopy(alloc, b) catch return 0;

    var i: usize = 0;
    var j: usize = 0;
    var lcs: usize = 0;
    while (i < la.len and j < lb.len) {
        if (la[i] == lb[j]) {
            lcs += 1;
            i += 1;
            j += 1;
        } else if (la.len - i > lb.len - j) {
            i += 1;
        } else {
            j += 1;
        }
    }

    const num: f64 = @floatFromInt(lcs);
    const denom: f64 = @floatFromInt(std.math.max(la.len, lb.len));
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
/// 策略：优先根据文件名抽取的集号进行确定匹配；未匹配到的文件留给后续兜底分配。
pub fn matchFilesToEpisodes(
    alloc: std.mem.Allocator,
    episodes: []api.Episode,
    localFiles: []LocalFileInfo,
    videoExts: []const []const u8,
    subtitleExts: []const []const u8,
) !MatchResult {
    var matched = std.AutoHashMap(u64, EpisodeMatch).init(alloc);
    var used = std.AutoHashMap(usize, void).init(alloc);

    for (episodes) |ep| {
        const key = sortKey(ep.sort);
        if (matched.contains(key)) continue;
        try matched.put(key, .{ .video = null, .subs = &[_]LocalFileInfo{} });
    }

    for (episodes) |ep| {
        const ep_int: i64 = @intFromFloat(ep.sort);
        const ep_int_f: f64 = @floatFromInt(ep_int);
        if (@abs(ep.sort - ep_int_f) < 0.001 and ep.sort >= 1.0) {
            const ep_num = ep.sort;
            const ep_key = sortKey(ep_num);

            for (localFiles, 0..) |f, idx| {
                if (used.contains(idx)) continue;
                const epOpt = extractEpisodeNumber(f.name_only);
                if (epOpt) |num| {
                    if (@abs(num - ep_num) < 0.001) {
                        if (isVideoExt(f.ext, videoExts)) {
                            if (matched.getPtr(ep_key)) |m| {
                                if (m.video == null) {
                                    m.video = f;
                                    try used.put(idx, {});
                                }
                            }
                        } else if (isSubtitleExt(f.ext, subtitleExts)) {
                            if (matched.getPtr(ep_key)) |m| {
                                var list = std.ArrayList(LocalFileInfo).empty;
                                if (m.subs.len > 0) {
                                    try list.appendSlice(alloc, m.subs);
                                    alloc.free(m.subs);
                                }
                                try list.append(alloc, f);
                                m.subs = try list.toOwnedSlice(alloc);
                                try used.put(idx, {});
                            }
                        }
                    }
                }
            }
        }
    }

    for (episodes) |ep| {
        const ep_num = ep.sort;
        const ep_key = sortKey(ep_num);

        const ep_num_int: i64 = @intFromFloat(ep_num);
        const ep_num_int_f: f64 = @floatFromInt(ep_num_int);
        if (@abs(ep_num - ep_num_int_f) >= 0.001 or ep_num == 0.0) {
            for (localFiles, 0..) |f, idx| {
                if (used.contains(idx)) continue;
                const epOpt = extractEpisodeNumber(f.name_only);
                if (epOpt) |num| {
                    if (@abs(num - ep_num) < 0.001) {
                        if (isVideoExt(f.ext, videoExts)) {
                            if (matched.getPtr(ep_key)) |m| {
                                if (m.video == null) {
                                    m.video = f;
                                    try used.put(idx, {});
                                }
                            }
                        } else if (isSubtitleExt(f.ext, subtitleExts)) {
                            if (matched.getPtr(ep_key)) |m| {
                                var list = std.ArrayList(LocalFileInfo).empty;
                                if (m.subs.len > 0) {
                                    try list.appendSlice(alloc, m.subs);
                                    alloc.free(m.subs);
                                }
                                try list.append(alloc, f);
                                m.subs = try list.toOwnedSlice(alloc);
                                try used.put(idx, {});
                            }
                        }
                    }
                }
            }
        }
    }

    return .{ .matched = matched, .used = used };
}

/// 对剩余未匹配文件做“顺序兜底分配”：按自然排序把视频/字幕依次分配给 episode。
fn assignRemainingFiles(
    alloc: std.mem.Allocator,
    matched: *std.AutoHashMap(u64, EpisodeMatch),
    used: *std.AutoHashMap(usize, void),
    remainingVideos: []LocalFileInfo,
    remainingSubs: []LocalFileInfo,
    episodes: []api.Episode,
) !void {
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
                try used.put(videoIdx, {});
                videoIdx += 1;
            }
            if (m.subs.len == 0 and subIdx < remainingSubs.len) {
                var list = std.ArrayList(LocalFileInfo).empty;
                defer list.deinit(alloc);
                try list.append(alloc, remainingSubs[subIdx]);
                m.subs = try list.toOwnedSlice(alloc);
                try used.put(subIdx, {});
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

    for (episodes) |ep| {
        const key = try formatEpisodeNumberWithPrefix(ep.sort, total, prefix, alloc);
        const ep_key = sortKey(ep.sort);

        const cleanEpName = try util.sanitizeFilename(alloc, ep.name);
        defer alloc.free(cleanEpName);
        const newBaseName = try std.fmt.allocPrint(alloc, "{s} - {s}", .{ key, cleanEpName });
        defer alloc.free(newBaseName);

        var video_src: ?[]const u8 = null;
        var video_dst: ?[]const u8 = null;
        var subtitles = std.StringHashMap([]const u8).init(alloc);
        errdefer {
            if (video_src) |v| alloc.free(v);
            if (video_dst) |v| alloc.free(v);
            var it = subtitles.iterator();
            while (it.next()) |e| {
                alloc.free(e.key_ptr.*);
                alloc.free(e.value_ptr.*);
            }
            subtitles.deinit();
        }

        var video_stem: []const u8 = "";
        if (matched.get(ep_key)) |m| {
            if (m.video) |v| {
                video_stem = v.name_only;
                video_src = try alloc.dupe(u8, v.rel_path);

                const dst_file = try std.fmt.allocPrint(alloc, "{s}{s}", .{ newBaseName, v.ext });
                defer alloc.free(dst_file);
                if (std.fs.path.dirname(v.rel_path)) |dirp| {
                    video_dst = try std.fs.path.join(alloc, &[_][]const u8{ dirp, dst_file });
                } else {
                    video_dst = try alloc.dupe(u8, dst_file);
                }
            } else if (m.subs.len > 0) {
                video_stem = m.subs[0].name_only;
            }

            for (m.subs) |s| {
                const src_sub = try alloc.dupe(u8, s.rel_path);

                const sub_base = std.fs.path.basename(s.rel_path);
                const suffix = getSubtitleSuffix(sub_base, if (video_stem.len > 0) video_stem else s.name_only);

                const dst_file = try std.fmt.allocPrint(alloc, "{s}{s}", .{ newBaseName, suffix });
                defer alloc.free(dst_file);
                const dst_sub = if (std.fs.path.dirname(s.rel_path)) |dirp|
                    try std.fs.path.join(alloc, &[_][]const u8{ dirp, dst_file })
                else
                    try alloc.dupe(u8, dst_file);

                subtitles.put(src_sub, dst_sub) catch {
                    alloc.free(src_sub);
                    alloc.free(dst_sub);
                };
            }
        }

        if (result.getPtr(key)) |old_entry| {
            alloc.free(key);
            old_entry.deinit(alloc);
            old_entry.* = .{
                .bangumi_sort = ep.sort,
                .bangumi_name = try alloc.dupe(u8, ep.name),
                .video_src = video_src,
                .video_dst = video_dst,
                .subtitles = subtitles,
            };
        } else {
            try result.put(key, .{
                .bangumi_sort = ep.sort,
                .bangumi_name = try alloc.dupe(u8, ep.name),
                .video_src = video_src,
                .video_dst = video_dst,
                .subtitles = subtitles,
            });
        }
    }

    return result;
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
    var matched_used = try matchFilesToEpisodes(alloc, episodes, localFiles, videoExts, subtitleExts);
    defer matched_used.deinit(alloc);

    var remainingVideos = std.ArrayList(LocalFileInfo).empty;
    defer remainingVideos.deinit(alloc);
    var remainingSubs = std.ArrayList(LocalFileInfo).empty;
    defer remainingSubs.deinit(alloc);

    for (localFiles, 0..) |f, idx| {
        if (matched_used.used.contains(idx)) continue;
        if (isVideoExt(f.ext, videoExts)) {
            try remainingVideos.append(alloc, f);
        } else if (isSubtitleExt(f.ext, subtitleExts)) {
            try remainingSubs.append(alloc, f);
        }
    }

    std.sort.block(LocalFileInfo, remainingVideos.items, {}, naturalLessThan);
    std.sort.block(LocalFileInfo, remainingSubs.items, {}, naturalLessThan);

    try assignRemainingFiles(alloc, &matched_used.matched, &matched_used.used, remainingVideos.items, remainingSubs.items, episodes);

    return try buildEpisodeCache(alloc, &matched_used.matched, episodes, total, "E");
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
        if (matched_used.used.contains(idx)) continue;
        if (isVideoExt(f.ext, videoExts)) {
            try remainingVideos.append(alloc, f);
        } else if (isSubtitleExt(f.ext, subtitleExts)) {
            try remainingSubs.append(alloc, f);
        }
    }

    std.sort.block(LocalFileInfo, remainingVideos.items, {}, naturalLessThan);
    std.sort.block(LocalFileInfo, remainingSubs.items, {}, naturalLessThan);

    try assignRemainingFiles(alloc, &matched_used.matched, &matched_used.used, remainingVideos.items, remainingSubs.items, episodes);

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
        .bangumi_season_name = try alloc.dupe(u8, season_name),
        .total_bangumi_episodes = @intCast(episodes.items.len),
        .episodes = eps_cache,
    };
}
