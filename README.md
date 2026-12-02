# device-motorola-cuscoi

Out-of-tree Nura / postmarketOS device port packages for **Motorola Edge 50 Fusion** (`motorola-cuscoi`, Qualcomm SM6450).

## Repositories

- [`Programivan/device-motorola-cuscoi`](https://github.com/Programivan/device-motorola-cuscoi) — Out-of-tree `pmaports` packages (`device-motorola-cuscoi`, `firmware-motorola-cuscoi`, `linux-motorola-cuscoi`) and release tarballs (`v1.0-cuscoi`).
- [`Programivan/linux-motorola-cuscoi`](https://github.com/Programivan/linux-motorola-cuscoi) — Downstream GKI 6.6.118 kernel source (`cuscoi_gki_defconfig`) and kernel/DTB/modules archive (`v6.6.118-cuscoi`).
- [`Programivan/pmaports`](https://github.com/Programivan/pmaports) — Ready-to-use `pmaports` tree with `motorola-cuscoi` integrated.
- [`Programivan/pmbootstrap`](https://github.com/Programivan/pmbootstrap) — `pmbootstrap` fork with `init_boot_a` (`flash_initboot`), `deviceinfo_boot_size` / `deviceinfo_rootfs_image_max_size`, and `mkfs.ext4 -m 1` support for A/B dynamic partitions.

## Quick Start (`pmbootstrap`)

Using [`Programivan/pmbootstrap`](https://github.com/Programivan/pmbootstrap) and [`Programivan/pmaports`](https://github.com/Programivan/pmaports) (cloned automatically by `pmbootstrap init`):

```bash
git clone https://github.com/Programivan/pmbootstrap.git
cd pmbootstrap

./pmbootstrap.py init
# Choose channel: edge
# Choose vendor: motorola
# Choose device codename: cuscoi

./pmbootstrap.py install
```

### Out-of-tree usage with an existing `pmaports` checkout

If you already maintain your own `pmaports` tree:

```bash
git clone https://github.com/Programivan/device-motorola-cuscoi.git
./device-motorola-cuscoi/scripts/install-into-pmaports.sh /path/to/pmaports
```

> Note: Building/flashing for `motorola-cuscoi` requires the patches in [`Programivan/pmbootstrap`](https://github.com/Programivan/pmbootstrap) for `init_boot_a` flashing and `216 MiB` boot / `2552 MiB` rootfs sizing.

## Flashing (Fastboot / FastbootD)

Put the phone into bootloader (`fastboot`) mode on **Slot A** (`boot_a`, `init_boot_a`, `system_a`):

```bash
./pmbootstrap.py flasher flash_kernel
```

This flashes:
- `boot_a`: standalone header v4 image with kernel, DTB (`parrot-cuscoi.dtb`), cmdline, and AVB `boot` footer.
- `init_boot_a`: header v4 8 MiB `lz4 -l` Stage 1 ramdisk (`cuscoi-stage1-init.sh` + Stage 1 kernel modules + `initramfs-extra`) with AVB `init_boot` footer.
- `vendor_boot_a` and all `_b` / `userdata` partitions are left untouched.

Then reboot into fastbootd (`fastboot reboot fastboot`) if `system_a` is a dynamic logical partition, and flash the rootfs (`2552 MiB` ext4):

```bash
./pmbootstrap.py flasher flash_rootfs
fastboot reboot
```

Once booted, USB networking (RNDIS) is reachable at `172.16.42.1`.

## Package Layout

- `device/downstream/device-motorola-cuscoi` — `deviceinfo`, Stage 1/2 split `mkinitfs` hook (`cuscoi-avb-footer.sh`), OpenRC hardware service (`cuscoi-hw.initd`), firmware loader rules, display/audio/env configuration.
- `device/downstream/firmware-motorola-cuscoi` — Device firmware package (release tarball hosted in `v1.0-cuscoi`).
- `device/downstream/linux-motorola-cuscoi` — Kernel `APKBUILD` + `config-motorola-cuscoi.aarch64` (release tarball hosted in [`v6.6.118-cuscoi`](https://github.com/Programivan/linux-motorola-cuscoi/releases/tag/v6.6.118-cuscoi)).
