# Radeon 860M (Krackan Point) on macOS Tahoe: patches

Patches that brought the **Radeon 860M** (PCI `1002:1114`, GC 11.5.2) of a Lenovo Yoga 7 14AKP10 to a working Metal desktop on **macOS Tahoe 26.7.3**, on top of [m7hta/krackan-radeon-macos](https://github.com/m7hta/krackan-radeon-macos). That project and the work it builds on (StrixArc, nullarc, NullMoth, Cobalt64, Mesa) did the hard part. This repository only holds the differences.

> **Simulation only for the new changes.** Patches 0004–0007, mesa-0003 and the runtime tool have no hardware validation. See [HP OMEN and Yoga results, tests and limits](SIMULATION.md) for [issue #1](https://github.com/cyberpika17/krackan-860m-macos-patches/issues/1). Keep a working installation intact.
>
> **Original version tested on one laptop.** It can end in a black screen or a Mac that does not start. Keep a tested OpenCore USB stick and a backup. No warranty.

## Result on the laptop, December 2026
- WindowServer and apps ran on the 860M through Metal, including Safari's GPU process.
- H.264 and HEVC decoding on the video engine worked. AMD CPPC power management was switched on by the start-up job.
- **Known problems:** a garbled strip when the screen turns off; no external display; no sleep. On December 25 the start-up job wrongly took an ordinary restart for a crash and switched graphics off.
- **macOS 27: not supported.** The Metal plug-in refuses it. Work on that has started, nothing is proven.

## Patches
Use `git apply` in a clean source tree. Against krackan-radeon-macos commit `f6bb14f`, in this order:
1. `0001-krackan-860m.patch`: Yoga's measured `GB_ADDR_CONFIG` set in the profile (0x142), Krackan's own firmware names in the scripts, device id 1114.
2. `0002-panel-only-when-armed.patch`: the display driver takes the panel only if the NVRAM variable `phxfb-boot` was set, for one-boot arming. Persistent injection defeats fallback.
3. `0003-video-engine.patch`: allows the VCN 4.0.5 tool on Krackan.

Simulation-only follow-ups, in order:

4. `0004-krackan-panel.patch` removes the competing Strix framebuffer match on 1114 and checks one-shot removal.
5. `0005-krackan-layout.patch` samples the powered GPU at queue handoff. Pair with `mesa-0003`.
6. `0006-accelerator-lifetime.patch` holds display objects until the last asynchronous copy callback and reduces diagnostic overhead.
7. `0007-batch-panel-rows.patch` batches contiguous CPU copies on the existing SSE path.

`mesa-0001` adds the 860M to the RADV Darwin device table, `mesa-0002` enables its video engine. They go on top of Mesa `f5cb8ee032adabef599ae892ec4e42d796b84da9` plus [Cobalt64](https://github.com/Almosst-DEV/Cobalt64) `d1f7bad` patches 0001–0009 and krackan-radeon-macos `userspace/mesa-patches` 0001–0011. Upstream 0012 does not apply to this Mesa revision. Follow with `mesa-0003-krackan-layout.patch` for the simulated pair.

`start-up-job/yoga-gpu-boot.sh` (v7) is the job that ran on the laptop, here as a reference. Its folders and safety checks are made for this one machine. `untested-v8.diff` is meant to cure the false alarm above and was only rehearsed with fake tools.

## Licences
- `0002`, the PhxAccel portion of `0004`, `0006`, `0007` and the start-up job derive from PhxAccel: **PolyForm Noncommercial 1.0.0, noncommercial use only**.
- `0001`, `0003`, the StrixAMDFB portion of `0004` and `0005` retain the upstream MIT or GPL-2.0-only terms. Mesa patches, test harnesses and runtime helper are MIT. Tests that compile upstream source remain subject to that source’s licence.

```
Required Notice: Copyright (c) 2026 NullMoth Systems (https://nullmothsystems.com)
```
Full texts are in `LICENSES/`. No Apple files, firmware or binaries are included. Not made by or affiliated with Apple, AMD, Lenovo or the projects named above.
