# Radeon 860M (Krackan Point) on macOS Tahoe: patches

Patches that brought the **Radeon 860M** (PCI `1002:1114`, GC 11.5.2) of a Lenovo Yoga 7 14AKP10 to a working Metal desktop on **macOS Tahoe 26.7.3**, on top of [m7hta/krackan-radeon-macos](https://github.com/m7hta/krackan-radeon-macos). That project and the work it builds on (StrixArc, nullarc, NullMoth, Cobalt64, Mesa) did the hard part. This repository only holds the differences.

> **Experimental, tested on one laptop.** It can end in a black screen or a Mac that does not start. Keep a tested OpenCore USB stick and a backup. No warranty.

## Result on the laptop, December 2026
- WindowServer and apps ran on the 860M through Metal, including Safari's GPU process.
- H.264 and HEVC decoding on the video engine worked. AMD CPPC power management was switched on by the start-up job.
- **Known problems:** a garbled strip when the screen turns off; no external display; no sleep. On December 25 the start-up job wrongly took an ordinary restart for a crash and switched graphics off.
- **macOS 27: not supported.** The Metal plug-in refuses it. Work on that has started, nothing is proven.

## Patches
Against krackan-radeon-macos commit `f6bb14f`, in this order:
1. `0001-krackan-860m.patch`: `GB_ADDR_CONFIG` read from the real chip (0x142), Krackan's own firmware names in the scripts, device id 1114.
2. `0002-panel-only-when-armed.patch`: the display driver takes the panel only if the NVRAM variable `phxfb-boot` was set, so a failed start falls back to the firmware picture.
3. `0003-video-engine.patch`: allows the VCN 4.0.5 tool on Krackan.

`mesa-0001` adds the 860M to the RADV Darwin device table, `mesa-0002` enables its video engine. They go on top of Mesa `f5cb8ee032adabef599ae892ec4e42d796b84da9` plus that project's `userspace/mesa-patches`.

`start-up-job/yoga-gpu-boot.sh` (v7) is the job that ran on the laptop, here as a reference. Its folders and safety checks are made for this one machine. `untested-v8.diff` is meant to cure the false alarm above and was only rehearsed with fake tools.

## Licences
- `0002` changes `PhxAccel`, and the start-up job derives from the same work: **PolyForm Noncommercial 1.0.0, noncommercial use only**.
- `0001` and `0003`: MIT or GPL-2.0-only, as upstream. Mesa patches: MIT.

```
Required Notice: Copyright (c) 2026 NullMoth Systems (https://nullmothsystems.com)
```
Full texts are in `LICENSES/`. No Apple files, firmware or binaries are included. Not made by or affiliated with Apple, AMD, Lenovo or the projects named above.
