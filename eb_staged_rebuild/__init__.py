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
import shutil
import subprocess
import sys
from pathlib import Path

from . import _launch

__version__ = "3.1.0"

BINARY_NAME = "eb-staged-rebuild"


def binary_path() -> str:
    """Locate the ``eb-staged-rebuild`` executable.

    Returns the binary bundled inside the installed wheel when present, or the
    first executable named ``eb-staged-rebuild`` found on ``PATH``.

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
    if bundled.is_file() and os.access(bundled, os.X_OK):
        return str(bundled)
    found = shutil.which(BINARY_NAME)
    if found:
        return found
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
    argv : list of str, optional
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
    _launch.execv(binary, [BINARY_NAME, *args])
    return 0  # _launch.execv does not return
