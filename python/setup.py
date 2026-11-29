"""Builds the extension with `zig build python` and packages it as abi3.

`pip` runs this from an isolated environment with `ziglang` installed; the
`MSGPACKPP_ZIG` variable names another `zig` executable instead. The
`MSGPACKPP_OPTIMIZE` variable is the mode of the build, ReleaseSafe unless
set, and `MSGPACKPP_TARGET` a Zig target for a cross build.
"""

import os
import shutil
import subprocess
import sys
import sysconfig
from pathlib import Path

from setuptools import Extension, setup
from setuptools.command.build_ext import build_ext

# The `build.zig` of the package is at the root of the repository.
ROOT = Path(__file__).resolve().parent.parent


class ZigExtension(Extension):
    """An extension whose source is `build.zig`, built for the limited API."""

    def __init__(self, name):
        super().__init__(name, sources=[], py_limited_api=True)


class build_zig(build_ext):
    def build_extension(self, ext):
        # A Debug build has the checks of Zig in it and reports a count of
        # its allocations, which the tests read.
        optimize = os.environ.get("MSGPACKPP_OPTIMIZE", "ReleaseSafe")
        command = [sys.executable, "-m", "ziglang", "build", "python"]
        if os.environ.get("MSGPACKPP_ZIG"):
            command = [os.environ["MSGPACKPP_ZIG"], "build", "python"]
        prefix = Path(self.build_temp or "build") / "zig-out"
        command += [
            "-Dpython-include=" + sysconfig.get_paths()["include"],
            "-Doptimize=" + optimize,
            "--prefix", str(prefix.resolve()),
        ]
        if os.environ.get("MSGPACKPP_TARGET"):
            command += ["-Dtarget=" + os.environ["MSGPACKPP_TARGET"]]
        subprocess.check_call(command, cwd=ROOT)

        # The artifact is `msgpackpp.abi3.so`, or `msgpackpp.pyd` on Windows.
        built = sorted(path for path in (prefix / "python").glob("msgpackpp.*") if path.suffix in (".so", ".pyd"))
        if len(built) != 1:
            raise RuntimeError(f"expected one extension in {prefix / 'python'}, found {built}")
        destination = Path(self.get_ext_fullpath(ext.name))
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(built[0], destination)
        print(f"built {destination}")


setup(ext_modules=[ZigExtension("msgpackpp")], cmdclass={"build_ext": build_zig})
