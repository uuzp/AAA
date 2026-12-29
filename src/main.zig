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
        error.MissingOverridesPath => {
            std.debug.print("[ERROR] --overrides 后面必须提供纠错 JSON 路径\n", .{});
            printUsage();
            return err;
        },
        error.UnexpectedArgument => {
            std.debug.print("[ERROR] 有未知参数，或配置路径重复\n", .{});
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

    cfg.dry_run = cli.dry_run;
    if (cli.overrides_path) |path| {
        cfg.overrides = @import("io/overrides.zig").load(init.io, alloc, path) catch |err| {
            std.debug.print("[ERROR] 无法加载纠错文件: {s} ({s})\n", .{ path, @errorName(err) });
            return err;
        };
    }
    try log.init(init.io, alloc, cfg.debug and !cfg.dry_run, cfg.log_dir);
    defer log.deinit();

    try app.run(init.io, alloc, cfg);
}

fn printUsage() void {
    std.debug.print(
        "用法: aaa [--dry-run] [--overrides 纠错.json] [--config 配置.toml | 配置.toml]\n" ++
            "  -c, --config            指定配置文件，默认 config.toml\n" ++
            "  -n, --dry-run, --preview 预览匹配、缺集和同名冲突，不写输出、缓存或日志\n" ++
            "      --overrides         按条目键指定 Bangumi ID 或文件集号\n" ++
            "  -h, --help              显示帮助\n",
        .{},
    );
}
