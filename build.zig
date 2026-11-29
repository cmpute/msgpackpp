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

    // The Python extension module is a shared library that holds the package
    // as well. It goes to zig-out/python/, where Python can import it from:
    //   zig build python -Dpython-include="$(python3 -c 'import sysconfig; print(sysconfig.get_paths()["include"])')"
    // An extension module takes the symbols of the interpreter from the
    // process that loads it, so it links no Python library.
    const python_step = b.step("python", "Build the Python extension module");
    const python_include = b.option([]const u8, "python-include", "The directory that holds Python.h") orelse {
        python_step.dependOn(&b.addFail("the python step needs -Dpython-include=<the directory of Python.h>").step);
        return;
    };
    const cpython = b.addTranslateC(.{
        .root_source_file = b.path("python/python.h"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    cpython.addIncludePath(.{ .cwd_relative = python_include });
    const extension = b.createModule(.{
        .root_source_file = b.path("python/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "msgpackpp", .module = msgpackpp },
            .{ .name = "cpython", .module = cpython.addModule("cpython") },
        },
    });
    const library = b.addLibrary(.{ .linkage = .dynamic, .name = "msgpackpp", .root_module = extension });
    const filename = if (target.result.os.tag == .windows) "msgpackpp.pyd" else "msgpackpp.abi3.so";
    const install = b.addInstallArtifact(library, .{
        .dest_dir = .{ .override = .{ .custom = "python" } },
        .dest_sub_path = filename,
    });
    python_step.dependOn(&install.step);
}
