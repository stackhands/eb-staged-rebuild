"""Python launcher and helpers for ``eb-staged-rebuild``.

The wheel bundles the static Zig binary under ``eb_staged_rebuild/bin``.
Both ``python3 -m eb_staged_rebuild`` and the ``eb-staged-rebuild`` console
script replace the Python process via ``_launch`` (``execv(2)``) so every
command executes the same binary implementation.

``site_hooks`` (an EasyBuild hook file) and ``ship`` (a checksum manifest for
a copied installation) are the Python-only modules.
"""

from __future__ import annotations

import json
import os
import stat
import subprocess
import sys
from pathlib import Path

from . import _launch

_ELF = b"\x7fELF"

__version__ = "3.6.3"

BINARY_NAME = "eb-staged-rebuild"


def _is_elf(path: str) -> bool:
    """True when path is a regular file whose first bytes are ELF magic."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC | getattr(os, "O_NONBLOCK", 0))
    except OSError:
        return False
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            return False
        return os.read(fd, len(_ELF)) == _ELF
    except OSError:
        return False
    finally:
        os.close(fd)


def binary_path() -> str:
    """Locate the ``eb-staged-rebuild`` executable.

    Returns the ELF bundled inside the installed wheel when present, or the
    first ELF named ``eb-staged-rebuild`` on an absolute ``PATH`` entry.
    Empty and relative ``PATH`` entries are skipped, so a file of that name
    under the current directory is never the one that runs.

    Returns
    -------
    str
        Absolute path to the executable binary.

    Raises
    ------
    FileNotFoundError
        If neither the bundled wheel binary nor a binary on ``PATH`` exists.
    """
    bundled = Path(__file__).resolve().parent / "bin" / BINARY_NAME
    if _is_elf(str(bundled)) and os.access(bundled, os.X_OK):
        return str(bundled)
    for entry in os.environ.get("PATH", "").split(os.pathsep):
        # An empty entry and a relative entry name a directory under the
        # current directory; no binary is taken from there.
        if not os.path.isabs(entry):
            continue
        candidate = os.path.join(entry, BINARY_NAME)
        if _is_elf(candidate) and os.access(candidate, os.X_OK):
            return os.path.abspath(candidate)
    raise FileNotFoundError(
        f"no {BINARY_NAME} binary: {bundled} is missing and {BINARY_NAME} is not on PATH; "
        "install a wheel that carries it, or a release binary"
    )


def run(*args: str, **kwargs) -> subprocess.CompletedProcess:
    """Execute ``eb-staged-rebuild`` with the given arguments.

    Parameters
    ----------
    *args : str
        Command-line arguments passed directly to ``eb-staged-rebuild``.
    **kwargs
        Additional keyword arguments forwarded to :func:`subprocess.run`.
        ``capture_output`` and ``text`` default to ``True``.

    Returns
    -------
    subprocess.CompletedProcess
        Completed process object containing return code, stdout, and stderr.
    """
    kwargs.setdefault("capture_output", True)
    kwargs.setdefault("text", True)
    return subprocess.run([binary_path(), *args], check=False, **kwargs)


def run_json(*args: str):
    """Run a JSON-capable subcommand and return the parsed JSON document.

    Subcommands ``probe``, ``status``, and ``gc`` support ``--json``.
    Exit status 1 of ``probe`` and ``status`` accompanies a JSON document.

    Parameters
    ----------
    *args : str
        Subcommand and flags, excluding ``--json`` (appended automatically).

    Returns
    -------
    Any
        Parsed JSON object emitted on standard output.

    Raises
    ------
    RuntimeError
        If the binary exits with a status other than 0 or 1, or emits no
        standard output.
    """
    done = run(*args, "--json")
    if done.returncode not in (0, 1) or not done.stdout.strip():
        raise RuntimeError(f"{BINARY_NAME} {' '.join(args)} exited {done.returncode}: {done.stderr.strip()}")
    return json.loads(done.stdout)


def main(argv: list[str] | None = None) -> int:
    """Replace the current process with ``eb-staged-rebuild`` via ``execv(2)``.

    Parameters
    ----------
    argv : list of str or None
        Argument vector excluding ``argv[0]``. Defaults to ``sys.argv[1:]``.

    Returns
    -------
    int
        Never returns on success; returns 2 when the binary cannot be found.
    """
    args = list(sys.argv[1:] if argv is None else argv)
    try:
        binary = binary_path()
    except FileNotFoundError as error:
        sys.stderr.write(f"{BINARY_NAME}: {error}\n")
        return 2
    sys.stdout.flush()
    sys.stderr.flush()
    try:
        _launch.execv(binary, [binary, *args])
    except OSError as error:
        sys.stderr.write(f"{BINARY_NAME}: {error}\n")
        return 126
    return 0  # _launch.execv does not return
