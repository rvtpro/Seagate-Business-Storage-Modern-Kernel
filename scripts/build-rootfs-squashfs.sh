#!/usr/bin/env bash
# Build a minimal Debian Trixie armel root filesystem as a squashfs image,
# without root privileges on the build host.
#
#   ./scripts/build-rootfs-squashfs.sh
#   -> out/rootfs-trixie-armel-<date>.squashfs  (<date> = YYMMDD, override with BUILD_DATE)
#
# How it works (all as a normal user):
#   mmdebstrap --mode=unshare      bootstraps armel packages inside a user
#                                  namespace (uid map from /etc/subuid);
#                                  qemu-user-static (binfmt_misc) runs the
#                                  target's maintainer scripts
#   sqfstar                        packs the resulting tar into squashfs,
#                                  keeping uid/gid, no mount or loop device
#
# Host prerequisites (one-time, installed by an administrator):
#   apt install mmdebstrap uidmap qemu-user-static squashfs-tools
#   echo "$USER:100000:65536" >> /etc/subuid; same for /etc/subgid
#   (fakechroot mode does not work: it needs libfakechroot:armel, which Ubuntu
#   amd64 does not provide)
# Do NOT install qemu-user-binfmt next to qemu-user-static: they conflict.
#
# Environment overrides:
#   SUITE=trixie  MIRROR=http://deb.debian.org/debian  HOSTNAME_=cns3420
#   ROOT_PASSWORD=root          console login password (change it)
#   AUTHORIZED_KEYS=<file>      installed as /root/.ssh/authorized_keys
#   EXTRA_PACKAGES="a b c"      added to the package list
#   COMP=zstd  COMP_LEVEL=19    squashfs compressor (kernel has zlib/lzo/lz4/xz/zstd)
#   BLOCK=128K                  squashfs block size
#   KEYRING=<file>              archive keyring for SUITE (see below)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
top=$(cd "$here/.." && pwd)
SUITE=${SUITE:-trixie}
MIRROR=${MIRROR:-http://deb.debian.org/debian}
export HOSTNAME_=${HOSTNAME_:-cns3420}
export ROOT_PASSWORD=${ROOT_PASSWORD:-root}
export AUTHORIZED_KEYS=${AUTHORIZED_KEYS:-}
# Files copied over the finished root (etc/, ...). Owned by root:root in the image.
export ROOTFS_OVERLAY=${ROOTFS_OVERLAY:-$top/rootfs}
COMP=${COMP:-zstd}
COMP_LEVEL=${COMP_LEVEL:-19}
BLOCK=${BLOCK:-128K}
work=$top/build/rootfs
out=$top/out
tarball=$work/rootfs-$SUITE-armel.tar
BUILD_DATE=${BUILD_DATE:-$(date +%y%m%d)}
image=$out/rootfs-$SUITE-armel-$BUILD_DATE.squashfs

# Minimal set. nano is not in minbase and is not added; vim-tiny is the editor.
PACKAGES=(
    systemd-sysv udev dbus libpam-systemd systemd-timesyncd
    systemd-resolved ethtool
    kmod iproute2 iputils-ping procps
    curl grep lm-sensors hdparm smartmontools fancontrol util-linux-extra
    bsdextrautils
    openssh-server ca-certificates
    vim-tiny
    e2fsprogs f2fs-tools fdisk rsync
    usbutils pciutils
    libubootenv-tool
)
# shellcheck disable=SC2206
PACKAGES+=(${EXTRA_PACKAGES:-})

# ---------------------------------------------------------------- preflight
missing=()
for c in mmdebstrap newuidmap sqfstar; do
    command -v "$c" >/dev/null || missing+=("$c")
done
if [ "${#missing[@]}" -gt 0 ]; then
    echo "error: missing on the host: ${missing[*]}" >&2
    echo "       ask an administrator to run:" >&2
    echo "       apt install mmdebstrap uidmap qemu-user-static squashfs-tools" >&2
    exit 1
fi
for f in /etc/subuid /etc/subgid; do
    if ! grep -q "^\($(id -un)\|$(id -u)\):" "$f" 2>/dev/null; then
        echo "error: no entry for $(id -un) in $f (needed for --mode=unshare)." >&2
        echo "       as root:  echo '$(id -un):100000:65536' >> $f" >&2
        exit 1
    fi
done
if [ ! -e /proc/sys/fs/binfmt_misc/qemu-arm ]; then
    echo "error: binfmt_misc has no qemu-arm handler (needs qemu-user-static)." >&2
    echo "       apt install qemu-user-static   (not qemu-user-binfmt, they conflict)" >&2
    exit 1
fi
if ! grep -q '^flags: .*F' /proc/sys/fs/binfmt_misc/qemu-arm 2>/dev/null; then
    echo "warning: qemu-arm handler lacks the F (fix-binary) flag; chroot may fail" >&2
fi

[ -d "$ROOTFS_OVERLAY" ] || { echo "error: no overlay dir $ROOTFS_OVERLAY" >&2; exit 1; }

# ------------------------------------------------------------------ keyring
# Trixie is signed with keys newer than what Ubuntu 24.04 packages usually carry.
KEYRING=${KEYRING:-}
if [ -z "$KEYRING" ]; then
    for k in "$top/build/keyring/usr/share/keyrings/debian-archive-keyring.gpg" \
             /usr/share/keyrings/debian-archive-keyring.gpg; do
        [ -f "$k" ] && { KEYRING=$k; break; }
    done
fi
if [ -z "$KEYRING" ]; then
    echo "error: no Debian archive keyring found." >&2
    echo "       Either install debian-archive-keyring (version >= 2025.1 for trixie)" >&2
    echo "       or pass KEYRING=/path/to/debian-archive-keyring.gpg" >&2
    exit 1
fi
echo "==> keyring: $KEYRING"

# -------------------------------------------------------------------- build
mkdir -p "$work" "$out"
rm -f "$tarball" "$image"
include=$(IFS=,; echo "${PACKAGES[*]}")
echo "==> mmdebstrap $SUITE armel: $include"

# Docs, man pages and locales cost ~30% of a minbase system and are useless on a
# read-only appliance image; licences are kept.
excludes='path-exclude=/usr/share/doc/*
path-include=/usr/share/doc/*/copyright
path-exclude=/usr/share/man/*
path-exclude=/usr/share/info/*
path-exclude=/usr/share/locale/*
path-include=/usr/share/locale/locale.alias
path-exclude=/usr/share/lintian/*
path-exclude=/usr/share/bash-completion/*'

# The hook is passed as text, not as a path: inside the user namespace the script
# file may be unreadable/unexecutable (home directory permissions, lost +x bit).
# Likewise the overlay goes in through mmdebstrap's own copy-in.
q() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
overlay_hooks=()
overlay_files=""
for e in "$ROOTFS_OVERLAY"/*; do
    [ -e "$e" ] || continue
    overlay_hooks+=(--customize-hook="copy-in $e /")
done
while IFS= read -r f; do overlay_files+="$f "; done < <(cd "$ROOTFS_OVERLAY" && find . -mindepth 1 | sed 's|^\./||')
hook_script="HOSTNAME_=$(q "$HOSTNAME_")
ROOT_PASSWORD=$(q "$ROOT_PASSWORD")
OVERLAY_FILES=$(q "$overlay_files")
AUTHORIZED_KEYS_DATA=$(q "$([ -n "$AUTHORIZED_KEYS" ] && [ -f "$AUTHORIZED_KEYS" ] && cat "$AUTHORIZED_KEYS" || true)")
$(cat "$here/rootfs-customize.sh")"

mmdebstrap \
    --mode=unshare \
    --variant=minbase \
    --architecture=armel \
    --components=main \
    --keyring="$KEYRING" \
    --aptopt='APT::Install-Recommends "false"' \
    --include="$include" \
    --setup-hook='mkdir -p "$1/etc/dpkg/dpkg.cfg.d"' \
    --setup-hook="printf '%s\n' '$excludes' > \"\$1/etc/dpkg/dpkg.cfg.d/90-minimal\"" \
    "${overlay_hooks[@]}" \
    --customize-hook="$hook_script" \
    "$SUITE" "$tarball" "$MIRROR"

# ------------------------------------------------------------------- squash
echo "==> sqfstar -comp $COMP (level $COMP_LEVEL), block $BLOCK"
case "$COMP" in
    zstd) copts=(-Xcompression-level "$COMP_LEVEL") ;;
    xz)   copts=() ;;
    *)    copts=() ;;
esac
sqfstar -quiet -force -comp "$COMP" "${copts[@]}" -b "$BLOCK" \
    -no-xattrs "$image" < "$tarball"

# ------------------------------------------------------------------- verify
echo "==> checks"
fail=0
listing=$(unsquashfs -ll "$image" 2>/dev/null || true)
for p in sbin/init usr/lib/systemd/systemd usr/bin/vim.tiny usr/sbin/mkfs.f2fs \
         usr/sbin/mkfs.ext4 usr/bin/lsusb usr/bin/lspci usr/bin/fw_printenv \
         usr/bin/hexdump usr/sbin/hwclock usr/local/sbin/install-rootfs usr/lib/systemd/systemd-networkd \
         usr/lib/systemd/systemd-resolved; do
    if grep -q " squashfs-root/$p\( ->.*\)\?$" <<<"$listing"; then echo "    ok      /$p"
    else echo "    MISSING /$p"; fail=1; fi
done
for p in usr/bin/nano usr/sbin/ifup usr/sbin/dhcpcd usr/sbin/udhcpc; do
    if grep -q " squashfs-root/$p\( ->.*\)\?$" <<<"$listing"; then
        echo "    FOUND   /$p (must be absent)"; fail=1
    fi
done
echo "    /etc/resolv.conf: $(grep ' squashfs-root/etc/resolv.conf ' <<<"$listing" | sed 's/.* -> /-> /')"
echo "    default.target: $(grep ' squashfs-root/etc/systemd/system/default.target ' <<<"$listing" | sed 's/.* -> /-> /')"
echo "    owner of /etc/shadow: $(grep ' squashfs-root/etc/shadow$' <<<"$listing" | awk '{print $2}')"
ls -l "$image"
echo "==> done: $image"
exit $fail
