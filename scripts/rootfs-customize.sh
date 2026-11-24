#!/bin/sh
# mmdebstrap customize-hook for build-rootfs-squashfs.sh. $1 = rootfs directory.
# Runs without root under fakechroot; only edits files inside $1 and calls
# chroot "$1" for the few things that need the target's own tools.
# build-rootfs-squashfs.sh prepends HOSTNAME_, ROOT_PASSWORD, OVERLAY_FILES and
# AUTHORIZED_KEYS_DATA to this text and passes it to mmdebstrap as a string.
#
# The image is meant to run as a READ-ONLY root (squashfs, no initramfs, no
# overlay), so everything that gets written at runtime is moved to tmpfs here.
set -eu
R="$1"
: "${HOSTNAME_:=cns3420}"
: "${ROOT_PASSWORD:=root}"

echo "$HOSTNAME_" > "$R/etc/hostname"
cat > "$R/etc/hosts" <<EOT
127.0.0.1	localhost
127.0.1.1	$HOSTNAME_
::1		localhost ip6-localhost ip6-loopback
EOT

# Project configuration (network, journald, logind, fancontrol, fw_env, ...) was
# copied in by mmdebstrap (copy-in) before this hook; make it root-owned.
for f in $OVERLAY_FILES; do
    chroot "$R" chown 0:0 "/$f"
done
chmod 644 "$R/etc/fancontrol" "$R/etc/fw_env.config"
chmod 644 "$R"/etc/systemd/network/*.network "$R"/etc/systemd/system/rtc-systohc*
chmod 755 "$R/usr/local/sbin/install-rootfs"
# Leftovers of ifupdown must not be present: networkd is the only network manager
if [ -e "$R/etc/network/interfaces" ] || [ -e "$R/usr/sbin/ifup" ]; then
    echo "error: ifupdown configuration/binary found in the image" >&2
    exit 1
fi

# Root is mounted read-only by the kernel (root=PARTUUID=... ro), so it has no
# fstab entry. Writable paths are RAM-backed; the directories must exist here.
for d in tmp var/tmp var/log var/cache var/spool var/lib/systemd run/sshd-hostkeys; do
    mkdir -p "$R/$d"
done
cat > "$R/etc/fstab" <<'EOT'
# <fs>  <mountpoint>      <type>  <options>                          <dump> <pass>
tmpfs   /tmp              tmpfs   defaults,nosuid,nodev              0      0
tmpfs   /var/tmp          tmpfs   defaults,nosuid,nodev              0      0
tmpfs   /var/log          tmpfs   defaults,nosuid,nodev,size=16m     0      0
tmpfs   /var/cache        tmpfs   defaults,nosuid,nodev,size=16m     0      0
tmpfs   /var/spool        tmpfs   defaults,nosuid,nodev,size=4m      0      0
tmpfs   /var/lib/systemd  tmpfs   defaults,nosuid,nodev,size=4m      0      0
EOT

# SSH host keys are not baked into the image (identical on every unit) and /etc is
# read-only, so they are generated into /run at boot. They change on each boot;
# store them on a writable disk later if a stable fingerprint is needed.
rm -f "$R"/etc/ssh/ssh_host_*
mkdir -p "$R/etc/ssh/sshd_config.d"
cat > "$R/etc/ssh/sshd_config.d/10-hostkeys.conf" <<'EOT'
HostKey /run/sshd-hostkeys/ssh_host_ed25519_key
EOT
cat > "$R/etc/systemd/system/ssh-hostkeys.service" <<'EOT'
[Unit]
Description=Generate SSH host key in /run
Before=ssh.service
ConditionPathExists=!/run/sshd-hostkeys/ssh_host_ed25519_key

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'mkdir -p -m 700 /run/sshd-hostkeys && /usr/bin/ssh-keygen -q -t ed25519 -N "" -f /run/sshd-hostkeys/ssh_host_ed25519_key'

[Install]
WantedBy=ssh.service
EOT

# Network: systemd-networkd (configs in rootfs/etc/systemd/network) with
# systemd-resolved for DNS. networkd itself never writes /etc/resolv.conf;
# resolved publishes the DHCP-provided servers behind its stub at 127.0.0.53.
rm -f "$R/etc/resolv.conf"
ln -s ../run/systemd/resolve/stub-resolv.conf "$R/etc/resolv.conf"

chroot "$R" systemctl enable \
    systemd-networkd.service systemd-networkd-wait-online.service \
    systemd-resolved.service systemd-timesyncd.service fancontrol.service \
    ssh-hostkeys.service ssh.service serial-getty@ttyS0.service \
    rtc-systohc.timer rtc-systohc-shutdown.service

# Console login. Change it; the default is only for the first boot.
echo "root:$ROOT_PASSWORD" | chroot "$R" chpasswd
if [ -n "${AUTHORIZED_KEYS_DATA:-}" ]; then
    mkdir -p "$R/root/.ssh"
    chmod 700 "$R/root/.ssh"
    printf '%s\n' "$AUTHORIZED_KEYS_DATA" > "$R/root/.ssh/authorized_keys"
    chmod 600 "$R/root/.ssh/authorized_keys"
fi

# vim-tiny is the system editor; nano must not be present
chroot "$R" update-alternatives --set editor /usr/bin/vim.tiny >/dev/null 2>&1 || true
if [ -e "$R/bin/nano" ] || [ -e "$R/usr/bin/nano" ]; then
    echo "error: nano ended up in the image" >&2
    exit 1
fi

# Headless box with a serial console: boot to multi-user, not graphical.target
chroot "$R" systemctl set-default multi-user.target
[ "$(readlink "$R/etc/systemd/system/default.target")" = /usr/lib/systemd/system/multi-user.target ] || {
    echo "error: default.target is not multi-user.target" >&2; exit 1; }

# debconf: plain-text prompts (no dialog/whiptail UI on the serial console).
# Stored in /var/cache/debconf/config.dat, which is what the installed system
# (install-rootfs) gets; on the read-only squashfs root /var/cache is a tmpfs,
# but apt/dpkg are not usable there anyway.
echo 'debconf debconf/frontend select Teletype' | chroot "$R" debconf-set-selections
grep -A3 '^Name: debconf/frontend$' "$R/var/cache/debconf/config.dat" | grep -q '^Value: Teletype$' || {
    echo "error: debconf/frontend is not Teletype" >&2; exit 1; }

# Per-machine state must be created on the target, not shared by all units.
# systemd mounts a transient tmpfs over an empty /etc/machine-id on a read-only root.
: > "$R/etc/machine-id"
rm -f "$R/var/lib/dbus/machine-id"
rm -rf "$R/var/lib/apt/lists/"* "$R/var/cache/apt/"*.bin "$R/var/cache/apt/archives/"*.deb
rm -f "$R/var/log/"*.log "$R/var/log/apt/"* "$R/var/log/alternatives.log"
