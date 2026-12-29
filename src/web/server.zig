const std = @import("std");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const http = @import("http.zig");
const app = @import("../runtime/app.zig");
const Review = @import("../runtime/review.zig");
const config = @import("../io/config.zig");
const overrides = @import("../io/overrides.zig");
const cache = @import("../io/cache.zig");
const api = @import("../services/api.zig");

// 同一端口可能从不同目录启动，或用 -c 选择不同配置。此键只用于隔离浏览器偏好。
fn profileKey(a: Allocator, cwd: []const u8, path: []const u8, cfg: *const config.AppConfig) ![]u8 {
    const identity = try std.json.Stringify.valueAlloc(a, .{ cwd, path, cfg.base, cfg.anime, cfg.cache_dir, cfg.use_cn, cfg.offline }, .{});
    defer a.free(identity);
    return std.fmt.allocPrint(a, "{x}", .{std.hash.Wyhash.hash(0, identity)});
}

pub fn serve(io: std.Io, gpa: Allocator, cfg: *const config.AppConfig, port: u16, config_path: []const u8) !void {
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const profile = try profileKey(gpa, cwd, config_path, cfg);
    defer gpa.free(profile);
    var ctx = Console{ .io = io, .gpa = gpa, .config = cfg, .profile = profile };
    defer ctx.clear();
    try http.serve(io, gpa, port, &ctx);
}

fn json(a: Allocator, value: anytype) !http.Response {
    return .{ .body = try std.json.Stringify.valueAlloc(a, value, .{}) };
}

fn parse(comptime T: type, a: Allocator, body: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, a, body, .{}) catch return error.InvalidRequest;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const PreviewRequest = struct {
    profile: ?[]const u8 = null,
    base: []const u8,
    anime: []const u8,
    use_cn: bool = true,
    offline: bool = false,
    rematch: bool = false,
    llm: bool = false,
    overrides: []const u8 = "{}",
    previous: ?[]const u8 = null,
};

const Console = struct {
    io: std.Io,
    gpa: Allocator,
    config: *const config.AppConfig,
    profile: []const u8,
    active: ?Review = null,

    fn clear(self: *Console) void {
        if (self.active) |*old| old.deinit(self.gpa);
        self.active = null;
    }

    pub fn handle(self: *Console, a: Allocator, method: std.http.Method, target: []const u8, body: []const u8) !http.Response {
        return self.route(a, method, target, body) catch |err| {
            const kind = @errorName(err);
            return .{
                .status = if (err == error.StalePreview or err == error.SourceChanged) .conflict else .bad_request,
                .body = try std.json.Stringify.valueAlloc(a, .{ .@"error" = kind }, .{}),
            };
        };
    }

    fn route(self: *Console, a: Allocator, method: std.http.Method, target: []const u8, body: []const u8) !http.Response {
        if (method == .GET) {
            const assets = .{
                .{ "/", "text/html", "index.html" },
                .{ "/style.css", "text/css", "style.css" },
                .{ "/app.js", "text/javascript", "app.js" },
                .{ "/demo.js", "text/javascript", "demo.js" },
                .{ "/icon.svg", "image/svg+xml", "icon.svg" },
            };
            inline for (assets) |asset| {
                if (eq(target, asset[0])) return .{ .content_type = asset[1] ++ "; charset=utf-8", .body = @embedFile(asset[2]) };
            }
            if (eq(target, "/api/info")) {
                const cfg = self.config;
                const valid = if (app.validateRuntimePaths(self.io, a, cfg.base, cfg.anime)) |_| true else |_| false;
                return json(a, .{
                    .version = @import("../version.zig").string,
                    .sep = Dir.path.sep_str,
                    .profile = self.profile,
                    .base = cfg.base,
                    .anime = cfg.anime,
                    .configured = valid,
                    .offline = cfg.offline,
                    .use_cn = cfg.use_cn,
                    .has_llm = cfg.llm_api_key.len != 0,
                });
            }
        } else if (method == .POST) {
            if (eq(target, "/api/preview")) return self.preview(a, try parse(PreviewRequest, a, body));
            if (eq(target, "/api/commit")) {
                const req = try parse(struct { token: []const u8, indices: []const usize }, a, body);
                return self.commit(a, req.token, req.indices);
            }
            if (eq(target, "/api/folders")) {
                const req = try parse(struct { path: []const u8 }, a, body);
                return self.folders(a, req.path);
            }
            if (eq(target, "/api/search") or eq(target, "/api/card")) {
                if (self.config.offline) return error.Offline;
                api.configureBangumi(.{ .user_agent = self.config.bangumi_user_agent });
                defer api.configureBangumi(.{});
                if (eq(target, "/api/search")) {
                    const req = try parse(struct { query: []const u8, use_cn: bool = true }, a, body);
                    const term = std.mem.trim(u8, req.query, &std.ascii.whitespace);
                    if (term.len == 0 or term.len > 512) return error.InvalidRequest;
                    return json(a, try api.searchCards(self.io, a, term, req.use_cn));
                }
                const req = try parse(struct { id: i32, use_cn: bool = true }, a, body);
                return json(a, try api.subjectCard(self.io, a, req.id, req.use_cn));
            }
        }
        return .{ .status = .not_found, .body = "{\"error\":\"NotFound\"}" };
    }

    fn folders(self: *Console, a: Allocator, raw: []const u8) !http.Response {
        if (std.mem.findScalar(u8, raw, 0) != null) return error.InvalidRequest;
        const root = try Dir.cwd().realPathFileAlloc(self.io, if (raw.len == 0) "." else raw, a);
        const dir = try Dir.cwd().openDir(self.io, root, .{ .iterate = true });
        defer dir.close(self.io);
        var it = dir.iterate();
        var dirs: std.ArrayList([]const u8) = .empty;
        while (try it.next(self.io)) |entry| {
            if (entry.kind == .directory and !std.mem.startsWith(u8, entry.name, ".") and std.unicode.utf8ValidateSlice(entry.name))
                try dirs.append(a, try a.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, dirs.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.ascii.lessThanIgnoreCase(x, y);
            }
        }.less);
        return json(a, .{ .path = root, .parent = Dir.path.dirname(root), .dirs = dirs.items, .sep = Dir.path.sep_str });
    }

    fn preview(self: *Console, a: Allocator, req: PreviewRequest) !http.Response {
        // 旧页面不能把上个服务的目录和付费选项带进新配置。
        if (req.profile) |key| {
            if (!eq(key, self.profile)) return error.ConfigurationChanged;
        } else if (req.llm) return error.ConfigurationChanged;
        if (req.base.len == 0 or req.anime.len == 0 or std.mem.findScalar(u8, req.base, 0) != null or std.mem.findScalar(u8, req.anime, 0) != null) return error.InvalidPathConfiguration;
        var cfg = self.config.*;
        cfg.offline = req.offline or cfg.offline;
        cfg.rematch = req.rematch;
        if (cfg.offline and cfg.rematch) return error.IncompatibleOptions;
        if (!req.llm) cfg.llm_api_key = "";
        cfg.use_cn = req.use_cn;
        cfg.base = try Dir.cwd().realPathFileAlloc(self.io, req.base, a);
        cfg.anime = try app.resolveOutputPath(self.io, a, req.anime);
        cfg.overrides = try overrides.parse(a, req.overrides);
        // Different libraries must not overwrite each other's work item mappings.
        const original = Dir.cwd().realPathFileAlloc(self.io, self.config.base, a) catch "";
        if (!eq(cfg.base, original)) {
            const key = try std.fmt.allocPrint(a, "web-{x}", .{std.hash.Wyhash.hash(0, cfg.base)});
            cfg.cache_dir = try Dir.path.join(a, &.{ cfg.cache_dir, key });
        }
        var prior: ?*const Review = null;
        if (req.previous) |token| {
            const old = if (self.active) |*p| p else return error.StalePreview;
            if (!eq(&old.token, token)) return error.StalePreview;
            if (!cfg.rematch and old.offline == cfg.offline and old.use_cn == cfg.use_cn and eq(old.base, cfg.base)) prior = old;
        }
        var next = try Review.init(self.io, self.gpa, cfg.base, cfg.anime, cfg.offline, cfg.use_cn);
        errdefer next.deinit(self.gpa);
        try app.prepare(self.io, self.gpa, cfg, &next, prior);
        const response = try json(a, .{ .token = &next.token, .items = next.items.items, .base = next.base, .anime = next.anime, .offline = next.offline });
        self.clear();
        self.active = next;
        return response;
    }

    fn commit(self: *Console, a: Allocator, token: []const u8, indices: []const usize) !http.Response {
        const plan = if (self.active) |*p| p else return error.StalePreview;
        if (!eq(&plan.token, token)) return error.StalePreview;
        defer self.clear();
        try app.validateRuntimePaths(self.io, a, plan.base, plan.anime);
        const base = try Dir.cwd().realPathFileAlloc(self.io, plan.base, a);
        const anime = try app.resolveOutputPath(self.io, a, plan.anime);
        if (!eq(base, plan.base) or !eq(anime, plan.anime)) return error.SourceChanged;
        const output = &plan.output;
        const existing = output.existing;
        output.commitSelected(self.io, self.gpa, plan.anime, indices) catch |err| {
            return .{ .status = .conflict, .body = try std.json.Stringify.valueAlloc(a, .{
                .@"error" = @errorName(err),
                .linked = output.linked,
                .copied = output.copied,
            }, .{}) };
        };
        var warning: ?[]const u8 = null;
        if (!plan.offline) cache.store.saveIfCurrent(self.io, plan.cache_path, &plan.data.?, plan.cache_snapshot) catch |err| {
            warning = @errorName(err);
        };
        return json(a, .{ .linked = output.linked, .copied = output.copied, .skipped = output.existing - existing, .cache_warning = warning });
    }
};

test "web preview does not write or reveal credentials; stale and replayed selections cannot commit" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "source/Demo");
    try tmp.dir.createDirPath(t.io, "cache");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "source/Demo/E01.mkv", .data = "episode1" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "source/Demo/E02.mkv", .data = "episode2" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "app.toml", .data = "[paths]\nbase=\"source\"\nanime=\"out\"" });
    const data =
        \\{"version":2,"work_items":{"Demo":{"source_rel":"Demo","target_rel":"Demo","search_term":"Demo","bangumi_season_id":42,"bangumi_season_name":"Show","use_cn":true}},
        \\"seasons":{"42":{"bangumi_season_id":42,"bangumi_season_name":"Show","total_bangumi_episodes":3,"use_cn":true,
        \\"episodes":{"E1":{"bangumi_sort":1,"bangumi_name":"first"},"E2":{"bangumi_sort":2,"bangumi_name":"second"},"E3":{"bangumi_sort":3,"bangumi_name":"third"}}}}}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cache/cache.json", .data = data });
    var request_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer request_arena.deinit();
    const a = request_arena.allocator();
    const path = try tmp.dir.realPathFileAlloc(t.io, "app.toml", a);
    var cfg = try config.loadFromFile(t.io, t.allocator, path, "must-never-appear");
    defer config.deinit(&cfg, t.allocator);
    cfg.offline = true;
    const profile = try profileKey(a, "cwd", path, &cfg);
    try t.expectEqualStrings(profile, try profileKey(a, "cwd", path, &cfg));
    try t.expect(!eq(profile, try profileKey(a, "another-cwd", path, &cfg)));
    try t.expect(!eq(profile, try profileKey(a, "cwd", "other.toml", &cfg)));
    var ctx = Console{ .io = t.io, .gpa = t.allocator, .config = &cfg, .profile = profile };
    defer ctx.clear();
    const info = try ctx.handle(a, .GET, "/api/info", "");
    try t.expect(std.mem.find(u8, info.body, "must-never-appear") == null);
    const metadata = try std.json.parseFromSliceLeaky(std.json.Value, a, info.body, .{});
    try t.expectEqualStrings(@import("../version.zig").string, metadata.object.get("version").?.string);
    try t.expectEqualStrings(Dir.path.sep_str, metadata.object.get("sep").?.string);
    try t.expectEqualStrings(profile, metadata.object.get("profile").?.string);
    try t.expectEqual(.bad_request, (try ctx.handle(a, .POST, "/api/search", "{}")).status);
    var input = PreviewRequest{ .base = cfg.base, .anime = cfg.anime, .llm = true };
    try t.expectError(error.ConfigurationChanged, ctx.preview(a, input));
    input.profile = "previous-profile";
    try t.expectError(error.ConfigurationChanged, ctx.preview(a, input));
    input.profile = profile;
    input.llm = false;
    const initial = try ctx.preview(a, input);
    try t.expect(std.mem.find(u8, initial.body, "must-never-appear") == null);
    // The service's --offline flag overrides even a client which requested online mode.
    try t.expect(std.mem.find(u8, initial.body, "\"offline\":true") != null);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out", .{}));
    const token = ctx.active.?.token;
    input.previous = &token;
    input.overrides =
        \\{"Demo":{"episodes":{"E02.mkv":3}}}
    ;
    _ = try ctx.preview(a, input);
    try t.expectError(error.StalePreview, ctx.commit(a, &token, &.{0}));
    const next = ctx.active.?.token;
    const item = ctx.active.?.items.items[0];
    try t.expectEqual(2, item.files.len);
    try t.expectEqualStrings("Show/E3 - third.mkv", item.files[0].dest);
    try t.expectEqual(3, item.files[0].episode);
    const forged = try std.json.Stringify.valueAlloc(a, .{ .token = &next, .indices = .{0}, .dest = "elsewhere" }, .{});
    try t.expectEqual(.bad_request, (try ctx.handle(a, .POST, "/api/commit", forged)).status);
    const response = try ctx.commit(a, &next, &.{item.files[0].index});
    try t.expectEqual(.ok, response.status);
    try t.expectError(error.StalePreview, ctx.commit(a, &next, &.{0}));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out/Show/E1 - first.mkv", .{}));
    try t.expectEqualStrings("episode2", try tmp.dir.readFileAlloc(t.io, "out/Show/E3 - third.mkv", a, .limited(40)));
    try t.expectEqualStrings(data, try tmp.dir.readFileAlloc(t.io, "cache/cache.json", a, .limited(4096)));
}
