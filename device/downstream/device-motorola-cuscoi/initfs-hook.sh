#!/bin/busybox ash
# Dual-boot Slot A (system_a in super) helper for Motorola Edge 50 Fusion (cuscoi)
# 1. Disables 60s kernel firmware sysfs fallback stalls and loads initramfs modules
#    (init.sh skips load_modules when jumping straight to init_2nd.sh).
# 2. Brings up USB NCM gadget if dwc3-msm probed after init_2nd.sh's early setup_usb_network.
# 3. Waits for UFS super partition, maps slot 0 (system_a), and exposes 4K GPT subpartitions.

[ -r /usr/share/deviceinfo/deviceinfo ] && . /usr/share/deviceinfo/deviceinfo

# Prevent 60s request_firmware sysfs fallback stalls on Android GKI cmdline/bootconfig
echo 0 > /proc/sys/kernel/firmware_config/force_sysfs_fallback 2>/dev/null || true
echo 1 > /sys/class/firmware/timeout 2>/dev/null || true

# Stage 2 skips load_modules in init.sh; explicitly modprobe initramfs.load + UFS/USB/loop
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
for _m in phy-qcom-ufs phy-qcom-ufs-qmp-v4-waipio ufs-qcom phy-msm-snps-hs phy-msm-ssusb-qmp dwc3-msm loop; do
	modprobe -q "$_m" 2>/dev/null || true
done

udevadm trigger --action=add 2>/dev/null || true
udevadm settle --timeout=5 2>/dev/null || true

# Retry USB NCM gadget if UDC appeared after dwc3-msm loaded
if [ -z "$(cat /sys/kernel/config/usb_gadget/g1/UDC 2>/dev/null || true)" ]; then
	_u=0
	while [ "$_u" -lt 25 ]; do
		[ -n "$(ls /sys/class/udc 2>/dev/null)" ] && break
		sleep 0.2
		_u=$((_u + 1))
	done
	if [ -n "$(ls /sys/class/udc 2>/dev/null)" ]; then
		if ! command -v setup_usb_network >/dev/null 2>&1 && [ -r /init_functions.sh ]; then
			. /init_functions.sh
			[ -r /usr/share/misc/source_deviceinfo ] && . /usr/share/misc/source_deviceinfo
		fi
		if command -v setup_usb_network >/dev/null 2>&1; then
			rm -f /tmp/_setup_usb_network
			setup_usb_network || true
			start_unudhcpd || true
		fi
	fi
fi

# Wait up to 15s for UFS super partition (by-partlabel or /sys/class/block PARTNAME=super)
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
	_super_real="$(_resolve_super)"
	[ -b "$_super_real" ] && break
	sleep 0.2
	_w=$((_w + 1))
done

if [ ! -e /dev/mapper/system_a ] && [ -b "$_super_real" ] && command -v make-dynpart-mappings >/dev/null 2>&1; then
	make-dynpart-mappings "$_super_real" 0 || true
	command -v dmsetup >/dev/null 2>&1 && dmsetup mknodes 2>/dev/null || true
	udevadm settle --timeout=5 2>/dev/null || true
fi

if [ -e /dev/mapper/system_a ] && [ -z "$(blkid --label pmOS_root 2>/dev/null)" ]; then
	_sys_a="$(readlink -f /dev/mapper/system_a 2>/dev/null || echo /dev/mapper/system_a)"
	_parts="$(fdisk -l "$_sys_a" 2>/dev/null | grep -cE '^ +[0-9]|^'"$_sys_a" || true)"
	if [ "${_parts:-0}" -ne 2 ]; then
		_sec="${deviceinfo_rootfs_image_sector_size:-4096}"
		_loop="$(losetup --show -Pf --direct-io=on --sector-size "$_sec" "$_sys_a" 2>/dev/null || losetup --show -Pf --sector-size "$_sec" "$_sys_a" 2>/dev/null || true)"
		if [ -n "$_loop" ]; then
			udevadm settle --timeout=5 2>/dev/null || true
			if [ -n "$(blkid --label pmOS_root 2>/dev/null)" ] || [ -n "$(blkid --match-token TYPE=crypto_LUKS 2>/dev/null)" ]; then
				# Expand nested GPT partition 2 (pmOS_root) to fill system_a if free space remains
				if command -v parted >/dev/null 2>&1 && parted -s "$_loop" print free 2>/dev/null | tail -n2 | head -n1 | grep -qi "free space"; then
					parted -f -s "$_loop" resizepart 2 100% 2>/dev/null || true
					losetup -d "$_loop" 2>/dev/null || true
					(losetup --show -Pf --direct-io=on --sector-size "$_sec" "$_sys_a" || losetup --show -Pf --sector-size "$_sec" "$_sys_a") >/dev/null 2>&1 || true
					udevadm settle --timeout=5 2>/dev/null || true
				fi
			else
				losetup -d "$_loop" 2>/dev/null || true
			fi
		fi
	fi
fi
