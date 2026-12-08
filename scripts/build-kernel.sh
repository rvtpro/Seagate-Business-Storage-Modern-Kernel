#!/usr/bin/env bash
# Cross-build a Linux 6.1.x kernel for the Seagate Business Storage NAS family.
#
# Usage: build-kernel.sh
#
# One universal image serves all three Business Storage chassis (1/2/4-Bay): the
# model is detected at runtime (patch 0004) from the kernel command line
# "whitney_model=1bay|2bay|4bay", else the u-boot "model_name" env, else a
# hardcoded 2-Bay fallback. There is no per-model build flag and no per-model
# Kconfig.
#
# Starting point is bertofurth's Seagate Central kernel, with the configuration
# adjusted for our board. The important deltas, and why:
#
#   CIRRUS_DUAL_MTD_ENV=n   our board has ONE 64 KB u-boot env at 0x30000, not two
#                           32 KB blocks -> fixes "env_read: No good env found" and
#                           the random MAC address
#   PCI=y + XHCI            the two rear USB 3.0 sockets hang off an ASMedia ASM1042
#                           xHCI controller on PCIe0. Without PCI they are dead, which
#                           is why plugging a stick produced nothing in dmesg
#   IP_PNP + ROOT_NFS       allows plain root=/dev/nfs, no initramfs needed
#   EFI_PARTITION           GPT-partitioned USB drives
#
# The build runs natively on the host with the arm-linux-gnueabi cross toolchain.
# No container is used: this machine already has the toolchain and all build
# dependencies installed, so there is nothing to apt-install and no proxy/TLS
# plumbing to worry about.
#
# Output (<ver> = 6.1.194-whitney, <date> = build date YYMMDD, e.g. 260115):
#         out/uImage-<ver>-<date>
#         out/modules-<ver>-<date>.tar.gz
#         out/linux-modules-<ver>_<date>_armel.deb
#         out/config-<ver>-<date>.txt
# The date is today's by default; override with BUILD_DATE=YYMMDD.
set -euo pipefail

# --- arguments --------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            sed -n '2,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: $1 (this build takes no options)" >&2; exit 2 ;;
    esac
done

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
WORK="$ROOT/build/kernel"
OUT="$ROOT/out"
# Build date stamped into every published artifact name (YYMMDD).
BUILD_DATE="${BUILD_DATE:-$(date +%y%m%d)}"
case "$BUILD_DATE" in [0-9][0-9][0-9][0-9][0-9][0-9]) ;; *) echo "BUILD_DATE must be YYMMDD, got: $BUILD_DATE" >&2; exit 2 ;; esac

# Our Business Storage deltas, applied after the upstream 0001-SC base patch and
# after new-files are copied in. Numbered from 0002 so they sort after 0001-SC.
BSPATCHES="$ROOT/patches-business-storage"
# The upstream base patch and the config files, all shipped in the fork root.
# 0001-SC-linux-6.1.194.patch is the upstream 0001-SC-linux-6.1.28.patch re-based
# onto vanilla 6.1.194 (exact context, no fuzz/offset; its 64K-only mm/memory.c
# hunk is dropped because the loop it touched was rewritten upstream). The
# original 6.1.28 patch stays in the repo untouched for reference.
SCBASE_PATCH="$ROOT/0001-SC-linux-6.1.194.patch"

KVER="${KVER:-6.1.194}"
JOBS="${JOBS:-$(nproc)}"
PAGES="${PAGES:-4K}"          # 4K or 64K
CROSS="${CROSS_COMPILE:-arm-linux-gnueabi-}"
# Kernel local version suffix: this is "whitney" (the board codename), giving a
# release string like 6.1.194-whitney and matching artifact names. Overrides the
# upstream config's "-sc" (set below via set_opt, upstream files untouched).
LOCALVERSION="${LOCALVERSION:--whitney}"

SRC="$WORK/linux-$KVER"      # extracted + patched kernel tree. Patch diff paths
                             # may say linux-$KVER-new/, but patch -p1 strips the
                             # leading component, so the dir name does not matter.
OBJ="$WORK/obj"              # out-of-tree build output (KBUILD_OUTPUT)

mkdir -p "$WORK" "$OUT"

# --- helper: list the in-tree files a patch touches -------------------------
# Handles both header styles present in our patches:
#   "+++ b/path"                                   (git-style, 0001..0005)
#   "diff -ru linux-6.1.194/path linux-6.1.194-new/path"  (0007 tommy)
# Emits tree-relative paths with the leading component (a/, b/, linux-*/) stripped.
patch_targets() {
    awk '
        /^diff -ru / { print $4; next }        # tommy style: 4th field is the new file
        /^\+\+\+ /   { print $2 }              # git style:   +++ b/path
    ' "$1" | sed -E 's#^[^/]+/##' | sort -u
}

# --- preflight: fail early and clearly if a tool is missing -----------------
need() {
    command -v "$1" >/dev/null 2>&1 || {
        echo "ERROR: '$1' not found in PATH ($2)" >&2; exit 1; }
}
need "${CROSS}gcc"  "cross toolchain, e.g. apt install gcc-arm-linux-gnueabi"
need make           "build-essential"
need bc             "bc"
need bison          "bison"
need flex           "flex"
need patch          "patch"
need cpio           "cpio"
need xz             "xz-utils"
need mkimage        "u-boot-tools (also used by 'make uImage')"
# libssl-dev / libelf-dev are header-only; they surface as compile errors rather
# than missing binaries, so we do not probe for them here.

# --- host-side source acquisition -------------------------------------------
# This script runs from inside the fork, which already IS the Seagate Central
# kernel repo (0001-SC patch, new-files/, config-sc-*.txt), so there is nothing
# to clone. Only the vanilla kernel tarball is fetched, on the host (never in a
# container) because of a TLS-intercepting corporate proxy; keep the mirror
# fallback.
if [ ! -f "$WORK/linux-$KVER.tar.xz" ]; then
    echo "==> downloading linux-$KVER source"
    # cdn.kernel.org is blocked by some corporate DNS/web filters, so try mirrors
    ok=0
    for base in "https://cdn.kernel.org/pub/linux/kernel/v6.x" \
                "https://mirrors.edge.kernel.org/pub/linux/kernel/v6.x" \
                "https://www.kernel.org/pub/linux/kernel/v6.x"; do
        echo "    trying $base"
        if curl -fSL --progress-bar -o "$WORK/linux-$KVER.tar.xz.part" \
                "$base/linux-$KVER.tar.xz"; then
            mv "$WORK/linux-$KVER.tar.xz.part" "$WORK/linux-$KVER.tar.xz"
            ok=1
            break
        fi
    done
    rm -f "$WORK/linux-$KVER.tar.xz.part"
    [ "$ok" = 1 ] || { echo "could not download the kernel source" >&2; exit 1; }
fi

[ -f "$SCBASE_PATCH" ]              || { echo "missing $SCBASE_PATCH";           exit 1; }
[ -d "$ROOT/new-files" ]           || { echo "missing $ROOT/new-files";         exit 1; }
[ -f "$WORK/linux-$KVER.tar.xz" ]   || { echo "missing linux-$KVER.tar.xz";      exit 1; }
[ -f "$ROOT/config-sc-v6.1.69-basic.$PAGES.txt" ] || {
    echo "missing sc config for $PAGES pages"; exit 1; }

echo "==> building universal linux-$KVER$LOCALVERSION (pages=$PAGES, jobs=$JOBS, cross=$CROSS)"

# Reuse is only safe if the pristine snapshot covers every patch target that is
# not shipped by new-files. An older tree (or one from before a patch grew new
# targets) may have an incomplete snapshot; reusing it would half-revert a patch
# and break the apply. In that case force a clean re-extract.
if [ -d "$SRC" ]; then
    stale=0
    for p in "$BSPATCHES"/*.patch; do
        [ -f "$p" ] || continue
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            [ -e "$ROOT/new-files/$f" ] && continue       # restored via new-files
            [ -f "$SRC/$f" ] || continue                     # patch-created file, no snapshot needed
            [ -f "$WORK/pristine/$f" ] || { stale=1; break; }
        done < <(patch_targets "$p")
        [ "$stale" = 1 ] && break
    done
    if [ "$stale" = 1 ]; then
        echo "=== pristine snapshot incomplete, forcing clean re-extract"
        rm -rf "$SRC"
    fi
fi

# --- unpack + base patch (first run only) -----------------------------------
if [ ! -d "$SRC" ]; then
    echo "=== extracting linux-$KVER.tar.xz -> $(basename "$SRC")"
    tar -C "$WORK" -xf "$WORK/linux-$KVER.tar.xz"
    # tarball extracts to linux-$KVER, which is exactly $SRC now - no rename.

    echo "=== applying $(basename "$SCBASE_PATCH")"
    patch -d "$SRC" -p1 --fuzz=0 --no-backup-if-mismatch < "$SCBASE_PATCH"
    if find "$SRC" -name '*.rej' | grep -q .; then
        echo "PATCH REJECTS PRESENT:"; find "$SRC" -name '*.rej'; exit 1
    fi

    # Snapshot the "pristine base" for every file our own patches touch but
    # sc/new-files does not ship. This is the state right after 0001-SC and
    # before any of our patches, which is exactly what they expect to apply onto.
    # On later runs we restore from here instead of guessing, which was the source
    # of a half-applied patch and a silently stale uImage.
    #
    # The list is derived from the patches themselves, not hard-coded: the 0007
    # "tommy" patch alone touches 15 files (core.c, devices.c, pm.c, spi.c, ...),
    # and missing any one of them leaves it half-reverted on reuse and the apply
    # fails with "Reversed (or previously applied) patch detected".
    rm -rf "$WORK/pristine"
    for p in "$BSPATCHES"/*.patch; do
        [ -f "$p" ] || continue
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            # new-files are restored separately (cp -r below); only snapshot the
            # files not shipped there.
            [ -e "$ROOT/new-files/$f" ] && continue
            if [ -f "$SRC/$f" ]; then
                mkdir -p "$WORK/pristine/$(dirname "$f")"
                cp "$SRC/$f" "$WORK/pristine/$f"
            fi
            # A target that does not exist yet (a file the patch creates) needs
            # no snapshot: restoring "absent" means simply not creating it, and
            # the forward apply recreates it. We record such paths so the restore
            # step can delete any leftover from a previous run.
        done < <(patch_targets "$p")
    done
fi

# --- make patching idempotent -----------------------------------------------
# A reused tree still carries whatever the previous run's patches left behind, so
# every patch target has to be reset to its post-0001-SC pristine state before we
# re-apply. Two sources cover all targets:
#   - files shipped in sc/new-files (seagate.c, cns3xxx_eth.c, ...) - restored by
#     the cp -r below;
#   - every other patch target (pcie.c, core.c, pm.c, Kconfig, spi.c, ...) -
#     restored from the pristine snapshot taken right after 0001-SC.
# Leaving even one target patched is the mixed state that makes a forward apply
# fail with "Reversed (or previously applied) patch detected" (0007) or silently
# produce a stale uImage (an earlier 0005 half-apply). Resetting every target
# first means the patches always apply forward unconditionally.
# Clear any .rej/.orig left behind by a previous (failed) patch run. Otherwise a
# stale reject from an earlier attempt trips the "PATCH REJECTS PRESENT" guard
# below even though the current run applied cleanly.
find "$SRC" \( -name '*.rej' -o -name '*.orig' \) -delete

echo "=== restoring new-files over the tree"
cp -r "$ROOT"/new-files/* "$SRC/"

echo "=== restoring patch targets from pristine snapshot"
restored=0
for p in "$BSPATCHES"/*.patch; do
    [ -f "$p" ] || continue
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        [ -e "$ROOT/new-files/$f" ] && continue   # handled by cp -r above
        if [ -f "$WORK/pristine/$f" ]; then
            mkdir -p "$SRC/$(dirname "$f")"
            cp "$WORK/pristine/$f" "$SRC/$f"
            restored=$((restored + 1))
        else
            # No pristine copy => the patch creates this file from scratch.
            # Remove any leftover from a previous run so the forward apply does
            # not trip on an already-present target.
            rm -f "$SRC/$f"
        fi
    done < <(patch_targets "$p")
done
echo "  restored $restored file(s) from pristine"

# Apply our patches in numeric glob order (0002..0015). Only *.patch
# is globbed, so any *.patch-disabled file is intentionally skipped. The second
# Ethernet (0007) is always enabled; CONFIG_CNS3XXX_SECOND_ETH=y is set below and
# the 1-Bay demotes to one port at runtime.
#
# Patches are generated against the exact 6.1.194 tree (0001-SC-linux-6.1.194
# plus new-files plus all earlier patches), so they apply with --fuzz=0 and no
# offsets. Any mismatch (e.g. after bumping KVER) fails here and must be fixed
# by re-basing the patch, not by loosening the fuzz.
shopt -s nullglob
for p in "$BSPATCHES"/*.patch; do
    echo "=== applying $(basename "$p")"
    patch -d "$SRC" -p1 --forward --batch --fuzz=0 --no-backup-if-mismatch < "$p" || {
        echo "PATCH FAILED: $p"; exit 1; }
done
shopt -u nullglob
if find "$SRC" -name '*.rej' | grep -q .; then
    echo "PATCH REJECTS PRESENT:"; find "$SRC" -name '*.rej'; exit 1
fi

echo "=== availability of optional cns3xxx drivers in this tree ==="
for f in arch/arm/mach-cns3xxx/pcie.c drivers/mmc/host/sdhci-cns3xxx.c \
         drivers/i2c/busses/i2c-cns3xxx.c; do
    [ -f "$SRC/$f" ] && echo "  present: $f" || echo "  absent : $f"
done

# --- configure --------------------------------------------------------------
rm -rf "$OBJ"
mkdir -p "$OBJ"
cp "$ROOT/config-sc-v6.1.69-basic.$PAGES.txt" "$OBJ/.config"

export ARCH=arm
export CROSS_COMPILE="$CROSS"
export KBUILD_OUTPUT="$OBJ"
export LOADADDR=0x22000000

# Do not leak the builder's login and hostname into the published kernel. They
# end up in the "Linux version ..." banner (dmesg, /proc/version). Override with
# KBUILD_BUILD_USER / KBUILD_BUILD_HOST if you want something else.
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-builder}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-localhost}"
MAKE=(make -C "$SRC" O="$OBJ" ARCH=arm CROSS_COMPILE="$CROSS" LOADADDR=0x22000000)

# --- configuration deltas for the 2-Bay ------------------------------------
set_opt() { # set_opt CONFIG_FOO y|n|m|"value"
    key="$1"; val="$2"
    sed -i "/^$key=/d; /^# $key is not set$/d" "$OBJ/.config"
    if [ "$val" = "n" ]; then
        echo "# $key is not set" >> "$OBJ/.config"
    else
        echo "$key=$val" >> "$OBJ/.config"
    fi
}

# single u-boot env block -> correct MAC from flash
set_opt CONFIG_CIRRUS_DUAL_MTD_ENV n
# PCIe + xHCI -> the physical USB 3.0 ports
set_opt CONFIG_PCI y
set_opt CONFIG_PCI_DEBUG n
set_opt CONFIG_USB_XHCI_HCD y
set_opt CONFIG_USB_XHCI_PCI y
set_opt CONFIG_USB_XHCI_PLATFORM n
# USB mass storage path (mostly already enabled upstream of us)
set_opt CONFIG_SCSI y
set_opt CONFIG_BLK_DEV_SD y
set_opt CONFIG_USB_STORAGE y
set_opt CONFIG_USB_UAS y
# partition tables found on commodity USB sticks
set_opt CONFIG_PARTITION_ADVANCED y
set_opt CONFIG_MSDOS_PARTITION y
set_opt CONFIG_EFI_PARTITION y
# native NFS root, so an initramfs becomes optional
set_opt CONFIG_IP_PNP y
set_opt CONFIG_IP_PNP_DHCP y
set_opt CONFIG_IP_PNP_BOOTP y
set_opt CONFIG_ROOT_NFS y
# quality of life
set_opt CONFIG_MAGIC_SYSRQ y
set_opt CONFIG_DEVTMPFS y
set_opt CONFIG_DEVTMPFS_MOUNT y

# internal SD and i2c only if the drivers actually exist in this tree
if [ -f "$SRC/drivers/mmc/host/sdhci-cns3xxx.c" ]; then
    set_opt CONFIG_MMC y
    set_opt CONFIG_MMC_BLOCK y
    set_opt CONFIG_MMC_SDHCI y
    set_opt CONFIG_MMC_SDHCI_PLTFM y
    set_opt CONFIG_MMC_SDHCI_CNS3XXX y
    # The driver alone is not enough: seagate.c never registers the platform
    # device, so nothing probes and mmcblk0 never appears. Added by patch 0005.
    set_opt CONFIG_CNS3XXX_SDHCI y
fi
if [ -f "$SRC/drivers/i2c/busses/i2c-cns3xxx.c" ]; then
    set_opt CONFIG_I2C y
    set_opt CONFIG_I2C_CHARDEV y
    set_opt CONFIG_I2C_CNS3XXX y
    set_opt CONFIG_HWMON y
    set_opt CONFIG_SENSORS_ADT7475 y
fi
set_opt CONFIG_LEDS_CNS3XXX n
# Front-panel LEDs via the generic leds-gpio driver, fed platform data from the
# board file (patch 0008). NEW_LEDS/LEDS_CLASS are already on upstream of us.
# The model choice below picks the matching LED map. Triggers wired by the
# board file: blue:status -> heartbeat. The rest are handy generic ones to keep
# around (timer/oneshot for manual blink, disk/default-on for scripting).
set_opt CONFIG_LEDS_GPIO y
set_opt CONFIG_LEDS_TRIGGERS y
set_opt CONFIG_LEDS_TRIGGER_DEFAULT_ON y
set_opt CONFIG_LEDS_TRIGGER_DISK y
set_opt CONFIG_LEDS_TRIGGER_HEARTBEAT y
set_opt CONFIG_LEDS_TRIGGER_ONESHOT y
set_opt CONFIG_LEDS_TRIGGER_TIMER y
# Kernel local version: "-whitney" (board codename), so kernel.release is
# 6.1.69-whitney and the artifacts (uImage, modules, .deb) carry that suffix.
# This overrides the upstream config's "-sc" without editing upstream files.
set_opt CONFIG_LOCALVERSION "\"$LOCALVERSION\""
# Chassis model is detected entirely at RUNTIME (kernel cmdline "whitney_model="
# > u-boot env "model_name" > hardcoded 2-Bay fallback, patch 0004), so there is
# no per-model Kconfig to set here any more - one universal image serves all
# three chassis.
# Front-panel push-buttons via the generic gpio-keys driver, fed platform data
# from the board file (patch 0009). The stock /dev/button char driver is NOT
# ported; gpio-keys exposes each button as an input event on /dev/input/event*,
# and press/hold policy lives in userspace. INPUT=y is already on upstream of
# us; the parent INPUT_KEYBOARD menu and EVDEV are off in the base config, so
# enable them here along with gpio-keys itself. Interrupt-driven gpio-keys is
# fine: gpio-cns3xxx.c provides a working irqchip, so GPIO_POLLED is not needed.
set_opt CONFIG_INPUT y
set_opt CONFIG_INPUT_EVDEV y
set_opt CONFIG_INPUT_KEYBOARD y
set_opt CONFIG_KEYBOARD_GPIO y
# This is a headless NAS: no mouse. CONFIG_INPUT_MOUSEDEV (on in bertofurth's
# base config) is what creates /dev/input/mice and the "mousedev: PS/2 mouse
# device common for all mice" line - drop it. VGA_ARB is only useful with a
# graphics card; PCI pulls it in by default, turn it off too.
set_opt CONFIG_INPUT_MOUSEDEV n
set_opt CONFIG_VGA_ARB n
set_opt CONFIG_SATA_PMP y
set_opt CONFIG_WATCHDOG y
set_opt CONFIG_MPCORE_WATCHDOG m

# Second Ethernet. Always on in the universal image: the 2/4-Bay have a second
# RTL8211E on MAC1, and on the 1-Bay the driver demotes to a single port at
# runtime (patch 0007 reads model_name=whitney_1bay and sets plat->ports=0x01),
# so this is safe everywhere.
set_opt CONFIG_CNS3XXX_SECOND_ETH y

# LIO iSCSI target (targetcli-fb / rtslib). All builtin (=y), not modules:
# the long-term rootfs is a read-only squashfs, and building these in avoids any
# modprobe at runtime. configfs is the mandatory base - rtslib mounts
# /sys/kernel/config and refuses to run without it. target_core_mod + the iblock/
# fileio/pscsi backstores + the iSCSI fabric are what `targetctl`/`targetcli` drive.
# Note: rtslib still shell-calls `modprobe configfs`; that only succeeds if
# /lib/modules/<ver>/modules.builtin exists, which is why this build now also runs
# `make modules_install` (see below).
set_opt CONFIG_CONFIGFS_FS y
set_opt CONFIG_TARGET_CORE y
set_opt CONFIG_ISCSI_TARGET y
set_opt CONFIG_TCM_IBLOCK y
set_opt CONFIG_TCM_FILEIO y
set_opt CONFIG_TCM_PSCSI y

# Kernel stack: this ARMv6 has only an 8 KB (2-page) kernel stack per thread, and
# the stack protector that bertofurth's base config leaves on makes it worse. On
# the board a deep call chain under a heavy apt postinst (process "sed", during
# ca-certificates setup while installing targetcli-fb) overflowed the stack and
# panicked - logs/stbn700-linux6-2bay3-adt7475.log:
#   "Insufficient stack space to handle exception!"
#   "Internal error: kernel stack overflow"
#   backtrace: check_and_switch_context <- __schedule <- schedule <- do_work_pending
# STACKPROTECTOR_PER_TASK is already on the steering "do not enable" list for this
# core (adds a canary prologue to every function, more stack and more work right
# in the switch/abort path). Turn the whole stack-protector family off; the base
# config enabled it, so it has to be explicitly cleared here.
set_opt CONFIG_STACKPROTECTOR n
set_opt CONFIG_STACKPROTECTOR_STRONG n
set_opt CONFIG_STACKPROTECTOR_PER_TASK n
# VMAP_STACK stays on: it does not enlarge the stack but turns a silent overflow
# into the clean, catchable report we saw. Keep the guard page.
set_opt CONFIG_VMAP_STACK y

# NTFS as a loadable module, not built-in: NTFS is only needed when a user plugs
# in an NTFS-formatted external disk, so keep it out of the always-resident
# kernel image and let it load on demand.
set_opt CONFIG_NTFS3_FS m
set_opt CONFIG_NTFS3_FS_POSIX_ACL y

# Suspend-to-RAM ("systemctl suspend"). The base config had CONFIG_SUSPEND off,
# so the PM core advertised S2R as unsupported and systemctl suspend failed.
# ARCH_SUSPEND_POSSIBLE is already y on this platform. Patch 0010 provides the
# platform_suspend_ops (cns_pwr_doze: DOZE mode + PMU/RTC/GPIOA wake sources +
# WFI), ported from the stock 2.6.35 pm.c. Turn the option on so that code and
# the generic suspend path are built in.
set_opt CONFIG_SUSPEND y
# Built-in default command line, appended to whatever U-Boot passes (EXTEND).
# console= no longer has to be typed on every boot; an explicit console= in
# bootargs still works (the last one wins). Deliberately NO mem=: the
# bootloader's ATAG_MEM already describes 512M@0x20000000 (the kernel logs
# "Bootloader detected DRAM start 0x20000000 size 0x20000000"), and a second
# mem= would discard it and add a duplicate region.
set_opt CONFIG_CMDLINE_FROM_BOOTLOADER n
set_opt CONFIG_CMDLINE_EXTEND y
set_opt CONFIG_CMDLINE "\"console=ttyS0,38400\""
set_opt CONFIG_OVERLAY_FS y
set_opt CONFIG_F2FS_FS y

# PM debug was only needed to diagnose the suspend bring-up (it names the wakeup
# source/IRQ that aborts a transition). Suspend works now (rtcwake + Power button,
# logs/srn02d-suspend-13-2.log), so turn the debug back off for the production
# kernel. Re-enable these two if a suspend regression needs investigating.
set_opt CONFIG_PM_DEBUG n
set_opt CONFIG_PM_SLEEP_DEBUG n

# --- trim options this NAS does not use ------------------------------------
# PC-only input: no PS/2 keyboard/controller on this ARM board. KEYBOARD_GPIO
# (the front-panel buttons) stays - it is INPUT_KEYBOARD + KEYBOARD_GPIO, a
# different driver. (SERIO_I8042 / X86_DEBUG_FPU are x86-only and already absent.)
set_opt CONFIG_KEYBOARD_ATKBD n
# Bare 8.3 MS-DOS fs: USB sticks and the u-boot FAT boot partition mount via
# VFAT_FS (kept on), so MSDOS_FS is dead weight.
set_opt CONFIG_MSDOS_FS n
# Disk quotas: not used on this appliance.
set_opt CONFIG_QUOTA n
# Legacy dnotify: superseded by inotify/fanotify (both kept).
set_opt CONFIG_DNOTIFY n
# ext4 security xattrs: only needed for SELinux/Smack labels; we run AppArmor
# (path-based, no fs labels), so drop them.
set_opt CONFIG_EXT4_FS_SECURITY n
# Yama LSM: ptrace scope hardening we do not rely on. AppArmor stays the default
# LSM; "yama" lingering in CONFIG_LSM is harmless (unknown LSMs are ignored).
set_opt CONFIG_SECURITY_YAMA n

# --- enable options this board needs ---------------------------------------
# Compile-time fixed CPU count (we are always 2) - drops a little runtime cpumask
# machinery. NR_CPUS is already 2.
set_opt CONFIG_FORCE_NR_CPUS y
# md RAID1: the stock HDD volumes are md RAID1 (tech.md section 2 requires this).
# It had regressed to off; turn it back on, built in (root may sit on an md).
set_opt CONFIG_MD_RAID1 y

# --- device-mapper targets + extra filesystems, as loadable modules --------
# Loaded on demand; needs /lib/modules/<ver>, which this build already ships
# (make modules_install -> modules-<ver>.tar.gz, tech.md section 17).
# olddefconfig auto-selects DM_PERSISTENT_DATA / DM_BUFIO for the thin/cache/raid
# targets, so they do not need to be set explicitly.
set_opt CONFIG_DM_SNAPSHOT m
set_opt CONFIG_DM_THIN_PROVISIONING m
set_opt CONFIG_DM_RAID m
set_opt CONFIG_DM_CACHE m
# External-disk filesystems: build as modules (like NTFS3 above) so they only
# load when such a disk is plugged in, not resident in every boot.
set_opt CONFIG_EXFAT_FS m
set_opt CONFIG_HFS_FS m
set_opt CONFIG_HFSPLUS_FS m

# RTC wakeup-source leak that blocks suspend. On the board the cns3xxx-rtc wakeup
# source becomes permanently active ~90 s after boot (logs/srn02d-suspend-6-2.log:
# all-zeros right after boot, then active_count=1 at last_change ~91.8 s) and then
# pm_wakeup_pending() aborts every suspend. The ~90 s timing and the fact that
# active_count only ever reaches 1 (one event, never a second) pin the trigger to
# a single rtc_set_time(): the kernel's SYSTOHC sync writes the just-synchronised
# system time back to the RTC once NTP settles. rtc_set_time() does
# pm_stay_awake(parent)+schedule_work(&rtc->irqwork), and on this legacy driver
# the matching pm_relax (end of rtc_timer_do_work) never balances it, so the
# source sticks active. Remove the kernel-side trigger:
#   - CONFIG_RTC_SYSTOHC: the kernel no longer writes system->RTC in the
#     background (userspace/systemd still sets the RTC explicitly at shutdown).
#   - CONFIG_RTC_DRV_CNS3XXX_LOG_IN_FLASH: cns3xxx_rtc_settime() otherwise does a
#     slow SPI-flash write (rtcnvet_do_setenv) while holding a spinlock on every
#     set_time; dropping it makes set_time cheap and avoids a sleep-in-atomic
#     path. The RTC keeps time via its own counter; the flash offset log is not
#     needed for suspend.
# This targets the confirmed trigger. If a userspace RTC write later reintroduces
# the leak, the proper fix is to rework the driver onto the core alarm model
# (.alarm_irq_enable + dev_pm_set_wake_irq) so the core stay/relax always balances.
set_opt CONFIG_RTC_SYSTOHC n
set_opt CONFIG_RTC_DRV_CNS3XXX_LOG_IN_FLASH n

# Turn off ethernet-vendor families this board does not have. The only NIC is the
# on-SoC Cavium switch (cns3xxx_eth), which lives under NET_VENDOR_CAVIUM - that
# one stays on. Every other NET_VENDOR_* only pulls in PCI/USB NICs we can never
# have (no slots), yet kbuild still descends into each vendor dir and emits an
# empty built-in.a (the "AR drivers/net/ethernet/<vendor>/built-in.a" lines in
# build.log). Clearing the umbrella symbol makes kbuild skip the directory
# entirely. KEEP CONFIG_NET_VENDOR_CAVIUM=y. All these produce no .o today, so
# this is purely build-log/scan-time tidying, not a size change.
for v in 3COM ADAPTEC ADI AGERE ALTEON AMD ASIX ATHEROS BROCADE CHELSIO CISCO \
         DAVICOM DEC DLINK EMULEX ENGLEDER FUNGIBLE MELLANOX MYRI NETERION \
         NVIDIA OKI PACKET_ENGINES QLOGIC RDC REALTEK SILAN SIS SUN TEHUTI TI \
         VERTEXCOM WANGXUN; do
    set_opt "CONFIG_NET_VENDOR_$v" n
done

# Note on the "unused driver" dirs in the build log (drivers/soc/*,
# drivers/media/platform/<vendor>, drivers/clk/ralink, ...): these are NOT built.
# Their subsystems are already disabled (CONFIG_MEDIA_SUPPORT, CONFIG_SOC_TI,
# CONFIG_ARCH_BCM, ... are all off), so kbuild only descends into the dirs and
# emits an empty built-in.a - zero object files. Verified: no *.o under
# build/kernel/obj/drivers/{soc,media/platform,clk/ralink}. Nothing to turn off.

"${MAKE[@]}" olddefconfig

echo "=== resulting values of the options we care about ==="
for k in CONFIG_CIRRUS_DUAL_MTD_ENV CONFIG_CNS3XXX_ETHADDR_IN_FLASH \
         CONFIG_FORTIFY_SOURCE CONFIG_PCI CONFIG_USB_XHCI_HCD \
         CONFIG_USB_XHCI_PCI CONFIG_USB_STORAGE CONFIG_BLK_DEV_SD \
         CONFIG_MMC_SDHCI_CNS3XXX CONFIG_CNS3XXX_SDHCI \
         CONFIG_EFI_PARTITION CONFIG_IP_PNP \
         CONFIG_ROOT_NFS CONFIG_OVERLAY_FS CONFIG_F2FS_FS CONFIG_SQUASHFS \
         CONFIG_MSDOS_PARTITION CONFIG_BLK_DEV_SD \
         CONFIG_CNS3XXX_HIGH_PHYS_OFFSET CONFIG_SMP CONFIG_MMC CONFIG_I2C \
         CONFIG_LEDS_GPIO CONFIG_LEDS_TRIGGERS CONFIG_LEDS_TRIGGER_DISK \
         CONFIG_INPUT_EVDEV CONFIG_INPUT_KEYBOARD CONFIG_KEYBOARD_GPIO \
         CONFIG_STACKPROTECTOR CONFIG_STACKPROTECTOR_PER_TASK CONFIG_VMAP_STACK \
         CONFIG_CONFIGFS_FS CONFIG_TARGET_CORE CONFIG_ISCSI_TARGET \
         CONFIG_TCM_IBLOCK CONFIG_TCM_FILEIO CONFIG_NTFS3_FS CONFIG_SUSPEND \
         CONFIG_PM_DEBUG CONFIG_PM_SLEEP_DEBUG \
         CONFIG_RTC_SYSTOHC CONFIG_RTC_DRV_CNS3XXX_LOG_IN_FLASH \
         CONFIG_NET_VENDOR_CAVIUM CONFIG_CNS3XXX_ETH \
         CONFIG_KEYBOARD_ATKBD CONFIG_KEYBOARD_GPIO CONFIG_MSDOS_FS CONFIG_VFAT_FS \
         CONFIG_QUOTA CONFIG_DNOTIFY CONFIG_EXT4_FS_SECURITY CONFIG_SECURITY_YAMA \
         CONFIG_FORCE_NR_CPUS CONFIG_MD_RAID1 \
         CONFIG_DM_SNAPSHOT CONFIG_DM_THIN_PROVISIONING CONFIG_DM_RAID CONFIG_DM_CACHE \
         CONFIG_EXFAT_FS CONFIG_HFS_FS CONFIG_HFSPLUS_FS \
         CONFIG_PM_DEBUG; do
    v=$(grep -E "^($k=|# $k is)" "$OBJ/.config" || echo "(absent)")
    printf '  %-34s %s\n' "$k" "$v"
done

# --- build ------------------------------------------------------------------
# Tee the compile to a persistent log so the full output (warnings, which dirs
# were entered, any error) can be analysed afterwards. Overwritten each run, kept
# otherwise - do not delete it. pipefail makes the make exit status win over tee.
set -o pipefail
"${MAKE[@]}" -j"$JOBS" uImage modules 2>&1 | tee "$WORK/build.log"

# Full release string, e.g. "6.1.69-whitney" (includes CONFIG_LOCALVERSION). All
# artifacts are named after it, since one universal image serves every chassis.
KVER_FULL=$(cat "$OBJ/include/config/kernel.release")
cp "$OBJ/arch/arm/boot/uImage" "$WORK/uImage-$KVER_FULL"
cp "$OBJ/.config"              "$WORK/config-$KVER_FULL"
echo "BUILD-OK"

# --- kernel module tree -----------------------------------------------------
# Even though everything we need is built in (=y), userspace still expects
# /lib/modules/<kver> to exist: tools like rtslib (targetcli) shell-call
# `modprobe configfs`, and modprobe only treats a builtin module as "already
# present" (exit 0 instead of "module not found") when it can read
# <kver>/modules.builtin. modules_install creates that, plus any real .ko
# (here just the handful of =m drivers like mpcore_wdt). INSTALL_MOD_PATH makes
# it a self-contained tree we can drop into any rootfs under /.
#
# depmod needs the target kernel's System.map; point it there explicitly so the
# host's /boot is never consulted. We do not run depmod's module.dep against a
# host kernel. (KVER_FULL was computed right after the build above.)
MODSTAGE="$WORK/modules-$KVER_FULL"
rm -rf "$MODSTAGE"
mkdir -p "$MODSTAGE"
"${MAKE[@]}" INSTALL_MOD_PATH="$MODSTAGE" modules_install
# drop the dangling build/source symlinks modules_install leaves pointing at the
# host build tree; they are useless on the target and confuse tar.
rm -f "$MODSTAGE/lib/modules/$KVER_FULL/build" \
      "$MODSTAGE/lib/modules/$KVER_FULL/source"

# --- Debian package of the modules -----------------------------------------
# Package the module tree as a .deb ready to `dpkg -i` on the target (Debian
# armel). No debhelper/dpkg-dev or container is needed: a kernel-modules package
# is just the lib/modules/<ver> payload plus a tiny DEBIAN/ control dir, which
# `dpkg-deb --build` assembles directly. fakeroot gives the packaged files
# root:root ownership without building as real root.
#
# Requires: dpkg-deb, fakeroot (both already present). The arch is armel to
# match the arm-linux-gnueabi (soft-float) toolchain and the Debian armel rootfs.
if command -v dpkg-deb >/dev/null 2>&1 && command -v fakeroot >/dev/null 2>&1; then
    DEB_ARCH="${DEB_ARCH:-armel}"
    # Debian version must start with a digit. The package version is the build
    # date (YYMMDD, numerically increasing, so dpkg orders builds correctly); the
    # kernel release stays in the package name, like linux-image-<ver>.
    PKG_NAME="linux-modules-$KVER_FULL"
    PKG_VER="$BUILD_DATE"
    DEBROOT="$WORK/deb-$KVER_FULL"
    rm -rf "$DEBROOT"
    mkdir -p "$DEBROOT/DEBIAN" "$DEBROOT/lib/modules"
    cp -a "$MODSTAGE/lib/modules/$KVER_FULL" "$DEBROOT/lib/modules/"

    # Installed-Size in KiB (dpkg convention), for apt/dpkg accounting.
    INST_KB=$(du -sk "$DEBROOT/lib" | cut -f1)

    cat > "$DEBROOT/DEBIAN/control" <<EOF
Package: $PKG_NAME
Version: $PKG_VER
Architecture: $DEB_ARCH
Maintainer: Seagate Business Storage kernel <none@example.invalid>
Section: kernel
Priority: optional
Installed-Size: $INST_KB
Description: Linux $KVER_FULL loadable modules for Seagate Business Storage
 Loadable kernel modules (and modules.builtin/dep metadata) matching the
 $KVER_FULL uImage built by this project for the Cavium CNS3420 based
 Seagate Business Storage NAS family. Unpacks under /lib/modules/$KVER_FULL
 and runs depmod on install.
EOF

    # postinst/postrm: rebuild module dependency data on the target for this
    # exact kernel release. "depmod <ver>" never touches the running kernel's
    # tree, so it is safe to run on install even if a different kernel is live.
    cat > "$DEBROOT/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
if command -v depmod >/dev/null 2>&1; then
    depmod -a "$KVER_FULL" || true
fi
EOF
    cat > "$DEBROOT/DEBIAN/postrm" <<EOF
#!/bin/sh
set -e
if [ "\$1" = remove ] || [ "\$1" = purge ]; then
    rm -f "/lib/modules/$KVER_FULL/modules.dep" \\
          "/lib/modules/$KVER_FULL/modules.dep.bin" 2>/dev/null || true
fi
EOF
    chmod 0755 "$DEBROOT/DEBIAN" "$DEBROOT/DEBIAN/postinst" "$DEBROOT/DEBIAN/postrm"

    DEB_FILE="$OUT/${PKG_NAME}_${PKG_VER}_${DEB_ARCH}.deb"
    fakeroot dpkg-deb --build "$DEBROOT" "$DEB_FILE" >/dev/null
    echo "=== built module .deb: $(basename "$DEB_FILE") ==="
    dpkg-deb --info "$DEB_FILE" | sed -n 's/^/  /p' | head -20
else
    echo "WARNING: dpkg-deb or fakeroot missing - skipping .deb (install dpkg + fakeroot)"
    DEB_FILE=""
fi

# --- publish artifacts ------------------------------------------------------
UIMAGE_FILE="uImage-$KVER_FULL-$BUILD_DATE"
MODTAR_FILE="modules-$KVER_FULL-$BUILD_DATE.tar.gz"
cp "$WORK/uImage-$KVER_FULL" "$OUT/$UIMAGE_FILE"
cp "$WORK/config-$KVER_FULL" "$OUT/config-$KVER_FULL-$BUILD_DATE.txt"
# Pack the module tree so the rootfs build (or a manual scp+tar) can unpack it
# straight under the rootfs root: it contains lib/modules/<kver>/...
tar -C "$MODSTAGE" -czf "$OUT/$MODTAR_FILE" "lib/modules/$KVER_FULL"
echo
# Show the uImage header. mkimage -l also checks the header and data CRCs and
# exits non-zero on a corrupt image, so with set -e a bad image fails the build.
mkimage -l "$OUT/$UIMAGE_FILE"
echo
echo "==> out/$UIMAGE_FILE ready"
echo "==> out/$MODTAR_FILE ready"
echo "    unpack under the rootfs root:  tar -C <rootfs> -xzf $MODTAR_FILE"
if [ -n "${DEB_FILE:-}" ]; then
    echo "==> $(basename "$DEB_FILE") ready"
    echo "    install on the target:  dpkg -i $(basename "$DEB_FILE")"
fi
