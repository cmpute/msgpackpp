"""Builds the extension with `zig build python` and packages it.

Two packages come out of the one source, by `MSGPACKPP_PYTHON_API`:

- `limited`, the default: the limited API, a `cp310-abi3` wheel that serves
  every CPython from 3.10 on the platform.
- `full`: the whole API of the interpreter that runs the build. Its macros
  read the objects directly, which makes packing and unpacking a tenth
  faster or so, and the wheel, `cp3XY-cp3XY`, serves that CPython alone.
  Where both are on an index, pip gives each interpreter its own.

`pip` runs this from an isolated environment with `ziglang` installed; the
`MSGPACKPP_ZIG` variable names another `zig` executable instead. The
`MSGPACKPP_OPTIMIZE` variable is the mode of the build, ReleaseSafe unless
set, and `MSGPACKPP_TARGET` a Zig target, for a cross build of the limited
API. The full API has the layout of the interpreter whose headers are read,
so it builds for the machine it is built on. The `MSGPACKPP_CPU` variable
is the CPU of the build, instead of the portable `x86_64_v2` that
`build.zig` holds an x86-64 build to.
"""

import os
import shutil
import subprocess
import sys
import sysconfig
from pathlib import Path

from setuptools import Extension, setup
from setuptools.command.build_ext import build_ext
from wheel.bdist_wheel import bdist_wheel

# The `build.zig` of the package is at the root of the repository.
ROOT = Path(__file__).resolve().parent.parent

API = os.environ.get("MSGPACKPP_PYTHON_API", "limited")
if API not in ("limited", "full"):
    raise SystemExit(f"MSGPACKPP_PYTHON_API is limited or full, not {API!r}")
LIMITED = API == "limited"


class ZigExtension(Extension):
    """An extension whose source is `build.zig`."""

    def __init__(self, name):
        super().__init__(name, sources=[], py_limited_api=LIMITED)


class build_zig(build_ext):
    def build_extension(self, ext):
        # A Debug build has the checks of Zig in it and reports a count of
        # its allocations, which the tests read.
        optimize = os.environ.get("MSGPACKPP_OPTIMIZE", "ReleaseSafe")
        command = [sys.executable, "-m", "ziglang", "build", "python"]
        if os.environ.get("MSGPACKPP_ZIG"):
            command = [os.environ["MSGPACKPP_ZIG"], "build", "python"]
        # Each flavor has its own directory, so that one does not find the
        # file of the other.
        prefix = Path(self.build_temp or "build") / f"zig-out-{API}"
        command += [
            "-Dpython-include=" + sysconfig.get_paths()["include"],
            "-Doptimize=" + optimize,
            "--prefix", str(prefix.resolve()),
        ]
        if os.environ.get("MSGPACKPP_CPU"):
            command += ["-Dcpu=" + os.environ["MSGPACKPP_CPU"]]
        if not LIMITED:
            # The file goes by the name the interpreter looks for, which
            # tells its version.
            command += [
                "-Dpython-api=full",
                "-Dpython-ext-suffix=" + sysconfig.get_config_var("EXT_SUFFIX"),
            ]
        if sys.platform == "darwin":
            # The floor of the build is macOS 11 (see build.zig), and
            # bdist_wheel takes the platform tag of the wheel from this
            # variable, so the two have to say the same thing.
            os.environ.setdefault("MACOSX_DEPLOYMENT_TARGET", "11.0")
        if sys.platform == "win32" and not LIMITED:
            # The full flavor is for this interpreter alone, and links its
            # own import library, next to the interpreter (a venv has none).
            # The limited flavor generates its own python3.lib from the
            # checked-in definition; see build.zig.
            command += [
                "-Dpython-libs-dir=" + str(Path(sys.base_prefix) / "libs"),
                "-Dpython-lib-name=python%d%d" % (sys.version_info[0], sys.version_info[1]),
            ]

        elif os.environ.get("MSGPACKPP_TARGET"):
            command += ["-Dtarget=" + os.environ["MSGPACKPP_TARGET"]]
        subprocess.check_call(command, cwd=ROOT)

        built = sorted(path for path in (prefix / "python").glob("msgpackpp.*") if path.suffix in (".so", ".pyd"))
        if len(built) != 1:
            raise RuntimeError(f"expected one extension in {prefix / 'python'}, found {built}")
        destination = Path(self.get_ext_fullpath(ext.name))
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(built[0], destination)
        print(f"built {destination}")


class bdist_wheel_api(bdist_wheel):
    def run(self):
        # The tag says what the package serves: every CPython from 3.10 on,
        # or the one version of a build with the whole API.
        self.py_limited_api = "cp310" if LIMITED else False
        super().run()


setup(ext_modules=[ZigExtension("msgpackpp")], cmdclass={"build_ext": build_zig, "bdist_wheel": bdist_wheel_api})
