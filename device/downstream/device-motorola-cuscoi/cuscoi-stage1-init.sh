#!/bin/busybox ash
# Stage 1 init (/init and /pmos_init inside init_boot.img) for Motorola Edge 50 Fusion (cuscoi)
# Loads UFS + USB modules, maps dynamic super/system_a + 4K nested GPT, then loads
# /boot/initramfs-extra from pmOS_boot and jumps to Stage 2 (/init_2nd.sh).
# shellcheck disable=SC1091

set -a

IN_CI="false"
LOG_PREFIX="[pmOS-rd]"

trap 'halt -f' USR1
trap 'poweroff -f' USR2
trap 'reboot -f' TERM

[ -e /hooks/10-verbose-initfs.sh ] && set -x
[ -e /hooks/05-ci.sh ] && IN_CI="true"

[ -e /etc/unudhcpd.conf ] && . /etc/unudhcpd.conf
. ./init_functions.sh
. /usr/share/misc/source_deviceinfo
[ -e /etc/os-release ] && . /etc/os-release
[ -e /usr/lib/os-release ] && . /usr/lib/os-release
VERSION="${VERSION:-unknown}"
INITRAMFS_PKG_VERSION="<<INITRAMFS_PKG_VERSION>>"

export PATH=/usr/bin:/bin:/usr/sbin:/sbin
/bin/busybox --install -s
/bin/busybox-extras --install -s

mount_proc_sys_dev

# Prevent 60s request_firmware sysfs fallback stalls from Android bootconfig
echo 0 > /proc/sys/kernel/firmware_config/force_sysfs_fallback 2>/dev/null || true
echo 1 > /sys/class/firmware/timeout 2>/dev/null || true

parse_cmdline < /proc/cmdline
setup_log
echo "  << PMOS STAGE 1 (cuscoi init_boot) >>"
echo "initramfs version: $INITRAMFS_PKG_VERSION"
setup_firmware_path

# If unified initramfs is used, jump directly to Stage 2
jump_init_2nd

echo "Loading initramfs-extra..."

setup_mdev

# Load Stage 1 modules in topological order so BusyBox modprobe/insmod loads everything cleanly
_kver="$(uname -r)"
if [ -r /lib/modules/initramfs.paths ]; then
	while IFS= read -r _rel || [ -n "$_rel" ]; do
		case "$_rel" in
			""|\#*) continue ;;
		esac
		_base="${_rel##*/}"
		_name="${_base%.ko}"
		modprobe -q "$_name" 2>/dev/null || insmod "/lib/modules/$_kver/$_rel" 2>/dev/null || true
	done < /lib/modules/initramfs.paths
else
	_mod_list=""
	[ -r /lib/modules/initramfs.load ] && _mod_list=/lib/modules/initramfs.load
	[ -z "$_mod_list" ] && [ -r /usr/lib/modules/initramfs.load ] && _mod_list=/usr/lib/modules/initramfs.load
	if [ -n "$_mod_list" ]; then
		while IFS= read -r _m || [ -n "$_m" ]; do
			case "$_m" in
				""|\#*) continue ;;
			esac
			modprobe -q "$_m" 2>/dev/null || true
		done < "$_mod_list"
	fi
fi
for _m in phy-qcom-ufs phy-qcom-ufs-qmp-v4-waipio phy-qcom-ufs-qrbtc-sdm845 ufs-qcom phy-msm-snps-hs phy-msm-ssusb-qmp dwc3-msm loop; do
	modprobe -q "$_m" 2>/dev/null || true
done
mdev -s 2>/dev/null || true

setup_usb_network
start_unudhcpd

# Retry USB NCM gadget if dwc3-msm UDC registered asynchronously
if [ -z "$(cat /sys/kernel/config/usb_gadget/g1/UDC 2>/dev/null || true)" ]; then
	_u=0
	while [ "$_u" -lt 25 ]; do
		[ -n "$(ls /sys/class/udc 2>/dev/null)" ] && break
		sleep 0.2
		_u=$((_u + 1))
	done
	if [ -n "$(ls /sys/class/udc 2>/dev/null)" ]; then
		rm -f /tmp/_setup_usb_network
		setup_usb_network || true
		start_unudhcpd || true
	fi
fi

if [ "$IN_CI" = "false" ]; then
	setup_framebuffer
fi

# Wait up to 15s for UFS super partition and map Slot 0 dynamic system_a + 4K GPT subpartitions
_resolve_super() {
	if [ -b /dev/disk/by-partlabel/super ]; then
		readlink -f /dev/disk/by-partlabel/super 2>/dev/null || true
		return
	fi
	_hit="$(grep -l -E '^PARTNAME=super$' /sys/class/block/*/uevent 2>/dev/null | head -n 1 || true)"
	if [ -n "$_hit" ]; then
		_dev="${_hit#/sys/class/block/}"
		_dev="/dev/${_dev%/uevent}"
		[ -b "$_dev" ] && echo "$_dev"
	fi
}

_super_real=""
_w=0
while [ "$_w" -lt 75 ]; do
	mdev -s 2>/dev/null || true
	_super_real="$(_resolve_super)"
	[ -b "$_super_real" ] && break
	sleep 0.2
	_w=$((_w + 1))
done

if [ ! -e /dev/mapper/system_a ] && [ -b "$_super_real" ] && command -v make-dynpart-mappings >/dev/null 2>&1; then
	echo "Mapping dynamic partitions from $_super_real (slot 0)..."
	make-dynpart-mappings "$_super_real" 0 || true
	command -v dmsetup >/dev/null 2>&1 && dmsetup mknodes 2>/dev/null || true
	mdev -s 2>/dev/null || true
fi

if [ -e /dev/mapper/system_a ] && [ -z "$(blkid --label pmOS_boot 2>/dev/null)" ]; then
	_sys_a="$(readlink -f /dev/mapper/system_a 2>/dev/null || echo /dev/mapper/system_a)"
	_sec="${deviceinfo_rootfs_image_sector_size:-4096}"
	_loop="$(losetup --show -Pf --direct-io=on --sector-size "$_sec" "$_sys_a" 2>/dev/null || losetup --show -Pf --sector-size "$_sec" "$_sys_a" 2>/dev/null || true)"
	if [ -n "$_loop" ]; then
		mdev -s 2>/dev/null || true
		sleep 0.2
		mdev -s 2>/dev/null || true
		if [ -n "$(blkid --label pmOS_boot 2>/dev/null)" ] && [ -n "$(blkid --label pmOS_root 2>/dev/null)" ]; then
			SUBPARTITION_DEV="$_sys_a"
			SUBPARTITION_LOOP="$_loop"
			find_boot_partition
			find_root_partition
		else
			losetup -d "$_loop" 2>/dev/null || true
		fi
	fi
fi

mount_subpartitions

wait_boot_partition
mount_boot_partition /boot
extract_initramfs_extra /boot/initramfs-extra
umount /boot

killall mdev 2>/dev/null || kill mdev 2>/dev/null || true

jump_init_2nd

echo "$LOG_PREFIX ERROR: /init_2nd.sh not found!"
echo "$LOG_PREFIX For more information, see <https://postmarketos.org/debug-shell>"
fail_halt_boot
