const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // 交叉编译时宿主机 strip 未必认识目标格式，交给 Zig 自己剥离。
    const strip = b.option(bool, "strip", "Strip the installed binary");

    const web_mod = b.createModule(.{
        .root_source_file = b.path("web/embed.zig"),
        .target = target,
        .optimize = optimize,
    });

    // 版本号唯一来源是 build.zig.zon，编译期注入。
    const zon_path = b.root.joinString(b.graph.arena, "build.zig.zon") catch @panic("OOM");
    const zon_text = std.Io.Dir.cwd().readFileAlloc(b.graph.io, zon_path, b.graph.arena, .limited(64 * 1024)) catch
        @panic("failed to read build.zig.zon");
    const version_mark = ".version = \"";
    const version_start = std.mem.indexOf(u8, zon_text, version_mark) orelse @panic("missing version in build.zig.zon");
    const version_from = version_start + version_mark.len;
    const version_end = std.mem.indexOfScalarPos(u8, zon_text, version_from, '"') orelse @panic("invalid version in build.zig.zon");
    const version = zon_text[version_from..version_end];

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    mod.addImport("web_assets", web_mod);
    mod.addImport("build_options", build_options.createModule());

    const exe = b.addExecutable(.{
        .name = "my-tty",
        .root_module = mod,
    });
    b.installArtifact(exe);
}
