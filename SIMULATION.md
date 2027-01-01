# Radeon 860M desktop checks • simulation only

[Issue #1](https://github.com/cyberpika17/krackan-860m-macos-patches/issues/1)
describes an HP OMEN 17 with PCI 1002:1114 on Tahoe 26.7.1. The reporter
[got a working desktop](https://github.com/cyberpika17/krackan-860m-macos-patches/issues/1#issuecomment-8278070866)
using their own build. The Yoga 7 previously ran on Tahoe 26.7.3. Neither machine
has tested these new patches. No installer, firmware, EFI or signed binaries are supplied.

## What the report changed

| Symptom | What to distinguish | Simulation change |
|---|---|---|
| CoreDisplay assertion before Metal loads | StrixAMDFB 1.9.0 matches 1114 at score 70000, ahead of PhxAMDFB at 60000. The reporter's older Strix driver did not match 1114. | 0004 leaves the 1114 framebuffer match to PhxAMDFB. Keeps the Strix and Phoenix entries. This tests matching priority, not Apple's assertion. |
| Apps have Metal but WindowServer stays on firmware | Apps-only operation can succeed without accelerated desktop presentation. The reporter confirmed the existing WindowServer allow rule. | Keep the allow-list and boot-off switches. Missing arming or a key still present after removal declines panel takeover. The result of the sync request is logged and decides nothing. |
| No usable plug-in after cleanup | Both links must reach the expected files in the linked PhxGPU layout. A newly built RADV must pass code-signature verification. | The offline staging tool recreates the links, signs a copy and verifies through the link before publishing the staging directory. |
| Vulkan finds zero devices | The report first gave 0x142, later 0x242 from RADV. At the pinned upstream revision, QueryInfo returns the chip profile, which originally hardcodes 0x242. The trace alone cannot establish the physical HP register. | 0005 and mesa-0003 use the sample from the powered GPU. The simulated handshake and the register read used for tiling agree on both layouts. |

**Do not persistently inject `phxfb-boot` through OpenCore.** A loader that
re-adds the key every boot can defeat even successful removal. The HP report
includes a boot loop. An absent key deliberately leaves the firmware picture.
A successful sync request cannot guarantee persistence across power cycles.
Keep a tested recovery path. Avoid changing a working setup for these tests.

## Source builds

Use the pinned revisions and order in the [README](README.md). The driver base
is `f6bb14f42caaf62bbd1cb5f87ef147b71684e4a4`. Apply the numbered driver
patches only to that tree and the `mesa-*` patches only to the prepared Mesa
tree. The unrelated upstream 0012 targets a different disk-cache layout. Leave
the pinned source's privilege checks intact.

For this build mesa-0003 defaults to `krackan1`. Omit any Meson
`-DACD_DEFAULT_CANNED` override, including inherited `strix1` flags, and
use a clean build directory. This avoids the quoting failure in the report.
The reported video build used `-Dvideo-codecs=all`. VCN advertisement still
requires a ring handed off to PhxBringup.

* On Krackan, queue adoption samples register 0x263e after bring-up. Each
  sample is two consecutive reads. Differing reads, invalid, unknown or
  changing values refuse adoption. QueryInfo publishes the sample
  using flag bit 4 in this paired build, without changing the structure size.
* Mesa accepts the original Yoga 0x142 profile for compatibility. It requires
  the new sample flag for 0x242. A legacy 0x242 profile fails unless
  `RADV_DARWIN_ALLOW_ADDRCFG=1` is set. Mesa then accepts the unsampled value
  and prints one warning. Test both components together. The override
  cannot force unknown layouts.
  The change does not infer new CU counts or other device properties.
* 0006 keeps the pipe and framebuffer alive across a delayed SDMA callback,
  caps repeated allocation refusal logs, releases a matching dictionary and
  counts incoming frame formats. A permanently stuck worker can hold its
  batch until recovery. This change does not reset a hung GPU.
* 0007 uses up to eight rows per SSE call for aligned, equal, whole-cache-line
  strides. At 1920×1200 with a 7680-byte stride this reduces 1200 register
  save/restore sequences to 150. Conversion, fallback, copy size and the final
  store fence are unchanged. Memory bandwidth can still dominate. No on-device
  speed gain is claimed. Neither patch turns GPU copying on.

## Check or stage the linked runtime

On macOS, `python3 tools/runtime.py check /` is read-only. It checks the
linked layout only. A direct-file installation uses a different layout.
Use only trusted, locally built inputs. Ad-hoc signing does not establish
provenance or prove that a sandboxed process can load the files.

For an offline rehearsal as an ordinary user, give the tool an unpacked
PhxGPU directory, a rebuilt library and a **new** output path.

```sh
python3 tools/runtime.py stage ./PhxGPU ./libvulkan_radeon.dylib ./offline
python3 tools/runtime.py check ./offline
```

The input must contain `NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver`,
`nvmtl/libvcnvt.dylib` and `nvmtl/radeon_icd.json` pointing to
`/Library/GPUBundles/nvmtl/libvulkan_radeon.dylib`. Staging copies the two
directories under `System/Library/CoreServices/CoreTypes.bundle/Contents/Library/PhxGPU`
inside the output, then links them from its `Library/GPUBundles`. Staging
refuses an input that contains any link. It resolves the output's parent
first and refuses, writing nothing, an output inside `/Library`, `/System`,
`/usr`, `/bin`, `/sbin` or `/private/var/db`. Do not
copy the staging tree onto a Mac. It is only a layout and signing test.

## Reproduce the simulation

Use x86-64 Linux with SSE4.1, Git, Python 3, a C11 compiler and a C++17
compiler with pthreads. Run from this repository. The two upstream checkouts
must contain the pinned commits. Their working files are ignored.

```sh
python3 -B -m unittest discover -s tests -v
python3 -Bu tests/simulate.py ../krackan-radeon-macos ../Cobalt64
SANITIZE=1 python3 -Bu tests/simulate.py ../krackan-radeon-macos ../Cobalt64
```

The runner reads Git objects into a temporary tree and applies the patches.
It compiles the changed functions with stand-ins for IOKit, the GPU and the
kernel transport. It checks before/after PCI matches, arming failures, both
layout values, invalid and differing samples, the override, VCN gating, delayed callbacks and pixel output.
The Python tests use real temporary links and a simulated signer.

By default the runner reconstructs the Darwin sources from the upstream
patches and tests the handshake and readback functions with a small device
fixture. Set `MESA` to an absolute path to a prepared, patched Mesa tree to
compile the full Darwin DRM translation unit and real device table instead.
This exercises the actual AMDGPU register query through a simulated transport.

These tests do not boot macOS, run WindowServer, reproduce CoreDisplay itself,
render through Metal, verify real signatures or establish crash-free operation.

## Independent review, 2027-01-01

Four fixes followed the review. None has run on hardware.

1. 0004: arming depends on the key being set and then removed. The result of the sync request is only logged. The log lines `phxfb-boot consumed` and `not armed (nvram phxfb-boot is not set)` keep the wording of 0002. New information goes in one additional line.
2. mesa-0003: `RADV_DARWIN_ALLOW_ADDRCFG=1` again admits an unsampled 0x242 or 0x142 for `krackan1`, with one warning on stderr. Without it, 0x142 is accepted unsampled and 0x242 needs the sample flag. Unknown values are refused either way.
3. `tools/runtime.py stage`: resolves the output's parent, refuses system locations and refuses an input tree that contains any link. `check` stays read-only.
4. 0005: each sample reads register 0x263e twice. Differing reads refuse adoption before the comparison with the first accepted sample.

Facts to keep in mind:

* The Lenovo Yoga 7 needs none of 0004, 0005 or mesa-0003. Do not install 0004 on a machine whose start-up scripts search the driver's log lines unless the wording is unchanged. Install 0005 and mesa-0003 together, never the new kernel part alone.
* 0006 changes the thread on which the display pipe can be freed, possibly the SDMA worker. This is untested on hardware. Do not combine it with other teardown fixes for the same pipe.
* 0007 measured no difference beyond noise on a Linux server CPU at 1920×1200. No speed gain is claimed.
* The simulation compiles extracted functions only. No kernel source file is compiled whole, so edits outside the extracted snippets have never been compiled.
* The pinned driver base `f6bb14f` is no longer on the upstream main branch. It can still be fetched by its full id.
* The Yoga's value 0x142 was measured once at register 0x263e. The HP's physical register value is still unknown. 0x242 came from a RADV trace of a kernel that reports a constant.
