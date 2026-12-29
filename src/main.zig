const std = @import("std");
const builtin = @import("builtin");

const app = @import("runtime/app.zig");
const config = @import("io/config.zig");
const log = @import("io/log.zig");

comptime {
    if (builtin.is_test) {
        _ = app;
        _ = @import("web/server.zig");
        _ = @import("web/http.zig");
        _ = @import("io/link.zig");
        _ = @import("io/scan.zig");
        _ = @import("io/overrides.zig");
        _ = @import("io/template.zig");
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

    if (args.len == 2 and (std.mem.eql(u8, args[1], "--version") or std.mem.eql(u8, args[1], "-V"))) {
        try std.Io.File.stdout().writeStreamingAll(init.io, "AAA " ++ @import("version.zig").string ++ "\n");
        return;
    }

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
        error.MissingExportPath => {
            std.debug.print("[ERROR] --export-overrides 后面必须提供新 JSON 文件路径\n", .{});
            printUsage();
            return err;
        },
        error.MissingOverridesPath => {
            std.debug.print("[ERROR] --overrides 后面必须提供纠错 JSON 路径\n", .{});
            printUsage();
            return err;
        },
        error.InvalidPort => {
            std.debug.print("[ERROR] --port 仅用于 --web，请提供 1 至 65535 的端口。\n", .{});
            return err;
        },
        error.WebOptions => {
            std.debug.print("[ERROR] 网页模式请在控制台中预览、重新匹配和导入导出规则。\n", .{});
            return err;
        },
        error.IncompatibleOptions => {
            std.debug.print("[ERROR] --rematch 需要联网，不能和 --offline 同时使用\n", .{});
            return err;
        },
        error.UnexpectedArgument => {
            std.debug.print("[ERROR] 有未知参数，或配置路径重复\n", .{});
            printUsage();
            return err;
        },
    };

    var cfg = config.loadFromFile(init.io, alloc, cli.config_path, init.environ_map.get("OPENROUTER_API_KEY") orelse "") catch |err| blk: {
        if (cli.web and err == error.FileNotFound and std.mem.eql(u8, cli.config_path, config.default_config_path)) break :blk try config.defaultConfig(alloc);
        if (err == error.InvalidToml or err == error.InvalidPathConfiguration) {
            std.debug.print("[ERROR] 请检查配置文件 {s}。路径不能留空或重复，Windows 示例：base = 'D:\\Anime' 或 base = \"D:/Anime\"。\n", .{cli.config_path});
        }
        if (err == error.FileNotFound) {
            std.debug.print("[ERROR] 配置文件不存在: {s}\n", .{cli.config_path});
            printUsage();
        }
        return err;
    };
    defer config.deinit(&cfg, alloc);

    cli.applyRuntime(&cfg);
    if (cli.web) return @import("web/server.zig").serve(init.io, alloc, &cfg, cli.port orelse 8788, cli.config_path);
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
        "用法: aaa [--dry-run] [--offline | --rematch] [--overrides 纠错.json] [--export-overrides 新模板.json] [--config 配置.toml | 配置.toml]\n" ++
            "  aaa --web [--port 8788] [--offline] [-c 配置.toml]  启动本机管理控制台\n" ++
            "  -c, --config            指定配置文件，默认 config.toml\n" ++
            "  -n, --dry-run, --preview 预览匹配、缺集和同名冲突，不写输出、缓存或日志\n" ++
            "      --overrides         按条目键指定 Bangumi ID 或文件集号\n" ++
            "      --rematch           重新搜索番剧，不沿用自动匹配的条目 ID\n" ++
            "      --offline           只用本地缓存，不访问 Bangumi 和 OpenRouter\n" ++
            "      --export-overrides  预览并新建可编辑的纠错 JSON，不覆盖已有文件\n" ++
            "  -V, --version           显示版本号\n" ++
            "  -h, --help              显示帮助\n",
        .{},
    );
}
