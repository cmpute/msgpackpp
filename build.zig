const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const msgpackpp = b.addModule("msgpackpp", .{
        .root_source_file = b.path("lib.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run unit tests");
    const unit_tests = b.addTest(.{ .root_module = msgpackpp });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    test_step.dependOn(&run_unit_tests.step);

    // The benchmark times optimized code, whatever `-Doptimize` says.
    const bench_step = b.step("bench", "Time the hot paths");
    const bench_module = b.createModule(.{
        .root_source_file = b.path("bench.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{.{ .name = "msgpackpp", .module = b.createModule(.{
            .root_source_file = b.path("lib.zig"),
            .target = target,
            .optimize = .ReleaseFast,
        }) }},
    });
    const run_bench = b.addRunArtifact(b.addExecutable(.{ .name = "bench", .root_module = bench_module }));
    bench_step.dependOn(&run_bench.step);
}
