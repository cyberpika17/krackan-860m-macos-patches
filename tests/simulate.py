#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Build the changed functions from pinned upstream sources in a temporary tree."""
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
PATCHES = HERE.parent / "patches"
KR = "f6bb14f42caaf62bbd1cb5f87ef147b71684e4a4"
CB = "d1f7bad8408a0a2c016b067c477422975a59de44"


def extract(repo, sha, directory, dest):
    # Read only the pinned objects. Ignore local edits and build outputs.
    git = ["git", "-C", repo, "show", sha + ":" + directory]
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(subprocess.check_output(git))


def port(repo, sha, directory, root, count):
    paths = subprocess.check_output(
        ["git", "-C", repo, "ls-tree", "--name-only", sha + ":" + directory], text=True
    ).splitlines()
    for n in range(1, count + 1):
        name, = [p for p in paths if p.startswith(f"{n:04}-") and p.endswith(".patch")]
        f = root / name
        extract(repo, sha, directory + "/" + name, f)
        apply(root, f, darwin=True)


def apply(root, patch, darwin=False):
    cmd = ["git", "apply", "--whitespace=nowarn"]
    if darwin:
        cmd.extend(["--include=src/amd/common/darwin/*", "--include=include/darwin/*"])
    subprocess.run([*cmd, patch], cwd=root, check=True)


def function(text, start):
    begin = text.index(start)
    return text[begin:text.index("\n}", begin)+2] + "\n"


def lines(text, *prefixes):
    return "".join(next(s for s in text.splitlines(True) if s.startswith(p)) for p in prefixes)


def candidates(root, device):
    matches = []
    for kext in ("PhxAccel", "StrixAMDFB"):
        plist = root / "kernel" / kext / "Info.plist"
        for p in plistlib.loads(plist.read_bytes())["IOKitPersonalities"].values():
            if p.get("IOMatchCategory") == "IOFramebuffer" and device in [
                    int(s, 16) for s in p["IOPCIPrimaryMatch"].split()]:
                matches.append((p["IOProbeScore"], p["IOClass"]))
    return sorted(matches, reverse=True)


def prepare(root, krackan, cobalt):
    sources = {"kernel/PhxAccel/Info.plist"}
    patches = sorted(PATCHES.glob("0*.patch"))
    for patch in patches:
        sources.update(s[6:] for s in patch.read_text().splitlines() if s.startswith("--- a/"))
    for src in sources:
        extract(krackan, KR, src, root / src)
        if src.startswith("scripts/"):
            (root / src).chmod(0o755)
    others = [0x19001002, 0x150e1002]
    old = [candidates(root, dev) for dev in others]
    assert candidates(root, 0x11141002) == [(70000, "StrixAMDFB"), (60000, "PhxAMDFB")]
    for patch in patches:
        apply(root, patch)
    assert candidates(root, 0x11141002) == [(60000, "PhxAMDFB")]
    assert old == [candidates(root, dev) for dev in others]
    print("PASS PCI match before and after, Phoenix and Strix preserved")
    port(cobalt, CB, "mesa-patches", root, 9)
    port(krackan, KR, "userspace/mesa-patches", root, 11)
    for patch in sorted(PATCHES.glob("mesa-*.patch")):
        apply(root, patch, darwin=True)


def build(root):
    fb = (root / "kernel/PhxAccel/accel/phxfb.cpp").read_text()
    assert fb.index('PE_parse_boot_argn("-phxfboff"') < fb.index("if (!consumeOptionalBootArming())")
    # Wording that start-up scripts search for.
    assert 'PFBLOG("not armed (nvram phxfb-boot is not set): leaving the firmware framebuffer");' in fb
    (root / "panel.inc").write_text(function(fb, "static bool consumeOptionalBootArming()"))
    k = (root / "kernel/PhxBringup/PhxBringup.cpp").read_text()
    (root / "fields.inc").write_text(lines(k, "    uint32_t krackanGb", "    uint32_t sampledGb"))
    (root / "sample.inc").write_text(function(k, "bool PhxBringup::sampleKrackanGbLocked()"))
    adopt = function(k, "IOReturn PhxBringup::adoptQueue(")
    assert adopt.index("IOLockLock(gpuLock)") < adopt.index("if (!sampleKrackanGbLocked())") < adopt.index("GpuQueue &q")
    query = function(k, "IOReturn IOAccelPhxNativeClient::doQueryInfo(")
    (root / "query.inc").write_text(query[query.index("    if (owner->chipProfile()"):query.index("    inf.ring_size_dw")])

    darwin = root / "src/amd/common/darwin"
    abi = (darwin / "ac_darwin_kext.h").read_text()
    (root / "abi.inc").write_text(lines(abi, "#define ACD_GB_ADDR_CONFIG_REG") +
                                  function(abi, "struct acd_hello {").rstrip() + ";\n")
    d = (darwin / "ac_darwin_drm.c").read_text()
    assert "info->read_mmr_reg.instance, out, dev->core->krackan_gb)" in d
    assert "acd_native_handshake(c->kext, canned, c)" in d
    assert "g_core && g_core->profile != dev->canned" in d
    (root / "radv.inc").write_text(lines(d, "#define ACD_DEFAULT_CANNED") + "".join(
        function(d, sig) for sig in ("uint32_t\nacd_canned_gb_addr_config(",
        "uint32_t\nacd_canned_gc_version(", "static bool\nenv_is_1(", "static int\nacd_native_handshake(",
        "static void\ninfo_read_mmr_reg(", "static bool\nacd_vcn(")))
    flags = ["-Wall", "-Wextra", "-Werror", "-I.", "-Iinclude/darwin"]
    if os.environ.get("SANITIZE") == "1":
        flags += ["-fsanitize=address,undefined", "-fno-sanitize-recover=all", "-fno-omit-frame-pointer"]
    link = ["radv.o"]
    if os.environ.get("MESA"):
        mesa = Path(os.environ["MESA"]).resolve()
        for path in ("src/amd/common/darwin/ac_darwin_drm.c", "include/darwin/navi48_native_abi.h"):
            if (mesa / path).read_bytes() != (root / path).read_bytes():
                sys.exit(f"patched Mesa differs from the source under test: {path}")
        headers = ["-I" + str(mesa / subdir) for subdir in
                   ("include/darwin", "include", "src", "src/amd", "src/amd/common",
                    "src/amd/common/darwin", "src/gallium/include", "src/util")]
        config = ["-DHAVE_" + flag for flag in
                  ("STRUCT_TIMESPEC", "PTHREAD", "TIMESPEC_GET", "ENDIAN_H", "__BUILTIN_BSWAP32",
                   "__BUILTIN_BSWAP64", "__BUILTIN_BSWAP16", "FUNC_ATTRIBUTE_PACKED", "FUNC_ATTRIBUTE_CONST",
                   "FUNC_ATTRIBUTE_PURE", "FUNC_ATTRIBUTE_UNUSED", "AMDGPU_DRM", "DARWIN")]
        subprocess.run(["cc", "-std=gnu11", "-O2", "-DFULL_MESA", "-ffunction-sections", "-fdata-sections",
                        *headers, *config, *[f for f in flags if f.startswith("-f")],
                        "-c", HERE / "radv.c", mesa / "src/amd/common/amdgpu_devices.c"], cwd=root, check=True)
        link.extend(["amdgpu_devices.o", "-Wl,--gc-sections"])
        print("Testing the full Darwin DRM source and Mesa device table")
    else:
        subprocess.run(["cc", "-std=c11", *flags, "-c", HERE / "radv.c"], cwd=root, check=True)
    subprocess.run(["c++", "-std=c++17", *flags, HERE / "kernel.cpp", *link, "-o", "sim"], cwd=root, check=True)
    accel = (root / "kernel/PhxAccel/accel/nvrm-accel.cpp").read_text()
    (root / "rowsse.inc").write_text(function(accel, "static void nvIopRowSSE("))
    (root / "copy.inc").write_text(lines(accel, "    const bool wide = ", "    const bool sse = ") +
        accel[accel.index("    const bool batchRows = "):accel.index('   // the frame is in DRAM')])
    (root / "samples.inc").write_text(accel[accel.index("    const bool logSamples = "):
                                                 accel.index("    if (!varied) OSAddAtomic64")])
    subprocess.run(["c++", "-std=c++17", *flags, "-msse4.1", "-O2",
                    HERE / "rows.cpp", "-o", "rows"], cwd=root, check=True)
    subprocess.run([root / "rows"], cwd=root, check=True, timeout=30)
    start = accel.index("struct NVSdmaAsync {")
    end = accel.index("static bool nvAccelIopFlip(", start)
    (root / "async.inc").write_text(accel[start:end])
    subprocess.run(["c++", "-std=c++17", *flags, "-pthread", "-Wno-unused-function",
                    HERE / "worker.cpp", "-o", "worker"], cwd=root, check=True)
    subprocess.run([root / "worker"], cwd=root, check=True, timeout=15)
    # Run both with and without the override. It admits an unsampled 0x242 with a
    # warning. Unknown layouts must still fail.
    for value in ("0", "1"):
        result = subprocess.run([root / "sim"], cwd=root, stderr=subprocess.PIPE, text=True,
                                env=dict(os.environ, RADV_DARWIN_ALLOW_ADDRCFG=value, RADV_DARWIN_CANNED=""), timeout=15)
        if result.returncode:
            sys.exit(result.stderr or f"sim exited {result.returncode}")
        assert ("was not sampled by the kernel" in result.stderr) == (value == "1"), result.stderr
        print("PASS RADV_DARWIN_ALLOW_ADDRCFG=" + value + ": unknown layouts rejected, unsampled 0x242 " +
              ("accepted with a warning" if value == "1" else "rejected"))


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 3:
        sys.exit("usage: python3 tests/simulate.py <krackan-radeon-macos> <Cobalt64>")
    with tempfile.TemporaryDirectory() as tmp:
        prepare(Path(tmp), *sys.argv[1:])
        build(Path(tmp))
