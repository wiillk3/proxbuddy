"""ProxBuddy: run the pm3 helper tools in-process on iOS.

iOS has no fork/exec, so ``subprocess.run`` cannot start ``staticnested_*`` or
``mfulc_des_brute``. ``build_pm3_ios.sh`` cross-compiles each tool as
``Frameworks/lib<tool>.framework/lib<tool>`` with its ``main`` renamed to
``<tool>_main`` (wrapped so ``exit()`` returns instead of killing the app).

``scripts/install_ios_pyscripts.sh`` appends a hook to the bundled
``pm3_resources.py`` that, on iOS only, swaps in :func:`find_tool` from this
module and calls :func:`install`. Scripts keep calling
``subprocess.run([find_tool("x"), ...])`` unchanged.

Limits of running in-process:
- Tools run one at a time on the calling thread; ``timeout`` is ignored.
- Output is captured at the file-descriptor level, so anything another
  Python thread prints to stdout during the call is captured too.
- ``subprocess.Popen`` (only used for ``--cuda``) is still unsupported.
"""

import ctypes
import os
import subprocess
import sys
import tempfile
import threading

_TOOL_SCHEME = "pm3-ios-tool:"
_lock = threading.Lock()
_libs = {}
_orig_run = subprocess.run


def _frameworks_dir():
    # sys.executable is unreliable when embedded; the stdlib lives at
    # <App>.app/python/lib/python3.X, and frameworks at <App>.app/Frameworks.
    home = os.environ.get("PYTHONHOME")
    if home:
        return os.path.join(os.path.dirname(home), "Frameworks")
    return os.path.join(os.path.dirname(os.path.dirname(os.__file__)),
                        "..", "..", "Frameworks")


def _library_path(tool_name):
    return os.path.join(_frameworks_dir(), f"lib{tool_name}.framework",
                        f"lib{tool_name}")


def find_tool(tool_name):
    """Return a token that :func:`run_tool` understands.

    Missing tools (e.g. ``*_cuda``) do not raise here, because some scripts
    look up every variant at import time. The error is raised when the tool
    is actually run.
    """
    return _TOOL_SCHEME + tool_name


def _tool_name(arg0):
    arg0 = os.fspath(arg0)
    if arg0.startswith(_TOOL_SCHEME):
        return arg0[len(_TOOL_SCHEME):]
    return None


def _load(tool_name):
    lib = _libs.get(tool_name)
    if lib is None:
        path = _library_path(tool_name)
        if not os.path.exists(path):
            raise FileNotFoundError(
                f"{tool_name} is not available in this ProxBuddy build")
        lib = ctypes.CDLL(path)
        _libs[tool_name] = lib
    entry = getattr(lib, f"{tool_name}_main")
    entry.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_char_p)]
    entry.restype = ctypes.c_int
    return entry


def _call_captured(entry, argv, capture):
    args = [os.fsencode(os.fspath(a)) for a in argv]
    c_argv = (ctypes.c_char_p * (len(args) + 1))(*args, None)
    libc = ctypes.CDLL(None)
    libc.fflush.argtypes = [ctypes.c_void_p]

    if not capture:
        sys.stdout.flush()
        sys.stderr.flush()
        rc = entry(len(args), c_argv)
        libc.fflush(None)
        return rc, b"", b""

    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        sys.stdout.flush()
        sys.stderr.flush()
        libc.fflush(None)
        saved_out, saved_err = os.dup(1), os.dup(2)
        try:
            os.dup2(out.fileno(), 1)
            os.dup2(err.fileno(), 2)
            rc = entry(len(args), c_argv)
            libc.fflush(None)
        finally:
            os.dup2(saved_out, 1)
            os.dup2(saved_err, 2)
            os.close(saved_out)
            os.close(saved_err)
        out.seek(0)
        err.seek(0)
        return rc, out.read(), err.read()


def run_tool(args, *, capture_output=False, stdout=None, stderr=None,
             text=None, universal_newlines=None, encoding=None, errors=None,
             check=False, **_ignored):
    """In-process stand-in for ``subprocess.run`` for pm3 helper tools."""
    argv = [args] if isinstance(args, (str, bytes, os.PathLike)) else list(args)
    tool = _tool_name(argv[0]) if argv else None
    if tool is None:
        return _orig_run(args, capture_output=capture_output, stdout=stdout,
                         stderr=stderr, text=text,
                         universal_newlines=universal_newlines,
                         encoding=encoding, errors=errors, check=check,
                         **_ignored)

    capture = capture_output or stdout == subprocess.PIPE or stderr == subprocess.PIPE
    with _lock:
        entry = _load(tool)
        rc, out, err = _call_captured(entry, [tool] + argv[1:], capture)

    if text or universal_newlines or encoding or errors:
        enc = encoding or "utf-8"
        out = out.decode(enc, errors or "replace")
        err = err.decode(enc, errors or "replace")
    if not capture:
        out = err = None

    result = subprocess.CompletedProcess(argv, rc, out, err)
    if check:
        result.check_returncode()
    return result


def install():
    """Route ``subprocess.run`` for helper tools through :func:`run_tool`."""
    if subprocess.run is not run_tool:
        subprocess.run = run_tool
