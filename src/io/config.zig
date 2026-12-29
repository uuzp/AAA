const std = @import("std");

/// config模块：负责从config.toml读取和生成配置
/// 包括LLM请求地址、APIkey、提示词、输入输出文件夹路径、启动参数等
pub const AppConfig = struct {
    dry_run: bool = false,
    offline: bool = false,
    rematch: bool = false,
    export_path: ?[]const u8 = null,
    overrides: @import("overrides.zig").Overrides = .{},
    base: []const u8, // 源目录
    anime: []const u8, // 输出目录
    cache_dir: []const u8, // 缓存目录
    log_dir: []const u8, // 日志目录
    use_cn: bool, // 是否优先使用中文名
    debug: bool, // 是否写入调试日志
    llm_url: []const u8, // LLM API地址
    llm_api_key: []const u8, // LLM API密钥
    llm_model: []const u8, // LLM模型名称
    llm_prompt_template: []const u8, // LLM提示词模板
    bangumi_user_agent: []const u8, // Bangumi API User-Agent
    filter_custom_rules: []const []const u8, // 自定义过滤规则（类正则）
    special_folders: []const []const u8, // 特典/附加内容文件夹名列表（仅文件夹名，不含路径）
};

const DEFAULT_BASE = ".";
const DEFAULT_ANIME = "./anime";
const DEFAULT_CACHE_DIR = "./cache";
const DEFAULT_LOG_DIR = "./cache/logs";
const DEFAULT_LLM_URL = "https://openrouter.ai/api/v1/chat/completions";
const DEFAULT_LLM_MODEL = "arcee-ai/trinity-mini:free";
const DEFAULT_BANGUMI_UA = @import("../version.zig").user_agent;
const DEFAULT_PROMPT_TEMPLATE =
    \\根据以下文件夹名称，识别动画名称并返回JSON格式：
    \\文件夹名：{s}
    \\
    \\请返回格式：{"anime_name": "识别到的动画名称"}
;

pub const CliOptions = struct {
    web: bool = false,
    port: ?u16 = null,
    config_path: []const u8 = default_config_path,
    dry_run: bool = false,
    offline: bool = false,
    rematch: bool = false,
    export_path: ?[]const u8 = null,
    overrides_path: ?[]const u8 = null,

    pub fn applyRuntime(self: CliOptions, cfg: *AppConfig) void {
        cfg.dry_run = self.dry_run;
        cfg.offline = self.offline;
        cfg.rematch = self.rematch;
        cfg.export_path = self.export_path;
    }
};

pub const default_config_path = "config.toml";

const PathKey = enum { base, anime, cache_dir, log_dir };

fn bareName(name: []const u8) []const u8 {
    if (name.len >= 2 and (name[0] == '"' or name[0] == '\'') and name[name.len - 1] == name[0])
        return name[1 .. name.len - 1];
    return name;
}

fn pathKey(section: []const u8, key: []const u8) ?PathKey {
    const dot = if (section.len == 0) std.mem.findScalar(u8, key, '.') else null;
    const table = if (dot) |i| std.mem.trimEnd(u8, key[0..i], &std.ascii.whitespace) else section;
    const name = if (dot) |i| std.mem.trimStart(u8, key[i + 1 ..], &std.ascii.whitespace) else key;
    const field = std.meta.stringToEnum(PathKey, bareName(name)) orelse return null;
    const expected: []const u8 = switch (field) {
        .base, .anime => "paths",
        .cache_dir, .log_dir => "runtime",
    };
    return if (std.mem.eql(u8, bareName(table), expected)) field else null;
}

/// 从config.toml加载配置
pub fn loadFromFile(io: std.Io, alloc: std.mem.Allocator, path: []const u8, env_key: []const u8) !AppConfig {
    var cfg = try getDefault(alloc, env_key);
    errdefer deinit(&cfg, alloc);

    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1024 * 1024));
    defer alloc.free(data);

    var section: []const u8 = "";
    var seen_paths: std.EnumSet(PathKey) = .empty;
    var it = std.mem.splitScalar(u8, if (std.mem.startsWith(u8, data, "\xef\xbb\xbf")) data[3..] else data, '\n');

    var pending_multiline_key: ?[]const u8 = null;
    var pending_multiline_section: []const u8 = "";
    var pending_multiline_buf = std.ArrayList(u8).empty;
    defer pending_multiline_buf.deinit(alloc);

    var pending_array_key: ?[]const u8 = null;
    var pending_array_section: []const u8 = "";
    var pending_array_items = std.ArrayList([]const u8).empty;
    defer {
        for (pending_array_items.items) |s| alloc.free(s);
        pending_array_items.deinit(alloc);
    }

    while (it.next()) |raw_line_in| {
        var raw_line = raw_line_in;
        if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r') raw_line = raw_line[0 .. raw_line.len - 1];

        // 正在解析 """ 多行字符串
        if (pending_multiline_key) |k| {
            if (std.mem.find(u8, raw_line, "\"\"\"")) |end_idx| {
                try pending_multiline_buf.appendSlice(alloc, raw_line[0..end_idx]);
                try applyTomlKeyValue(alloc, &cfg, pending_multiline_section, k, .{ .string = pending_multiline_buf.items });
                pending_multiline_key = null;
                continue;
            } else {
                try pending_multiline_buf.appendSlice(alloc, raw_line);
                try pending_multiline_buf.append(alloc, '\n');
                continue;
            }
        }

        // 正在解析多行数组（目前仅支持字符串数组）
        if (pending_array_key) |k| {
            const cleaned = stripTomlComments(raw_line);
            const line = std.mem.trim(u8, cleaned, &std.ascii.whitespace);
            if (line.len == 0) continue;

            if (try parseTomlStringArrayLine(alloc, &pending_array_items, line)) {
                try applyTomlKeyValue(alloc, &cfg, pending_array_section, k, .{ .string_array = pending_array_items.items });
                for (pending_array_items.items) |item| alloc.free(item);
                pending_array_items.clearRetainingCapacity();
                pending_array_key = null;
            }
            continue;
        }

        const cleaned = stripTomlComments(raw_line);
        const line = std.mem.trim(u8, cleaned, &std.ascii.whitespace);
        if (line.len == 0) continue;

        if (line[0] == '[' and line[line.len - 1] == ']') {
            section = std.mem.trim(u8, line[1 .. line.len - 1], &std.ascii.whitespace);
            continue;
        }

        const eq_idx = std.mem.findScalar(u8, line, '=') orelse {
            if (std.mem.eql(u8, bareName(section), "paths") or std.mem.eql(u8, bareName(section), "runtime")) return error.InvalidToml;
            continue;
        };
        const key = std.mem.trim(u8, line[0..eq_idx], &std.ascii.whitespace);
        var value_src = std.mem.trim(u8, line[eq_idx + 1 ..], &std.ascii.whitespace);
        if (key.len == 0) continue;

        // 路径直接决定写入位置。解析失败时不能悄悄使用默认值或丢掉反斜杠。
        if (pathKey(section, key)) |field| {
            if (seen_paths.contains(field)) return error.InvalidToml;
            seen_paths.insert(field);
            const dest = switch (field) {
                .base => &cfg.base,
                .anime => &cfg.anime,
                .cache_dir => &cfg.cache_dir,
                .log_dir => &cfg.log_dir,
            };
            const value = try parseTomlStringOwned(alloc, value_src, .path);
            alloc.free(dest.*);
            dest.* = value;
            continue;
        }

        // """ 多行字符串
        if (std.mem.startsWith(u8, value_src, "\"\"\"")) {
            value_src = value_src[3..];
            if (std.mem.find(u8, value_src, "\"\"\"")) |end_idx| {
                try applyTomlKeyValue(alloc, &cfg, section, key, .{ .string = value_src[0..end_idx] });
            } else {
                pending_multiline_key = key;
                pending_multiline_section = section;
                pending_multiline_buf.clearRetainingCapacity();
                try pending_multiline_buf.appendSlice(alloc, value_src);
                try pending_multiline_buf.append(alloc, '\n');
            }
            continue;
        }

        // 字符串数组（可多行）
        if (value_src.len > 0 and value_src[0] == '[') {
            pending_array_key = key;
            pending_array_section = section;
            pending_array_items.clearRetainingCapacity();
            if (try parseTomlStringArrayLine(alloc, &pending_array_items, value_src)) {
                try applyTomlKeyValue(alloc, &cfg, pending_array_section, key, .{ .string_array = pending_array_items.items });
                for (pending_array_items.items) |item| alloc.free(item);
                pending_array_items.clearRetainingCapacity();
                pending_array_key = null;
            }
            continue;
        }

        if (value_src.len > 0 and value_src[0] == '"') {
            const owned = try parseTomlStringOwned(alloc, value_src, .other);
            defer alloc.free(owned);
            try applyTomlKeyValue(alloc, &cfg, section, key, .{ .string = owned });
            continue;
        }

        if (std.ascii.eqlIgnoreCase(value_src, "true") or std.ascii.eqlIgnoreCase(value_src, "false")) {
            const b = std.ascii.eqlIgnoreCase(value_src, "true");
            try applyTomlKeyValue(alloc, &cfg, section, key, .{ .boolean = b });
            continue;
        }
    }

    if (pending_array_key != null or pending_multiline_key != null) return error.InvalidToml;
    for (cfg.special_folders) |name| {
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
            std.mem.findAny(u8, name, "/\\:\x00") != null) return error.InvalidSpecialFolder;
    }
    try resolvePathsRelativeToConfig(alloc, path, &cfg);

    return cfg;
}

/// 获取默认配置（分配所有字段；调用方必须 deinit）
pub fn defaultConfig(alloc: std.mem.Allocator) !AppConfig {
    return getDefault(alloc, "");
}

fn getDefault(alloc: std.mem.Allocator, env_key: []const u8) !AppConfig {
    var cfg: AppConfig = .{
        .base = "",
        .anime = "",
        .cache_dir = "",
        .log_dir = "",
        .use_cn = true,
        .debug = false,
        .llm_url = "",
        .llm_api_key = "",
        .llm_model = "",
        .llm_prompt_template = "",
        .bangumi_user_agent = "",
        .filter_custom_rules = &.{},
        .special_folders = &.{},
    };
    errdefer deinit(&cfg, alloc);
    cfg.base = try alloc.dupe(u8, DEFAULT_BASE);
    cfg.anime = try alloc.dupe(u8, DEFAULT_ANIME);
    cfg.cache_dir = try alloc.dupe(u8, DEFAULT_CACHE_DIR);
    cfg.log_dir = try alloc.dupe(u8, DEFAULT_LOG_DIR);
    cfg.llm_url = try alloc.dupe(u8, DEFAULT_LLM_URL);
    cfg.llm_api_key = try alloc.dupe(u8, env_key);
    cfg.llm_model = try alloc.dupe(u8, DEFAULT_LLM_MODEL);
    cfg.llm_prompt_template = try alloc.dupe(u8, DEFAULT_PROMPT_TEMPLATE);
    cfg.bangumi_user_agent = try alloc.dupe(u8, DEFAULT_BANGUMI_UA);
    return cfg;
}

/// 预览、纠错和重新匹配选项可以放在配置路径之前或之后。
pub fn parseCliOptions(args: []const [:0]const u8) !CliOptions {
    var options: CliOptions = .{};
    var has_config = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return error.ShowUsage;
        if (std.mem.eql(u8, arg, "--web")) {
            options.web = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--port")) {
            if (options.port != null) return error.InvalidPort;
            i += 1;
            if (i >= args.len) return error.InvalidPort;
            options.port = std.fmt.parseInt(u16, args[i], 10) catch return error.InvalidPort;
            if (options.port == 0) return error.InvalidPort;
            continue;
        }
        if (std.mem.eql(u8, arg, "--dry-run") or std.mem.eql(u8, arg, "--preview") or std.mem.eql(u8, arg, "-n")) {
            options.dry_run = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--rematch")) {
            if (options.offline) return error.IncompatibleOptions;
            options.rematch = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--offline")) {
            if (options.rematch) return error.IncompatibleOptions;
            options.offline = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--export-overrides")) {
            if (options.export_path != null) return error.UnexpectedArgument;
            i += 1;
            if (i >= args.len or args[i].len == 0 or args[i][0] == '-') return error.MissingExportPath;
            options.export_path = args[i];
            options.dry_run = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--overrides")) {
            if (options.overrides_path != null) return error.UnexpectedArgument;
            i += 1;
            if (i >= args.len or args[i].len == 0 or args[i][0] == '-') return error.MissingOverridesPath;
            options.overrides_path = args[i];
            continue;
        }
        if (has_config) return error.UnexpectedArgument;
        if (std.mem.eql(u8, arg, "--config") or std.mem.eql(u8, arg, "-c")) {
            i += 1;
            if (i >= args.len) return error.MissingConfigPath;
        }
        if (args[i].len == 0) return error.MissingConfigPath;
        if (args[i][0] == '-') return error.UnexpectedArgument;
        has_config = true;
        options.config_path = args[i];
    }
    if (options.port != null and !options.web) return error.InvalidPort;
    if (options.web and (options.overrides_path != null or options.export_path != null or options.dry_run or options.rematch)) return error.WebOptions;
    return options;
}

/// 释放 `AppConfig` 内所有由 `alloc` 分配的字段。
///
/// 注意：`AppConfig` 内的字符串、字符串数组均为 owned memory。
pub fn deinit(cfg: *AppConfig, alloc: std.mem.Allocator) void {
    cfg.overrides.deinit(alloc);
    alloc.free(cfg.base);
    alloc.free(cfg.anime);
    alloc.free(cfg.cache_dir);
    alloc.free(cfg.log_dir);
    alloc.free(cfg.llm_url);
    alloc.free(cfg.llm_api_key);
    alloc.free(cfg.llm_model);
    alloc.free(cfg.llm_prompt_template);
    alloc.free(cfg.bangumi_user_agent);

    for (cfg.filter_custom_rules) |s| alloc.free(s);
    alloc.free(cfg.filter_custom_rules);

    for (cfg.special_folders) |s| alloc.free(s);
    alloc.free(cfg.special_folders);
}

const TomlValue = union(enum) {
    string: []const u8,
    boolean: bool,
    string_array: []const []const u8,
};

/// 去掉 TOML 行尾注释（支持字符串内的 `#` 不被当作注释）。
fn stripTomlComments(line: []const u8) []const u8 {
    var quote: u8 = 0;
    var escape = false;
    for (line, 0..) |c, i| {
        if (escape) {
            escape = false;
            continue;
        }
        if (quote == '"' and c == '\\') {
            escape = true;
            continue;
        }
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '#') return line[0..i];
    }
    return line;
}

// 先完整分配，再替换，确保分配失败时旧配置仍可释放。
fn replaceOwnedString(alloc: std.mem.Allocator, dst: *[]const u8, src: []const u8) !void {
    const copy = try alloc.dupe(u8, src);
    alloc.free(dst.*);
    dst.* = copy;
}

fn replaceOwnedStringArray(alloc: std.mem.Allocator, dst: *[]const []const u8, src: []const []const u8) !void {
    const out = try alloc.alloc([]const u8, src.len);
    errdefer alloc.free(out);
    for (src, 0..) |s, i| {
        errdefer for (out[0..i]) |item| alloc.free(item);
        out[i] = try alloc.dupe(u8, s);
    }
    for (dst.*) |item| alloc.free(item);
    alloc.free(dst.*);
    dst.* = out;
}

fn resolvePathsRelativeToConfig(alloc: std.mem.Allocator, config_path: []const u8, cfg: *AppConfig) !void {
    try resolveOwnedPathField(alloc, config_path, &cfg.base);
    try resolveOwnedPathField(alloc, config_path, &cfg.anime);
    try resolveOwnedPathField(alloc, config_path, &cfg.cache_dir);
    try resolveOwnedPathField(alloc, config_path, &cfg.log_dir);
}

fn resolveOwnedPathField(alloc: std.mem.Allocator, config_path: []const u8, field: *[]const u8) !void {
    if (std.Io.Dir.path.isAbsolute(field.*)) return;

    const config_dir = std.Io.Dir.path.dirname(config_path) orelse ".";
    const resolved = try std.Io.Dir.path.resolveAlloc(alloc, &[_][]const u8{ config_dir, field.* });
    alloc.free(field.*);
    field.* = resolved;
}

/// 将解析到的 TOML 键值对应用到 `AppConfig`。
///
/// 支持的 section/key：
/// - [options] use_cn/debug
/// - [llm] url/api_key/model/prompt_template
/// - [bangumi] user_agent
/// - [filter] custom_rules
/// - [specials] folders (字符串数组)
fn applyTomlKeyValue(
    alloc: std.mem.Allocator,
    cfg: *AppConfig,
    section: []const u8,
    key: []const u8,
    value: TomlValue,
) !void {
    if (std.mem.eql(u8, section, "options")) {
        if (std.mem.eql(u8, key, "use_cn")) {
            if (value == .boolean) cfg.use_cn = value.boolean;
        } else if (std.mem.eql(u8, key, "debug")) {
            if (value == .boolean) cfg.debug = value.boolean;
        }
        return;
    }
    if (std.mem.eql(u8, section, "llm")) {
        if (std.mem.eql(u8, key, "url")) {
            if (value == .string) try replaceOwnedString(alloc, &cfg.llm_url, value.string);
        } else if (std.mem.eql(u8, key, "api_key")) {
            if (value == .string and value.string.len > 0) {
                try replaceOwnedString(alloc, &cfg.llm_api_key, value.string);
            }
        } else if (std.mem.eql(u8, key, "model")) {
            if (value == .string) try replaceOwnedString(alloc, &cfg.llm_model, value.string);
        } else if (std.mem.eql(u8, key, "prompt_template")) {
            if (value == .string) try replaceOwnedString(alloc, &cfg.llm_prompt_template, value.string);
        }
        return;
    }
    if (std.mem.eql(u8, section, "bangumi")) {
        if (std.mem.eql(u8, key, "user_agent")) {
            if (value == .string) try replaceOwnedString(alloc, &cfg.bangumi_user_agent, value.string);
        }
        return;
    }
    if (std.mem.eql(u8, section, "filter")) {
        if (std.mem.eql(u8, key, "custom_rules")) {
            if (value == .string_array) try replaceOwnedStringArray(alloc, &cfg.filter_custom_rules, value.string_array);
        }
        return;
    }

    if (std.mem.eql(u8, section, "specials")) {
        if (std.mem.eql(u8, key, "folders") or std.mem.eql(u8, key, "folder_names")) {
            if (value == .string_array) try replaceOwnedStringArray(alloc, &cfg.special_folders, value.string_array);
        }
        return;
    }
}

/// 路径支持不转义的单引号、转义的双引号，且必须完整占用一行。
/// 其它字段沿用原有的双引号解析方式，数组元素后允许再接逗号。
fn parseTomlStringOwned(alloc: std.mem.Allocator, src: []const u8, mode: enum { path, other }) ![]const u8 {
    if (src.len < 2 or (src[0] != '"' and !(mode == .path and src[0] == '\''))) return error.InvalidToml;
    const width: usize = if (mode == .path and src.len >= 3 and src[1] == src[0] and src[2] == src[0]) 3 else 1;
    var i: usize = width;
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);

    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (c == src[0] and std.mem.startsWith(u8, src[i..], src[0..width])) {
            if (mode == .path) {
                if (i + width != src.len) return error.InvalidToml;
                if (out.items.len == 0 or !std.unicode.utf8ValidateSlice(out.items)) return error.InvalidPathConfiguration;
                for (out.items) |byte| if (std.ascii.isControl(byte)) return error.InvalidPathConfiguration;
            }
            return out.toOwnedSlice(alloc);
        }
        if (src[0] == '"' and c == '\\') {
            i += 1;
            if (i >= src.len) return error.InvalidToml;
            const esc = src[i];
            switch (esc) {
                'n' => try out.append(alloc, '\n'),
                'r' => try out.append(alloc, '\r'),
                't' => try out.append(alloc, '\t'),
                '\\' => try out.append(alloc, '\\'),
                '"' => try out.append(alloc, '"'),
                else => if (mode == .path) {
                    const digits: usize = switch (esc) {
                        'x' => 2,
                        'u' => 4,
                        'U' => 8,
                        else => return error.InvalidToml,
                    };
                    if (src.len - i <= digits) return error.InvalidToml;
                    const hex = src[i + 1 ..][0..digits];
                    for (hex) |digit| if (!std.ascii.isHex(digit)) return error.InvalidToml;
                    const cp = std.fmt.parseInt(u21, hex, 16) catch return error.InvalidToml;
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidToml;
                    try out.appendSlice(alloc, buf[0..n]);
                    i += digits;
                } else try out.append(alloc, esc),
            }
            continue;
        }
        try out.append(alloc, c);
    }

    return error.InvalidToml;
}

/// 解析 TOML 字符串数组的一行，并把解析到的元素追加到 `out`。
///
/// 允许数组跨多行：调用方会不断喂入行内容，直到遇到 `]`。
fn parseTomlStringArrayLine(alloc: std.mem.Allocator, out: *std.ArrayList([]const u8), line: []const u8) !bool {
    // 允许行内出现 [ 或 ]，以及字符串元素与逗号。
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == ']') return true;
        if (line[i] != '"') continue;
        const rest = line[i..];
        const s = try parseTomlStringOwned(alloc, rest, .other);
        errdefer alloc.free(s);
        try out.append(alloc, s);

        // 前进到字符串结束（包含 escape）
        var j: usize = 1;
        var escape = false;
        while (j < rest.len) : (j += 1) {
            const c = rest[j];
            if (escape) {
                escape = false;
                continue;
            }
            if (c == '\\') {
                escape = true;
                continue;
            }
            if (c == '"') {
                break;
            }
        }
        i += j;
    }
    return false;
}

test "parseCliOptions: default config" {
    const args = [_][:0]const u8{"aaa"};
    const opts = try parseCliOptions(args[0..]);
    try std.testing.expectEqualStrings(default_config_path, opts.config_path);
}

test "parseCliOptions: explicit config flag" {
    const args = [_][:0]const u8{ "aaa", "--config", "custom.toml" };
    const opts = try parseCliOptions(args[0..]);
    try std.testing.expectEqualStrings("custom.toml", opts.config_path);
}

test "parseCliOptions: positional config path" {
    const args = [_][:0]const u8{ "aaa", "alt-config.toml" };
    const opts = try parseCliOptions(args[0..]);
    try std.testing.expectEqualStrings("alt-config.toml", opts.config_path);
}

test "reject repeated config options, missing paths and unknown flags" {
    const t = std.testing;
    try t.expectError(error.UnexpectedArgument, parseCliOptions(&.{ "aaa", "-c", "a", "b" }));
    try t.expectError(error.UnexpectedArgument, parseCliOptions(&.{ "aaa", "a", "--config", "b" }));
    try t.expectError(error.UnexpectedArgument, parseCliOptions(&.{ "aaa", "-c", "a", "-c", "b" }));
    try t.expectError(error.UnexpectedArgument, parseCliOptions(&.{ "aaa", "--bad" }));
    try t.expectError(error.MissingConfigPath, parseCliOptions(&.{ "aaa", "-c" }));
    try t.expectError(error.ShowUsage, parseCliOptions(&.{ "aaa", "-h" }));
}

test "config resolves paths, keeps quoted brackets in arrays and rejects incomplete values" {
    const t = std.testing;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "config.toml" });
    defer alloc.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config.toml", .data =
        \\[paths]
        \\base = "source"
        \\anime = "library"
        \\[filter]
        \\custom_rules = [
        \\  "[0-9]+", # not the closing bracket
        \\  "#tag",
        \\]
        \\[llm]
        \\api_key = ""
    });
    var cfg = try loadFromFile(t.io, alloc, path, "from-env");
    defer deinit(&cfg, alloc);
    const expected = try std.Io.Dir.path.join(alloc, &.{ root, "source" });
    defer alloc.free(expected);
    try t.expectEqualStrings(expected, cfg.base);
    try t.expectEqualStrings("from-env", cfg.llm_api_key);
    try t.expectEqual(2, cfg.filter_custom_rules.len);
    try t.expectEqualStrings("#tag", cfg.filter_custom_rules[1]);
    for ([_][]const u8{ "[filter]\ncustom_rules = [\"[ab]\"", "[llm]\nprompt_template = \"\"\"unfinished" }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "config.toml", .data = bad });
        try t.expectError(error.InvalidToml, loadFromFile(t.io, alloc, path, ""));
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config.toml", .data = "[specials]\nfolders = [\"../input\"]" });
    try t.expectError(error.InvalidSpecialFolder, loadFromFile(t.io, alloc, path, ""));
}

test "path settings preserve literal backslashes, quotes, comment characters and Unicode escapes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const path = try std.Io.Dir.path.join(t.allocator, &.{ root, "config.toml" });
    defer t.allocator.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config.toml", .data =
        \\paths.base = 'Shows\#1' # literal
        \\paths.'anime' = "Library\\\u732B\U0001F31F" # escaped
        \\["runtime"]
        \\cache_dir = 'data #1'
        \\log_dir = "it's #2"
    });
    var cfg = try loadFromFile(t.io, t.allocator, path, "");
    defer deinit(&cfg, t.allocator);
    for ([_][]const u8{ "Shows\\#1", "Library\\猫🌟", "data #1", "it's #2" }, [_][]const u8{ cfg.base, cfg.anime, cfg.cache_dir, cfg.log_dir }) |rel, actual| {
        const expected = try std.Io.Dir.path.join(t.allocator, &.{ root, rel });
        defer t.allocator.free(expected);
        try t.expectEqualStrings(expected, actual);
    }
}

test "invalid path settings never fall back to a different destination" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const path = try std.Io.Dir.path.join(t.allocator, &.{ root, "config.toml" });
    defer t.allocator.free(path);
    for ([_][]const u8{
        "[paths]\nanime = unquoted",
        "[paths]\nanime 'missing equals'",
        "[paths]\n'anime' = 'one'\nanime = 'two'",
        "[paths]\nbase = false",
        "[paths]\nanime = \"D:\\Anime\"",
        "[paths]\nanime = 'output' trailing",
        "[paths]\nanime = 'unfinished",
        "[paths]\nbase = \"one\"\nbase = 'two'",
        "[runtime]\ncache_dir = []",
        "[runtime]\nlog_dir = \"\\uD800\"",
    }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "config.toml", .data = bad });
        try t.expectError(error.InvalidToml, loadFromFile(t.io, t.allocator, path, ""));
    }
    for ([_][]const u8{ "[paths]\nbase = ''", "[paths]\nanime = \"D:\\temp\"", "[runtime]\ncache_dir = \"bad\\u0000dir\"" }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "config.toml", .data = bad });
        try t.expectError(error.InvalidPathConfiguration, loadFromFile(t.io, t.allocator, path, ""));
    }
}

test "preview and override flags combine with existing CLI forms" {
    const t = std.testing;
    for ([_][:0]const u8{ "-n", "--dry-run", "--preview" }) |arg| {
        const opts = try parseCliOptions(&.{ "aaa", arg, "--overrides", "rules.json", "-c", "custom.toml" });
        try t.expect(opts.dry_run);
        try t.expectEqualStrings("rules.json", opts.overrides_path.?);
        try t.expectEqualStrings("custom.toml", opts.config_path);
    }
    const opts = try parseCliOptions(&.{ "aaa", "custom.toml", "-n" });
    try t.expect(opts.dry_run);
    try t.expectEqualStrings("custom.toml", opts.config_path);
    try t.expectError(error.MissingOverridesPath, parseCliOptions(&.{ "aaa", "--overrides", "-n" }));
    try t.expectError(error.UnexpectedArgument, parseCliOptions(&.{ "aaa", "--overrides", "a.json", "--overrides", "b.json" }));
}

test "offline is independent; exporting corrections always previews" {
    const t = std.testing;
    const local = try parseCliOptions(&.{ "aaa", "--offline", "test.toml" });
    try t.expect(local.offline and !local.dry_run);
    const export_cli = try parseCliOptions(&.{ "aaa", "-c", "test.toml", "--export-overrides", "new.json", "--offline", "--overrides", "old.json" });
    try t.expect(export_cli.offline and export_cli.dry_run);
    try t.expectEqualStrings("new.json", export_cli.export_path.?);
    try t.expectEqualStrings("old.json", export_cli.overrides_path.?);
    try t.expectError(error.MissingExportPath, parseCliOptions(&.{ "aaa", "--export-overrides", "-n" }));
    try t.expectError(error.UnexpectedArgument, parseCliOptions(&.{ "aaa", "--export-overrides", "a", "--export-overrides", "b" }));
}

test "rematch combines with preview but never with offline mode" {
    const t = std.testing;
    const cli = try parseCliOptions(&.{ "aaa", "--rematch", "-n" });
    var cfg = try defaultConfig(t.allocator);
    defer deinit(&cfg, t.allocator);
    cli.applyRuntime(&cfg);
    try t.expect(cfg.rematch and cfg.dry_run and !cfg.offline);
    try t.expectError(error.IncompatibleOptions, parseCliOptions(&.{ "aaa", "--offline", "--rematch" }));
    try t.expectError(error.IncompatibleOptions, parseCliOptions(&.{ "aaa", "--rematch", "--offline" }));
}

test "web starts on loopback with optional port and config; CLI write options cannot leak into server mode" {
    const t = std.testing;
    const cli = try parseCliOptions(&.{ "aaa", "--web", "--port", "9090", "-c", "other.toml", "--offline" });
    try t.expect(cli.web and cli.offline);
    try t.expectEqual(9090, cli.port);
    try t.expectEqualStrings("other.toml", cli.config_path);
    try t.expectError(error.InvalidPort, parseCliOptions(&.{ "aaa", "--web", "--port", "65536" }));
    try t.expectError(error.InvalidPort, parseCliOptions(&.{ "aaa", "--port", "8000" }));
    try t.expectError(error.WebOptions, parseCliOptions(&.{ "aaa", "--web", "--export-overrides", "x.json" }));
}
