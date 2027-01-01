#!/usr/bin/env python3
"""Simulation only. Check a linked PhxGPU tree or prepare a new offline copy."""
# SPDX-License-Identifier: MIT
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

GPU = Path("System/Library/CoreServices/CoreTypes.bundle/Contents/Library/PhxGPU")
LINKS = Path("Library/GPUBundles")
PLUGIN = Path("NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver")
RADV = Path("nvmtl/libvulkan_radeon.dylib")
CONVERTER = Path("nvmtl/libvcnvt.dylib")
ICD = Path("nvmtl/radeon_icd.json")
ITEMS = ("NVMTLDriver.bundle", "nvmtl")
# Staging never writes below these, even through a linked parent directory.
FORBIDDEN = tuple(Path(p) for p in ("/Library", "/System", "/usr", "/bin", "/sbin", "/private/var/db"))


def regular_file(path):
    if path.is_symlink() or not path.is_file() or not path.stat().st_size:
        raise ValueError(f"missing, linked or empty file: {path}")


def codesign(*args):
    subprocess.run(["/usr/bin/codesign", *args], check=True, timeout=30)


def check(root):
    """Verify the linked layout used by the two reports. No writes."""
    gpu = root / GPU
    links = root / LINKS
    for item in ITEMS:
        link = links / item
        target = gpu / item
        if (not link.is_symlink() or not target.is_dir() or target.is_symlink()
                or link.resolve(strict=True) != target.resolve(strict=True)):
            raise ValueError(f"expected {link} -> {target}")
    for name in (PLUGIN, CONVERTER, RADV, ICD):
        regular_file(gpu / name)
    with (gpu / ICD).open() as f:
        if json.load(f)["ICD"]["library_path"] != str(Path("/") / LINKS / RADV):
            raise ValueError("unexpected ICD library_path")
    codesign("--verify", "--strict", str(links / RADV))


def no_links(folder):
    """Refuse a tree that contains any link, whatever it points to."""
    for base, dirs, files in os.walk(folder, followlinks=False, onerror=raise_error):
        for name in dirs + files:
            if (Path(base) / name).is_symlink():
                raise ValueError(f"refusing link inside the input: {Path(base) / name}")


def raise_error(error):
    raise error


def stage(source, rebuilt, output, forbidden=FORBIDDEN):
    """Never modify the input, an existing destination or the live system tree."""
    if os.geteuid() == 0:
        raise ValueError("stage as a regular user")
    source = source.resolve(strict=True)
    output = output.absolute()
    if output.exists() or output.is_symlink():
        raise ValueError("use a new output directory")
    # Follow links in the parent first. Every later write uses the resolved path.
    output = output.parent.resolve(strict=True) / output.name
    if output.exists() or output.is_symlink():
        raise ValueError("use a new output directory")
    if output == Path(output.anchor):
        raise ValueError("refusing the root directory as output")
    for literal in forbidden:
        for root in (Path(literal), Path(literal).resolve()):
            if output == root or root in output.parents:
                raise ValueError(f"refusing output inside {root}")
    if source == output or source in output.parents:
        raise ValueError("output must be outside the input tree")
    no_links(source)
    regular_file(rebuilt)
    for name in (PLUGIN, CONVERTER, ICD):
        regular_file(source / name)
    for item in ITEMS:
        folder = source / item
        if not folder.is_dir() or folder.is_symlink():
            raise ValueError(f"expected a real directory: {folder}")
    # The replacement is the only file signed here. Never sign through a link.
    if (source / RADV).is_symlink():
        raise ValueError("refusing linked source RADV")
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        root = Path(temp) / "stage"
        gpu = root / GPU
        links = root / LINKS
        links.mkdir(parents=True)
        for item in ITEMS:
            shutil.copytree(source / item, gpu / item)
            (links / item).symlink_to(os.path.relpath(gpu / item, links))
        dest = gpu / RADV
        if dest.is_symlink():
            raise ValueError("refusing linked staged RADV")
        if dest.exists():
            dest.unlink()
        shutil.copyfile(rebuilt, dest)
        dest.chmod(0o755)
        codesign("--force", "--sign", "-", str(dest))
        check(root)
        # Reserve the destination only after the checks succeed.
        output.mkdir()
        root.rename(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    commands = parser.add_subparsers(required=True, dest="action")
    commands.add_parser("check").add_argument("root", type=Path)
    prepare = commands.add_parser("stage")
    for name in ("source", "rebuilt", "output"):
        prepare.add_argument(name, type=Path)
    args = parser.parse_args()
    try:
        if args.action == "check":
            check(args.root)
        else:
            stage(args.source, args.rebuilt, args.output)
    except (OSError, ValueError, KeyError, TypeError, RuntimeError, subprocess.SubprocessError) as exc:
        print(f"STOP: {exc}", file=sys.stderr)
        return 1
    print("Linked runtime and RADV signature checked. No installation or GPU test.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
