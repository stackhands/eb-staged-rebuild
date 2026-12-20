"""Check that a built wheel has the tag and the contents its CPython needs.

The wheel carries Python source, the ``_launch`` C extension and a static
executable. There are two kinds:

* ``cp311-abi3-manylinux*``: one wheel for every GIL CPython from 3.11, with
  exactly one ``_launch.abi3.so``, built against the limited API.
* ``cp313-cp313t-manylinux*`` and ``cp314-cp314t-manylinux*``: free-threaded
  CPython installs no abi3 wheel, so each free-threaded version has its own,
  with ``_launch.cpython-31Xt-<triplet>.so``.

Both carry the bundled binary and the Free Threading classifier. The
extension links libc, so the platform is ``manylinux2014`` or
``manylinux_2_17`` for one architecture. ``auditwheel repair`` writes that
tag. ``--local`` also accepts ``linux_<arch>`` for a wheel built outside a
manylinux image; use it for local testing only. ``--binary`` is the musl
executable the wheel member must match byte for byte. ``--arch`` is
``x86_64`` or ``aarch64`` when the caller already knows the build
architecture; otherwise the architecture is the one in the wheel tag.

Usage: python tools/check_wheel.py [--local] [--binary FILE] [--arch ARCH] DIST/NAME.whl
Exit status 0 when every check passes, 1 with one line per failure otherwise.
"""

from __future__ import annotations

import hashlib
import re
import struct
import sys
import zipfile
from email.parser import Parser
from pathlib import Path

ARCH = r"(?:x86_64|aarch64)"
ONE_ARCH = r"(x86_64|aarch64)"
MANYLINUX = rf"manylinux(?:1|2010|2014|_2_(?:5|12|17))_{ONE_ARCH}"
LOCAL = rf"linux_{ONE_ARCH}"
FREE_THREADING = "Programming Language :: Python :: Free Threading :: 3 - Stable"
BINARY = "eb_staged_rebuild/bin/eb-staged-rebuild"
FREE_THREADED = {"cp313t": "cp313-cp313t", "cp314t": "cp314-cp314t"}
ELF_MAGIC = b"\x7fELF"
EM_X86_64 = 62
EM_AARCH64 = 183
MACHINE = {"x86_64": EM_X86_64, "aarch64": EM_AARCH64}


def expand(tag: str) -> set[str]:
    """The tags a compressed ``py.abi.plat`` triple stands for, as in PEP 425."""
    python, abi, plat = tag.split("-")
    return {f"{p}-{a}-{t}" for p in python.split(".") for a in abi.split(".") for t in plat.split(".")}


def platform_arch(plat: str, local: bool) -> str | None:
    """The single architecture of a platform tag, or None when the tag is mixed or unknown."""
    pattern = LOCAL if local and re.fullmatch(LOCAL, plat) else MANYLINUX
    parts = plat.split(".")
    found: set[str] = set()
    for part in parts:
        match = re.fullmatch(pattern, part)
        if match is None:
            return None
        found.add(match.group(1))
    if len(found) != 1:
        return None
    return next(iter(found))


def zip_mode(info: zipfile.ZipInfo) -> int:
    return (info.external_attr >> 16) & 0o170000


def elf_machine(data: bytes) -> int | None:
    if len(data) < 20 or data[:4] != ELF_MAGIC:
        return None
    encoding = data[5]
    if encoding == 1:
        order = "little"
    elif encoding == 2:
        order = "big"
    else:
        return None
    return struct.unpack_from("<H" if order == "little" else ">H", data, 18)[0]


def member_digest(wheel: zipfile.ZipFile, name: str) -> str:
    digest = hashlib.sha256()
    with wheel.open(name) as member:
        while True:
            chunk = member.read(1 << 20)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def check(path: Path, local: bool = False, binary: Path | None = None, arch: str | None = None) -> list[str]:
    problems = []
    parts = path.name[: -len(".whl")].split("-")
    file_tag = "-".join(parts[-3:])
    python, abi, plat = parts[-3:]
    wheel_arch = platform_arch(plat, local)
    if wheel_arch is None:
        want = "manylinux2014_<arch> or manylinux_2_17_<arch>" + (" or linux_<arch>" if local else "")
        problems.append(f"file name platform {plat}, expected {want}")
    if arch is not None and arch not in MACHINE:
        problems.append(f"--arch {arch}, expected x86_64 or aarch64")
    elif arch is not None and wheel_arch is not None and arch != wheel_arch:
        problems.append(f"file name architecture {wheel_arch}, expected {arch}")
    expect_arch = arch or wheel_arch
    if f"{python}-{abi}" == "cp311-abi3":
        suffix = "abi3"
    elif f"{python}-{abi}" in FREE_THREADED.values():
        suffix = f"cpython-{python[2:]}t"
    else:
        problems.append(
            f"file name tag {python}-{abi}, expected cp311-abi3, cp313-cp313t or cp314-cp314t"
        )
        suffix = ""
    with zipfile.ZipFile(path) as wheel:
        infos = wheel.infolist()
        names = [info.filename for info in infos]
        for info in infos:
            name = info.filename
            if name.startswith("/") or "\\" in name or ".." in name.split("/"):
                problems.append(f"{name}: member path escapes the wheel")
        dist_infos = []
        for name in names:
            head = name.split("/")[0]
            if head.endswith(".dist-info") and head not in dist_infos:
                dist_infos.append(head)
        if len(dist_infos) != 1:
            problems.append(f"expected one .dist-info directory, found {dist_infos}")
            return problems
        dist_info = dist_infos[0]
        meta = Parser().parsestr(wheel.read(f"{dist_info}/WHEEL").decode())
        tags = meta.get_all("Tag") or []
        if set(tags) != expand(file_tag):
            problems.append(f"WHEEL Tag lines {tags}, expected {sorted(expand(file_tag))}")
        if meta.get("Root-Is-Purelib") != "false":
            problems.append("WHEEL Root-Is-Purelib is not false; the wheel carries a compiled extension")
        extensions = [n for n in names if re.search(r"\.(so|pyd|dylib)$", n)]
        tail = "" if suffix == "abi3" else "-[^/]+"
        wanted = re.compile(rf"eb_staged_rebuild/_launch\.{re.escape(suffix)}{tail}\.so")
        launch = [n for n in extensions if wanted.fullmatch(n)] if suffix else []
        if suffix and len(launch) != 1:
            problems.append(f"expected exactly one _launch.{suffix}*.so, found {launch}")
        for name in extensions:
            if name not in launch:
                problems.append(f"{name}: an extension module the wheel should not carry")
        if expect_arch is not None:
            for name in launch:
                info = wheel.getinfo(name)
                if zip_mode(info) == 0o120000:
                    problems.append(f"{name}: extension is a symbolic link")
                    continue
                data = wheel.read(name)
                machine = elf_machine(data)
                if machine != MACHINE[expect_arch]:
                    problems.append(f"{name}: ELF machine {machine}, expected {MACHINE[expect_arch]} for {expect_arch}")
        binary_info = next((info for info in infos if info.filename == BINARY), None)
        if binary_info is None:
            problems.append(f"{BINARY} is missing; the wheel must bundle the binary")
        else:
            if zip_mode(binary_info) == 0o120000 or (binary_info.external_attr >> 16) & 0o170000 == 0o120000:
                problems.append(f"{BINARY}: bundled binary is a symbolic link")
            elif binary_info.file_size <= 0:
                problems.append(f"{BINARY}: bundled binary is empty")
            else:
                data = wheel.read(BINARY)
                if elf_machine(data) is None:
                    problems.append(f"{BINARY}: bundled binary is not an ELF executable")
                elif expect_arch is not None and elf_machine(data) != MACHINE[expect_arch]:
                    problems.append(
                        f"{BINARY}: ELF machine {elf_machine(data)}, expected {MACHINE[expect_arch]} for {expect_arch}"
                    )
                if binary is not None:
                    want = hashlib.sha256(binary.read_bytes()).hexdigest()
                    got = hashlib.sha256(data).hexdigest()
                    if got != want:
                        problems.append(f"{BINARY}: sha256 {got}, expected {want} from {binary}")
        metadata = Parser().parsestr(wheel.read(f"{dist_info}/METADATA").decode())
        if FREE_THREADING not in (metadata.get_all("Classifier") or []):
            problems.append(f"METADATA lacks the classifier {FREE_THREADING!r}")
    return problems


def main(argv: list[str]) -> int:
    local = False
    binary: Path | None = None
    arch: str | None = None
    args: list[str] = []
    i = 0
    while i < len(argv):
        item = argv[i]
        if item == "--local":
            local = True
        elif item == "--binary" and i + 1 < len(argv):
            i += 1
            binary = Path(argv[i])
        elif item == "--arch" and i + 1 < len(argv):
            i += 1
            arch = argv[i]
        else:
            args.append(item)
        i += 1
    if len(args) != 1:
        sys.stderr.write("usage: check_wheel.py [--local] [--binary FILE] [--arch ARCH] WHEEL\n")
        return 2
    problems = check(Path(args[0]), local, binary, arch)
    for line in problems:
        print(f"check_wheel: {line}")
    if not problems:
        print(f"check_wheel: {Path(args[0]).name}: tag, extension, binary and classifier match")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
