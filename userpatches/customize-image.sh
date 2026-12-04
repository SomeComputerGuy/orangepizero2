#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Armbian customize-image hook: runs chrooted in the image at the end of the build.
# Board-level configuration for the Orange Pi Zero2 print server. Keep everything here
# (not on the board) so a clean build reproduces the deployed state.
set -euo pipefail
RELEASE=$1; LINUXFAMILY=$2; BOARD=$3; BUILD_DESKTOP=$4

# Networking. The stack is Armbian's NETWORKING_STACK: systemd-networkd on minimal, NetworkManager
# on the server variant (BUILD_MINIMAL=no). Each Armbian network extension drops its netplan file
# before this script runs, so that file tells the stacks apart.
if [ -e /etc/netplan/10-dhcp-all-interfaces.yaml ]; then OPIZ2_NET=networkd
elif [ -e /etc/netplan/00-default-use-network-manager.yaml ]; then OPIZ2_NET=networkmanager
else OPIZ2_NET=none; echo "customize-image: no Armbian netplan config found, network tweaks skipped" >&2
fi

# 1. Do not hold boot for Wi-Fi: wait-online only needs one routable link (Ethernet usually).
# networkd only: NetworkManager-wait-online is disabled by Armbian, and on NetworkManager images
# networkd manages no link, so --any would only make systemd-networkd-wait-online time out.
if [ "$OPIZ2_NET" = networkd ]; then
mkdir -p /etc/systemd/system/systemd-networkd-wait-online.service.d
cat > /etc/systemd/system/systemd-networkd-wait-online.service.d/any-link.conf <<'CONF'
[Service]
ExecStart=
ExecStart=/usr/lib/systemd/systemd-networkd-wait-online --any
CONF
fi

# 2. Hardware watchdog: the sunxi wdt maximum is 16 s, so stay below it, also for reboots (a longer
# RebootWatchdogSec is refused with EINVAL and systemd then disarms the watchdog for the whole shutdown).
# The kernel stops a running watchdog in its reboot notifier, before device_shutdown(), unless
# watchdog.stop_on_reboot=0: keep it running so a reboot that hangs in the kernel (e.g. on a device lock
# left held by an earlier oops) still resets within 16 s. Power-off and halt are unaffected: systemd
# disarms the watchdog for them before it calls the kernel. Needs the image branch's TF-A watchdog fixes
# (SYSTEM_RESET restarts the counter, SYSTEM_OFF stops it) and the kernel's keepalive fix, or forced reboots hang.
mkdir -p /etc/systemd/system.conf.d
cat > /etc/systemd/system.conf.d/watchdog.conf <<'CONF'
[Manager]
RuntimeWatchdogSec=15
RebootWatchdogSec=15
CONF
if [ -f /boot/armbianEnv.txt ] && ! grep -q 'watchdog.stop_on_reboot=' /boot/armbianEnv.txt; then
	if grep -q '^extraargs=' /boot/armbianEnv.txt; then
		sed -i 's/^extraargs=\(.*\)$/extraargs=\1 watchdog.stop_on_reboot=0/' /boot/armbianEnv.txt
	else
		echo 'extraargs=watchdog.stop_on_reboot=0' >> /boot/armbianEnv.txt
	fi
elif [ ! -f /boot/armbianEnv.txt ]; then
	echo "customize-image: no /boot/armbianEnv.txt, watchdog.stop_on_reboot=0 not set" >&2
fi

# 2b. Out of memory: with 1 GB and zram swap, a process whose working set does not fit makes the kernel
# evict and refault pages (program text, swap) without end. Reclaim still makes progress, so the OOM killer
# never runs, systemd no longer gets to the watchdog and the board resets. The multi-gen LRU's thrashing
# prevention (Documentation/admin-guide/mm/multigen_lru.rst) calls the OOM killer when pages used within
# the last N ms cannot be kept in memory; 1000 is the value the kernel documentation gives.
cat > /etc/tmpfiles.d/opiz2-lru-gen-min-ttl.conf <<'CONF'
w /sys/kernel/mm/lru_gen/min_ttl_ms - - - - 1000
CONF

# DHCP: one identity (01:<MAC>) for U-Boot (netboot/PXE), kernel ip=dhcp and the OS. With the
# default DUID client ID, a server that keys leases by client ID (systemd-networkd's) refuses the
# OS its reserved address for the lease time after any U-Boot DHCP attempt.
# networkd: extends Armbian's all-eth-interfaces netplan definition (10-dhcp-all-interfaces.yaml).
if [ "$OPIZ2_NET" = networkd ]; then
cat > /etc/netplan/20-dhcp-identifier-mac.yaml <<'NETPLAN'
network:
  version: 2
  ethernets:
    all-eth-interfaces:
      dhcp-identifier: mac
NETPLAN
chmod 600 /etc/netplan/20-dhcp-identifier-mac.yaml
fi
# NetworkManager: netplan defines no Ethernet connection there (NM's automatic "Wired connection"
# profiles do DHCP), so set the same identity as a connection default for Ethernet devices. A
# zz- file loads last, so its section takes precedence. ipv6.dhcp-duid=ll matches Armbian's
# networkd DUIDType=link-layer.
if [ "$OPIZ2_NET" = networkmanager ]; then
mkdir -p /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/zz-30-opiz2-dhcp-identity.conf <<'CONF'
# Orange Pi Zero2: one DHCP identity (01:<MAC>) for U-Boot, the kernel's ip=dhcp and the OS.
[connection-opiz2-dhcp-identity]
match-device=type:ethernet
ipv4.dhcp-client-id=mac
ipv6.dhcp-duid=ll
CONF
fi

# 3. CUPS: reachable from the LAN, shared printers, web admin for the lpadmin group.
if command -v cupsd >/dev/null; then
	cupsctl --remote-admin --remote-any --share-printers 2>/dev/null || true
	systemctl enable cups cups-browsed ipp-usb avahi-daemon >/dev/null 2>&1 || true
fi

# 3b. Scan: ipp-usb serves the MFP's eSCL to the LAN (driverless scanning from Windows/macOS/iOS/
# Android/Linux), saned (socket-activated) shares the local SANE backends with private-range clients.
if [ -f /etc/ipp-usb/ipp-usb.conf ]; then
	sed -i -E 's/^(\s*interface\s*=\s*)loopback/\1all/' /etc/ipp-usb/ipp-usb.conf
fi
if [ -f /etc/sane.d/saned.conf ]; then
	grep -qx '# opiz2: LAN clients' /etc/sane.d/saned.conf || cat >> /etc/sane.d/saned.conf <<'SANED'
# opiz2: LAN clients
10.0.0.0/8
172.16.0.0/12
192.168.0.0/16
fe80::/10
SANED
	systemctl enable saned.socket >/dev/null 2>&1 || true
fi
