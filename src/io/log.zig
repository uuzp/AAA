const std = @import("std");

const LogFile = struct { io: std.Io, file: std.Io.File };
var output: ?LogFile = null;

pub fn init(io: std.Io, alloc: std.mem.Allocator, enabled: bool, log_dir: []const u8) !void {
    if (!enabled) return;

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, log_dir);
    const now = std.Io.Timestamp.now(io, .real);
    const filename = try std.fmt.allocPrint(alloc, "run_{d}.log", .{now.nanoseconds});
    defer alloc.free(filename);
    const path = try std.Io.Dir.path.join(alloc, &.{ log_dir, filename });
    defer alloc.free(path);

    const file = try cwd.createFile(io, path, .{ .exclusive = true });
    errdefer file.close(io);
    var buf: [128]u8 = undefined;
    const header = try std.fmt.bufPrint(&buf, "=== AAA log start (ts={d}) ===\n", .{now.toSeconds()});
    try file.writeStreamingAll(io, header);
    output = .{ .io = io, .file = file };
}

pub fn deinit() void {
    if (output) |out| out.file.close(out.io);
    output = null;
}

/// 日志写入失败时仍保留控制台输出，避免对每条消息重复报错。
pub fn print(comptime fmt: []const u8, args: anytype) void {
    if (!@import("builtin").is_test) std.debug.print(fmt, args);
    const out = output orelse return;
    writeLine(out, fmt, args) catch {
        std.debug.print("[WARN] 日志文件写入失败，后续仅输出到控制台\n", .{});
        deinit();
    };
}

fn writeLine(out: LogFile, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    var writer = out.file.writerStreaming(out.io, &buf);
    try writer.interface.print("{d}: ", .{std.Io.Timestamp.now(out.io, .real).toSeconds()});
    try writer.interface.print(fmt, args);
    if (fmt.len == 0 or fmt[fmt.len - 1] != '\n') try writer.interface.writeByte('\n');
    try writer.interface.flush();
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    print("[ERROR] " ++ fmt, args);
}

pub fn warn(comptime fmt: []const u8, args: anytype) void {
    print("[WARN] " ++ fmt, args);
}

pub fn info(comptime fmt: []const u8, args: anytype) void {
    print("[INFO] " ++ fmt, args);
}
