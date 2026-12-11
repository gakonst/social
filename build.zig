const std = @import("std");

pub fn build(b: *std.Build) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    });
    const exe = b.addExecutable(.{ .name = "social", .root_module = mod });
    b.installArtifact(exe);
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = mod }));
    const mock = b.addExecutable(.{
        .name = "social-mock",
        .root_module = b.createModule(.{
            .root_source_file = b.path("mock.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const integration = b.addSystemCommand(&.{"python3"});
    integration.addFileArg(b.path("test_cli.py"));
    integration.addArtifactArg(mock);
    const suite = b.step("test", "Run unit tests, simulations and CLI fixtures");
    suite.dependOn(&tests.step);
    suite.dependOn(&integration.step);
    b.step("integration", "Run the CLI against loopback APIs").dependOn(&integration.step);
}
