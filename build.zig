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
    // The limited API makes one file for every CPython from 3.10 on. The
    // whole API of the interpreter whose headers are given reads the objects
    // directly, which is faster, and serves that CPython alone.
    const Api = enum { limited, full };
    const api = b.option(Api, "python-api", "limited: one file for every CPython from 3.10 on. full: the whole API of the interpreter whose headers are given, which is faster and serves that CPython alone") orelse .limited;
    // The extension travels to machines that did not build it, so a build
    // for the host is held to an ABI floor, unless `-Dtarget=` names a
    // target. Without it Zig reads everything of the host: its CPU, which
    // is how a wheel with AVX-512 died on an AMD host with SIGILL in the
    // CI, its glibc, whose version the wheels of PyPI may not exceed, and
    // its macOS version, which the Mach-O would demand at load. The floors:
    // the glibc of manylinux_2_17, macOS 11, x86_64_v2 on x86-64, the
    // baseline of armv8-a on Linux arm64, and the CPU of the host on macOS
    // arm64, where every real machine is Apple silicon of one family
    // anyway. `-Dcpu=` still names another CPU.
    const cpu_pinned = b.user_input_options.get("cpu") != null;
    var query = target.query;
    if (query.cpu_arch == null) {
        switch (target.result.os.tag) {
            .linux => {
                query.os_tag = .linux;
                query.abi = .gnu;
                query.glibc_version = .{ .major = 2, .minor = 17, .patch = 0 };
            },
            .macos => {
                query.os_tag = .macos;
                query.os_version_min = .{ .semver = .{ .major = 11, .minor = 0, .patch = 0 } };
            },
            else => {},
        }
        if (!cpu_pinned) {
            switch (target.result.cpu.arch) {
                .x86_64 => query.cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v2 },
                .aarch64 => if (target.result.os.tag == .linux) {
                    query.cpu_model = .baseline;
                },
                else => {},
            }
        }
    }
    const extension_target = b.resolveTargetQuery(query);
    const cpython = b.addTranslateC(.{
        .root_source_file = b.path(switch (api) {
            .limited => "python/python.h",
            .full => "python/python_full.h",
        }),
        .target = extension_target,
        .optimize = .ReleaseFast,
    });
    if (api == .full) {
        // The translator reads this `assert.h` before the one of the system.
        cpython.addIncludePath(.{ .cwd_relative = "python/shim" });
    }
    cpython.addIncludePath(.{ .cwd_relative = python_include });
    // Its own copy of the library, so that the extension and the artifacts
    // of the root target analyze it for their own CPUs.
    const extension_msgpackpp = b.createModule(.{
        .root_source_file = b.path("lib.zig"),
        .target = extension_target,
        .optimize = optimize,
    });
    const extension = b.createModule(.{
        .root_source_file = b.path("python/lib.zig"),
        .target = extension_target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "msgpackpp", .module = extension_msgpackpp },
            .{ .name = "cpython", .module = cpython.addModule("cpython") },
        },
    });
    const library = b.addLibrary(.{ .linkage = .dynamic, .name = "msgpackpp", .root_module = extension });
    switch (target.result.os.tag) {
        // A Mach-O extension resolves the symbols of the interpreter when
        // it is loaded, as every Python extension on macOS does. Without
        // this the linker refuses the file: no library on the machine has
        // the symbols of the C API.
        .macos, .tvos, .watchos, .visionos, .ios => library.linker_allow_shlib_undefined = true,
        // On Windows the import library of the interpreter resolves the C
        // API at build time, and its DLL has the symbols at load.
        .windows => switch (api) {
            // The limited flavor imports only the stable ABI, and must not
            // link pythonXY.lib: a .pyd that imports python312.dll fails to
            // load into any other CPython. Its import library is generated
            // from the checked-in definition of the symbols it needs.
            .limited => {
                const def_file = b.addWriteFiles().addCopyFile(b.path("python/python3.def"), "python3.def");
                const dlltool = b.addSystemCommand(&.{ b.graph.zig_exe, "dlltool", "-m", "i386:x86-64", "-d" });
                dlltool.addFileArg(def_file);
                dlltool.addArg("-l");
                const import_lib = dlltool.addOutputFileArg("python3.lib");
                extension.addObjectFile(import_lib);
            },
            // The full flavor serves this interpreter alone, and links its
            // own import library.
            .full => {
                const libs_dir = b.option([]const u8, "python-libs-dir", "The directory that holds the import library of the interpreter") orelse {
                    python_step.dependOn(&b.addFail("a build for Windows needs -Dpython-libs-dir=<the directory of pythonXY.lib>").step);
                    return;
                };
                extension.addLibraryPath(.{ .cwd_relative = libs_dir });
                extension.linkSystemLibrary(b.option([]const u8, "python-lib-name", "The name of the import library, pythonXY, without the extension") orelse "python3", .{});
            },
        },
        else => {},
    }
    const filename = switch (api) {
        .limited => if (target.result.os.tag == .windows) "msgpackpp.pyd" else "msgpackpp.abi3.so",
        // The name the interpreter looks for, which tells its version.
        .full => b.fmt("msgpackpp{s}", .{b.option([]const u8, "python-ext-suffix", "The EXT_SUFFIX of the interpreter that a build with -Dpython-api=full is for") orelse {
            python_step.dependOn(&b.addFail("a build with -Dpython-api=full needs -Dpython-ext-suffix=<the EXT_SUFFIX of its interpreter>").step);
            return;
        }}),
    };
    const install = b.addInstallArtifact(library, .{
        .dest_dir = .{ .override = .{ .custom = "python" } },
        .dest_sub_path = filename,
    });
    python_step.dependOn(&install.step);
}
