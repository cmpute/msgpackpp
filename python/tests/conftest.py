"""Finds the extension module, which `zig build python` puts in zig-out/python.

Set `MSGPACKPP_PATH` to the directory of the module to test another build.
"""

import os
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
BUILT = Path(os.environ.get("MSGPACKPP_PATH", ROOT / "zig-out" / "python"))

sys.path.insert(0, str(BUILT))
try:
    import msgpackpp  # noqa: E402
except ImportError as error:
    pytest.skip(
        f"msgpackpp is not built in {BUILT} ({error}); run "
        '`zig build python -Dpython-include="$(python3 -c \'import sysconfig; print(sysconfig.get_paths()["include"])\')"`',
        allow_module_level=True,
    )

try:
    import msgpack
except ImportError:  # pragma: no cover - the parity tests skip
    msgpack = None

needs_msgpack = pytest.mark.skipif(msgpack is None, reason="the msgpack module is not installed")


def outcome(function):
    """What a call returns, or the exception it raises, as its type and message."""
    try:
        return ("ok", function())
    except Exception as error:  # noqa: BLE001 - the point is to compare failures
        return ("error", type(error).__name__, str(error))


def assert_same_as_msgpack(data, ours=None, **options):
    """Checks that both modules make the same of `data`: the value, or an
    exception of the same name with the same message. `ours` holds the
    options that only msgpackpp has."""
    if msgpack is None:
        pytest.skip("the msgpack module is not installed")
    ours_options = dict(options, **(ours or {}))
    ours_value = outcome(lambda: msgpackpp.unpackb(data, **ours_options))
    theirs_value = outcome(lambda: msgpack.unpackb(data, **options))
    # A Timestamp is each module's own class, so values are compared as
    # they read. A document nested near the depth limit cannot be compared
    # with ==, which recurses in Python.
    def flatten(parts):
        return [part if isinstance(part, str) else repr(part) for part in parts]
    # The text of a document nested near the depth limit cannot be built,
    # because repr recurses; the iterative walk takes over both the
    # building and the comparison then.
    try:
        ours_text = [part if isinstance(part, str) else repr(part) for part in ours_value]
        theirs_text = [part if isinstance(part, str) else repr(part) for part in theirs_value]
        if ours_text != theirs_text:
            raise AssertionError(f"{ours_value} != {theirs_value}")
    except RecursionError:
        assert same_shaped(ours_value[1], theirs_value[1])


def same_shaped(a, b):
    """Equality that walks containers iteratively, for the deep ones."""
    stack = [(a, b)]
    while stack:
        x, y = stack.pop()
        if isinstance(x, list) and isinstance(y, list):
            if len(x) != len(y):
                return False
            stack.extend(zip(x, y))
        elif isinstance(x, tuple) and isinstance(y, tuple):
            if len(x) != len(y):
                return False
            stack.extend(zip(x, y))
        elif isinstance(x, dict) and isinstance(y, dict):
            if len(x) != len(y):
                return False
            stack.extend(zip(x.items(), y.items()))
        elif isinstance(x, float) and isinstance(y, float):
            if not (x == y or (x != x and y != y)):
                return False
        elif x != y:
            # A Timestamp or an ExtType is each module's own class, whose
            # == does not know the other's; their texts are the same.
            if repr(x) != repr(y):
                return False
    return True
