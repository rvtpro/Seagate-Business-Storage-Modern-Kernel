# Seagate Business Storage support (fork)

This branch extends bertofurth's **Seagate-Central-Modern-Slot-In-Kernel** so the
same Linux 6.1.x kernel also runs on the **Seagate Business Storage** NAS family
(1-Bay / 2-Bay / 4-Bay) built on the same Cavium CNS3420 SoC, while leaving the
original Seagate Central (single-drive, `cirrus_v1`) path unchanged.

## What differs between the models

Verified against the stock 2.6.35 GPL source tree (board file, per-model
defconfigs, `button.c`, and the `cns3xxx_pse_init` Ethernet driver).

| Feature            | Seagate Central | BS 1-Bay      | BS 2-Bay          | BS 4-Bay            |
|--------------------|-----------------|---------------|-------------------|---------------------|
| `model_name` (env) | `cirrus_v1`     | `whitney_1bay`| `whitney_2bay`    | `whitney_4bay`      |
| RAM                | 256 MB          | 512 MB        | 512 MB            | 512 MB              |
| Ethernet ports     | 1               | 1             | 2                 | 2                   |
| Internal SD/MMC    | no              | no            | yes               | yes                 |
| SATA ports         | 1               | 1             | 3 (2 bays + USM)  | 5 (4 bays + USM)    |
| Front-panel buttons| -               | 3             | 3                 | 2                   |

SATA notes: the 2-Bay has a third SATA port behind the USM (user-swappable
media) slot in addition to its two drive bays. The 4-Bay likewise has five
SATA ports (four drive bays + USM). The stock defconfigs enable the
SATA Port Multiplier (`CONFIG_SATA_PMP`) on all three Whitney models, and this
build does the same, so PMP is not 4-Bay-specific. The extra `CONFIG_SATA_SIL24`
controller is present on 2/4-Bay but not 1-Bay; the 4-Bay additionally enables
`CONFIG_MD_RAID10`.

A single kernel image serves the whole Whitney family: the chassis model is
determined at runtime and the board file selects the matching LED / button map
and Ethernet port count accordingly. Detection order:

1. kernel command line `whitney_model=1bay|2bay|4bay` (also accepts the full
   `whitney_1bay` form) — overrides everything, so a wrong or missing env can be
   corrected at boot without reflashing;
2. the u-boot `model_name` env variable (`whitney_1bay`/`2bay`/`4bay`);
3. a hardcoded 2-Bay fallback when neither is available.

There is no per-model build option — the build is always universal.

## Layout of this fork

| Path                           | What                                                               |
|--------------------------------|--------------------------------------------------------------------|
| `0001-SC-linux-6.1.194.patch`  | Upstream base patch re-based onto vanilla 6.1.194 (exact context; the 64K-only `mm/memory.c` hunk is dropped, so the 64K variant is untested). Used by the build. |
| `0001-SC-linux-6.1.28.patch`   | **Upstream** original base patch (for 6.1.28). Unchanged, reference only. |
| `new-files/`                   | **Upstream** replacement/new source files, plus our new driver `drivers/i2c/busses/i2c-cns3xxx.c`. Copied into the tree before our patches. |
| `patches-business-storage/`    | Our Business Storage deltas, `0002`..`0019`, applied after `0001-SC`, with `--fuzz=0` (no offsets). |
| `config-sc-v6.1.69-basic.{4K,64K}.txt` | **Upstream** base kernel configs.                          |
| `scripts/build-kernel.sh`      | Cross-build driver: extracts the kernel, applies `0001-SC`, copies `new-files/`, applies our patches, sets the Business Storage config deltas, builds `uImage` + modules. |
| `scripts/`                     | Supporting tools (initramfs, rootfs, uImage helper).               |


The patches are numbered from `0002` so they sort directly after the upstream
`0001-SC` base patch, without gaps.

## Our patch series

| Patch | Summary |
|-------|---------|
| `0002` single-uboot-env build fix       | compile fix for the single (non-dual) env branch |
| `0003` eth single-env MAC lookup         | read the MAC from the single flash env correctly |
| `0004` board model runtime detect        | read `model_name`, pick LED/button/port map at runtime |
| `0005` enlarge kernel stack              | 8 KB -> 16 KB thread stack (did not cure the crash, see `0016`) |
| `0006` register the SDHCI controller     | bring up the internal SD on 2/4-Bay |
| `0007` second Ethernet                   | eth1 on 2/4-Bay; 1-Bay demoted to one port at runtime |
| `0008` tommy normalisation               | PCIe register map, 512 MB, misc board fixes |
| `0009` gpio LEDs + keys                  | front-panel LEDs and buttons via gpio-leds / gpio-keys |
| `0010` i2c bus driver                    | wire in the SoC I2C controller + ADT7473 (driver in `new-files/`) |
| `0011` suspend-to-RAM                    | platform_suspend_ops + doze path |
| `0012` RTC suspend fixes                 | wakealarm, stuck-wakeup, alarm register maths |
| `0013` wire CPU hotplug ops              | `.cpu_die/kill/disable` in smp_ops (suspend prerequisite) |
| `0014` power-button wakeup               | Power button as a wake source |
| `0015` doze arm only RTC + GPIOA         | mask the noisy switch line during doze |
| `0016` clean D-cache after vmalloc PGD sync (in `memcpy_pgd()`) | real fix for the random "kernel stack overflow" (ARMv6 SMP + VMAP_STACK) |
| `0017` RTC: deliver alarm IRQ to the core | `hwclock -r` / update interrupts work; `.alarm_irq_enable` |
| `0018` Wake-on-LAN | RTL8211E `get_wol/set_wol` + ethtool + `.shutdown` arming for power-off (stock `pse_init.c` sequence). Verified on the 2-Bay: WoL works per port, independently |
| `0019` f2fs: fix NULL deref in `f2fs_issue_flush()` | backport of mainline `b3d83066cbeb` (adapted to 6.1.194): allocate `fcc_info` even on read-only mounts. Fixes the fsync Oops when a `ro`-mounted f2fs root is remounted rw (6.1.y regression after `67bbc929bb05`). Replaces our earlier local workaround. Verified on the 2-Bay (`ro` root remounted rw, no Oops) |

## Building

```bash
scripts/build-kernel.sh
```

One universal image serves all three chassis (the model is detected at runtime
from the u-boot `model_name` env), so there is no per-model build flag. The
kernel gets `CONFIG_LOCALVERSION=-whitney`, so the release string is
`6.1.194-whitney` and every artifact carries that suffix.

Output in `out/` (with `<ver>` = `6.1.194-whitney` and `<date>` = build date
`YYMMDD`, today's by default, override with `BUILD_DATE=YYMMDD`). File names are
final: they can be published as-is, and the date tells builds apart.
* `uImage-<ver>-<date>` — the kernel image for TFTP / SD boot (internal name
  `Linux-6.1.194-whitney`).
* `modules-<ver>-<date>.tar.gz` — the `/lib/modules/<ver>` tree; unpack under the
  rootfs root (`tar -C <rootfs> -xzf ...`).
* `linux-modules-<ver>_<date>_armel.deb` — the same module tree as an installable
  Debian package (package version = `<date>`): `dpkg -i` on the target (armel)
  drops the modules under `/lib/modules/<ver>` and runs `depmod`. Built
  with `dpkg-deb` + `fakeroot` (no debhelper, no container).
* `config-<ver>-<date>.txt` — the final kernel `.config`.
* `rootfs-trixie-armel-<date>.squashfs` — from `scripts/build-rootfs-squashfs.sh`.
The build runs natively with an `arm-linux-gnueabi-` cross toolchain; it fetches
the vanilla kernel tarball into `build/kernel/` on first run. The `.deb` step is
skipped with a warning if `dpkg-deb` or `fakeroot` are not installed.

## Verification status - read this before trusting a model

* **2-Bay (SRN02D): verified on real hardware.** Boot to shell, both Ethernet
  ports, internal SD, USB 3.0, SATA, RTC, I2C/fan, suspend/resume, poweroff and
  Wake-on-LAN from poweroff all confirmed on the board via serial console.
* **1-Bay (SRN01D) and 4-Bay (SRN04D): not run on hardware.** Their LED/button
  maps and port counts are derived from the stock 2.6.35 source and verified to
  compile, but no physical unit was available to test. Treat them as
  "code-verified, not board-verified".
* **Seagate Central (single-drive): not re-tested here.** The Business Storage
  additions are gated by `CONFIG_MACH_SEAGATE_CENTRAL` branches, runtime model
  detection and dedicated Kconfig options, so the Central path is left as
  upstream intends - but this has not been re-run on a Central unit.