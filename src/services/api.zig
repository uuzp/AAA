const std = @import("std");
const log = @import("../io/log.zig");
const filter = @import("../io/filter.zig");

pub const BangumiOptions = struct {
    user_agent: ?[]const u8 = null,
};

const default_user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";
var g_user_agent: ?[]const u8 = null;

pub fn configureBangumi(opts: BangumiOptions) void {
    const agent = opts.user_agent orelse "";
    g_user_agent = if (agent.len > 0) agent else null;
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

        const result = client.fetch(.{
            .location = .{ .url = url },
            .method = .POST,
            .payload = body,
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .authorization = .{ .override = auth_header_value },
            },
            .response_writer = &response_writer.writer,
        }) catch |err| {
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

/// 单集信息（sort 为集号/排序，可能是小数）。
pub const Episode = struct {
    sort: f64,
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
        .sort = "rank",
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

    const result = try client.fetch(.{
        .location = .{ .url = url },
        .payload = payload,
        .headers = .{
            .user_agent = .{ .override = g_user_agent orelse default_user_agent },
            .content_type = if (payload != null) .{ .override = "application/json" } else .omit,
        },
        .response_writer = &response_writer.writer,
    });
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

/// 手动指定条目只查询详情，不再用名称搜索或让 LLM 重新选择。
pub fn getSeasonById(io: std.Io, alloc: std.mem.Allocator, id: i32, use_cn: bool) !Season {
    if (id <= 0) return error.InvalidSubjectId;
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://api.bgm.tv/v0/subjects/{d}", .{id});
    var client = std.http.Client{ .io = io, .allocator = alloc };
    defer client.deinit();
    const body = try fetchBangumi(&client, url, null);
    defer alloc.free(body);
    return parseSubjectById(alloc, body, id, use_cn);
}

fn parseSubjectById(alloc: std.mem.Allocator, body: []const u8, id: i32, use_cn: bool) !Season {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidBangumiSubject;
    const subject = parsed.value.object;
    const actual = subject.get("id") orelse return error.InvalidBangumiSubject;
    if (actual != .integer or actual.integer != id) return error.SubjectIdMismatch;
    const kind = subject.get("type") orelse return error.InvalidBangumiSubject;
    if (kind != .integer or kind.integer != 2) return error.SubjectNotAnime;
    return try seasonFromSubject(alloc, subject, use_cn) orelse error.InvalidBangumiSubject;
}

/// 通过 Bangumi 搜索获取一个最匹配的 Season。
///
/// - term：搜索关键词（建议包含季信息，如 "Season 2"/"S2"）
/// - use_cn：优先使用 name_cn（若存在且非空）
///
/// 返回：
/// - null：未找到合适结果
/// - Season：其 name/platform 为 owned slice，调用方必须 `deinitSeason`
pub fn getSeason(io: std.Io, alloc: std.mem.Allocator, term: []const u8, use_cn: bool) !?Season {
    const url = "https://api.bgm.tv/v0/search/subjects";
    const request_body = try buildSearchRequestBody(alloc, term);
    defer alloc.free(request_body);

    log.print("    [API] 请求 URL: {s}\n", .{url});

    var client = std.http.Client{ .io = io, .allocator = alloc };
    defer client.deinit();
    const body = fetchBangumi(&client, url, request_body) catch |err| {
        log.print("    [API] 请求失败: {}\n", .{err});
        return err;
    };
    defer alloc.free(body);
    log.print("    [API] 响应长度: {} 字节\n", .{body.len});
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch |err| {
        log.print("    [API] JSON 解析失败: {}\n", .{err});
        return err;
    };
    defer parsed.deinit();
    log.print("    [API] JSON 解析成功\n", .{});

    const root = parsed.value;
    const root_obj = switch (root) {
        .object => |o| o,
        else => {
            log.print("    [API] 响应不是 JSON 对象\n", .{});
            return null;
        },
    };

    // 新 API 返回的是 {data: [...], total: N} 格式
    const data_node = root_obj.get("data") orelse {
        log.print("    [API] 响应中没有 'data' 字段\n", .{});
        return null;
    };
    const data_array = switch (data_node) {
        .array => |a| a,
        else => {
            log.print("    [API] 'data' 字段不是数组\n", .{});
            return null;
        },
    };
    if (data_array.items.len == 0) {
        log.print("    [API] 搜索结果为空\n", .{});
        return null;
    }
    log.print("    [API] 找到 {} 个搜索结果\n", .{data_array.items.len});

    // 智能选择：优先选择 TV 动画且有集数的结果，并尽量匹配查询里的季信息
    const desired_season: u8 = filter.detectSeasonNumber(term) orelse 1;
    var best_match: ?std.json.ObjectMap = null;
    var best_score: i32 = -1;

    for (data_array.items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };

        var score: i32 = 0;

        // 季度匹配（避免同名第二季/续作被误选）
        const cand_name_v = obj.get("name") orelse null;
        const cand_name_cn_v = obj.get("name_cn") orelse null;
        const cand_name = if (cand_name_v) |v| valueAsString(v) orelse "" else "";
        const cand_name_cn = if (cand_name_cn_v) |v| valueAsString(v) orelse "" else "";
        const cand_title: []const u8 = if (cand_name_cn.len > 0) cand_name_cn else cand_name;
        const cand_season: u8 = filter.detectSeasonNumber(cand_title) orelse 1;
        if (cand_season == desired_season) {
            score += 15;
        } else {
            // 不匹配就扣分，但不要扣太狠（避免搜索词确实更像第二季时被完全压制）
            score -= 10;
        }

        // 优先 TV 类型 (+20分)
        if (obj.get("platform")) |platform_val| {
            if (valueAsString(platform_val)) |platform| {
                if (std.mem.eql(u8, platform, "TV")) score += 20;
            }
        }

        // 有集数的 (+10分)
        if (obj.get("eps")) |eps_val| {
            if (valueAsI64(eps_val)) |eps| {
                if (eps > 0) score += 10;
            }
        }

        // 有评分的 (+5分)
        if (obj.get("rating")) |rating_val| {
            if (rating_val == .object) score += 5;
        }

        // 不是锁定或 NSFW 的 (+3分)
        if (obj.get("locked")) |locked_val| {
            if (locked_val == .bool and locked_val.bool == false) score += 3;
        }

        if (score > best_score) {
            best_score = score;
            best_match = obj;
        }
    }

    // 如果没有找到好的匹配，使用第一个结果
    const selected = best_match orelse switch (data_array.items[0]) {
        .object => |o| o,
        else => return null,
    };

    log.print("    [API] 选择最佳匹配（得分: {}）\n", .{best_score});
    return seasonFromSubject(alloc, selected, use_cn);
}

/// 搜索和条目详情共用语言选择与字段解析，返回值不借用 JSON 内存。
fn seasonFromSubject(alloc: std.mem.Allocator, selected: std.json.ObjectMap, use_cn: bool) !?Season {
    const id_val = selected.get("id") orelse return null;
    const id_i64 = valueAsI64(id_val) orelse return null;
    const id_int = std.math.cast(i32, id_i64) orelse return null;
    if (id_int <= 0) return null;

    const name_val_v = selected.get("name") orelse return null;
    const original = std.mem.trim(u8, valueAsString(name_val_v) orelse return null, &std.ascii.whitespace);
    const chinese = if (selected.get("name_cn")) |cn| std.mem.trim(u8, valueAsString(cn) orelse "", &std.ascii.whitespace) else "";
    const chosen = if (use_cn and chinese.len > 0) chinese else original;
    if (chosen.len == 0) return null;
    const name_copy = try jsonStringDup(alloc, chosen);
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
        if (ep_i64 < min_ep) continue;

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
        try episodes.append(alloc, .{ .sort = sort_f, .name = name_copy });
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
    try std.testing.expectEqualStrings("rank", parsed.value.sort);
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
