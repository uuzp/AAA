const std = @import("std");
const log = @import("../io/log.zig");
const filter = @import("../io/filter.zig");
const media = @import("../io/media_kind.zig");

pub const BangumiOptions = struct {
    user_agent: ?[]const u8 = null,
};

const default_user_agent = @import("../version.zig").user_agent;
var g_user_agent: ?[]const u8 = null;

pub fn configureBangumi(opts: BangumiOptions) void {
    const agent = opts.user_agent orelse "";
    g_user_agent = if (agent.len > 0) agent else null;
}

// A stalled endpoint otherwise occupies the console's single resolver indefinitely.
// Both tasks must finish before the caller releases the HTTP client or body buffer.
fn fetchTimed(client: *std.http.Client, options: std.http.Client.FetchOptions, timeout: std.Io.Duration) !std.http.Client.FetchResult {
    const Outcome = union(enum) {
        response: std.http.Client.FetchError!std.http.Client.FetchResult,
        timer: std.Io.Cancelable!void,
    };
    var buffer: [2]Outcome = undefined;
    var race = std.Io.Select(Outcome).init(client.io, &buffer);
    defer race.cancelDiscard();
    try race.concurrent(.response, std.http.Client.fetch, .{ client, options });
    try race.concurrent(.timer, std.Io.sleep, .{ client.io, timeout, .awake });
    return switch (try race.await()) {
        .response => |response| response,
        .timer => |timer| {
            try timer;
            return error.Timeout;
        },
    };
}

test "a server that accepts connections without responding times out" {
    const t = std.testing;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try std.fmt.allocPrint(t.allocator, "http://127.0.0.1:{d}/", .{listener.socket.address.getPort()});
    defer t.allocator.free(url);
    var client = std.http.Client{ .io = t.io, .allocator = t.allocator };
    defer client.deinit();
    try t.expectError(error.Timeout, fetchTimed(&client, .{ .location = .{ .url = url } }, .fromMilliseconds(150)));
}

/// 统一 API 模块入口：
/// - 本文件：Bangumi API + LLM API
///
/// 约定：业务侧只依赖 `api.llm.*`；LLM 的 URL / key / model / prompt 由上层（通常是 io.config）注入。
pub const llm = struct {
    const OpenRouter = struct {
        pub const api_url = "https://openrouter.ai/api/v1/chat/completions";
        pub const default_model = "arcee-ai/trinity-mini:free";
    };

    pub const Options = struct {
        url: ?[]const u8 = null,
        api_key: ?[]const u8 = null,
        model: ?[]const u8 = null,
        prompt_template: ?[]const u8 = null,
    };

    var g_url: ?[]const u8 = null;
    var g_api_key: ?[]const u8 = null;
    var g_model: ?[]const u8 = null;
    var g_prompt_template: ?[]const u8 = null;

    /// 注入/覆盖 LLM 配置。
    ///
    /// 说明：这里不做 owned copy，只保存上层提供的 slice（由上层管理生命周期）。
    pub fn configure(opts: Options) void {
        g_url = opts.url;
        g_api_key = opts.api_key;
        g_model = opts.model;
        g_prompt_template = opts.prompt_template;
    }

    /// 从 OpenAI-style chat completion JSON 响应里提取 message.content。
    fn chatCompletionContent(alloc: std.mem.Allocator, response: []const u8) !?[]const u8 {
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, response, .{}) catch return null;
        defer parsed.deinit();

        const root_obj = switch (parsed.value) {
            .object => |o| o,
            else => return null,
        };
        const choices_v = root_obj.get("choices") orelse return null;
        const choices = switch (choices_v) {
            .array => |a| a,
            else => return null,
        };
        if (choices.items.len == 0) return null;

        const c0 = choices.items[0];
        const c0_obj = switch (c0) {
            .object => |o| o,
            else => return null,
        };
        const msg_v = c0_obj.get("message") orelse return null;
        const msg_obj = switch (msg_v) {
            .object => |o| o,
            else => return null,
        };
        const content_v = msg_obj.get("content") orelse return null;
        const content = switch (content_v) {
            .string => |s| s,
            else => return null,
        };
        return try alloc.dupe(u8, content);
    }

    /// 去掉 Markdown ``` 代码块包裹（LLM 有时会把 JSON 放在代码块里）。
    fn stripCodeFences(input: []const u8) []const u8 {
        var s = std.mem.trim(u8, input, &std.ascii.whitespace);
        if (!std.mem.startsWith(u8, s, "```")) return s;

        const first_nl = std.mem.findScalar(u8, s, '\n') orelse return s;
        s = s[first_nl + 1 ..];

        if (std.mem.findLast(u8, s, "```")) |idx| {
            s = s[0..idx];
        }
        return std.mem.trim(u8, s, &std.ascii.whitespace);
    }

    /// 发送一次 LLM 请求并返回原始响应 body。
    ///
    /// - 环境变量和配置文件中的 key 由配置层统一处理
    /// - 返回值为 owned slice，调用方负责 free
    pub fn req_llm(io: std.Io, alloc: std.mem.Allocator, prompt: []const u8) ![]const u8 {
        const url = g_url orelse OpenRouter.api_url;
        const model = g_model orelse OpenRouter.default_model;

        const api_key = std.mem.trim(u8, g_api_key orelse "", &std.ascii.whitespace);
        if (api_key.len == 0) return error.MissingApiKey;

        const auth_header_value = try std.fmt.allocPrint(alloc, "Bearer {s}", .{api_key});
        defer alloc.free(auth_header_value);

        const body = try std.json.Stringify.valueAlloc(alloc, .{
            .model = model,
            .messages = .{.{ .role = "user", .content = prompt }},
        }, .{});
        defer alloc.free(body);

        var client = std.http.Client{ .io = io, .allocator = alloc };
        defer client.deinit();

        var response_writer = std.Io.Writer.Allocating.init(alloc);
        defer response_writer.deinit();

        const result = fetchTimed(&client, .{
            .location = .{ .url = url },
            .method = .POST,
            .payload = body,
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .authorization = .{ .override = auth_header_value },
            },
            .response_writer = &response_writer.writer,
        }, .fromSeconds(60)) catch |err| {
            log.print("[LLM] API 请求失败: {}\n", .{err});
            return err;
        };

        if (result.status != .ok) {
            log.print("[LLM] API 返回非成功状态: {}\n", .{result.status});
            return error.ApiError;
        }

        return try response_writer.toOwnedSlice();
    }

    /// 从 LLM 响应 body 中提取“番剧名称”字符串。
    ///
    /// 返回 owned slice；若无法提取则返回 null。
    pub fn extractAnimeNameFromResponse(alloc: std.mem.Allocator, response: []const u8) !?[]const u8 {
        const content_opt = try chatCompletionContent(alloc, response);
        if (content_opt == null) return null;
        const content_owned = content_opt.?;
        defer alloc.free(content_owned);

        const content = stripCodeFences(content_owned);
        const trimmed = std.mem.trim(u8, content, &std.ascii.whitespace);
        if (trimmed.len == 0) return null;
        if (std.ascii.eqlIgnoreCase(trimmed, "null")) return null;
        // 默认模板要求 JSON，用户自定义提示词也可以直接返回标题。
        if (trimmed[0] == '{' or trimmed[0] == '"') {
            const parsed = std.json.parseFromSlice(std.json.Value, alloc, trimmed, .{}) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return null,
            };
            defer parsed.deinit();
            const value = switch (parsed.value) {
                .object => |obj| obj.get("anime_name") orelse return null,
                else => parsed.value,
            };
            const name = std.mem.trim(u8, valueAsString(value) orelse return null, &std.ascii.whitespace);
            if (name.len == 0) return null;
            return try alloc.dupe(u8, name);
        }
        return try alloc.dupe(u8, trimmed);
    }

    /// 单个文件夹名 -> 让 LLM 提取番剧名称（尽力而为）。
    pub fn extractAnimeNameWithLLM(io: std.Io, alloc: std.mem.Allocator, folder_name: []const u8) !?[]const u8 {
        log.print("[LLM] 尝试使用 LLM 提取番剧名称...\n", .{});

        const prompt = try buildSinglePrompt(alloc, folder_name);
        defer alloc.free(prompt);

        const response = req_llm(io, alloc, prompt) catch |err| {
            log.print("[LLM] LLM 请求失败: {}\n", .{err});
            return null;
        };
        defer alloc.free(response);

        const anime_name = extractAnimeNameFromResponse(alloc, response) catch |err| {
            log.print("[LLM] 解析 LLM 响应失败: {}\n", .{err});
            return null;
        };

        if (anime_name) |name| {
            log.print("[LLM] LLM 提取到的番剧名称: {s}\n", .{name});
        } else {
            log.print("[LLM] LLM 未能提取到番剧名称\n", .{});
        }

        return anime_name;
    }

    /// 构造单条请求 prompt。
    ///
    /// - 若配置了 prompt_template，且包含 {s}，则做一次字符串插入
    /// - 否则追加 folder_name 作为补充信息
    fn buildSinglePrompt(alloc: std.mem.Allocator, folder_name: []const u8) ![]const u8 {
        if (g_prompt_template) |tpl| {
            if (std.mem.find(u8, tpl, "{s}")) |idx| {
                const before = tpl[0..idx];
                const after = tpl[idx + "{s}".len ..];
                return try std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ before, folder_name, after });
            }
            return try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ tpl, folder_name });
        }

        return try std.fmt.allocPrint(alloc,
            \\请根据这个文件夹名称提取番剧信息，只返回番剧的中文名称，不要其他内容。如果有多个季度信息（如 Season 2、S2等），请保留季度信息。
            \\文件夹名: {s}
        , .{folder_name});
    }

    /// 批量提取：把多个文件夹名一次性交给 LLM，返回 folder->name 的映射。
    ///
    /// - 返回 map 的 key/value 都是 owned slice；调用方需逐项释放
    /// - LLM 返回无法判断时 name 为 null，此处会忽略该条（不放入 map）
    pub fn extractAnimeNamesWithLLM(io: std.Io, alloc: std.mem.Allocator, folder_names: []const []const u8) !std.StringHashMap([]const u8) {
        var map = std.StringHashMap([]const u8).init(alloc);
        errdefer {
            var it = map.iterator();
            while (it.next()) |entry| {
                alloc.free(entry.key_ptr.*);
                alloc.free(entry.value_ptr.*);
            }
            map.deinit();
        }
        if (folder_names.len == 0) return map;

        var prompt_buf = std.ArrayList(u8).empty;
        defer prompt_buf.deinit(alloc);
        try prompt_buf.appendSlice(alloc, "请根据每个文件夹名提取对应番剧中文名称，保留季/季度信息例如 S2 Season 2。只输出严格 JSON，不要代码块。JSON 顶层包含 items 数组，每一项包含 folder 和 name 字段；无法判断则 name 为 null。folders:");
        for (folder_names, 0..) |folder, idx| {
            try prompt_buf.print(alloc, " [{d}] {s};", .{ idx + 1, folder });
        }

        const response = req_llm(io, alloc, prompt_buf.items) catch |err| {
            log.print("[LLM] 批量 LLM 请求失败: {}\n", .{err});
            return map;
        };
        defer alloc.free(response);

        const content_opt = chatCompletionContent(alloc, response) catch null;
        if (content_opt == null) return map;
        const content_owned = content_opt.?;
        defer alloc.free(content_owned);

        const content = stripCodeFences(content_owned);
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, content, .{}) catch |err| {
            log.print("[LLM] 批量结果 JSON 解析失败: {}\n", .{err});
            return map;
        };
        defer parsed.deinit();

        const root_obj = switch (parsed.value) {
            .object => |o| o,
            else => return map,
        };
        const items_v = root_obj.get("items") orelse return map;
        const items = switch (items_v) {
            .array => |a| a,
            else => return map,
        };

        for (items.items) |it| {
            const obj = switch (it) {
                .object => |o| o,
                else => continue,
            };
            const folder_v = obj.get("folder") orelse continue;
            const name_v = obj.get("name") orelse continue;

            const folder = switch (folder_v) {
                .string => |s| s,
                else => continue,
            };
            const name_opt: ?[]const u8 = switch (name_v) {
                .string => |s| s,
                .null => null,
                else => null,
            };

            if (name_opt) |name| {
                const k = try alloc.dupe(u8, folder);
                errdefer alloc.free(k);
                const v = try alloc.dupe(u8, std.mem.trim(u8, name, &std.ascii.whitespace));
                errdefer alloc.free(v);
                if (try map.fetchPut(k, v)) |old| {
                    alloc.free(k);
                    alloc.free(old.value);
                }
            }
        }

        return map;
    }
};

/// Bangumi 搜索结果中抽象出的“番剧/条目”信息。
pub const Season = struct {
    id: i32,
    name: []const u8,
    platform: []const u8, // TV, Web, OVA 等
    eps: i32, // 总集数
    score: f64, // 评分
};

/// 控制台候选卡片。各字段归调用方所有，不借用 HTTP 响应或 JSON 解析器的内存。
pub const SubjectCard = struct {
    id: i32,
    title: []const u8,
    original: []const u8,
    platform: []const u8,
    date: []const u8,
    cover: []const u8,

    pub fn deinit(self: SubjectCard, alloc: std.mem.Allocator) void {
        alloc.free(self.title);
        alloc.free(self.original);
        alloc.free(self.platform);
        alloc.free(self.date);
        alloc.free(self.cover);
    }
};

/// 单集信息（sort 为集号/排序，可能是小数）。
pub const Episode = struct {
    sort: f64,
    // Bangumi 的 ep 是季内集号，sort 可能是全集编号（如 29 或 11.5）。
    number: ?i32 = null,
    name: []const u8,
};

pub const EpisodeList = std.ArrayList(Episode);

pub const EpisodeData = struct {
    total: i32,
    data: []Episode,
};

/// 构造 Bangumi v0 search/subjects 的 POST JSON body。
///
/// 新 API 使用 POST JSON body，不再需要 URL 编码。
pub fn buildSearchRequestBody(alloc: std.mem.Allocator, keyword: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, .{
        .keyword = keyword,
        .sort = "match",
        .filter = .{ .type = .{2} },
    }, .{});
}

/// 构造 Bangumi v0 episodes endpoint 的 URL（分页）。
pub fn buildEpisodesUrl(alloc: std.mem.Allocator, id: i32, limit: i32, offset: i32) ![]u8 {
    return std.fmt.allocPrint(alloc, "https://api.bgm.tv/v0/episodes?subject_id={d}&limit={d}&offset={d}", .{ id, limit, offset });
}

/// 同一轮分页复用连接。错误状态的 JSON 不能当作空搜索结果或空剧集列表。
fn fetchBangumi(client: *std.http.Client, url: []const u8, payload: ?[]const u8) ![]u8 {
    var response_writer = std.Io.Writer.Allocating.init(client.allocator);
    defer response_writer.deinit();

    const result = try fetchTimed(client, .{
        .location = .{ .url = url },
        .payload = payload,
        .headers = .{
            .user_agent = .{ .override = g_user_agent orelse default_user_agent },
            .content_type = if (payload != null) .{ .override = "application/json" } else .omit,
        },
        .response_writer = &response_writer.writer,
    }, .fromSeconds(20));
    if (result.status != .ok) {
        log.print("    [API] Bangumi 请求失败: {}\n", .{result.status});
        return error.ApiError;
    }
    return response_writer.toOwnedSlice();
}

/// 把 JSON 字符串字段复制为 owned slice。
fn jsonStringDup(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    return try alloc.dupe(u8, s);
}

/// 从 json.Value 中取 string（否则返回 null）。
fn valueAsString(v: std.json.Value) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

/// 从 json.Value 中取整数（支持 integer/float/number_string）。
fn valueAsI64(v: std.json.Value) ?i64 {
    return switch (v) {
        .integer => |i| i,
        .float => |f| if (f >= -0x1p63 and f < 0x1p63) @intFromFloat(f) else null,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

/// 从 json.Value 中取浮点数（支持 float/integer/number_string）。
fn valueAsF64(v: std.json.Value) ?f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn fetchSubject(io: std.Io, alloc: std.mem.Allocator, id: i32) ![]u8 {
    if (id <= 0) return error.InvalidSubjectId;
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://api.bgm.tv/v0/subjects/{d}", .{id});
    var client = std.http.Client{ .io = io, .allocator = alloc };
    defer client.deinit();
    return fetchBangumi(&client, url, null);
}

fn checkedSubject(value: std.json.Value, id: i32) !std.json.ObjectMap {
    if (value != .object) return error.InvalidBangumiSubject;
    const subject = value.object;
    const actual = subject.get("id") orelse return error.InvalidBangumiSubject;
    if (actual != .integer or actual.integer != id) return error.SubjectIdMismatch;
    const kind = subject.get("type") orelse return error.InvalidBangumiSubject;
    if (kind != .integer or kind.integer != 2) return error.SubjectNotAnime;
    return subject;
}

/// 手动指定条目只查询详情，不再用名称搜索或让 LLM 重新选择。
pub fn getSeasonById(io: std.Io, alloc: std.mem.Allocator, id: i32, use_cn: bool) !Season {
    const body = try fetchSubject(io, alloc, id);
    defer alloc.free(body);
    return parseSubjectById(alloc, body, id, use_cn);
}

fn parseSubjectById(alloc: std.mem.Allocator, body: []const u8, id: i32, use_cn: bool) !Season {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const subject = try checkedSubject(parsed.value, id);
    return try seasonFromSubject(alloc, subject, use_cn) orelse error.InvalidBangumiSubject;
}

const search_url = "https://api.bgm.tv/v0/search/subjects";

pub fn subjectCard(io: std.Io, alloc: std.mem.Allocator, id: i32, use_cn: bool) !SubjectCard {
    const body = try fetchSubject(io, alloc, id);
    defer alloc.free(body);
    return parseSubjectCard(alloc, body, id, use_cn);
}

fn parseSubjectCard(alloc: std.mem.Allocator, body: []const u8, id: i32, use_cn: bool) !SubjectCard {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    return makeCard(alloc, try checkedSubject(parsed.value, id), id, use_cn);
}

/// 手动选择保留 Bangumi 的相关性排序，不套用自动识别的季号和片种排除规则。
pub fn searchCards(io: std.Io, alloc: std.mem.Allocator, term: []const u8, use_cn: bool) ![]SubjectCard {
    const keyword = std.mem.trim(u8, term, &std.ascii.whitespace);
    if (keyword.len == 0) return &.{};
    var client = std.http.Client{ .io = io, .allocator = alloc };
    defer client.deinit();
    const payload = try buildSearchRequestBody(alloc, keyword);
    defer alloc.free(payload);
    const body = try fetchBangumi(&client, search_url, payload);
    defer alloc.free(body);
    return parseSearchCards(alloc, body, use_cn);
}

fn searchRows(value: std.json.Value) ![]const std.json.Value {
    if (value != .object) return error.InvalidBangumiSearch;
    const data = value.object.get("data") orelse return error.InvalidBangumiSearch;
    if (data != .array) return error.InvalidBangumiSearch;
    return data.array.items;
}

fn parseSearchCards(alloc: std.mem.Allocator, body: []const u8, use_cn: bool) ![]SubjectCard {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const rows = try searchRows(parsed.value);
    var cards = try std.ArrayList(SubjectCard).initCapacity(alloc, @min(12, rows.len));
    errdefer {
        for (cards.items) |card| card.deinit(alloc);
        cards.deinit(alloc);
    }
    next: for (rows) |row| {
        if (row != .object) continue;
        const id_value = row.object.get("id") orelse continue;
        if (id_value != .integer) continue;
        const id = std.math.cast(i32, id_value.integer) orelse continue;
        if (id <= 0) continue;
        const subject = checkedSubject(row, id) catch continue;
        for (cards.items) |card| if (card.id == id) continue :next;
        const card = makeCard(alloc, subject, id, use_cn) catch |err| switch (err) {
            error.InvalidBangumiSubject => continue,
            else => return err,
        };
        cards.appendAssumeCapacity(card);
        if (cards.items.len == 12) break;
    }
    return cards.toOwnedSlice(alloc);
}

fn coverUrl(obj: std.json.ObjectMap) []const u8 {
    const images = obj.get("images") orelse return "";
    if (images != .object) return "";
    // 主机后必须紧跟 /，不能把用户信息、伪造域名后缀或其它端口交给浏览器。
    const origin = "https://lain.bgm.tv/";
    for ([_][]const u8{ "common", "medium", "large", "small", "grid" }) |size| {
        const url = stringField(images.object, size);
        if (url.len <= origin.len or !std.ascii.startsWithIgnoreCase(url, origin)) continue;
        for (url[origin.len..]) |c| {
            if (std.ascii.isControl(c) or c == ' ' or c == '\\') break;
        } else return url;
    }
    return "";
}

fn makeCard(alloc: std.mem.Allocator, obj: std.json.ObjectMap, id: i32, use_cn: bool) !SubjectCard {
    const names = subjectNames(obj, use_cn) orelse return error.InvalidBangumiSubject;
    var card: SubjectCard = .{ .id = id, .title = "", .original = "", .platform = "", .date = "", .cover = "" };
    errdefer card.deinit(alloc);
    card.title = try alloc.dupe(u8, names.title);
    card.original = try alloc.dupe(u8, names.original);
    card.platform = try alloc.dupe(u8, stringField(obj, "platform"));
    card.date = try alloc.dupe(u8, stringField(obj, "date"));
    card.cover = try alloc.dupe(u8, coverUrl(obj));
    return card;
}

/// 返回的 Season 由调用方释放。没有相关候选时返回 null，不用排行榜首项兜底。
pub fn getSeason(io: std.Io, alloc: std.mem.Allocator, term: []const u8, use_cn: bool) !?Season {
    var client = std.http.Client{ .io = io, .allocator = alloc };
    defer client.deinit();
    return searchSeason(alloc, term, use_cn, &client, fetchBangumi);
}

fn searchSeason(alloc: std.mem.Allocator, term: []const u8, use_cn: bool, client: anytype, comptime fetch: anytype) !?Season {
    const query = try Title.init(alloc, term);
    defer query.deinit(alloc);
    if (query.key.len == 0) return null;

    // 仅在有效响应没有匹配项时，用去季号、片种的标题检索一次。两次都按原查询筛选。
    for ([_][]const u8{ term, query.base }, 0..) |keyword, i| {
        if (i == 1) {
            if (keyword.len == 0 or std.mem.eql(u8, term, keyword)) break;
            log.info("未命中指定季度或片种，使用基础标题再查一次: {s}\n", .{keyword});
        }
        const payload = try buildSearchRequestBody(alloc, keyword);
        defer alloc.free(payload);
        const body = try fetch(client, search_url, payload);
        defer alloc.free(body);
        if (try selectSeason(alloc, query, body, use_cn)) |season| return season;
    }
    return null;
}

const Title = struct {
    key: []const u8,
    base: []const u8,
    season: ?u8,
    kind: ?media.Kind,

    fn deinit(self: Title, alloc: std.mem.Allocator) void {
        alloc.free(self.key);
        if (self.season != null or self.kind != null) alloc.free(self.base);
    }

    fn init(alloc: std.mem.Allocator, raw: []const u8) !Title {
        const season = filter.detectSeasonNumber(raw);
        const kind = media.detect(raw);
        const no_season = if (season != null) try filter.seasonBase(alloc, raw) else raw;
        defer if (season != null and kind != null) alloc.free(no_season);
        const base = if (kind != null) try media.base(alloc, no_season) else no_season;
        errdefer if (season != null or kind != null) alloc.free(base);

        // 比较时忽略常用中日英文标点、全角空格、英文大小写及全角英数字差异。
        var key = try std.ArrayList(u8).initCapacity(alloc, base.len);
        defer key.deinit(alloc);
        var it = (try std.unicode.Utf8View.init(base)).iterator();
        while (it.nextCodepointSlice()) |bytes| {
            const cp = std.unicode.utf8Decode(bytes) catch unreachable;
            switch (cp) {
                0...127, 0xff01...0xff5e => {
                    const c: u8 = @intCast(if (cp > 127) cp - 0xfee0 else cp);
                    if (std.ascii.isAlphanumeric(c)) key.appendAssumeCapacity(std.ascii.toLower(c));
                },
                '×', '·', '・', 0x2000...0x206f, 0x3000...0x3003, 0x3008...0x301f => {},
                else => key.appendSliceAssumeCapacity(bytes),
            }
        }
        return .{ .key = try key.toOwnedSlice(alloc), .base = base, .season = season, .kind = kind };
    }
};

fn stringField(obj: std.json.ObjectMap, name: []const u8) []const u8 {
    return valueAsString(obj.get(name) orelse return "") orelse "";
}

/// 仅当查询基础标题完整匹配时才把候选尾部的 II / 2 等视作弱季号，保留《86》等数字标题。
fn sequelSuffix(key: []const u8, query: []const u8) ?u8 {
    if (!std.mem.startsWith(u8, key, query) or key.len == query.len) return null;
    const suffix = key[query.len..];
    const roman = [_][]const u8{ "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix", "x" };
    for (roman, 2..) |numeral, n| if (std.mem.eql(u8, suffix, numeral)) return @intCast(n);
    if (suffix.len > 2 or std.mem.findNone(u8, suffix, "0123456789") != null) return null;
    const number = std.fmt.parseInt(u8, suffix, 10) catch return null;
    return if (number > 0) number else null;
}

const Candidate = struct {
    score: i32 = 0,
    season: ?u8 = null,
    inferred_season: ?u8 = null,
    kind: ?media.Kind = null,

    fn consider(self: *Candidate, alloc: std.mem.Allocator, query: Title, text: []const u8, alias: bool) !void {
        if (text.len == 0) return;
        const title = try Title.init(alloc, text);
        defer title.deinit(alloc);
        const suffix = if (title.season == null) sequelSuffix(title.key, query.key) else null;
        const shorter, const longer = if (title.key.len < query.key.len)
            .{ title.key, query.key }
        else
            .{ query.key, title.key };
        // 正式名称或别名完全相等，优先于附带副标题的前缀匹配。短词不放宽。
        const relevance: i32 = if (std.mem.eql(u8, title.key, query.key))
            100
        else if (suffix != null)
            95
        else if (query.kind != null and query.key.len >= 4 and std.mem.startsWith(u8, title.key, query.key))
            70
        else if (shorter.len >= 4 and shorter.len >= longer.len / 2 and std.mem.startsWith(u8, longer, shorter))
            65
        else
            0;
        if (alias and relevance == 0) return;
        // 季度可能只标在日文原名，按正式标题、相关别名的顺序补充信息。
        if (self.season == null) self.season = title.season;
        if (self.inferred_season == null) self.inferred_season = suffix;
        if (self.kind == null) self.kind = title.kind;
        self.score = @max(self.score, relevance - @as(i32, if (alias) 4 else 0));
    }

    fn aliases(self: *Candidate, alloc: std.mem.Allocator, query: Title, value: std.json.Value) !void {
        if (value == .string) return self.consider(alloc, query, value.string, true);
        if (value != .array) return;
        for (value.array.items) |entry| {
            const text = switch (entry) {
                .string => |s| s,
                .object => |o| stringField(o, "v"),
                else => continue,
            };
            try self.consider(alloc, query, text, true);
        }
    }
};

fn candidateScore(alloc: std.mem.Allocator, query: Title, obj: std.json.ObjectMap) !?i32 {
    const id = obj.get("id") orelse return null;
    if (id != .integer or id.integer <= 0 or id.integer > std.math.maxInt(i32)) return null;
    if (obj.get("type")) |t| if (t != .integer or t.integer != 2) return null;
    const original = stringField(obj, "name");
    if (std.mem.trim(u8, original, &std.ascii.whitespace).len == 0) return null;

    var candidate: Candidate = .{ .kind = media.detect(stringField(obj, "platform")) };
    try candidate.consider(alloc, query, stringField(obj, "name_cn"), false);
    try candidate.consider(alloc, query, original, false);
    for ([_][]const u8{ "aliases", "alias", "name_en" }) |field| {
        if (obj.get(field)) |v| try candidate.aliases(alloc, query, v);
    }
    if (obj.get("infobox")) |info| {
        if (info == .array) for (info.array.items) |row| {
            if (row != .object) continue;
            const key = stringField(row.object, "key");
            if (!std.mem.eql(u8, key, "别名") and !std.mem.eql(u8, key, "別名")) continue;
            try candidate.aliases(alloc, query, row.object.get("value") orelse continue);
        };
    }
    if (candidate.score == 0) return null;
    const season = candidate.season orelse candidate.inferred_season orelse 1;
    if (query.season != null and query.season != season) return null;
    if (query.kind != null and query.kind != candidate.kind) return null;
    if (query.season == null and season != 1) candidate.score -= 40;
    if (query.kind == null and candidate.kind == .tv) candidate.score += 2;
    if (query.kind == null and (candidate.kind == .ova or candidate.kind == .movie)) candidate.score -= 10;
    if (obj.get("eps")) |eps| if ((valueAsI64(eps) orelse 0) > 0) {
        candidate.score += 1;
    };
    return candidate.score;
}

fn selectSeason(alloc: std.mem.Allocator, query: Title, body: []const u8, use_cn: bool) !?Season {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    var best: ?std.json.ObjectMap = null;
    var highest: i32 = 0;
    for (try searchRows(parsed.value)) |item| {
        if (item != .object) continue;
        const score = try candidateScore(alloc, query, item.object) orelse continue;
        if (score > highest) {
            best = item.object;
            highest = score;
        }
    }
    return seasonFromSubject(alloc, best orelse return null, use_cn);
}

fn subjectNames(obj: std.json.ObjectMap, use_cn: bool) ?struct { title: []const u8, original: []const u8 } {
    const original = std.mem.trim(u8, stringField(obj, "name"), &std.ascii.whitespace);
    const chinese = std.mem.trim(u8, stringField(obj, "name_cn"), &std.ascii.whitespace);
    const chosen = if (use_cn and chinese.len > 0) chinese else original;
    if (chosen.len == 0) return null;
    return .{ .title = chosen, .original = original };
}

/// 搜索和条目详情共用语言选择与字段解析，返回值不借用 JSON 内存。
fn seasonFromSubject(alloc: std.mem.Allocator, selected: std.json.ObjectMap, use_cn: bool) !?Season {
    const id_val = selected.get("id") orelse return null;
    const id_i64 = valueAsI64(id_val) orelse return null;
    const id_int = std.math.cast(i32, id_i64) orelse return null;
    if (id_int <= 0) return null;

    const names = subjectNames(selected, use_cn) orelse return null;
    const name_copy = try jsonStringDup(alloc, names.title);
    errdefer alloc.free(name_copy);

    // 提取平台信息
    const platform_str = if (selected.get("platform")) |p| valueAsString(p) orelse "Unknown" else "Unknown";
    const platform_copy = try jsonStringDup(alloc, platform_str);

    // 提取集数
    const eps_count: i32 = if (selected.get("eps")) |e| blk: {
        const eps_i64 = valueAsI64(e) orelse 0;
        break :blk std.math.cast(i32, eps_i64) orelse 0;
    } else 0;

    // 提取评分
    var rating_score: f64 = 0.0;
    if (selected.get("rating")) |rating_val| {
        if (rating_val == .object) {
            const rating_obj = rating_val.object;
            if (rating_obj.get("score")) |score_val| {
                rating_score = valueAsF64(score_val) orelse 0.0;
            }
        }
    }

    return Season{
        .id = id_int,
        .name = name_copy,
        .platform = platform_copy,
        .eps = eps_count,
        .score = rating_score,
    };
}

test "subject cards preserve API order, filter invalid or duplicate rows and stop at twelve" {
    const t = std.testing;
    const alloc = t.allocator;
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(alloc);
    try json.appendSlice(alloc,
        \\{"data":[null,{"type":1,"id":1,"name":"book"},{"type":2,"id":0,"name":"invalid"},
        \\{"type":2,"id":3,"name":" "},{"type":2,"id":42,"name":"Original","name_cn":"中文名","platform":"TV","date":"2026-04-01",
        \\"images":{"common":"https://lain.bgm.tv/r/400/pic/cover/l/42.jpg"}},{"id":42,"type":2,"name":"duplicate"}
    );
    for (1..15) |n| try json.print(alloc, ",{{\"type\":2,\"id\":{d},\"name\":\"Title {d}\"}}", .{ n, n });
    try json.appendSlice(alloc, "]}");
    const cards = try parseSearchCards(alloc, json.items, true);
    defer {
        for (cards) |card| card.deinit(alloc);
        alloc.free(cards);
    }
    @memset(json.items, 0); // 返回的字段不能指向响应或解析临时内存。
    try t.expectEqual(12, cards.len);
    try t.expectEqual(42, cards[0].id);
    try t.expectEqualStrings("中文名", cards[0].title);
    try t.expectEqualStrings("Original", cards[0].original);
    try t.expectEqualStrings("TV", cards[0].platform);
    try t.expectEqualStrings("2026-04-01", cards[0].date);
    try t.expectEqualStrings("https://lain.bgm.tv/r/400/pic/cover/l/42.jpg", cards[0].cover);
    try t.expectEqualStrings("Title 1", cards[1].title);
    try t.expectEqualStrings("", cards[1].date);
    try t.expectEqual(11, cards[11].id);
    try t.expectError(error.InvalidBangumiSearch, parseSearchCards(alloc, "{}", true));
    const empty = try searchCards(t.io, alloc, " \t", true);
    defer alloc.free(empty);
    try t.expectEqual(0, empty.len);
}

test "subject card validates ID, anime type and exact HTTPS cover origin" {
    const t = std.testing;
    const body =
        \\{"id":42,"type":2,"name":"Original","name_cn":"中文名","date":null,"images":{
        \\"common":"https://lain.bgm.tv.evil.invalid/fake","medium":"https://lain.bgm.tv/image.jpg"}}
    ;
    const card = try parseSubjectCard(t.allocator, body, 42, false);
    defer card.deinit(t.allocator);
    try t.expectEqualStrings("Original", card.title);
    try t.expectEqualStrings("https://lain.bgm.tv/image.jpg", card.cover);
    try t.expectEqualStrings("", card.date);
    try t.expectError(error.SubjectIdMismatch, parseSubjectCard(t.allocator, body, 43, true));
    try t.expectError(error.SubjectNotAnime, parseSubjectCard(t.allocator,
        \\{"id":42,"type":4,"name":"game"}
    , 42, true));
    try t.expectError(error.InvalidSubjectId, subjectCard(t.io, t.allocator, -1, true));
    const untrusted = try parseSubjectCard(t.allocator,
        \\{"type":2,"id":42,"name":"A","images":{"common":"http://lain.bgm.tv/a","medium":"https://lain.bgm.tv@evil.invalid/b",
        \\"large":"https://lain.bgm.tv:8443/c","small":"//lain.bgm.tv/d","grid":"data:image/png;base64,AA"}}
    , 42, true);
    defer untrusted.deinit(t.allocator);
    try t.expectEqualStrings("", untrusted.cover);
}

fn expectSelection(term: []const u8, body: []const u8, expected: ?i32) !void {
    const alloc = std.testing.allocator;
    const query = try Title.init(alloc, term);
    defer query.deinit(alloc);
    const result = try selectSeason(alloc, query, body, true);
    defer if (result) |season| deinitSeason(alloc, season);
    try std.testing.expectEqual(expected, if (result) |s| s.id else null);
}

test "Bangumi search: title relevance beats TV popularity and rejects unrelated results" {
    const body =
        \\{"data":[
        \\ {"id":1,"name":"Unrelated","platform":"TV","rating":{"score":9.9},"eps":24},
        \\ {"id":2,"name":"BLUE-LOCK","name_cn":"蓝色监狱","platform":"Web",
        \\  "aliases":["Bluelock Anime"],"infobox":[{"key":"别名","value":[{"v":"藍色監獄"}]}]},
        \\ {"id":3,"name":"BLUE LOCK EXTRA","platform":"TV","eps":12},
        \\ {"id":4,"type":1,"name":"蓝色监狱","platform":"TV","eps":12}
        \\]}
    ;
    for ([_][]const u8{ "Ｂｌｕｅ．ＬＯＣＫ", "蓝色监狱", "Bluelock Anime", "藍色監獄" }) |term| {
        try expectSelection(term, body, 2);
    }
    try expectSelection("Other show", body, null);
    try expectSelection("LO", body, null);
}

test "Bangumi search: explicit season never falls back to first, other or unmarked seasons" {
    const body =
        \\{"data":[
        \\ {"id":3,"name":"星之旅 第三季","platform":"TV","eps":12},
        \\ {"id":1,"name":"星之旅","platform":"TV","eps":24},
        \\ {"id":2,"name":"星の旅 第2期","name_cn":"星之旅","platform":"Web"},
        \\ {"id":4,"name":"Demo II"},{"id":5,"name":"另一个作品 第二季"}
        \\]}
    ;
    try expectSelection("星之旅 Season 2", body, 2);
    try expectSelection("星之旅 S04", body, null);
    try expectSelection("星之旅", body, 1);
    try expectSelection("星之旅 S01", body, 1);
    try expectSelection("Demo S2", body, 4);
    try expectSelection("Demo S1", body, null);
    try expectSelection("86",
        \\{"data":[{"id":5,"name":"86"}]}
    , 5);
}

test "Bangumi search: media type constrains both platform and title matches" {
    const body =
        \\{"data":[
        \\ {"id":1,"name":"氷菓","name_cn":"冰菓","platform":"TV","eps":22},
        \\ {"id":111762,"name":"氷菓 持つべきものは","name_cn":"冰菓 应该持有之物","platform":"OVA"},
        \\ {"id":3,"name":"劇場版 氷菓","name_cn":"冰菓","platform":"剧场版"},
        \\ {"id":4,"name":"作品 OAD","platform":"Web"}
        \\]}
    ;
    for ([_][]const u8{ "冰菓 OAD", "冰菓 OVA" }) |term| try expectSelection(term, body, 111762);
    for ([_][]const u8{ "冰菓 The Movie", "冰菓 電影", "映画 氷菓", "剧场版 冰菓" }) |term| {
        try expectSelection(term, body, 3);
    }
    try expectSelection("冰菓 TV", body, 1);
    try expectSelection("冰菓", body, 1);
    try expectSelection("作品 OVA", body, 4);
    try expectSelection("作品 Movie", body, null);
}

test "Bangumi search: retry stripped keyword once, never retry errors or drop original constraints" {
    const t = std.testing;
    const Mock = struct {
        calls: usize = 0,
        fail: bool = false,

        fn fetch(self: *@This(), _: []const u8, payload: []const u8) ![]u8 {
            self.calls += 1;
            if (self.fail) return error.NetworkDown;
            const request = try std.json.parseFromSlice(struct { keyword: []const u8 }, t.allocator, payload, .{ .ignore_unknown_fields = true });
            defer request.deinit();
            try t.expectEqualStrings(if (self.calls == 1) "Demo S2 OVA" else "Demo", request.value.keyword);
            return t.allocator.dupe(u8, if (self.calls == 1)
                \\{"data":[{"id":1,"name":"Demo OVA"}]}
            else
                \\{"data":[{"id":1,"name":"Demo OVA"},{"id":2,"name":"Demo S2","platform":"TV"},{"id":3,"name":"Demo 第二季","platform":"OVA"}]}
            );
        }
    };
    var mock: Mock = .{};
    const season = (try searchSeason(t.allocator, "Demo S2 OVA", true, &mock, Mock.fetch)).?;
    defer deinitSeason(t.allocator, season);
    try t.expectEqual(3, season.id);
    try t.expectEqual(2, mock.calls);
    mock = .{ .fail = true };
    try t.expectError(error.NetworkDown, searchSeason(t.allocator, "Demo S2 OVA", true, &mock, Mock.fetch));
    try t.expectEqual(1, mock.calls);
}

test "manual subject ID: check identity and animation type, prefer Chinese with original fallback" {
    const t = std.testing;
    const body =
        \\{"id":42,"type":2,"name":"原題","name_cn":"中文名","platform":"TV","eps":12,"rating":{"score":8.5}}
    ;
    const cn = try parseSubjectById(t.allocator, body, 42, true);
    defer deinitSeason(t.allocator, cn);
    try t.expectEqualStrings("中文名", cn.name);
    try t.expectEqualStrings("TV", cn.platform);
    try t.expectEqual(12, cn.eps);
    try t.expectEqual(8.5, cn.score);
    const original = try parseSubjectById(t.allocator, body, 42, false);
    defer deinitSeason(t.allocator, original);
    try t.expectEqualStrings("原題", original.name);
    const no_cn = try parseSubjectById(t.allocator,
        \\{"id":42,"type":2,"name":"原題","name_cn":" "}
    , 42, true);
    defer deinitSeason(t.allocator, no_cn);
    try t.expectEqualStrings("原題", no_cn.name);
    try t.expectError(error.SubjectIdMismatch, parseSubjectById(t.allocator, body, 43, true));
    try t.expectError(error.SubjectNotAnime, parseSubjectById(t.allocator,
        \\{"id":42,"type":1,"name":"书籍"}
    , 42, true));
    try t.expectError(error.InvalidBangumiSubject, parseSubjectById(t.allocator,
        \\{"id":42,"type":2,"name":"  "}
    , 42, true));
    try t.expectError(error.InvalidSubjectId, getSeasonById(t.io, t.allocator, 0, true));
}

/// 获取某个 Season 的所有 episodes 列表（会处理分页）。
///
/// 返回值为 `std.ArrayList(Episode)`：每个 Episode.name 为 owned slice，调用方必须 `deinitEpisodeList`。
pub fn getEpisodes(io: std.Io, alloc: std.mem.Allocator, id: i32, use_cn: bool) !?EpisodeList {
    return getEpisodesByType(io, alloc, id, use_cn, 0);
}

/// 正剧 (type=0) 要求 ep>0；特典 (type=1) 允许 ep=0。
pub fn getEpisodesByType(io: std.Io, alloc: std.mem.Allocator, id: i32, use_cn: bool, episode_type: i64) !?EpisodeList {
    var client = std.http.Client{ .io = io, .allocator = alloc };
    defer client.deinit();
    var episodes = EpisodeList.empty;
    errdefer deinitEpisodeList(alloc, &episodes);

    const limit: i32 = 100;
    var cursor: EpisodeCursor = .{};

    while (true) {
        const url = try buildEpisodesUrl(alloc, id, limit, cursor.offset);
        defer alloc.free(url);
        const body = try fetchBangumi(&client, url, null);
        defer alloc.free(body);

        try parseEpisodesResponsePage(alloc, body, use_cn, &episodes, &cursor, episode_type);
        if (cursor.offset == cursor.total) break;
    }

    return if (episodes.items.len == 0) null else episodes;
}

const EpisodeCursor = struct {
    offset: i32 = 0,
    total: ?i32 = null,
};

/// 解析 Bangumi v0 /episodes 响应的一页，追加指定类型的剧集。
///
/// 关键点：Bangumi 的 episodes 会混入特别篇/OVA 等（type=1 等），它们常见的 sort 也从 1/2 开始，
/// 若不过滤会覆盖正片 E01/E02 的名称，导致重命名错误。
///
/// 过滤规则（默认正片）：
/// - type 必须为 0
/// - ep 必须 > 0（避免 ep=0 的特典/条目）
fn parseEpisodesResponsePage(
    alloc: std.mem.Allocator,
    body: []const u8,
    use_cn: bool,
    episodes: *EpisodeList,
    cursor: *EpisodeCursor,
    episode_type: i64,
) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();

    const root_obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidEpisodePage,
    };
    const total_node = root_obj.get("total") orelse return error.InvalidEpisodePage;
    const total = std.math.cast(i32, valueAsI64(total_node) orelse return error.InvalidEpisodePage) orelse return error.InvalidEpisodePage;
    if (total < 0 or (cursor.total != null and total != cursor.total)) return error.InvalidEpisodePage;

    const data_node = root_obj.get("data") orelse return error.InvalidEpisodePage;
    const data_arr = switch (data_node) {
        .array => |a| a,
        else => return error.InvalidEpisodePage,
    };

    // 必须按原始条数推进，即使整页都被类型过滤也不能提前停止。
    const consumed = data_arr.items.len;
    if (consumed > total - cursor.offset) return error.InvalidEpisodePage;
    if (consumed == 0 and cursor.offset < total) return error.IncompleteEpisodeList;
    const min_ep: i64 = if (episode_type == 0) 1 else 0;
    for (data_arr.items) |ep_node| {
        const ep_obj = switch (ep_node) {
            .object => |o| o,
            else => continue,
        };

        const type_val = ep_obj.get("type") orelse continue;
        const ep_val = ep_obj.get("ep") orelse continue;
        const type_i64 = valueAsI64(type_val) orelse continue;
        const ep_i64 = valueAsI64(ep_val) orelse continue;
        if (type_i64 != episode_type) continue;
        if (ep_i64 < min_ep or ep_i64 > std.math.maxInt(i32)) continue;

        const sort_val = ep_obj.get("sort") orelse continue;
        const name_val_v = ep_obj.get("name") orelse continue;
        const name_cn_val_v = ep_obj.get("name_cn") orelse name_val_v;

        const sort_f = valueAsF64(sort_val) orelse continue;
        if (!(sort_f >= 0 and sort_f < 0x1p31)) continue;
        const name_val = valueAsString(name_val_v) orelse continue;
        const name_cn_val = valueAsString(name_cn_val_v);
        const chosen: []const u8 = if (use_cn and name_cn_val != null and name_cn_val.?.len > 0) name_cn_val.? else name_val;
        const name_copy = try jsonStringDup(alloc, chosen);
        errdefer alloc.free(name_copy);
        try episodes.append(alloc, .{ .sort = sort_f, .number = if (episode_type == 0) @intCast(ep_i64) else null, .name = name_copy });
    }

    cursor.total = total;
    cursor.offset += @intCast(consumed);
}

test "getEpisodes: filter out specials (type!=0/ep==0) to avoid overriding E01" {
    const fixture =
        "{\n" ++
        "  \"total\": 4,\n" ++
        "  \"data\": [\n" ++
        "    {\"type\": 0, \"ep\": 1, \"sort\": 1, \"name\": \"TV1\", \"name_cn\": \"正片1\"},\n" ++
        "    {\"type\": 0, \"ep\": 2, \"sort\": 2, \"name\": \"TV2\", \"name_cn\": \"正片2\"},\n" ++
        "    {\"type\": 1, \"ep\": 0, \"sort\": 1, \"name\": \"SP1\", \"name_cn\": \"特典1\"},\n" ++
        "    {\"type\": 1, \"ep\": 0, \"sort\": 2, \"name\": \"SP2\", \"name_cn\": \"特典2\"}\n" ++
        "  ]\n" ++
        "}\n";

    var cursor: EpisodeCursor = .{};
    var eps = EpisodeList.empty;
    defer deinitEpisodeList(std.testing.allocator, &eps);

    try parseEpisodesResponsePage(std.testing.allocator, fixture, true, &eps, &cursor, 0);
    try std.testing.expectEqual(4, cursor.offset);
    try std.testing.expectEqual(@as(usize, 2), eps.items.len);
    try std.testing.expectEqual(@as(f64, 1.0), eps.items[0].sort);
    try std.testing.expectEqualStrings("正片1", eps.items[0].name);
    try std.testing.expectEqual(@as(f64, 2.0), eps.items[1].sort);
    try std.testing.expectEqualStrings("正片2", eps.items[1].name);
}

test "episodes: skip non-matching pages, reject interrupted or inconsistent lists" {
    const alloc = std.testing.allocator;
    var eps = EpisodeList.empty;
    defer deinitEpisodeList(alloc, &eps);
    var cursor: EpisodeCursor = .{};
    const first =
        \\{"total":2,"data":[{"type":0,"ep":1,"sort":1,"name":"TV"}]}
    ;
    const second =
        \\{"total":2,"data":[{"type":1,"ep":0,"sort":1,"name":"SP"}]}
    ;
    try parseEpisodesResponsePage(alloc, first, true, &eps, &cursor, 1);
    try std.testing.expectEqual(1, cursor.offset);
    try std.testing.expectEqual(0, eps.items.len);
    try std.testing.expectError(error.IncompleteEpisodeList, parseEpisodesResponsePage(alloc, "{\"total\":2,\"data\":[]}", true, &eps, &cursor, 1));
    try std.testing.expectError(error.InvalidEpisodePage, parseEpisodesResponsePage(alloc, "{\"total\":1,\"data\":[]}", true, &eps, &cursor, 1));
    try parseEpisodesResponsePage(alloc, second, true, &eps, &cursor, 1);
    try std.testing.expectEqual(2, cursor.offset);
    try std.testing.expectEqual(1, eps.items.len);
    try std.testing.expectEqualStrings("SP", eps.items[0].name);
}

test "search body: escape quotes, backslashes and newlines without changing the filter" {
    const alloc = std.testing.allocator;
    const keyword = "动画 \"A\"\\B\nS2";
    const body = try buildSearchRequestBody(alloc, keyword);
    defer alloc.free(body);
    const Search = struct { keyword: []const u8, sort: []const u8, filter: struct { type: [1]i32 } };
    const parsed = try std.json.parseFromSlice(Search, alloc, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(keyword, parsed.value.keyword);
    try std.testing.expectEqualStrings("match", parsed.value.sort);
    try std.testing.expectEqual(2, parsed.value.filter.type[0]);
}

test "LLM: clearing config must not reuse a previously configured key" {
    llm.configure(.{ .api_key = "placeholder", .url = "invalid" });
    llm.configure(.{ .url = "invalid" });
    defer llm.configure(.{});
    try std.testing.expectError(error.MissingApiKey, llm.req_llm(std.testing.io, std.testing.allocator, "test"));
}

/// 释放 Season 内部的 name/platform。
pub fn deinitSeason(alloc: std.mem.Allocator, season: Season) void {
    alloc.free(season.name);
    alloc.free(season.platform);
}

/// 释放 EpisodeList：包括每集 name 与 ArrayList 本体。
pub fn deinitEpisodeList(alloc: std.mem.Allocator, list: *EpisodeList) void {
    for (list.items) |ep| {
        alloc.free(ep.name);
    }
    list.deinit(alloc);
}

test "LLM names accept default JSON and plain titles without querying for a JSON blob" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { content: []const u8, expected: ?[]const u8 }{
        .{ .content = "{\"anime_name\":\"星空\"}", .expected = "星空" },
        .{ .content = "Show Season 2", .expected = "Show Season 2" },
        .{ .content = "{\"anime_name\":null}", .expected = null },
        .{ .content = "{\"unrelated\":42}", .expected = null },
    };
    for (cases) |case| {
        const response = try std.json.Stringify.valueAlloc(alloc, .{ .choices = .{.{ .message = .{ .content = case.content } }} }, .{});
        defer alloc.free(response);
        const actual = try llm.extractAnimeNameFromResponse(alloc, response);
        defer if (actual) |title| alloc.free(title);
        if (case.expected) |title| {
            try std.testing.expectEqualStrings(title, actual orelse return error.MissingTitle);
        } else try std.testing.expect(actual == null);
    }
}
