const std = @import("std");
const builtin = @import("builtin");

const app = @import("runtime/app.zig");
const config = @import("io/config.zig");
const log = @import("io/log.zig");

comptime {
    if (builtin.is_test) {
        _ = app;
        _ = @import("io/link.zig");
        _ = @import("io/scan.zig");
        _ = @import("runtime/resolver.zig");
        _ = @import("services/api.zig");
        _ = @import("io/config.zig");
        _ = @import("io/util.zig");
        _ = @import("tests/cache_integration_test.zig");
    }
}

/// 程序入口。
///
/// 只负责：解析参数、初始化日志、执行一次完整流程。
pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    const cli = config.parseCliOptions(args) catch |err| switch (err) {
        error.ShowUsage => {
            printUsage();
            return;
        },
        error.MissingConfigPath => {
            std.debug.print("[ERROR] --config/-c 后面必须提供配置文件路径\n", .{});
            printUsage();
            return err;
        },
        error.UnexpectedArgument => {
            std.debug.print("[ERROR] 只支持一个配置文件路径参数\n", .{});
            printUsage();
            return err;
        },
    };

    var cfg = config.loadFromFile(init.io, alloc, cli.config_path, init.environ_map.get("OPENROUTER_API_KEY") orelse "") catch |err| {
        if (err == error.FileNotFound) {
            std.debug.print("[ERROR] 配置文件不存在: {s}\n", .{cli.config_path});
            printUsage();
        }
        return err;
    };
    defer config.deinit(&cfg, alloc);

    try log.init(init.io, alloc, cfg.debug, cfg.log_dir);
    defer log.deinit();

    try app.run(init.io, alloc, cfg);
}

fn printUsage() void {
    std.debug.print(
        "用法:\n" ++
            "  aaa\n" ++
            "  aaa <config-path>\n" ++
            "  aaa --config <config-path>\n" ++
            "  aaa -c <config-path>\n",
        .{},
    );
}
