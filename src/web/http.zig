//! 仅限 IPv4 本机的 HTTP/1.1 控制台；每个连接只处理一个请求。
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Request = std.http.Server.Request;
const Status = std.http.Status;
const max_body = 4 * 1024 * 1024;
const max_connections = 16;

pub const Response = struct {
    status: Status = .ok,
    content_type: []const u8 = "application/json; charset=utf-8",
    body: []const u8,
};

fn failure(status: Status) Response {
    return .{ .status = status, .body = if (status == .internal_server_error)
        "{\"error\":\"请求处理失败\"}"
    else
        "{\"error\":\"请求被拒绝\"}" };
}

fn reply(request: *Request, response: Response) !void {
    // 拒绝的请求无需继续上传；禁用持久连接，避免为复用套接字而等待未读的正文。
    request.head.expect = null;
    try request.respond(response.body, .{
        .status = response.status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "Content-Type", .value = response.content_type },
            .{ .name = "Cache-Control", .value = "no-store" },
            .{ .name = "X-Content-Type-Options", .value = "nosniff" },
            .{ .name = "X-Frame-Options", .value = "DENY" },
            .{ .name = "Referrer-Policy", .value = "no-referrer" },
            .{ .name = "Cross-Origin-Resource-Policy", .value = "same-origin" },
            .{ .name = "Content-Security-Policy", .value = "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; " ++
                "img-src 'self' data: https://*.bgm.tv https://*.bangumi.tv; connect-src 'self'; " ++
                "object-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'" },
        },
    });
}

/// 严格校验浏览器发送的来源与目标；不要信任代理转发头或开放跨域访问。
fn reject(request: *const Request, port: u16) ?Status {
    const head = request.head;
    if (head.target.len == 0 or head.target[0] != '/' or std.mem.startsWith(u8, head.target, "//") or
        std.mem.findAny(u8, head.target, " \t\r\n\\\x00") != null) return .bad_request;
    var host: ?[]const u8 = null;
    var origin: ?[]const u8 = null;
    var marker: ?[]const u8 = null;
    var content_type: ?[]const u8 = null;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        const field = if (std.ascii.eqlIgnoreCase(header.name, "Host"))
            &host
        else if (std.ascii.eqlIgnoreCase(header.name, "Origin"))
            &origin
        else if (std.ascii.eqlIgnoreCase(header.name, "X-AAA"))
            &marker
        else if (std.ascii.eqlIgnoreCase(header.name, "Content-Type"))
            &content_type
        else
            continue;
        if (field.* != null) return .bad_request;
        field.* = header.value;
    }

    const authority = host orelse return .forbidden;
    var buf: [32]u8 = undefined;
    const ip = std.fmt.bufPrint(&buf, "127.0.0.1:{d}", .{port}) catch unreachable;
    if (!std.ascii.eqlIgnoreCase(authority, ip)) {
        const local = std.fmt.bufPrint(&buf, "localhost:{d}", .{port}) catch unreachable;
        if (!std.ascii.eqlIgnoreCase(authority, local)) return .forbidden;
    }
    if (origin) |value| {
        if (!std.ascii.startsWithIgnoreCase(value, "http://") or
            !std.ascii.eqlIgnoreCase(value["http://".len..], authority)) return .forbidden;
    }
    if (head.transfer_encoding != .none and head.content_length != null) return .bad_request;
    if (head.transfer_compression != .identity) return .unsupported_media_type;
    if (head.expect) |expect| {
        if (!std.mem.eql(u8, expect, "100-continue")) return .expectation_failed;
    }
    switch (head.method) {
        .GET => {
            if ((head.content_length orelse 0) != 0 or head.transfer_encoding != .none) return .bad_request;
        },
        .POST => {
            if (origin == null or !std.mem.eql(u8, marker orelse "", "1")) return .forbidden;
            const mime = content_type orelse return .unsupported_media_type;
            const end = std.mem.findScalar(u8, mime, ';') orelse mime.len;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, mime[0..end], " \t"), "application/json")) return .unsupported_media_type;
            if (head.content_length == null and head.transfer_encoding == .none) return .length_required;
            if ((head.content_length orelse 0) > max_body) return .payload_too_large;
        },
        else => return .method_not_allowed,
    }
    return null;
}

const Incoming = struct {
    request: Request,
    target: []const u8,
    body: []const u8,
};

fn receive(server: *std.http.Server, arena: Allocator, port: u16) anyerror!?Incoming {
    var req = try server.receiveHead();
    if (reject(&req, port)) |status| {
        try reply(&req, failure(status));
        return null;
    }
    // 读取正文后 head 中的字符串会失效。
    const target = try arena.dupe(u8, req.head.target);
    const body = if (req.head.method == .POST) blk: {
        var buf: [4096]u8 = undefined;
        const reader = try req.readerExpectContinue(&buf);
        if (req.head.content_length) |len| {
            break :blk reader.readAllocAll(arena, @intCast(len)) catch {
                try reply(&req, failure(.bad_request));
                return null;
            };
        }
        break :blk reader.allocRemaining(arena, .limited(max_body)) catch |err| {
            try reply(&req, failure(if (err == error.StreamTooLong) .payload_too_large else .bad_request));
            return null;
        };
    } else "";
    return .{ .request = req, .target = target, .body = body };
}

/// 整个请求（含正文）共享一个读期限；业务处理不计入，长时间扫描不会被打断。
fn receiveTimed(io: Io, server: *std.http.Server, arena: Allocator, port: u16, timeout: Io.Duration) !?Incoming {
    const Result = union(enum) { data: anyerror!?Incoming, timer: Io.Cancelable!void };
    var results: [2]Result = undefined;
    var select = Io.Select(Result).init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.data, receive, .{ server, arena, port });
    try select.concurrent(.timer, Io.sleep, .{ io, timeout, .awake });
    return switch (try select.await()) {
        .data => |data| data,
        .timer => null,
    };
}

fn Workers(comptime Context: type) type {
    return struct {
        const Self = @This();
        io: Io,
        gpa: Allocator,
        ctx: Context,
        port: u16,
        timeout: Io.Duration = .fromSeconds(10),
        mutex: Io.Mutex = .init,
        active: std.atomic.Value(usize) = .init(0),

        fn start(self: *Self, group: *Io.Group, stream: Io.net.Stream) !void {
            if (self.active.fetchAdd(1, .monotonic) >= max_connections) {
                _ = self.active.fetchSub(1, .monotonic);
                stream.close(self.io);
                return;
            }
            group.concurrent(self.io, handleConnection, .{ self, stream }) catch |err| {
                _ = self.active.fetchSub(1, .monotonic);
                stream.close(self.io);
                return err;
            };
        }

        fn handleConnection(self: *Self, stream: Io.net.Stream) void {
            defer _ = self.active.fetchSub(1, .monotonic);
            defer stream.close(self.io);
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            var input: [16384]u8 = undefined;
            var output: [4096]u8 = undefined;
            var reader = stream.reader(self.io, &input);
            var writer = stream.writer(self.io, &output);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var data = (receiveTimed(self.io, &server, arena.allocator(), self.port, self.timeout) catch return) orelse return;
            const response = blk: {
                self.mutex.lock(self.io) catch return;
                defer self.mutex.unlock(self.io);
                break :blk self.ctx.handle(arena.allocator(), data.request.head.method, data.target, data.body) catch failure(.internal_server_error);
            };
            reply(&data.request, response) catch return;
        }
    };
}

pub fn serve(io: Io, gpa: Allocator, port: u16, ctx: anytype) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var workers = Workers(@TypeOf(ctx)){ .io = io, .gpa = gpa, .port = listener.socket.address.getPort(), .ctx = ctx };
    var group: Io.Group = .init;
    defer group.cancel(io);
    std.debug.print("[WEB] http://127.0.0.1:{d}/  (Ctrl+C to stop)\n", .{workers.port});
    while (true) {
        const stream = listener.accept(io) catch |err| switch (err) {
            error.ConnectionAborted => continue,
            else => return err,
        };
        try workers.start(&group, stream);
    }
}

test "web rejects ambiguous hosts, cross-origin writes and unsupported request bodies" {
    const post = "POST /test HTTP/1.1\r\nHost: 127.0.0.1:8111\r\n";
    const trusted = post ++ "Origin: http://127.0.0.1:8111\r\nX-AAA: 1\r\n";
    const json = trusted ++ "Content-Type: application/json; charset=utf-8\r\n";
    const cases = [_]struct { []const u8, ?Status }{
        .{ "GET / HTTP/1.1\r\nHost: localhost:8111\r\n\r\n", null },
        .{ "GET / HTTP/1.1\r\nHost: 127.0.0.1:8112\r\n\r\n", .forbidden },
        .{ "GET / HTTP/1.1\r\nHost: other.invalid:8111\r\n\r\n", .forbidden },
        .{ "GET / HTTP/1.1\r\nHost: localhost:8111\r\nHost: localhost:8111\r\n\r\n", .bad_request },
        .{ "OPTIONS / HTTP/1.1\r\nHost: localhost:8111\r\n\r\n", .method_not_allowed },
        .{ post ++ "X-AAA: 1\r\nContent-Type: application/json\r\nContent-Length: 0\r\n\r\n", .forbidden },
        .{ post ++ "Origin: http://localhost:8111\r\nX-AAA: 1\r\nContent-Type: application/json\r\nContent-Length: 0\r\n\r\n", .forbidden },
        .{ post ++ "Origin: http://127.0.0.1:8111\r\nContent-Type: application/json\r\nContent-Length: 0\r\n\r\n", .forbidden },
        .{ trusted ++ "Content-Type: text/plain\r\nContent-Length: 0\r\n\r\n", .unsupported_media_type },
        .{ json ++ "Content-Length: 4194304\r\n\r\n", null },
        .{ json ++ "Content-Length: 4194305\r\n\r\n", .payload_too_large },
        .{ json ++ "Content-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n", .bad_request },
    };
    for (cases) |case| {
        var in = Io.Reader.fixed(case[0]);
        var out = Io.Writer.failing;
        var server = std.http.Server.init(&in, &out);
        const request = try server.receiveHead();
        try std.testing.expectEqual(case[1], reject(&request, 8111));
    }
}

test "web parses fixed and chunked JSON and sends only same-origin response headers" {
    const t = std.testing;
    const pre = "POST /test?x=1 HTTP/1.1\r\nHost: localhost:8111\r\nOrigin: http://localhost:8111\r\nX-AAA: 1\r\nContent-Type: application/json\r\n";
    for ([_][]const u8{
        pre ++ "Content-Length: 2\r\n\r\n{}",
        pre ++ "Transfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n",
    }) |raw| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var buf: [2048]u8 = undefined;
        var in = Io.Reader.fixed(raw);
        var out = Io.Writer.fixed(&buf);
        var server = std.http.Server.init(&in, &out);
        var data = (try receive(&server, arena.allocator(), 8111)).?;
        try t.expectEqualStrings("/test?x=1", data.target);
        try t.expectEqualStrings("{}", data.body);
        try reply(&data.request, .{ .body = "{}" });
        const sent = out.buffered();
        try t.expect(std.mem.find(u8, sent, "Cache-Control: no-store") != null);
        try t.expect(std.mem.find(u8, sent, "script-src 'self'") != null);
        try t.expect(std.mem.find(u8, sent, "X-Frame-Options: DENY") != null);
        try t.expect(std.ascii.findIgnoreCase(sent, "access-control-allow-origin") == null);
    }
}

test "web idle preconnection times out without blocking a second local client" {
    const t = std.testing;
    const Context = struct {
        pub fn handle(_: *@This(), _: Allocator, _: std.http.Method, _: []const u8, _: []const u8) !Response {
            return .{ .body = "{\"ok\":true}" };
        }
    };
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(t.io, .{});
    defer listener.deinit(t.io);
    const local = listener.socket.address;
    var ctx: Context = .{};
    var workers = Workers(*Context){
        .io = t.io,
        .gpa = t.allocator,
        .ctx = &ctx,
        .port = local.getPort(),
        .timeout = .fromMilliseconds(500),
    };
    var group: Io.Group = .init;
    defer group.cancel(t.io);
    const idle = try local.connect(t.io, .{ .mode = .stream });
    defer idle.close(t.io);
    try workers.start(&group, try listener.accept(t.io));
    const client = try local.connect(t.io, .{ .mode = .stream });
    defer client.close(t.io);
    try workers.start(&group, try listener.accept(t.io));
    var buf: [2048]u8 = undefined;
    var writer = client.writer(t.io, &buf);
    try writer.interface.print("GET / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{local.getPort()});
    try writer.interface.flush();
    var reader = client.reader(t.io, &buf);
    const result = try reader.interface.allocRemaining(t.allocator, .limited(4096));
    defer t.allocator.free(result);
    try t.expect(std.mem.endsWith(u8, result, "{\"ok\":true}"));
    try group.await(t.io);
    try t.expectEqual(0, workers.active.load(.monotonic));
}
