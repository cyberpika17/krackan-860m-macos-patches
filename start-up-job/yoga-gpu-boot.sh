#!/bin/bash
# yoga-gpu-boot.sh - startup job for the Radeon 860M (Lenovo Yoga 7 14AKP10). Installed as
# /Users/Shared/gpu/yoga-gpu-boot.sh and run once per boot by launchd as root (local.yoga-gpu).
#
# What it does, unattended:
#   1. brings the GPU up with the sequence proven by hand in gpu-step1/2/3 (PSP ring, LOAD_TOC,
#      SETUP_TMR, 17 firmware pieces, AUTOLOAD_RLC, EnableGfxImu, GART, MES, compute + gfx queues
#      handed to the kext), checking every answer
#   2. hands the GPU to PhxAccel (mesboot claim) and waits for the accelerator
#   3. if PhxAMDFB took the panel this boot (it only does when `nvram phxfb-boot` was set): arms the
#      accelerator for WindowServer, writes the allow-list (WindowServer, plus the test tool or all
#      apps, see allow-mode), releases the display hold and watches WindowServer; on success it arms
#      the next boot too
#      otherwise: the desktop stays on the firmware framebuffer and apps on the allow-list get Metal
#
# Switches (files in /Users/Shared/gpu): off = do nothing; mode = "apps" or "full";
#   allow-mode = "probe" (Metal for the test tool only) or "all" (Metal for every app);
#   confirmed = the user has seen a good desktop on the GPU (gpu-status.sh writes it): only then
#   does this job arm PhxAMDFB for the following boot by itself.
# v4: with mode full + confirmed, a start that is not on PhxAMDFB (the one after a stick start) does
#   nothing to the GPU and only arms the next start: restart once more and the GPU desktop is back.
# v5 (2026-12-22): GPU idle fix. If phxboot-lnxcp exists ("db agg cpstart"), mesboot also makes the settings Linux
#   makes at bring-up, so that the command processor can go idle. While lnxcp-trial exists too, that is on trial: if
#   such a start fails or does not finish, only the switch is dropped (renamed to phxboot-lnxcp.failed) and the v4
#   configuration carries on; one good start ends the trial. If the GPU still reports busy after bring-up and gov-ok
#   exists (heat-fix.sh saw the clock governor work), the governor is switched on instead.
# v6 (2026-12-22): CPU power management (AMD CPPC through PhxBringup), only if the file cppc-on exists. Runs after the
#   GPU part is finished and saved. The chip picks its own speeds (mhz -1, epp 128); a 4 s load test follows, and if the
#   big cores are below 2000 MHz full speed is requested instead (mhz 0). If a start dies in this step (cppc-pending is
#   still there at the next one), cppc-on is renamed to cppc-on.failed and the step is skipped from then on.
# v7 (2026-12-23): video engine (VCN 4.0.5), only if the file vcn-on exists; the very last step. Uses its own tool and
#   firmware in $G/vcn, not the ones above. Not announced to macOS as VP9 decoder or as encoder (neither is installed).
#   If a start dies in this step or within 20 s after it (vcn-pending is still there at the next one), or the engine
#   does not start, vcn-on is renamed to vcn-on.failed: videos are then decoded by the CPU, as before.
# Safety: a marker (pending) is written before anything is sent and removed at the end; if it is
#   still there at the next boot, the job switches itself off. A failure with PhxAMDFB on the panel
#   disarms it and restarts the Mac once (after a 5 minute wait, see fail()), which comes back on the
#   firmware framebuffer.
#   Safe mode: does nothing. session = kern.bootsessionuuid of the start in which the job last ran.
#   A phxfb-boot variable that is still set once a display driver has the panel is deleted.
# Derived from scripts/phxboot.sh of m7hta/krackan-radeon-macos (PolyForm Noncommercial).

G="${YOGA_GPU_HOME:-/Users/Shared/gpu}"
export STRIXARC_HOME="$G" HOME=/Users/Shared LC_ALL=C
export PATH=/usr/sbin:/sbin:/usr/bin:/bin
P="$G/bin/phxctl"; M="$G/bin/mesboot"; FWPLAN="$G/bin/fwplan"; FW="$G/fw"
ALLOW="${YOGA_GPU_ALLOW:-/Library/GPUBundles/nvmtl-allow.txt}"
DIAG="${YOGA_GPU_DIAG:-/Library/Logs/DiagnosticReports}"
OFF="$G/off"; PENDING="$G/pending"
LNX="$G/phxboot-lnxcp"; TRIAL="$G/lnxcp-trial"
on_trial() { [ -e "$TRIAL" ] && [ -e "$LNX" ]; }
drop_trial() { mv -f "$LNX" "$LNX.failed"; rm -f "$TRIAL"; sync; say "GPU idle fix dropped: $1"; }
GC=gc_11_5_2; SDMA=sdma_6_1_2.bin; TOC=psp_14_0_4_toc.bin
PSP_RING=0x3000000; FWBUF=0x4000000
mkdir -p "$G/logs" 2>/dev/null
[ "${YOGA_GPU_STDOUT:-0}" = 1 ] || exec >> "$G/logs/boot.log" 2>&1
renice -n -20 $$ >/dev/null 2>&1 || true
T0=$SECONDS
say() { echo "$(date '+%T') +$((SECONDS - T0))s  $*"; }
BOOT_SEC="$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/.*sec = \([0-9]*\),.*/\1/p')"
BLOG="$G/logs/bringup-$BOOT_SEC.log"
sysctl -n kern.bootsessionuuid > "$G/session" 2>/dev/null
echo
echo "== $(date '+%F %T') yoga-gpu-boot  boot $BOOT_SEC  args: $(sysctl -n kern.bootargs 2>/dev/null)"
kmsg() { dmesg 2>/dev/null | grep -E 'PhxFB|NMXAccel|PhxBringup|PhxAGDC|StrixFB' | tail -600 > "$G/logs/dmesg-$BOOT_SEC.txt"; }
result() { printf '%s %s %s\n' "$BOOT_SEC" "$1" "$2" > "$G/last-result"; say "RESULT $1: $2"; kmsg; }
arm_next() {   # arm_next <log text>: only once the user has confirmed a good desktop on the GPU
  [ "$MODE" = full ] && [ -e "$G/confirmed" ] || return 0
  nvram phxfb-boot=1 && nvram IONVRAM-FORCESYNCNOW-PROPERTY=phxfb-boot && say "$1"
}
release_fb() { sysctl -w debug.phxfb_hold=0 >/dev/null 2>&1; }
wait_fb() {   # wait_fb <tenths>: until a display driver (firmware framebuffer or PhxAMDFB) has the panel
  local n=0; while [ "$n" -lt "$1" ]; do ioreg -rc IOFramebuffer -d0 2>/dev/null | grep -q 'class ' && return 0; sleep 0.1; n=$((n + 1)); done; return 1
}
disarm_leftover() {   # PhxAMDFB removes phxfb-boot itself when it takes the panel; this is the second line of defence
  nvram phxfb-boot >/dev/null 2>&1 || return 0
  say "note: phxfb-boot was still set after the display driver had started: deleting it"
  nvram -d phxfb-boot 2>/dev/null; nvram phxfb-boot >/dev/null 2>&1 && say "WARNING: phxfb-boot could not be deleted"
}
quiet_exit() { wait_fb 300; sleep 1; release_fb; disarm_leftover; exit 0; }
fb_on() { ioreg -rc PhxAMDFB -d0 2>/dev/null | grep -q PhxAMDFB; }
kprop() { ioreg -rc PhxBringup -d1 | sed -n "s/.*\"$1\" = \([0-9][0-9a-fA-Fx]*\).*/\1/p" | head -1; }
hex() { printf '0x%x' "$1"; }
le32() { od -A n -t u4 -j "$2" -N 4 "$1" | tr -d ' '; }
accepted() { printf '%s\n' "$1" | grep -qF 'kr 0x00000000  status 0x00000000'; }
val() { local v; v="$(printf '%s\n' "$1" | sed -n "s/^$(printf '0x%05x' $(($2))): \(0x[0-9a-f]*\)\$/\1/p" | head -1)"; printf '%s' "${v:-0}"; }

DENY="mediaanalysisd photoanalysisd intelligenceplatformd duetexpertd suggestd corespotlightd WallpaperVideoExtension WallpaperAgent ScreenTimeWidgetExtension efilogin-helper ScreenSaverEngine"
allow_probe() { printf '# yoga-gpu-boot: Metal for the test tool only\nmetalprobe\n' > "$ALLOW"; }
allow_all() {   # allow_all <header note> [extra rule]
  { printf '# yoga-gpu-boot: Metal for every app%s\n' "$1"
    for d in $DENY; do printf -- '-%s\n' "$d"; done
    printf -- '-Installer Progress\n-loginwindow\n*\n'
    [ -z "${2:-}" ] || printf '%s\n' "$2"; } > "$ALLOW"
}

# ---- reasons to do nothing
if [ "$(sysctl -n kern.safeboot 2>/dev/null)" = 1 ]; then say "safe mode: nothing to do"; release_fb; disarm_leftover; exit 0; fi
if [ -e "$OFF" ]; then say "switched off ($OFF exists): nothing to do"; quiet_exit; fi
if [ -e "$PENDING" ] && on_trial; then
  drop_trial "the trial start (boot $(cat "$PENDING" 2>/dev/null)) did not finish; going on without it"
  rm -f "$PENDING"
fi
if [ -e "$PENDING" ]; then
  say "the previous attempt (boot $(cat "$PENDING" 2>/dev/null)) did not finish: switching this job off and disarming PhxAMDFB"
  date > "$OFF"; rm -f "$PENDING" "$G/confirmed"; nvram -d phxfb-boot 2>/dev/null; echo apps > "$G/mode"; allow_probe; sync
  result FAIL "previous attempt did not finish; job switched off"
  quiet_exit
fi
[ -x "$P" ] && [ -x "$M" ] && [ -x "$FWPLAN" ] && [ -d "$FW" ] || { say "tools or firmware missing under $G"; quiet_exit; }

i=0; while [ "$i" -lt 600 ]; do ioreg -rc PhxBringup -d1 2>/dev/null | grep -q '"phx-build"' && break; sleep 0.1; i=$((i + 1)); done
if ! ioreg -rc PhxBringup -d1 2>/dev/null | grep -q '"phx-build"'; then say "PhxBringup is not loaded: nothing to do"; quiet_exit; fi
CHIP="$(ioreg -rc PhxBringup -d1 | sed -n 's/.*"phx-chip" = "\(.*\)".*/\1/p' | head -1)"
if [ "$CHIP" != krackan ]; then say "chip '$CHIP' is not the 860M: nothing to do"; quiet_exit; fi
wait_fb 900; sleep 1   # PhxAMDFB is in the registry while it is still starting; give it a second to decide
FBON=0; fb_on && FBON=1
disarm_leftover
MODE="$(cat "$G/mode" 2>/dev/null)"; [ "$MODE" = full ] || MODE=apps
AMODE="$(cat "$G/allow-mode" 2>/dev/null)"; [ "$AMODE" = all ] || AMODE=probe
say "PhxBringup build $(kprop phx-build), PhxAMDFB on the panel: $FBON, mode $MODE, allow-mode $AMODE"

# ---- v4: a start that is NOT on the GPU driver although desktop-on-GPU is the confirmed mode. That is the
# first start after one from the USB stick (the stick start uses up the arming) or after a failed one.
# Bringing the GPU up here the "apps" way and restarting afterwards ended in a start that hangs before
# OpenCore (12-12 20:20, seven minutes after the arming; same pattern as 14:42, 16:27, 17:15). A start in
# which PhxBringup was never called has always restarted cleanly, also right after the arming variable
# was written. So this start is left alone completely and only the next one is armed.
if [ "$FBON" = 0 ] && [ "$MODE" = full ] && [ -e "$G/confirmed" ]; then
  allow_probe
  arm_next "plain start, GPU not touched: PhxAMDFB armed for the next boot"
  result OK "plain: not on the GPU driver in this start, GPU left alone, next start armed"
  release_fb
  say "done"
  exit 0
fi
allow_probe
printf '%s\n' "$BOOT_SEC" > "$PENDING"; sync

fail() {   # fail <what>
  say "FAILED: $1"
  if on_trial; then
    drop_trial "$1"; rm -f "$PENDING"   # mode and confirmed stay: the next start is plain and arms the one after it
  else
    date > "$OFF"; rm -f "$PENDING" "$G/confirmed"; echo apps > "$G/mode"
  fi
  allow_probe
  nvram -d phxfb-boot 2>/dev/null
  result FAIL "$1"
  if [ "$FBON" = 1 ]; then
    sysctl -w debug.phxagdc=0 >/dev/null 2>&1
    # Three times on this machine a restart that followed a firmware-variable write within a minute, with this
    # GPU helper active, ended in a start that hangs before OpenCore (14:42, 16:27, 17:15). PhxAMDFB removed
    # phxfb-boot seconds ago, so wait before restarting.
    W="${YOGA_GPU_FAIL_WAIT:-300}"
    say "PhxAMDFB is on the panel: restarting once, in $W seconds, to come back on the firmware framebuffer"
    sync
    sleep "$W"
    say "restarting now"
    sync
    ${YOGA_GPU_REBOOT:-shutdown -r now}
    exit 1
  fi
  sync; release_fb; exit 1
}

# ---- 1. bring-up (output of every command goes to $BLOG)
bringup() {
  local R V O n
  : > "$BLOG"
  O="$("$P" regs 0xee7e 0x21a0 2>&1)"; echo "$O" >> "$BLOG"
  [ $(( $(val "$O" 0xee7e) & 0x80000000 )) -eq 0 ] || { BWHY="the graphics core is already up at the start of this boot"; return 1; }
  R="$("$P" psp status 2>&1)"; echo "$R" >> "$BLOG"
  [ "$(printf '%s\n' "$R" | sed -n 's/.*ring MC \(0x[0-9a-fA-F]*\).*/\1/p')" = "0x0" ] || { BWHY="a PSP ring is already open"; return 1; }
  FB_MC="$(kprop phx-fb-mc-base)"; FB_SIZE="$(kprop phx-fb-size)"; FB_PHYS="$(kprop phx-fb-phys)"; KOFF="$(kprop phx-vram-tmr-off)"
  echo "fb mc $FB_MC size $FB_SIZE phys $FB_PHYS kext tmr off $KOFF" >> "$BLOG"
  [ -n "$FB_MC" ] && [ -n "$FB_SIZE" ] && [ -n "$FB_PHYS" ] && [ "$FB_SIZE" -ge $((0x40000000)) ] || { BWHY="no usable video-memory layout from the kext"; return 1; }
  TMR_OFF=$((FB_SIZE - 0x20000000))
  [ -n "$KOFF" ] && [ "$KOFF" -eq "$TMR_OFF" ] || { BWHY="the kext's protected-region position ($KOFF) is not the expected one ($TMR_OFF)"; return 1; }
  TOC_SIZE="$(le32 "$FW/$TOC" 20)"; TOC_OFF="$(le32 "$FW/$TOC" 24)"
  [ "${TOC_SIZE:-0}" -gt 0 ] && [ "$TOC_SIZE" -le 65536 ] && [ "${TOC_OFF:-0}" -ge 32 ] && [ "$TOC_OFF" -le 4096 ] || { BWHY="the TOC file header does not look right"; return 1; }
  PLAN="$("$FWPLAN" "$FW" "$GC" "$SDMA" 2>> "$BLOG")" || { BWHY="fwplan could not read the firmware files"; return 1; }
  echo "$PLAN" >> "$BLOG"
  lookup_slot() {
    case "$1" in
      2) echo 0x000000 0x100000 ;;  1) echo 0x100000 0x100000 ;;  4) echo 0x200000 0x100000 ;;
      8) echo 0x300000 0x80000 ;;   71) echo 0x380000 0x40000 ;;  72) echo 0x3C0000 0x40000 ;;
      33) echo 0x400000 0x40000 ;;  34) echo 0x440000 0x40000 ;;  81) echo 0x480000 0x40000 ;;
      82) echo 0x4C0000 0x40000 ;;  68) echo 0x500000 0x100000 ;; 69) echo 0x600000 0x100000 ;;
      20) echo 0x700000 0x20000 ;;  21) echo 0x720000 0xE0000 ;;  26) echo 0x800000 0x40000 ;;
      48) echo 0x840000 0x40000 ;;  25) echo 0x880000 0x80000 ;;
      *) return 1 ;;
    esac
  }
  n=0
  while read -r fw_file fw_off fw_size fw_type; do
    case "$fw_file" in \#*|"") continue ;; esac
    pair="$(lookup_slot "$fw_type")" || { BWHY="no slot for firmware type $fw_type"; return 1; }
    [ "$fw_size" -gt 0 ] && [ "$fw_size" -le "$((${pair#* }))" ] || { BWHY="$fw_file type $fw_type does not fit its slot"; return 1; }
    n=$((n + 1))
  done <<< "$PLAN"
  [ "$n" -eq 17 ] || { BWHY="the load plan has $n pieces, not 17"; return 1; }

  R="$("$P" psp create "$PSP_RING" 2>&1)"; echo "$R" >> "$BLOG"
  printf '%s\n' "$R" | grep -qF 'kr 0x00000000' || { BWHY="the PSP did not accept the command ring"; return 1; }
  V="$(printf '%s\n' "$R" | sed -n 's/.*ring MC \(0x[0-9a-fA-F]*\).*/\1/p')"
  [ -n "$V" ] && [ "$V" != "0x0" ] || { BWHY="the PSP ring was not established"; return 1; }
  R="$("$P" stage "$FW/$TOC" "$TOC_OFF" "$TOC_SIZE" 0x0 2>&1)"; echo "$R" >> "$BLOG"
  printf '%s\n' "$R" | grep -qF ":+$TOC_SIZE] @fwbuf+0x0" || { BWHY="could not stage the TOC"; return 1; }
  TOC_MC=$((FB_MC + FWBUF))
  R="$("$P" raw 0x20 "$(hex $((TOC_MC & 0xFFFFFFFF)))" "$(hex $((TOC_MC >> 32)))" "$(hex "$TOC_SIZE")" 0 0 0 2>&1)"; echo "$R" >> "$BLOG"
  accepted "$R" || { BWHY="LOAD_TOC was refused"; return 1; }
  V="$("$P" vram "$(hex $((PSP_RING + 0x4000 + 864)))" 8 2>&1)"; echo "$V" >> "$BLOG"
  TMR_SIZE="$(printf '%s\n' "$V" | awk '/^vram\+/{print "0x"$6; exit}')"
  case "$TMR_SIZE" in 0x[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) BWHY="could not read the protected-region size"; return 1 ;; esac
  [ $((TMR_SIZE)) -ge $((0x100000)) ] && [ $((TMR_SIZE)) -le $((0x10000000)) ] || { BWHY="implausible protected-region size $TMR_SIZE"; return 1; }
  TMR_SIZE=$(( (TMR_SIZE + 0xFFFFF) & ~0xFFFFF ))
  [ $((TMR_OFF + TMR_SIZE)) -le $((FB_SIZE - 0x1000000)) ] && [ "$TMR_OFF" -ge $((0x08000000)) ] || { BWHY="the protected region does not fit video memory"; return 1; }
  TMR_MC=$((FB_MC + TMR_OFF)); TMR_PA=$((FB_PHYS + TMR_OFF))
  R="$("$P" raw 0x5 "$(hex $((TMR_MC & 0xFFFFFFFF)))" "$(hex $((TMR_MC >> 32)))" "$(hex "$TMR_SIZE")" 0x2 \
        "$(hex $((TMR_PA & 0xFFFFFFFF)))" "$(hex $((TMR_PA >> 32)))" 2>&1)"; echo "$R" >> "$BLOG"
  accepted "$R" || { BWHY="SETUP_TMR was refused"; return 1; }
  printf '%s %s %s %s\n' "$TMR_MC" "$TMR_SIZE" "$TMR_OFF" "$TMR_PA" > "$G/tmr.txt"
  n=0
  while read -r fw_file fw_off fw_size fw_type; do
    case "$fw_file" in \#*|"") continue ;; esac
    pair="$(lookup_slot "$fw_type")"
    R="$("$P" loadfw "$FW/$fw_file" "$fw_off" "$fw_size" "$fw_type" "${pair%% *}" 2>&1 < /dev/null)"; echo "$R" >> "$BLOG"
    printf '%s\n' "$R" | grep -qF ":+$fw_size] fwtype $fw_type " && accepted "$R" || { BWHY="LOAD_IP_FW was refused for $fw_file (type $fw_type) after $n of 17"; return 1; }
    n=$((n + 1))
  done <<< "$PLAN"
  say "firmware: ring, TOC, protected region $(hex "$TMR_SIZE"), $n pieces accepted"

  R="$("$P" autoload 2>&1)"; echo "$R" >> "$BLOG"
  accepted "$R" || { BWHY="AUTOLOAD_RLC was refused"; return 1; }
  "$P" smu 0x3 0 >> "$BLOG" 2>&1; "$P" smu 0x2 0 >> "$BLOG" 2>&1
  R="$("$P" smu 0x16 1 2>&1)"; echo "$R" >> "$BLOG"
  printf '%s\n' "$R" | grep -qF 'resp 0x01 (OK)' || say "note: unexpected answer to EnableGfxImu: $(printf '%s' "$R" | tail -1)"
  n=0; O=""
  while [ "$n" -lt 150 ]; do
    O="$("$P" regs 0xee7e 0x21a0 0x2004 0x263e 2>&1)"
    [ $(( $(val "$O" 0xee7e) & 0x80000000 )) -ne 0 ] && [ $(( $(val "$O" 0x21a0) )) -eq 0 ] && break
    n=$((n + 1)); sleep 0.1
  done
  echo "poll $n: $O" >> "$BLOG"
  [ "$n" -lt 150 ] || { BWHY="the graphics core did not report its firmware loaded (BOOTLOAD_STATUS $(val "$O" 0xee7e), CP_STAT $(val "$O" 0x21a0))"; return 1; }
  say "graphics core up: BOOTLOAD_STATUS $(val "$O" 0xee7e) GB_ADDR_CONFIG $(val "$O" 0x263e) after $n polls"

  "$P" wreg 0xDE0 1 >> "$BLOG" 2>&1; "$P" wreg 0xA802 0 >> "$BLOG" 2>&1; "$P" wreg 0xA803 0x01000000 >> "$BLOG" 2>&1
  R="$("$M" gart 2>&1)"; echo "$R" >> "$BLOG"
  printf '%s\n' "$R" | grep -q "cleared (verified)" && printf '%s\n' "$R" | grep -q "^gart: ack17=" || { BWHY="mesboot gart did not finish cleanly"; return 1; }
  "$M" mes >> "$BLOG" 2>&1
  R="$(env MESBOOT_MC=1 MESBOOT_CS=1 MESBOOT_GFX=1 ADOPT=1 ADOPT_GFX=1 "$M" kiqsched 2>&1)"; echo "$R" >> "$BLOG"
  [ "$(printf '%s\n' "$R" | grep -c '^mes .*-> TIMEOUT')" -eq 0 ] || { BWHY="a scheduler command timed out"; return 1; }
  printf '%s\n' "$R" | grep -q '^compute: scratch0=0xdeadbeef.*testbuf=0xfeedf00d' || { BWHY="the compute test did not pass"; return 1; }
  printf '%s\n' "$R" | grep -q '^gfx: scratch1=0xdeadbeef.*testbuf=0x6f7a6f7a' || { BWHY="the graphics test did not pass"; return 1; }
  [ "$(printf '%s\n' "$R" | grep -c 'adopt.*-> kr 0x0')" -eq 2 ] || { BWHY="the queues were not handed to the kext"; return 1; }
  say "scheduler up: $(printf '%s\n' "$R" | grep -c '^mes .*-> OK') commands answered, compute and graphics tests passed, both queues handed over"
  return 0
}
BWHY=""
bringup || fail "bring-up: $BWHY (see $BLOG)"
BRINGUP_SECS=$((SECONDS - T0))

# ---- 2. hand the GPU to PhxAccel
R="$("$M" claim 2>&1)"; echo "$R" >> "$BLOG"
printf '%s\n' "$R" | grep -q 'claim -> kr 0x0' || fail "mesboot claim was refused: $(printf '%s' "$R" | tail -1)"
sysctl -w debug.phxbos_flush=0 >/dev/null 2>&1
i=0; while [ "$i" -lt 200 ]; do ioreg -rc NMXAccel -d0 2>/dev/null | grep -q NMXAccel && break; sleep 0.1; i=$((i + 1)); done
ioreg -rc NMXAccel -d0 2>/dev/null | grep -q NMXAccel || fail "the accelerator (NMXAccel) did not start after the hand-over"
say "accelerator started"

setctl() {   # setctl <oid> <value>: one retry, as upstream
  sysctl -w "$1=$2" >/dev/null 2>&1 && return 0
  sleep 0.1; sysctl -w "$1=$2" >/dev/null 2>&1
}

if [ "$FBON" = 1 ]; then
  # ---- 3a. WindowServer on the GPU (the order is upstream's)
  i=0
  while [ "$i" -lt 50 ]; do
    sysctl -n debug.nvaccelfb >/dev/null 2>&1 && sysctl -n debug.nvaccel_iop >/dev/null 2>&1 && sysctl -n debug.nvaccel_iop_sse >/dev/null 2>&1 \
      && sysctl -n debug.nvaccel_iop_vsync >/dev/null 2>&1 && ! ioreg -rc NMXAccel -d0 | grep -q '"MetalPluginName"' && break
    sleep 0.1; i=$((i + 1))
  done
  [ "$i" -lt 50 ] || say "note: arming prerequisites not all seen after 5 s; going on"
  setctl debug.nvaccelfb 1 || fail "sysctl debug.nvaccelfb=1 failed"
  setctl debug.nvaccel_iop 1 || fail "sysctl debug.nvaccel_iop=1 failed"
  setctl debug.nvaccelfb 3 || fail "sysctl debug.nvaccelfb=3 failed"
  sysctl -w debug.phxagdc=1 >/dev/null 2>&1
  i=0; while [ "$i" -lt 100 ]; do [ "$(sysctl -n debug.phxagdc 2>/dev/null)" = 1 ] && break; sleep 0.02; i=$((i + 1)); done
  setctl debug.nvaccel_iop_sse 1 || fail "sysctl debug.nvaccel_iop_sse=1 failed"
  setctl debug.nvaccel_iop_vsync 1 || fail "sysctl debug.nvaccel_iop_vsync=1 failed"
  A="$(sysctl -n debug.nvaccelfb 2>/dev/null)"; B="$(sysctl -n debug.nvaccel_iop 2>/dev/null)"
  { [ "$A" = 1 ] || [ "$A" = 3 ]; } && [ "$B" = 1 ] || fail "arming did not read back (debug.nvaccelfb=$A, debug.nvaccel_iop=$B)"
  if [ "$AMODE" = all ]; then allow_all "; WindowServer composites on the GPU" '!WindowServer'
  else printf '# yoga-gpu-boot: WindowServer composites on the GPU; Metal for apps: the test tool only\nmetalprobe\n!WindowServer\n' > "$ALLOW"; fi
  ioreg -rc PhxAMDFB -d2 | grep -q IOFramebufferUserClient && fail "WindowServer opened the panel before arming (bring-up took $BRINGUP_SECS s)"
  WS0="$(ls "$DIAG" 2>/dev/null | grep -c '^WindowServer[-_]')"
  release_fb
  say "armed and released; agdc $(sysctl -n debug.phxagdc 2>/dev/null)"
  w=0
  while [ "$w" -lt "${YOGA_GPU_WATCH:-30}" ]; do
    sleep 5; w=$((w + 5))
    D=$(( $(ls "$DIAG" 2>/dev/null | grep -c '^WindowServer[-_]') - WS0 ))
    [ "$D" -ge 3 ] && fail "WindowServer crashed $D times on the GPU"
  done
  pgrep -qx WindowServer || fail "no WindowServer after the watch"
  FR="$(sysctl -n debug.nvaccel_iop_ok 2>/dev/null)"; case "$FR" in ''|*[!0-9]*) FR=0 ;; esac
  say "WindowServer pid $(pgrep -x WindowServer | head -1), frames on the panel $FR"
  [ "$FR" -gt 0 ] || fail "WindowServer presented 0 frames on the panel"
  arm_next "PhxAMDFB armed for the next boot"
  result OK "full: WindowServer on the GPU, $FR frames after the watch, allow-list $AMODE, bring-up $BRINGUP_SECS s"
else
  # ---- 3b. apps mode: the desktop stays on the firmware framebuffer
  release_fb
  if [ "$AMODE" = all ]; then allow_all " (WindowServer stays on the firmware framebuffer)"; else allow_probe; fi
  arm_next "mode is full and confirmed: PhxAMDFB armed for the next boot"
  result OK "apps: GPU up and handed to PhxAccel, allow-list $AMODE, bring-up $BRINGUP_SECS s"
fi
if [ -e "$TRIAL" ]; then rm -f "$TRIAL"; say "GPU idle fix: trial start passed"; fi
rm -f "$PENDING"; sync

# ---- v5: did the command processor go idle after bring-up? (GRBM_STATUS bit 31, read by mesboot 200 ms after its test)
GRBM="$(sed -n 's/^gfx: lnxcp .* 200 ms later grbm=\(0x[0-9a-f]*\) .*/\1/p' "$BLOG" | tail -1)"
if [ -z "$GRBM" ]; then say "GPU idle check: no reading"
elif [ $((GRBM & 0x80000000)) -eq 0 ]; then say "GPU idle check: idle (GRBM_STATUS $GRBM)"
else
  say "GPU idle check: STILL BUSY (GRBM_STATUS $GRBM)"
  if [ -e "$G/gov-ok" ]; then
    sysctl -w debug.phxgfx_gov=1 >/dev/null 2>&1 && say "clock governor switched on instead" || say "clock governor could not be switched on"
  fi
fi

# ---- v6: CPU power management
cppc_mhz() {   # median MHz of the loaded big cores (highest perf >= 170)
  local n i end tab; n="$(sysctl -n hw.activecpu 2>/dev/null)"; case "$n" in ''|*[!0-9]*|0) n=16 ;; esac
  end=$((SECONDS + 4))
  for ((i = 0; i < n; i++)); do ( while [ $SECONDS -lt $end ]; do :; done ) & done
  sleep 1; sysctl -n debug.phxcppc >/dev/null 2>&1; sleep 1.5; tab="$(sysctl -n debug.phxcppc 2>/dev/null)"; wait
  printf '%s\n' "$tab" | perl -ne 'push @b, $2 if /^c\d+ .* hi=(\d+) .* mhz=(\d+) .* c0=([\d.]+)%/ && $1 >= 170 && $3 >= 50; END { @b = sort { $a <=> $b } @b; print @b ? $b[$#b / 2] : 0 }'
}
if [ -e "$G/cppc-pending" ]; then
  mv -f "$G/cppc-on" "$G/cppc-on.failed" 2>/dev/null; rm -f "$G/cppc-pending"
  say "CPU power management: the last start did not get through this step; switched off"
elif [ -e "$G/cppc-on" ]; then
  date > "$G/cppc-pending"; sync
  if sysctl -w debug.phxcppc_mhz=-1 >/dev/null 2>&1 && sysctl -w debug.phxcppc_epp=128 >/dev/null 2>&1 && sysctl -w debug.phxcppc_enable=1 >/dev/null 2>&1; then
    sleep 1; MHZ="$(cppc_mhz)"
    if [ "${MHZ:-0}" -ge 2000 ]; then say "CPU power management: on (big cores $MHZ MHz under load)"
    else
      sysctl -w debug.phxcppc_mhz=0 >/dev/null 2>&1; sleep 1; M2="$(cppc_mhz)"
      say "CPU power management: only $MHZ MHz under load, asked for full speed instead: $M2 MHz"
      if [ "${M2:-0}" -lt 2000 ]; then mv -f "$G/cppc-on" "$G/cppc-on.failed"; say "CPU power management: still slow; switched off from the next start"; fi
    fi
  else say "CPU power management: the driver refused the settings"; fi
  rm -f "$G/cppc-pending"; sync
fi

# ---- v7: video engine
video_engine() {   # 0 = running and handed to the driver; VWHY says what went wrong
  local t="$G/vcn/mesboot" f="$G/vcn/vcn_4_0_5.bin" l="$G/logs/vcn-$BOOT_SEC.log" rc
  [ -x "$t" ] && [ -f "$f" ] || { VWHY="its files are missing"; return 1; }
  kprop phx-vcn | grep -qx 1 && return 0
  sysctl -w debug.phxvcn_gvax=0 >/dev/null 2>&1 && sysctl -w debug.phxvcn_gva_enc=0 >/dev/null 2>&1 || { VWHY="the driver refused the settings"; return 1; }
  "$t" vcn up "$f" > "$l" 2>&1; rc=$?
  if [ "$rc" -ne 0 ]; then
    VWHY="it did not start (code $rc)"; [ "$rc" -le 2 ] || "$t" vcn down >> "$l" 2>&1   # up to 2 it was never powered
    return 1
  fi
  "$t" vcn ringtest 3 >> "$l" 2>&1 || { VWHY="it does not take commands"; "$t" vcn down >> "$l" 2>&1; return 1; }
  "$t" vcn adopt "$f" >> "$l" 2>&1 || { VWHY="the driver did not accept it"; "$t" vcn down >> "$l" 2>&1; return 1; }
  kprop phx-vcn | grep -qx 1 || { VWHY="the driver does not show it"; return 1; }
}
if [ -e "$G/vcn-pending" ]; then
  mv -f "$G/vcn-on" "$G/vcn-on.failed" 2>/dev/null; rm -f "$G/vcn-pending"; sync
  say "video engine: the last start did not get through this step; switched off"
elif [ -e "$G/vcn-on" ]; then
  trap 'rm -f "$G/vcn-pending"; sync; exit 0' TERM   # an ordinary shutdown during the wait is not a failure
  date > "$G/vcn-pending"; sync; VWHY=""
  if video_engine; then say "video engine: on"; sleep 20 & wait $!
  else mv -f "$G/vcn-on" "$G/vcn-on.failed"; say "video engine: $VWHY; switched off from now on"; fi
  rm -f "$G/vcn-pending"; sync; trap - TERM
fi
say "done"

# ---- 4. with WindowServer on the GPU: restart if it hangs (as upstream); three in an hour disarm it
[ "$FBON" = 1 ] && [ "${YOGA_GPU_NO_HANGWATCH:-0}" != 1 ] || exit 0
BASE="$(ls "$DIAG" 2>/dev/null | grep -c '^WindowServer-.*\.ips$')"; FIRST=0
while :; do
  sleep 15
  CUR="$(ls "$DIAG" 2>/dev/null | grep -c '^WindowServer-.*\.ips$')"
  [ "$CUR" -gt "$BASE" ] || continue
  NOW="$(date +%s)"; [ "$FIRST" = 0 ] && FIRST="$NOW"
  if [ $((CUR - BASE)) -ge 2 ]; then
    say "WindowServer reported $((CUR - BASE)) hangs or crashes on the GPU: restarting"
    echo "$NOW" >> "$G/hang-reboots"
    if [ "$(awk -v c=$((NOW - 3600)) '$1 > c' "$G/hang-reboots" | wc -l)" -ge 3 ]; then
      say "3 such restarts within an hour: back to the firmware framebuffer"
      echo apps > "$G/mode"; rm -f "$G/confirmed"; nvram -d phxfb-boot 2>/dev/null
    fi
    kmsg
    sync; ${YOGA_GPU_REBOOT:-shutdown -r now}; exit 0
  fi
  [ $((NOW - FIRST)) -gt 300 ] && { BASE="$CUR"; FIRST=0; }
done
