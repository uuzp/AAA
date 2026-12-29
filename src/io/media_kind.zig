const std = @import("std");

pub const Kind = enum { movie, ova, tv };

const Marker = struct { kind: Kind, text: []const u8 };
const markers = [_]Marker{
    .{ .kind = .movie, .text = "剧场版" },
    .{ .kind = .movie, .text = "劇場版" },
    .{ .kind = .movie, .text = "电影版" },
    .{ .kind = .movie, .text = "電影版" },
    .{ .kind = .movie, .text = "映画" },
    .{ .kind = .movie, .text = "电影" },
    .{ .kind = .movie, .text = "電影" },
    .{ .kind = .movie, .text = "the movie" },
    .{ .kind = .movie, .text = "movie" },
    .{ .kind = .movie, .text = "gekijouban" },
    .{ .kind = .movie, .text = "gekijoban" },
    .{ .kind = .ova, .text = "ova" },
    .{ .kind = .ova, .text = "oad" },
    .{ .kind = .ova, .text = "oav" },
    .{ .kind = .tv, .text = "tv版" },
    .{ .kind = .tv, .text = "tv" },
};

// 英文标记必须是独立的单词，可接编号。不要在 NOVA、ROAD 或 MovieStar 中命中。
fn tokenAt(text: []const u8, i: usize, token: []const u8) bool {
    const end = i + token.len;
    if (end > text.len) return false;
    if (i > 0 and std.ascii.isAlphabetic(token[0]) and std.ascii.isAlphabetic(text[i - 1])) return false;
    if (end < text.len and std.ascii.isAlphabetic(token[token.len - 1]) and std.ascii.isAlphabetic(text[end])) return false;
    return std.ascii.eqlIgnoreCase(text[i..end], token);
}

fn markerAt(text: []const u8, i: usize) ?Marker {
    for (markers) |marker| {
        if (tokenAt(text, i, marker.text)) return marker;
    }
    return null;
}

pub fn detect(text: []const u8) ?Kind {
    var result: ?Kind = null;
    for (text, 0..) |_, i| {
        const marker = markerAt(text, i) orelse continue;
        if (marker.kind != .tv) return marker.kind;
        result = .tv;
    }
    return result;
}

/// 只去掉明确的片种标记，片名、季号和副标题留给匹配器比较。
pub fn base(alloc: std.mem.Allocator, title: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    const separators = " \t._-:[]()";
    var start: usize = 0;
    var i: usize = 0;
    while (i < title.len) {
        const marker = markerAt(title, i) orelse {
            i += 1;
            continue;
        };
        const part = std.mem.trimEnd(u8, title[start..i], separators);
        try out.appendSlice(alloc, part);
        i += marker.text.len;
        if (std.mem.startsWith(u8, title[i..], "版")) i += "版".len;
        while (i < title.len and std.mem.findScalar(u8, separators, title[i]) != null) i += 1;
        if (out.items.len > 0 and i < title.len) try out.append(alloc, ' ');
        start = i;
    }
    try out.appendSlice(alloc, title[start..]);
    return alloc.dupe(u8, std.mem.trim(u8, out.items, &std.ascii.whitespace));
}

fn containsMarker(text: []const u8, words: []const []const u8) bool {
    for (text, 0..) |_, i| {
        for (words) |word| {
            if (tokenAt(text, i, word)) return true;
        }
    }
    return false;
}

pub fn isSpecial(text: []const u8) bool {
    // "Special A" 等片名不能仅因含有 Special 就整季跳过。
    if (containsMarker(text, &.{ "SP", "specials", "特别篇", "特別篇", "特別編", "番外篇", "S00E", "S0E" })) return true;
    for (text, 0..) |_, i| {
        if (!tokenAt(text, i, "special")) continue;
        const tail = std.mem.trimStart(u8, text[i + "special".len ..], " ._-");
        if (tail.len != 0 and std.ascii.isDigit(tail[0])) return true;
    }
    return false;
}

pub fn isBonus(text: []const u8) bool {
    // 独立的「预告」及「次回予告」可直接带编号。避开「预告犯」等片名。
    for ([_][]const u8{ "预告", "預告", "予告" }) |marker| {
        const pos = std.mem.findLast(u8, text, marker) orelse continue;
        const tail = text[pos + marker.len ..];
        if (tail.len == 0 or tail[0] < 128 or std.mem.startsWith(u8, tail, "】") or std.mem.startsWith(u8, tail, "【")) return true;
    }
    return containsMarker(text, &.{
        "NCOP",       "NCED", "OP", "ED", "PV", "CM", "MENU", "trailer", "teaser",
        "creditless",
        "映像特典",
        "特典",
        "预告片",
        "預告片",
        "予告編",
    });
}

test "Chinese and Japanese previews stay out of regular episode matching" {
    for ([_][]const u8{ "Show 预告 01.mkv", "Show 第2话預告.ass", "Show [次回予告] 03.mp4", "Show 【下集预告】.mkv" }) |path| {
        try std.testing.expect(isBonus(path));
    }
    try std.testing.expect(!isBonus("预告犯 E01.mkv"));
}

test "media kind markers respect word boundaries and keep the original title and season" {
    const t = std.testing;
    try t.expectEqual(Kind.movie, detect("劇場版 星之旅"));
    try t.expectEqual(Kind.movie, detect("Movie"));
    try t.expectEqual(Kind.movie, detect("星之旅 電影版"));
    try t.expectEqual(Kind.ova, detect("Show [OAD02]"));
    try t.expectEqual(Kind.tv, detect("TV"));
    try t.expectEqual(null, detect("NOVA ROAD MovieStar"));
    try t.expect(isBonus("Bonus/Show - NCOP02"));
    try t.expect(isSpecial("Show.S00E03"));
    try t.expect(!isSpecial("Space.S01E01"));
    try t.expect(!isBonus("OPERATION RED"));
    const title = try base(t.allocator, "86 Season 2 - The Movie: Final");
    defer t.allocator.free(title);
    try t.expectEqualStrings("86 Season 2 Final", title);
}
