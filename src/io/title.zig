const std = @import("std");
const util = @import("util.zig");
const Allocator = std.mem.Allocator;
const Buffer = std.ArrayList(u8);
const SeasonSet = std.StaticBitSet(256);
const Season = struct {
    start: usize,
    end: usize,
    number: u8,
    cjk: bool = false,
    has_episode: bool = false,
};

fn oneOf(text: []const u8, items: []const []const u8) bool {
    for (items) |item| if (std.ascii.eqlIgnoreCase(text, item)) return true;
    return false;
}

fn skipSpaces(text: []const u8) []const u8 {
    return std.mem.trimStart(u8, text, " \t._-");
}

fn digits(text: []const u8) usize {
    return std.mem.findNone(u8, text, "0123456789") orelse text.len;
}

fn seasonNumber(raw: []const u8) ?u8 {
    const n = std.fmt.parseInt(u8, raw, 10) catch return null;
    return if (n > 0) n else null;
}

fn kanjiDigit(text: []const u8) ?u8 {
    for ([_][]const u8{ "一", "二", "三", "四", "五", "六", "七", "八", "九" }, 1..) |word, n| {
        if (std.mem.eql(u8, text, word)) return @intCast(n);
    }
    return null;
}

fn cjkNumber(raw: []const u8) ?u8 {
    if (std.mem.find(u8, raw, "十")) |index| {
        const before = raw[0..index];
        const after = raw[index + "十".len ..];
        const tens = if (before.len == 0) 1 else kanjiDigit(before) orelse return null;
        const units = if (after.len == 0) 0 else kanjiDigit(after) orelse return null;
        return tens * 10 + units;
    }
    if (kanjiDigit(raw)) |n| return n;
    var buf: [3]u8 = undefined;
    var remaining = raw;
    var count: usize = 0;
    while (remaining.len > 0) : (count += 1) {
        if (count == buf.len) return null;
        if (std.ascii.isDigit(remaining[0])) {
            buf[count] = remaining[0];
            remaining = remaining[1..];
        } else if (remaining.len >= 3 and remaining[0] == 0xef and remaining[1] == 0xbc and
            remaining[2] >= 0x90 and remaining[2] <= 0x99)
        {
            buf[count] = '0' + (remaining[2] - 0x90);
            remaining = remaining[3..];
        } else return null;
    }
    return seasonNumber(buf[0..count]);
}

fn cjkMarker(text: []const u8, start: usize) ?Season {
    const rest = text[start + "第".len ..];
    for (0..@min(rest.len, 16)) |i| {
        if (!std.mem.startsWith(u8, rest[i..], "季") and !std.mem.startsWith(u8, rest[i..], "期")) continue;
        const number = cjkNumber(std.mem.trim(u8, rest[0..i], " \t")) orelse return null;
        return .{ .start = start, .end = start + "第".len + i + "季".len, .number = number, .cjk = true };
    }
    return null;
}

/// S 必须在词首；不能把 OPUS2、Subs2、[组名S2] 里的 S 当成季标。
fn wordStart(text: []const u8, at: usize) bool {
    if (at == 0) return true;
    const prev = text[at - 1];
    if (prev < 128) return !std.ascii.isAlphanumeric(prev);
    // 中文标题后常紧跟 S02；方括号内紧邻汉字的 S 则更可能属于组名。
    const prefix = text[0..at];
    for ([_][2][]const u8{ .{ "[", "]" }, .{ "【", "】" }, .{ "［", "］" } }) |brackets| {
        if (std.mem.findLast(u8, prefix, brackets[0])) |open| {
            const inner = prefix[open + brackets[0].len ..];
            if (inner.len > 0 and std.mem.find(u8, inner, brackets[1]) == null) return false;
        }
    }
    return true;
}

fn englishMarker(text: []const u8, start: usize) ?Season {
    if (!wordStart(text, start)) return null;
    const token = text[start..];
    var end: usize = undefined;
    var number: u8 = undefined;
    var episode = false;
    if (std.ascii.isDigit(token[0])) {
        const len = digits(token);
        number = seasonNumber(token[0..len]) orelse return null;
        const suffix: []const u8 = switch (number % 100) {
            11...13 => "th",
            else => switch (number % 10) {
                1 => "st",
                2 => "nd",
                3 => "rd",
                else => "th",
            },
        };
        if (!std.ascii.startsWithIgnoreCase(token[len..], suffix)) return null;
        const rest = skipSpaces(token[len + 2 ..]);
        if (!std.ascii.startsWithIgnoreCase(rest, "Season")) return null;
        end = text.len - rest.len + "Season".len;
    } else {
        const rest = if (std.ascii.startsWithIgnoreCase(token, "Season")) skipSpaces(token[6..]) else token[1..];
        const len = digits(rest);
        number = seasonNumber(rest[0..len]) orelse return null;
        end = text.len - rest.len + len;
        if (end < text.len and std.ascii.toLower(text[end]) == 'e') {
            var ep_start = end + 1;
            if (ep_start < text.len and std.ascii.toLower(text[ep_start]) == 'p') ep_start += 1;
            const ep_len = digits(text[ep_start..]);
            if (ep_len == 0) return null;
            end = ep_start + ep_len;
            episode = true;
            if (end < text.len and (text[end] == '-' or text[end] == '~')) {
                var next = end + 1;
                if (next < text.len and std.ascii.toLower(text[next]) == 'e') next += 1;
                const stop = digits(text[next..]);
                if (stop > 0) end = next + stop;
            }
            if (end + 1 < text.len and std.ascii.toLower(text[end]) == 'v' and std.ascii.isDigit(text[end + 1])) {
                end += 1 + digits(text[end + 1 ..]);
            }
        }
    }
    if (end < text.len and std.ascii.isAlphanumeric(text[end])) return null;
    return .{ .start = start, .end = end, .number = number, .has_episode = episode };
}

fn nextSeason(text: []const u8, from: usize) ?Season {
    for (text[from..], from..) |c, i| {
        if (c == 'S' or c == 's' or std.ascii.isDigit(c)) {
            if (englishMarker(text, i)) |m| return m;
        } else if (std.mem.startsWith(u8, text[i..], "第")) {
            if (cjkMarker(text, i)) |m| return m;
        }
    }
    return null;
}

pub fn detectSeasonNumber(text: []const u8) ?u8 {
    return if (nextSeason(text, 0)) |m| m.number else null;
}

pub fn parseSeasonFromDirName(name: []const u8) ?u8 {
    const m = nextSeason(name, 0) orelse return null;
    if (m.has_episode or nextSeason(name, m.end) != null) return null;
    return m.number;
}

/// 只在范围两端都有明确季标时展开中间季，01-12 或 S01E01-12 都不是季范围。
pub fn collectSeasons(text: []const u8, found: *SeasonSet) void {
    var previous: ?Season = null;
    while (nextSeason(text, if (previous) |p| p.end else 0)) |m| {
        found.set(m.number);
        if (previous) |p| {
            const gap = std.mem.trim(u8, text[p.end..m.start], " \t");
            if (!p.has_episode and !m.has_episode and m.number > p.number and
                oneOf(gap, &.{ "-", "~", "～", "－", "—", "–", "至", "到" }))
            {
                for (@as(usize, p.number) + 1..m.number) |n| found.set(n);
            }
        }
        previous = m;
    }
}

/// 统一发布名中的分隔符，但保留 2.5、Ver1.1a、H.265 一类的小数点。
fn normalized(alloc: Allocator, line: []const u8) ![]u8 {
    var out: Buffer = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, line.len);
    var i: usize = 0;
    while (i < line.len) {
        var c = line[i];
        if (c >= 128) {
            const repl = [_]struct { []const u8, u8 }{
                .{ "【", '[' },
                .{ "】", ']' },
                .{ "［", '[' },
                .{ "］", ']' },
                .{ "（", '(' },
                .{ "）", ')' },
                .{ "　", ' ' },
                .{ "＿", ' ' },
                .{ "＋", '+' },
                .{ "～", '~' },
                .{ "－", '-' },
                .{ "–", '-' },
                .{ "—", '-' },
            };
            for (repl) |r| {
                if (std.mem.startsWith(u8, line[i..], r[0])) {
                    c = r[1];
                    i += r[0].len - 1;
                    break;
                }
            }
        } else if (c == '.') {
            const count = digits(line[i + 1 ..]);
            const decimal = i > 0 and std.ascii.isDigit(line[i - 1]) and count > 0 and count <= 2;
            const codec = i > 0 and std.ascii.toLower(line[i - 1]) == 'h' and count == 3;
            if (!decimal and !codec) c = ' ';
        } else if (c == '_' or std.ascii.isWhitespace(c)) c = ' ';
        out.appendAssumeCapacity(c);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn technical(word: []const u8) bool {
    if (word.len == 0) return false;
    if (oneOf(word, &.{
        "2160p",   "1080p",   "1080i",  "720p",    "480p",   "4K",     "8K",      "UHD",  "FHD",  "HDR",    "HDR10",  "SDR",    "DolbyVision",
        "HEVC",    "AVC",     "H.265",  "H.264",   "H265",   "H264",   "x264",    "x265", "AV1",  "Hi10P",  "Ma10P",  "10-bit", "10bit",
        "8-bit",   "8bit",    "BDRip",  "BDRemux", "Remux",  "BluRay", "Blu-Ray", "BD",   "DVD",  "DVDRip", "WEB-DL", "WEBRip", "WEBDL",
        "Baha",    "AAC",     "AAC2.0", "FLAC",    "FLACx2", "DTS",    "AC3",     "EAC3", "OPUS", "CHS",    "CHT",    "GB",     "BIG5",
        "CHS&CHT", "CHS+CHT",
        "简中",
        "繁中",
        "中字",
        "简体",
        "繁体",
        "简繁",
        "简繁内封",
        "简日双语",
        "繁日双语",
        "简中内嵌",
        "繁中内嵌",
        "内封字幕",
        "外挂字幕",
        "MKV",     "MP4",
    })) return true;
    const width = digits(word);
    if (width >= 3 and width <= 4 and word.len > width + 1 and std.ascii.toLower(word[width]) == 'x') {
        const height = digits(word[width + 1 ..]);
        return height >= 3 and width + 1 + height == word.len;
    }
    return false;
}

fn episodePrefix(t: []const u8) []const u8 {
    for ([_][]const u8{ "EP", "E", "第", "全" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(t, prefix)) return std.mem.trimStart(u8, t[prefix.len..], " ");
    }
    return t;
}

/// 裸数字默认属于标题，只有括号、明确的集号前缀、范围或分隔横线才表示集号。
fn episodeBlock(text: []const u8, allow_plain: bool) bool {
    var rest = episodePrefix(text);
    var explicit = allow_plain or rest.len != text.len;
    const n = digits(rest);
    if (n == 0 or n > 4) return false;
    // “Mob Psycho 100 - 01” 中的 100 属于标题；“01 - 12” 才按补零范围处理。
    if (!explicit and rest[0] != '0' and std.mem.startsWith(u8, rest[n..], " - ")) return false;
    rest = std.mem.trimStart(u8, rest[n..], " ");
    if (rest.len != 0 and (rest[0] == '-' or rest[0] == '~')) {
        rest = episodePrefix(std.mem.trimStart(u8, rest[1..], " "));
        const end = digits(rest);
        if (end == 0 or end > 4) return false;
        rest = std.mem.trimStart(u8, rest[end..], " ");
        explicit = true;
    }
    if (rest.len > 1 and std.ascii.toLower(rest[0]) == 'v' and digits(rest[1..]) == rest.len - 1) return true;
    if (rest.len == 0) return explicit;
    return collection(rest) or oneOf(rest, &.{ "集", "话", "話", "集全", "话全", "話全", "完", "END", "FIN" });
}

fn collection(word: []const u8) bool {
    return oneOf(word, &.{ "合集", "全集", "全季", "全套", "全巻", "合輯", "合辑", "Collection", "Complete", "Batch" });
}

fn bracketMetadata(text: []const u8, has_title: bool) bool {
    const first = text[0 .. std.mem.findScalar(u8, text, ' ') orelse text.len];
    if (technical(first) or collection(text) or episodeBlock(text, has_title)) return true;
    if (text.len == 8 and std.mem.findNone(u8, text, "0123456789abcdefABCDEF") == null) return true;
    for ([_][]const u8{ "字幕组", "字幕組", "字幕社", "字幕团", "字幕團", "压制组", "壓制組", "内嵌", "內嵌", "内封", "內封", "双语", "雙語" }) |tag| {
        if (std.mem.find(u8, text, tag) != null) return true;
    }
    return oneOf(text, &.{ "Group", "ANi", "LoliHouse", "VCB-Studio", "SubsPlease", "FIN", "END", "REV" });
}

fn titleFollows(after: []const u8) bool {
    if (after.len == 0) return false;
    const next = if (after[0] == '[')
        std.mem.trim(u8, after[1 .. std.mem.findScalar(u8, after, ']') orelse after.len], " ")
    else
        std.mem.trimEnd(u8, after[0 .. std.mem.findAny(u8, after, "[(") orelse after.len], " ");
    if (nextSeason(next, 0)) |m| {
        if (m.start == 0) return false;
    }
    return !bracketMetadata(next, true) and !oneOf(next, &.{ "OVA", "OAD", "剧场版", "劇場版" });
}

/// 常见形式：[组名] 标题 [集数]，以及 [组名][标题][技术信息]。
fn unwrap(alloc: Allocator, text: []const u8) ![]u8 {
    var out: Buffer = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '[' or text[i] == '(') {
            const close: u8 = if (text[i] == '[') ']' else ')';
            if (std.mem.findScalarPos(u8, text, i + 1, close)) |end| {
                const inner = std.mem.trim(u8, text[i + 1 .. end], " ");
                const after = std.mem.trimStart(u8, text[end + 1 ..], " ");
                const has_title = std.mem.trim(u8, out.items, " ").len > 0;
                const leading_group = !has_title and text[i] == '[' and titleFollows(after) and
                    !oneOf(inner, &.{ "剧场版", "劇場版", "OVA", "OAD", "Movie" }) and
                    detectSeasonNumber(text[i .. end + 1]) == null;
                if (!leading_group and !bracketMetadata(inner, has_title)) {
                    try out.append(alloc, ' ');
                    try out.appendSlice(alloc, inner);
                }
                try out.append(alloc, ' ');
                i = end + 1;
                continue;
            }
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn trimConnectors(text: []const u8) []const u8 {
    var title = std.mem.trim(u8, text, " ");
    while (title.len > 0 and (std.mem.findScalar(u8, "+&~", title[title.len - 1]) != null or
        std.mem.endsWith(u8, title, " -")))
    {
        title = std.mem.trimEnd(u8, title[0 .. title.len - 1], " ");
    }
    return title;
}

fn cleanWords(alloc: Allocator, text: []const u8) ![]u8 {
    var out: Buffer = .empty;
    defer out.deinit(alloc);
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    while (words.next()) |word| {
        if (technical(word) or (out.items.len != 0 and words.peek() == null and
            (collection(word) or oneOf(word, &.{ "END", "FIN" })))) continue;
        if (out.items.len > 0) try out.append(alloc, ' ');
        try out.appendSlice(alloc, word);
    }
    var title = trimConnectors(out.items);
    for (title, 0..) |c, i| {
        if (c != ' ' or i == 0) continue;
        if (std.ascii.isDigit(title[i + 1]) and std.ascii.endsWithIgnoreCase(title[0..i], "season")) continue;
        if (episodeBlock(title[i + 1 ..], std.mem.endsWith(u8, title[0..i], " -"))) {
            title = trimConnectors(title[0..i]);
            break;
        }
    }
    for ([_][]const u8{ "合集", "全集", "合辑", "合輯" }) |suffix| {
        if (title.len > suffix.len and std.mem.endsWith(u8, title, suffix)) title = trimConnectors(title[0 .. title.len - suffix.len]);
    }
    return alloc.dupe(u8, title);
}

fn build(alloc: Allocator, line: []const u8, base_only: bool) ![]u8 {
    const source = if (util.isVideoFile(line) or util.isSubtitleFile(line)) std.Io.Dir.path.stem(line) else line;
    const text = try normalized(alloc, source);
    defer alloc.free(text);
    const plain = try unwrap(alloc, text);
    defer alloc.free(plain);
    const clean = try cleanWords(alloc, plain);
    var found: SeasonSet = .empty;
    collectSeasons(clean, &found);
    if (found.count() == 0) return clean;
    defer alloc.free(clean);
    const strip = base_only or found.count() > 1;

    var out: Buffer = .empty;
    defer out.deinit(alloc);
    var pos: usize = 0;
    while (nextSeason(clean, pos)) |m| {
        var gap: []const u8 = clean[pos..m.start];
        if (strip and pos != 0) gap = std.mem.trim(u8, gap, " +&~,-");
        try out.appendSlice(alloc, gap);
        if (!strip) {
            if (m.cjk) {
                try out.appendSlice(alloc, clean[m.start..m.end]);
            } else {
                if (gap.len > 0 and gap[gap.len - 1] >= 128) try out.append(alloc, ' ');
                try out.print(alloc, "Season {d}", .{m.number});
            }
        }
        pos = m.end;
    }
    const rest = if (strip and pos != 0) std.mem.trimStart(u8, clean[pos..], " +&~,-") else clean[pos..];
    if (rest.len > 0 and pos != 0 and out.items.len > 0 and out.items[out.items.len - 1] != ' ' and rest[0] != ' ') {
        try out.append(alloc, ' ');
    }
    try out.appendSlice(alloc, rest);
    return alloc.dupe(u8, trimConnectors(out.items));
}

pub fn extractAnimeName(alloc: Allocator, line: []const u8) ![]const u8 {
    return build(alloc, line, false);
}

pub fn seasonBase(alloc: Allocator, title: []const u8) ![]u8 {
    return build(alloc, title, true);
}

test "season markers require boundaries and a complete label" {
    const t = std.testing;
    for ([_][]const u8{ "OPUS2", "Subs2", "[组名S2] 作品", "【组名S2】", "S2Studio", "S0", "S256", "S2E", "第2话", "Season Finale", "86", "Mob Psycho 100" }) |text| {
        try t.expectEqual(null, detectSeasonNumber(text));
    }
    try t.expectEqual(2, detectSeasonNumber("作品第２期"));
    try t.expectEqual(12, detectSeasonNumber("第十二季"));
    try t.expectEqual(20, detectSeasonNumber("第二十期"));
    try t.expectEqual(2, detectSeasonNumber("[组名S2] Show.2nd.Season"));
    try t.expectEqual(3, detectSeasonNumber("Show_3rd_Season"));
    try t.expectEqual(1, detectSeasonNumber("Show S01E12v2.mkv"));
    try t.expectEqual(4, detectSeasonNumber("【S04】"));
    try t.expectEqual(2, detectSeasonNumber("葬送的芙莉莲S02E01"));
    try t.expectEqual(2, detectSeasonNumber("葬送的芙莉莲S02"));
    try t.expectEqual(3, detectSeasonNumber("【组名S2】葬送的芙莉莲S03E01"));
    try t.expectEqual(null, parseSeasonFromDirName("S01-S03"));
    try t.expectEqual(null, parseSeasonFromDirName("S02E01"));
}

test "season collections only expand explicit season ranges" {
    var set: SeasonSet = .empty;
    collectSeasons("[组名S2] 01-12 全24话 S00 Subs3 OPUS2", &set);
    try std.testing.expectEqual(0, set.count());
    collectSeasons("Show [S01+S03] [01-24]", &set);
    try std.testing.expectEqual(2, set.count());
    try std.testing.expect(set.isSet(1) and set.isSet(3));
    collectSeasons("剧名 S01 - S03 + S05E01-12", &set);
    try std.testing.expectEqual(4, set.count());
    try std.testing.expect(set.isSet(2) and set.isSet(5));
    collectSeasons("作品 第六季～第八季", &set);
    try std.testing.expectEqual(7, set.count());
    try std.testing.expect(set.isSet(7) and !set.isSet(0));
}

test "release titles keep season, numeric, movie and OVA information" {
    const alloc = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "【示例字幕组】星之旅_第二季_全12话【简繁内封】", "星之旅 第二季" },
        .{ "[组名] 葬送的芙莉莲S02 [01-12合集]", "葬送的芙莉莲 Season 2" },
        .{ "【组名】葬送的芙莉莲S02E01【01-12合集】", "葬送的芙莉莲 Season 2" },
        .{ "[组名S2] 葬送的芙莉莲 S01+S02 [01-12合集]", "葬送的芙莉莲" },
        .{ "Show Season 2 - 12", "Show Season 2" },
        .{ "Show S01E01-12", "Show Season 1" },
        .{ "［ABC］［Mob_Psycho_100］［01-12］［BDRip 1920x1080 x265］", "Mob Psycho 100" },
        .{ "[字幕社][Show][S02][01-12][1080p]", "Show Season 2" },
        .{ "[XYZ] 86 -不存在的战区- [01-12][BDRip]", "86 -不存在的战区-" },
        .{ "Example.Title.2nd.Season.E01.1080p.WEB-DL.AAC.H.264.mkv", "Example Title Season 2" },
        .{ "Show.S02E03.1080p.x265", "Show Season 2" },
        .{ "作品 第2期 01 - 12 END", "作品 第2期" },
        .{ "Show S01+S02 合集", "Show" },
        .{ "Show [S01-S03][01-36] [HEVC]", "Show" },
        .{ "剧场版_侦探99_第2部（BDRip）", "剧场版 侦探99 第2部" },
        .{ "2.5次元的诱惑 01~24 [简体]", "2.5次元的诱惑" },
        .{ "86", "86" },
        .{ "Title 2", "Title 2" },
        .{ "3月的狮子 OVA", "3月的狮子 OVA" },
        .{ "[Group] Show - 01v2 [1080P][Baha][WEB-DL][AAC AVC][CHT][MP4]", "Show" },
    }) |pair| {
        const result = try extractAnimeName(alloc, pair[0]);
        defer alloc.free(result);
        try std.testing.expectEqualStrings(pair[1], result);
    }
}

test "base title drops explicit seasons but not numeric titles or movie format" {
    const alloc = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "作品第2期", "作品" },
        .{ "剧场版 86 第二季", "剧场版 86" },
        .{ "My Show.S01-S03.合集", "My Show" },
        .{ "OPUS2 OVA", "OPUS2 OVA" },
        .{ "Show 2nd Season OVA", "Show OVA" },
        .{ "Mob Psycho 100", "Mob Psycho 100" },
        .{ "Mob Psycho 100 - 01", "Mob Psycho 100" },
        .{ "The End of Example 2", "The End of Example 2" },
        .{ "[Group] Star_Title Season 2 [01-12]", "Star Title" },
    }) |pair| {
        const result = try seasonBase(alloc, pair[0]);
        defer alloc.free(result);
        try std.testing.expectEqualStrings(pair[1], result);
    }
}
