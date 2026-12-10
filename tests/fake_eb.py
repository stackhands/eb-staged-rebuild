#!/usr/bin/env python3
"""Stand-in for the eb executable used by unit tests.

It writes a generation the way the installpath and bwrap backends expect, and
it records the argv it was given. It does not build software.
"""

import json
import os
import re
import shutil
import sys


def _option(args, name):
    prefix = name + "="
    for arg in args:
        if arg.startswith(prefix):
            return arg[len(prefix):]
    return None


def _rel():
    return os.environ.get("FAKE_EB_REL", "demo/1")


def _payload():
    return os.environ.get("FAKE_EB_PAYLOAD", "from-eb\n")


def _record(args):
    path = os.environ.get("FAKE_EB_ARGV")
    if not path:
        return
    with open(path, "a", encoding="utf-8") as handle:
        handle.write(json.dumps(args) + "\n")


def _write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write(data)
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(tmp, path)


def elf_bytes(needed=(), rpath=None, runpath=None, interp=None, machine=62, wide=True, little=True, soname=None, symbols=(), versions=(), relocs=()):
    """A tiny ELF shared object with these dynamic entries, readable by ``readelf -d``.

    Its one PT_LOAD maps the whole file, so the dynamic string table is found
    the way the loader finds it; ``interp`` adds a PT_INTERP.

    ``symbols`` adds a .dynsym with these entries and ``versions`` a
    .gnu.version_d with these version names, behind a section header table
    (ELF64 little-endian only). An entry of ``symbols`` is ``(name, type,
    size)`` or a dict with ``name``, ``type``, ``size`` and optionally
    ``bind``, ``visibility`` and ``defined``. ``type`` is ``func``, ``object``,
    ``tls``, ``ifunc`` or ``notype``; ``bind`` is ``global`` (the default),
    ``weak`` or ``local``; ``visibility`` is ``default``, ``protected``,
    ``hidden`` or ``internal``; ``defined`` false makes an undefined symbol.
    """
    import struct

    extended = bool(symbols) or bool(versions) or bool(relocs)
    if extended and not (wide and little):
        raise ValueError("symbols, versions and relocations need an ELF64 little-endian file")

    order = "<" if little else ">"
    dynstr = b"\x00"
    tags = []
    for tag, value in [(1, name) for name in needed] + [(15, rpath), (29, runpath), (14, soname)]:
        if value is not None:
            tags.append((tag, len(dynstr)))
            dynstr += value.encode("utf-8") + b"\x00"
    sym_rows = []
    sym_rows_named = []
    ver_rows = []
    if extended:
        kinds = {"notype": 0, "object": 1, "func": 2, "tls": 6, "ifunc": 10}
        binds = {"local": 0, "global": 1, "weak": 2}
        visibilities = {"default": 0, "internal": 1, "hidden": 2, "protected": 3}
        for entry in symbols:
            if not isinstance(entry, dict):
                entry = dict(zip(("name", "type", "size"), entry))
            sym_rows_named.append((entry["name"],))
            sym_rows.append(
                (
                    len(dynstr),
                    (binds[entry.get("bind", "global")] << 4) | kinds[entry["type"]],
                    visibilities[entry.get("visibility", "default")],
                    1 if entry.get("defined", True) else 0,
                    entry.get("size", 0),
                )
            )
            dynstr += entry["name"].encode("utf-8") + b"\x00"
        if versions:
            for name in [soname or "libfake.so"] + list(versions):
                ver_rows.append(len(dynstr))
                dynstr += name.encode("utf-8") + b"\x00"
    ehsize, phsize, dynsize = (64, 56, 16) if wide else (52, 32, 8)
    count = 3 if interp is not None else 2
    interp_off = ehsize + phsize * count
    interp_bytes = b"" if interp is None else interp.encode("utf-8") + b"\x00"
    dyn_off = (interp_off + len(interp_bytes) + 7) // 8 * 8
    load_vaddr = 0x400000
    entries = [t for t in tags if t[0] == 1] + [(5, None), (10, len(dynstr))] + [t for t in tags if t[0] != 1] + [(0, 0)]
    str_off = dyn_off + dynsize * len(entries)
    file_size = str_off + len(dynstr)
    ident = b"\x7fELF" + bytes([2 if wide else 1, 1 if little else 2, 1, 0, 0]) + b"\x00" * 7
    head = "HHIQQQIHHHHHH" if wide else "HHIIIIIHHHHHH"
    tail = b""
    shoff = shnum = shentsize = 0
    if extended:
        sym_off = (file_size + 7) // 8 * 8
        syms = b"\x00" * 24 + b"".join(
            struct.pack("<IBBHQQ", name, info, other, shndx, 0, size) for name, info, other, shndx, size in sym_rows
        )
        ver_off = sym_off + len(syms)
        verdefs = b""
        for index, name_off in enumerate(ver_rows):
            last = index == len(ver_rows) - 1
            verdefs += struct.pack("<HHHHIII", 1, 1 if index == 0 else 0, index + 1, 1, 0, 20, 0 if last else 28)
            verdefs += struct.pack("<II", name_off, 0)
        rela_off = (ver_off + len(verdefs) + 7) // 8 * 8
        relas = b""
        if relocs:
            numbers = {"x86_64": {"copy": 5, "jump_slot": 7}, "aarch64": {"copy": 1024, "jump_slot": 1026}}
            arch = {62: "x86_64", 183: "aarch64"}.get(machine, "x86_64")
            names = [row[0] for row in sym_rows_named]
            for name, kind in relocs:
                number = numbers[arch][kind] if isinstance(kind, str) else kind
                relas += struct.pack("<QQq", 0x1000, ((names.index(name) + 1) << 32) | number, 0)
        shoff = (rela_off + len(relas) + 7) // 8 * 8
        sections = [
            (0, 0, 0, 0, 0, 0),
            (3, str_off, len(dynstr), 0, 0, 0),
            (11, sym_off, len(syms), 1, 1, 24),
        ]
        if ver_rows:
            sections.append((0x6FFFFFFD, ver_off, len(verdefs), 1, len(ver_rows), 0))
        if relas:
            sections.append((4, rela_off, len(relas), 2, 0, 24))
        table_bytes = b"".join(
            struct.pack("<IIQQQQIIQQ", 0, kind, 0, 0, off, size, link, info, 8, entsize)
            for kind, off, size, link, info, entsize in sections
        )
        tail = (
            b"\x00" * (sym_off - file_size)
            + syms
            + verdefs
            + b"\x00" * (rela_off - ver_off - len(verdefs))
            + relas
            + b"\x00" * (shoff - rela_off - len(relas))
            + table_bytes
        )
        shnum, shentsize = len(sections), 64
    ehdr = ident + struct.pack(order + head, 3, machine, 1, 0, ehsize, shoff, 0, ehsize, phsize, count, shentsize, shnum, 0)

    def phdr(p_type, p_offset, p_vaddr, p_filesz, p_align):
        if wide:
            return struct.pack(order + "IIQQQQQQ", p_type, 6, p_offset, p_vaddr, p_vaddr, p_filesz, p_filesz, p_align)
        return struct.pack(order + "IIIIIIII", p_type, p_offset, p_vaddr, p_vaddr, p_filesz, p_filesz, 6, p_align)

    table = phdr(1, 0, load_vaddr, file_size, 0x1000) + phdr(2, dyn_off, load_vaddr + dyn_off, dynsize * len(entries), 8)
    if interp is not None:
        table += phdr(3, interp_off, load_vaddr + interp_off, len(interp_bytes), 1)
    dyns = b"".join(
        struct.pack(order + ("qQ" if wide else "iI"), tag, load_vaddr + str_off if value is None else value)
        for tag, value in entries
    )
    padding = b"\x00" * (dyn_off - interp_off - len(interp_bytes))
    return ehdr + table + interp_bytes + padding + dyns + dynstr + tail


COPY_RELOCATIONS = {3: 5, 62: 5, 183: 1024, 40: 20, 20: 19, 21: 19, 243: 4, 22: 9}


def elf_library(symbols=(), versions=(), soname="libfake.so", machine=62, wide=True, little=True, sections=True, relocs=()):
    """A shared object a loader could map, of either class and byte order.

    One PT_LOAD maps the whole file. The dynamic section holds DT_SONAME,
    DT_STRTAB, DT_STRSZ, DT_SYMTAB, DT_SYMENT, DT_HASH, DT_VERDEF, DT_VERDEFNUM
    and, with ``relocs``, DT_RELA, DT_RELASZ and DT_RELAENT, so a reader that
    follows the dynamic section finds the symbols, versions and relocations.
    ``sections=False`` leaves out the section header table.

    ``symbols``, ``versions`` and ``relocs`` take the forms of ``elf_bytes``;
    ``relocs`` entries are ``(symbol name, "copy" or a number)``.
    """
    import struct

    order = "<" if little else ">"
    word = "Q" if wide else "I"
    kinds = {"notype": 0, "object": 1, "func": 2, "tls": 6, "ifunc": 10}
    binds = {"local": 0, "global": 1, "weak": 2}
    visibilities = {"default": 0, "internal": 1, "hidden": 2, "protected": 3}
    dynstr = b"\x00"
    soname_off = len(dynstr)
    dynstr += soname.encode("utf-8") + b"\x00"
    rows = []
    names = []
    for entry in symbols:
        if not isinstance(entry, dict):
            entry = dict(zip(("name", "type", "size"), entry))
        names.append(entry["name"])
        rows.append(
            (
                len(dynstr),
                (binds[entry.get("bind", "global")] << 4) | kinds[entry["type"]],
                visibilities[entry.get("visibility", "default")],
                1 if entry.get("defined", True) else 0,
                entry.get("size", 0),
            )
        )
        dynstr += entry["name"].encode("utf-8") + b"\x00"
    ver_names = [soname_off]
    for name in versions:
        ver_names.append(len(dynstr))
        dynstr += name.encode("utf-8") + b"\x00"
    ehsize, phsize, shsize, symsize, relsize = (64, 56, 64, 24, 24) if wide else (52, 32, 40, 16, 12)
    wsize = 8 if wide else 4
    entry_count = 10 + (3 if relocs else 0)
    nsyms = len(rows) + 1

    def align(n):
        return (n + 7) // 8 * 8

    dyn_off = align(ehsize + 2 * phsize)
    sym_off = align(dyn_off + entry_count * 2 * wsize)
    hash_off = align(sym_off + nsyms * symsize)
    ver_off = align(hash_off + 4 * (3 + nsyms))
    rela_off = align(ver_off + len(ver_names) * 28)
    str_off = align(rela_off + len(relocs) * relsize)
    sh_off = align(str_off + len(dynstr))
    shnum = (5 if relocs else 4) if sections else 0
    total = sh_off + shnum * shsize if sections else str_off + len(dynstr)
    base = 0x400000

    if wide:
        syms = b"\x00" * symsize + b"".join(
            struct.pack(order + "IBBHQQ", name, info, other, shndx, 0, size) for name, info, other, shndx, size in rows
        )
    else:
        syms = b"\x00" * symsize + b"".join(
            struct.pack(order + "IIIBBH", name, 0, size, info, other, shndx) for name, info, other, shndx, size in rows
        )
    hashes = struct.pack(order + "III", 1, nsyms, 0) + b"\x00" * (4 * nsyms)
    verdefs = b""
    for index, name_off in enumerate(ver_names):
        last = index == len(ver_names) - 1
        verdefs += struct.pack(order + "HHHHIII", 1, 1 if index == 0 else 0, index + 1, 1, 0, 20, 0 if last else 28)
        verdefs += struct.pack(order + "II", name_off, 0)
    relas = b""
    for name, kind in relocs:
        number = COPY_RELOCATIONS[machine] if kind == "copy" else kind
        sym = names.index(name) + 1
        if wide:
            relas += struct.pack(order + "QQq", 0x1000, (sym << 32) | number, 0)
        else:
            relas += struct.pack(order + "IIi", 0x1000, (sym << 8) | number, 0)
    entries = [
        (14, soname_off),
        (5, base + str_off),
        (10, len(dynstr)),
        (6, base + sym_off),
        (11, symsize),
        (4, base + hash_off),
        (0x6FFFFFFC, base + ver_off),
        (0x6FFFFFFD, len(ver_names)),
    ]
    if relocs:
        entries += [(7, base + rela_off), (8, len(relas)), (9, relsize)]
    entries += [(0, 0), (0, 0)]
    assert len(entries) == entry_count
    dyns = b"".join(struct.pack(order + ("qQ" if wide else "iI"), tag, value) for tag, value in entries)

    def phdr(kind, offset, size, alignment):
        if wide:
            return struct.pack(order + "IIQQQQQQ", kind, 6, offset, base + offset, base + offset, size, size, alignment)
        return struct.pack(order + "IIIIIIII", kind, offset, base + offset, base + offset, size, size, 6, alignment)

    head = "HHIQQQIHHHHHH" if wide else "HHIIIIIHHHHHH"
    ident = b"\x7fELF" + bytes([2 if wide else 1, 1 if little else 2, 1, 0, 0]) + b"\x00" * 7
    out = ident + struct.pack(
        order + head, 3, machine, 1, 0, ehsize, sh_off if sections else 0, 0, ehsize, phsize, 2, shsize, shnum, 0
    )
    out += phdr(1, 0, total, 0x1000) + phdr(2, dyn_off, entry_count * 2 * wsize, 8)
    for offset, data in ((dyn_off, dyns), (sym_off, syms), (hash_off, hashes), (ver_off, verdefs), (rela_off, relas), (str_off, dynstr)):
        out += b"\x00" * (offset - len(out)) + data
    if sections:
        rows_sh = [
            (0, 0, 0, 0, 0, 0),
            (3, str_off, len(dynstr), 0, 0, 0),
            (11, sym_off, len(syms), 1, 1, symsize),
            (0x6FFFFFFD, ver_off, len(verdefs), 1, len(ver_names), 0),
        ]
        if relocs:
            rows_sh.append((4, rela_off, len(relas), 2, 0, relsize))
        out += b"\x00" * (sh_off - len(out))
        shfmt = "IIQQQQIIQQ" if wide else "IIIIIIIIII"
        for kind, offset, size, link, info, entsize in rows_sh:
            if wide:
                out += struct.pack(order + shfmt, 0, kind, 0, 0, offset, size, link, info, 8, entsize)
            else:
                out += struct.pack(order + shfmt, 0, kind, 0, 0, offset, size, link, info, 4, entsize)
    return out


def _record_prefix(generation, root):
    """What an EasyBuild install records: a pkg-config file, a shebang, an RPATH."""
    if os.environ.get("FAKE_EB_RECORD_PREFIX") != "1":
        return
    _write(os.path.join(generation, "lib", "pkgconfig", "demo.pc"), f"prefix={root}\n")
    _write(os.path.join(generation, "bin", "demo"), f"#!{root}/bin/python\n")
    _write_bytes(os.path.join(generation, "lib", "libdemo.so"), elf_bytes(rpath=f"{root}/lib"))


def _write_bytes(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "wb") as handle:
        handle.write(data)
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(tmp, path)


def _extra(generation, root):
    """FAKE_EB_EXTRA: JSON naming more of the installation, by path inside it.

    "elf" maps a path to elf_bytes() keyword arguments, "text" to its content
    and "links" to a symbolic link's target; "modes" then sets modes. "@ROOT@"
    in any string is the installation's path as the module file names it.
    """
    raw = os.environ.get("FAKE_EB_EXTRA")
    if not raw:
        return
    spec = json.loads(raw.replace("@ROOT@", root))
    for rel, kwargs in (spec.get("elf") or {}).items():
        _write_bytes(os.path.join(generation, rel), elf_bytes(**kwargs))
    for rel, text in (spec.get("text") or {}).items():
        _write(os.path.join(generation, rel), text)
    for rel, target in (spec.get("links") or {}).items():
        path = os.path.join(generation, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        os.symlink(target, path)
    for rel, mode in (spec.get("modes") or {}).items():
        os.chmod(os.path.join(generation, rel), mode)


def _lua(root):
    # FAKE_EB_MODULE_NOTE: a comment line, so that runs write different module files.
    note = os.environ.get("FAKE_EB_MODULE_NOTE")
    return (
        f'local root = "{root}"\n'
        'conflict("demo")\n'
        'setenv("EBROOTDEMO", root)\n'
        'setenv("EBVERSIONDEMO", "1")\n'
    ) + (f"-- {note}\n" if note else "")


def _unseal(top):
    for directory, dirs, _files in os.walk(top):
        for name in dirs:
            path = os.path.join(directory, name)
            if not os.path.islink(path):
                os.chmod(path, 0o755)
    os.chmod(top, 0o755)


def _write_tree(software, modules, root_in_module, rel=None):
    rel = rel or _rel()
    generation = os.path.join(software, rel)
    # eb --rebuild replaces an installation an earlier attempt left, sealed
    # or not.
    if os.path.isdir(generation) and not os.path.islink(generation):
        _unseal(generation)
        shutil.rmtree(generation)
    _write(os.path.join(generation, "PAYLOAD"), _payload())
    _write(os.path.join(generation, "easybuild", "demo-1.eb"), "name = 'demo'\n")
    _record_prefix(generation, root_in_module)
    _extra(generation, root_in_module)
    module = os.path.join(modules, "all", rel + ".lua")
    _write(module, _lua(root_in_module))
    # FAKE_EB_ACL: hex bytes of a POSIX access ACL set on the written module.
    acl = os.environ.get("FAKE_EB_ACL")
    if acl:
        os.setxattr(module, "system.posix_acl_access", bytes.fromhex(acl))
    link = os.path.join(modules, "tools", rel + ".lua")
    os.makedirs(os.path.dirname(link), exist_ok=True)
    if not os.path.lexists(link):
        os.symlink(module, link)


def wrap(line, width):
    """Break a line as EasyBuild's rich output does at that console width.

    A break goes before a word that does not fit and the space before it
    stays on the line above; a word wider than the console is cut into
    pieces of that width, each on its own line.
    """
    lines = [""]
    start = 0
    for word in re.findall(r"\s*\S+\s*", line):
        length = len(word.rstrip())
        if width - len(lines[-1]) >= length:
            lines[-1] += word
        elif length > width:
            for offset in range(0, len(word), width):
                if start + offset:
                    lines.append("")
                lines[-1] = word[offset:offset + width]
        elif lines[-1] and start:
            lines.append(word)
        else:
            lines[-1] += word
        start += len(word)
    return lines


def _listed(name):
    return [rel for rel in os.environ.get(name, "").split(",") if rel]


def _robot(argv):
    return bool({arg.split("=", 1)[0] for arg in argv} & {"--robot", "-r"})


def _coloured(argv):
    """Whether the output is coloured, as EasyBuild with rich (FAKE_EB_RICH=1) colours it.

    Rich colours a pipe too once FORCE_COLOR is set and not empty, unless
    TERM is dumb or unknown, and EasyBuild uses rich unless its output style,
    from --output-style or else EASYBUILD_OUTPUT_STYLE, is basic or no_color.
    """
    if os.environ.get("FAKE_EB_RICH") != "1" or not os.environ.get("FORCE_COLOR"):
        return False
    if os.environ.get("TERM") in ("dumb", "unknown"):
        return False
    style = _option(argv, "--output-style") or os.environ.get("EASYBUILD_OUTPUT_STYLE") or "auto"
    return style in ("auto", "rich")


def _colour(line):
    """Style brackets bold and numbers bold cyan, as rich's highlighter does."""

    def style(match):
        code = "1;36" if match.group().isdigit() else "1"
        return f"\x1b[{code}m{match.group()}\x1b[0m"

    return re.sub(r"[\[\]()]|\d+", style, line)


def _print_wrapped(lines, argv):
    width = int(os.environ.get("FAKE_EB_WRAP") or 0)
    coloured = _coloured(argv)
    for line in lines:
        pieces = wrap(line, width) if width else [line]
        print("\n".join(_colour(piece) if coloured else piece for piece in pieces))


def _dry_run(argv):
    """Print the module list as EasyBuild 5.4.2 does for eb --dry-run.

    The listed easyconfigs are [R] with --rebuild, [F] with --force and [x]
    otherwise. With --robot, the dependencies come before them:
    FAKE_EB_DEPS names installed ones, as EESSI's are, marked [x];
    FAKE_EB_UNBUILT names ones marked [ ] that the build leaves alone, as the
    build dependencies of an installed toolchain are; FAKE_EB_MISSING names
    ones marked [ ] that the build installs. FAKE_EB_WRAP wraps every line
    at that many columns, as rich does when stdout is not a terminal, and
    FAKE_EB_RICH=1 colours the lines when rich would.
    """
    names = {arg.split("=", 1)[0] for arg in argv}
    status = "F" if names & {"--force", "-f"} else "R" if "--rebuild" in names else "x"
    robot = _robot(argv)
    lines = ["Dry run: printing build status of easyconfigs" + (" and dependencies" if robot else "")]
    if robot:
        lines += [f" * [x] {rel.replace('/', '-')}.eb (module: {rel})" for rel in _listed("FAKE_EB_DEPS")]
        unbuilt = _listed("FAKE_EB_UNBUILT") + _listed("FAKE_EB_MISSING")
        lines += [f" * [ ] {rel.replace('/', '-')}.eb (module: {rel})" for rel in unbuilt]
    for rel in (os.environ.get("FAKE_EB_RELS") or _rel()).split(","):
        lines.append(f" * [{status}] {rel.replace('/', '-')}.eb (module: {rel})")
    _print_wrapped(lines, argv)


def _extended_dry_run(argv):
    """Go through the easyconfigs to build as eb --extended-dry-run does.

    With --robot, the dependencies FAKE_EB_MISSING come first, then the
    listed easyconfigs. FAKE_EB_XFAIL is the exit status of a resolution
    that fails, and FAKE_EB_WRAP and FAKE_EB_RICH wrap and colour the lines
    as for the dry run. As EasyBuild 5.4.2 does in this mode, each install
    lock is left in .locks under the software tree unless --ignore-locks
    takes none.
    """
    failed = os.environ.get("FAKE_EB_XFAIL")
    if failed:
        print("ERROR: Missing dependencies: dep/9 (no easyconfig file or existing module found)", file=sys.stderr)
        return int(failed)
    rels = (_listed("FAKE_EB_MISSING") if _robot(argv) else []) + (os.environ.get("FAKE_EB_RELS") or _rel()).split(",")
    lines = []
    for rel in rels:
        if "--ignore-locks" not in argv:
            locks = os.path.join(os.environ["EASYBUILD_INSTALLPATH_SOFTWARE"], ".locks")
            os.makedirs(os.path.join(locks, f"_tmp_eb-fake___ROOT___{rel.replace('/', '_')}.lock"), exist_ok=True)
        lines += [
            f"== processing EasyBuild easyconfig {rel.replace('/', '-')}.eb",
            f"== building and installing {rel}...",
            "== COMPLETED: Installation ended successfully (took 0 secs)",
        ]
    lines.append(f"== Build succeeded for {len(rels)} out of {len(rels)} (total: 0 secs)")
    _print_wrapped(lines, argv)
    return 0


def main(argv):
    _record(argv)
    # FAKE_EB_IDS: a file to which each run adds the uid and gid it runs as.
    ids = os.environ.get("FAKE_EB_IDS")
    if ids:
        with open(ids, "a", encoding="utf-8") as handle:
            handle.write(f"{os.getuid()} {os.getgid()}\n")
    # FAKE_EB_MODULEPATH: a file to which each run adds the MODULEPATH it
    # gets, or - to print it.
    modulepath = os.environ.get("FAKE_EB_MODULEPATH")
    if modulepath == "-":
        print(f"MODULEPATH={os.environ.get('MODULEPATH', '')}", flush=True)
    elif modulepath:
        with open(modulepath, "a", encoding="utf-8") as handle:
            handle.write(os.environ.get("MODULEPATH", "") + "\n")
    # FAKE_EB_STYLE: a file to which each run adds the EASYBUILD_OUTPUT_STYLE
    # it gets, or - for none.
    style = os.environ.get("FAKE_EB_STYLE")
    if style:
        with open(style, "a", encoding="utf-8") as handle:
            handle.write(os.environ.get("EASYBUILD_OUTPUT_STYLE", "-") + "\n")
    # FAKE_EB_VERSION: answer eb --version as that EasyBuild release does.
    version = os.environ.get("FAKE_EB_VERSION")
    if version and "--version" in argv:
        print(f"This is EasyBuild {version} (framework: {version}, easyblocks: {version}) on host fake.")
        return 0
    if "--extended-dry-run" in argv:
        return _extended_dry_run(argv)
    if "--dry-run" in argv:
        _dry_run(argv)
        return 0
    if os.environ.get("FAKE_EB_FAIL") == "1":
        print("fake eb forced failure", file=sys.stderr)
        return 3
    if "--bwrap" in argv:
        stage = _option(argv, "--bwrap-installpath")
        if not stage:
            print("missing --bwrap-installpath", file=sys.stderr)
            return 2
        live_software = os.environ["EASYBUILD_INSTALLPATH_SOFTWARE"]
        rel = _rel()
        software = os.path.join(stage, "software")
        modules = os.path.join(stage, "modules")
        _write_tree(software, modules, os.path.join(live_software, rel))
        # Each module the dry run lists gets a mount point, as EasyBuild
        # 5.4.2's prepare_bwrap makes one: its live installation directory,
        # created if missing, with the stage directory bound over it.
        mounts = sorted([rel, *(_listed("FAKE_EB_UNBUILT") + _listed("FAKE_EB_MISSING") if _robot(argv) else [])])
        binds = []
        for mod in mounts:
            os.makedirs(os.path.join(live_software, mod), exist_ok=True)
            os.makedirs(os.path.join(software, mod), exist_ok=True)
            binds += ["--bind", os.path.join(software, mod), os.path.join(live_software, mod)]
        keys = {
            "bwrap_cmd": ["bwrap", "--dev-bind", "/", "/", *binds],
            "bwrap_installpath": stage,
            "installpath_software": live_software,
            "installpath_modules": os.environ.get("EASYBUILD_INSTALLPATH_MODULES", ""),
            "modules_to_install": mounts,
        }
        if os.environ.get("FAKE_EB_OVERLAY") == "1":
            keys["bwrap_cmd"] = ["bwrap", "--overlay", "upper", "work", "dest"]
        if os.environ.get("FAKE_EB_KEYS") != "legacy":
            keys["bwrap_installpath_software"] = software
            keys["bwrap_installpath_modules"] = modules
        _write(os.path.join(stage, "bwrap_info.json"), json.dumps(keys, indent=2, sort_keys=True) + "\n")
        return 0
    software = _option(argv, "--installpath-software")
    modules = _option(argv, "--installpath-modules")
    if not software or not modules:
        print("missing installpath", file=sys.stderr)
        return 2
    # FAKE_EB_RELS: a comma-separated list of modules to write instead of one.
    rels = (os.environ.get("FAKE_EB_RELS") or _rel()).split(",")
    for rel in rels:
        _write_tree(software, modules, os.path.join(software, rel), rel)
    # FAKE_EB_LEDGER_EDIT: a ledger configuration this build changes, to
    # show that the policy was frozen before the build started.
    edit = os.environ.get("FAKE_EB_LEDGER_EDIT")
    if edit:
        with open(edit, encoding="utf-8") as handle:
            policy = json.load(handle)
        policy["actor"] = "different-actor"
        with open(edit, "w", encoding="utf-8") as handle:
            json.dump(policy, handle)
    # FAKE_EB_SEAL=1: leave each installation and the module tree read-only,
    # as an easyconfig that seals its install does.
    # FAKE_EB_SEAL=modules: only the module tree.
    seal = os.environ.get("FAKE_EB_SEAL")
    if seal in ("1", "modules"):
        for top in ([os.path.join(software, rel) for rel in rels] if seal == "1" else []) + [modules]:
            _seal(top)
    return 0


def _seal(top):
    for directory, dirs, files in os.walk(top):
        for name in files:
            path = os.path.join(directory, name)
            if not os.path.islink(path):
                os.chmod(path, 0o444)
        for name in dirs:
            path = os.path.join(directory, name)
            if not os.path.islink(path):
                os.chmod(path, 0o555)
    os.chmod(top, 0o555)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
