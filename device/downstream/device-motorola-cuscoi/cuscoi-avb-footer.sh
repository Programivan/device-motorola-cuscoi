#!/bin/sh
set -eu

# boot-deploy runs deviceinfo_mkinitfs_postprocess with "$work_dir/$initfs_filename"
# immediately after create_bootimg, before copying images to /boot.
_initfs_path="${1:-}"
[ -n "$_initfs_path" ] && [ -f "$_initfs_path" ] || exit 0
_work_dir="$(dirname "$_initfs_path")"
_kernel="$_work_dir/vmlinuz"
_extra="$_work_dir/initramfs-extra"
[ -f "$_kernel" ] || exit 0

_tmp="$(mktemp -d)"
trap 'rm -rf "$_tmp"' EXIT

# Unpack Stage 1 initramfs (supports lz4 frame/legacy or gzip) into _tmp/s1
mkdir -p "$_tmp/s1" "$_tmp/s2"
if lz4 -dc "$_initfs_path" > "$_tmp/s1.cpio" 2>/dev/null; then
	:
elif gzip -dc "$_initfs_path" > "$_tmp/s1.cpio" 2>/dev/null; then
	:
else
	cp "$_initfs_path" "$_tmp/s1.cpio"
fi
(cd "$_tmp/s1" && cpio -idmu < "$_tmp/s1.cpio" >/dev/null 2>&1)
rm -f "$_tmp/s1.cpio"

if [ -f "$_extra" ]; then
	gzip -dc "$_extra" | (cd "$_tmp/s2" && cpio -idmu >/dev/null 2>&1)
fi

python3 - "$_tmp/s1" "$_tmp/s2" <<'PYEOF'
import os
import shutil
import struct
import subprocess
import sys

s1, s2 = sys.argv[1], sys.argv[2]

EXCLUDED = {
    "gh_virt_wdt",
    "qcom_wdt_core",
    "qcom_dload_mode",
    "goodix_brl_mmi",
    "focaltech_v3_4",
    "touchscreen_mmi",
    "msm_drm",
    "drm_display_helper",
    "qcom_spmi_wled",
}

STAGE1_BINS = {
    "busybox",
    "busybox-extras",
    "blkid",
    "losetup",
    "dmsetup",
    "make-dynpart-mappings",
    "unudhcpd",
    "iskey",
    "beebzzr",
}

STAGE1_BIN_LINKS = {"sh", "ash", "ln"}

def norm(name):
    return name.replace("-", "_")

def elf64_needed(path):
    try:
        with open(path, "rb") as f:
            hdr = f.read(64)
            if len(hdr) < 64 or hdr[:5] != b"\x7fELF\x02":
                return []
            phoff = struct.unpack("<Q", hdr[32:40])[0]
            phentsz, phnum = struct.unpack("<HH", hdr[54:58])
            shoff = struct.unpack("<Q", hdr[40:48])[0]
            shentsz, shnum = struct.unpack("<HH", hdr[58:62])
            f.seek(phoff)
            phdrs = f.read(phentsz * phnum)
            dyn_off = dyn_sz = 0
            for i in range(phnum):
                pt, pf, off, va, pa, fsz, msz, al = struct.unpack("<IIQQQQQQ", phdrs[i*phentsz:(i+1)*phentsz])
                if pt == 2:  # PT_DYNAMIC
                    dyn_off, dyn_sz = off, fsz
                    break
            if not dyn_sz:
                return []
            # Find .dynstr section by SHT_STRTAB / dynamic strtab vaddr->offset via PT_LOAD
            loads = []
            for i in range(phnum):
                pt, pf, off, va, pa, fsz, msz, al = struct.unpack("<IIQQQQQQ", phdrs[i*phentsz:(i+1)*phentsz])
                if pt == 1:  # PT_LOAD
                    loads.append((va, va + fsz, off))
            f.seek(dyn_off)
            dyn = f.read(dyn_sz)
            strtab_va = None
            needed_offs = []
            for i in range(0, len(dyn), 16):
                tag, val = struct.unpack("<qQ", dyn[i:i+16])
                if tag == 0:
                    break
                elif tag == 5:  # DT_STRTAB
                    strtab_va = val
                elif tag == 1:  # DT_NEEDED
                    needed_offs.append(val)
            if strtab_va is None or not needed_offs:
                return []
            strtab_off = None
            for va0, va1, foff in loads:
                if va0 <= strtab_va < va1:
                    strtab_off = foff + (strtab_va - va0)
                    break
            if strtab_off is None:
                return []
            out = []
            for noff in needed_offs:
                f.seek(strtab_off + noff)
                buf = f.read(256)
                out.append(buf.split(b"\x00", 1)[0].decode("utf-8", errors="ignore"))
            return out
    except OSError:
        return []

def unmerge_dir(root, top_name, rel_target):
    top = os.path.join(root, top_name)
    if os.path.islink(top):
        os.unlink(top)
    os.makedirs(top, exist_ok=True)
    return os.path.join(root, rel_target)

def move_to_s2(src_rel):
    src = os.path.join(s1, src_rel)
    if not os.path.lexists(src):
        return
    dst = os.path.join(s2, src_rel)
    if os.path.lexists(dst):
        if os.path.isdir(src) and not os.path.islink(src):
            shutil.copytree(src, dst, symlinks=True, dirs_exist_ok=True)
            shutil.rmtree(src, ignore_errors=True)
        else:
            os.unlink(src)
        return
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.move(src, dst)

s1_ubin = unmerge_dir(s1, "bin", "usr/bin")
unmerge_dir(s1, "sbin", "usr/bin")
s1_ulib = unmerge_dir(s1, "lib", "usr/lib")
s2_ubin = unmerge_dir(s2, "bin", "usr/bin")
unmerge_dir(s2, "sbin", "usr/bin")
s2_ulib = unmerge_dir(s2, "lib", "usr/lib")

# Move Stage-2-only trees and files out of Stage 1 so Stage 1 stays <= 8 MiB
for rel_tree in (
    "etc/fonts",
    "etc/plymouth",
    "etc/udev",
    "usr/lib/udev",
    "usr/share/consolefonts",
    "usr/share/libinput",
    "usr/share/plymouth",
    "usr/share/themes",
    "init_2nd.sh",
    "init_functions_2nd.sh",
):
    move_to_s2(rel_tree)

# Move non-Stage-1 binaries out of Stage 1 into s2/usr/bin and keep only Stage 1 bins + needed .so libs
for bdir_rel in ("usr/bin", "usr/sbin", "bin", "sbin"):
    bdir = os.path.join(s1, bdir_rel)
    if not os.path.isdir(bdir):
        continue
    for fn in list(os.listdir(bdir)):
        if fn in STAGE1_BINS or fn in STAGE1_BIN_LINKS:
            continue
        move_to_s2(os.path.join(bdir_rel, fn))

# Ensure /bin/{busybox,busybox-extras,sh,ash,ln} exist in s1/bin as real entries
for b in ("busybox", "busybox-extras"):
    src = os.path.join(s1_ubin, b)
    if not os.path.exists(src) and os.path.exists(f"/usr/bin/{b}"):
        src = f"/usr/bin/{b}"
    if os.path.exists(src):
        dst = os.path.join(s1, "bin", b)
        if os.path.islink(dst) or os.path.exists(dst):
            os.unlink(dst)
        shutil.copy2(os.path.realpath(src), dst)
        os.chmod(dst, 0o755)
for link_name in STAGE1_BIN_LINKS:
    lp = os.path.join(s1, "bin", link_name)
    if os.path.lexists(lp):
        os.unlink(lp)
    os.symlink("busybox", lp)

# Compute transitive ELF DT_NEEDED closure of Stage 1 binaries across s1/usr/lib & s1/lib
lib_search = [os.path.join(s1, "usr/lib"), os.path.join(s1, "lib")]
keep_libs = set()
queue = []
for bdir_rel in ("usr/bin", "bin"):
    bdir = os.path.join(s1, bdir_rel)
    if os.path.isdir(bdir):
        for fn in os.listdir(bdir):
            fp = os.path.join(bdir, fn)
            if os.path.isfile(fp) and not os.path.islink(fp):
                queue.extend(elf64_needed(fp))

def resolve_in_s1_lib(libname):
    for d in lib_search:
        p = os.path.join(d, libname)
        if os.path.lexists(p):
            return d, p
    return None, None

while queue:
    lib = queue.pop(0)
    if lib in keep_libs:
        continue
    d, p = resolve_in_s1_lib(lib)
    if not p:
        continue
    keep_libs.add(lib)
    real = os.path.realpath(p)
    if os.path.islink(p):
        target_name = os.path.basename(real)
        keep_libs.add(target_name)
    for dep in elf64_needed(real):
        if dep not in keep_libs:
            queue.append(dep)
    if "musl" in lib:
        keep_libs.update(("ld-musl-aarch64.so.1", "libc.musl-aarch64.so.1"))

# Move unused shared libs from s1/usr/lib (and non-module s1/lib) to s2/usr/lib
if os.path.isdir(s1_ulib):
    for fn in list(os.listdir(s1_ulib)):
        if fn in ("modules",):
            continue
        fp = os.path.join(s1_ulib, fn)
        if os.path.isfile(fp) or os.path.islink(fp):
            if fn not in keep_libs:
                move_to_s2(os.path.join("usr/lib", fn))

for lib_name in list(os.listdir(s1_ulib)) if os.path.isdir(s1_ulib) else []:
    if "musl" in lib_name:
        src = os.path.join(s1_ulib, lib_name)
        dst = os.path.join(s1, "lib", lib_name)
        if not os.path.lexists(dst):
            shutil.copy2(os.path.realpath(src), dst)

# Enforce cuscoi-stage1-init.sh as /init and /pmos_init
_mk_dir = os.environ.get("CUSCOI_MKINITFS_DIR", "/usr/share/mkinitfs")
s1_init_src = os.path.join(_mk_dir, "cuscoi-stage1-init.sh")
if os.path.exists(s1_init_src):
    for p in (os.path.join(s1, "init"), os.path.join(s1, "pmos_init")):
        if os.path.lexists(p):
            os.unlink(p)
    shutil.copy2(s1_init_src, os.path.join(s1, "init"))
    os.chmod(os.path.join(s1, "init"), 0o755)
    os.symlink("init", os.path.join(s1, "pmos_init"))
for unwanted in ("init", "pmos_init"):
    up = os.path.join(s2, unwanted)
    if os.path.lexists(up):
        os.unlink(up)

# Locate kver from CUSCOI_MODULES_DIR (/usr/lib/modules) or Stage 1
sys_mods_dir = os.environ.get("CUSCOI_MODULES_DIR", "/usr/lib/modules")
kver = ""
for cand in (sys_mods_dir, os.path.join(s1, "lib/modules"), os.path.join(s1, "usr/lib/modules")):
    if os.path.isdir(cand):
        dirs = [d for d in os.listdir(cand) if os.path.isdir(os.path.join(cand, d))]
        if dirs:
            kver = sorted(dirs)[-1]
            break

if kver:
    host_kdir = os.path.join(sys_mods_dir, kver)
    dep_file = os.path.join(host_kdir, "modules.dep")
    dep_map = {}
    if os.path.exists(dep_file):
        with open(dep_file) as f:
            for line in f:
                line = line.strip()
                if ":" not in line:
                    continue
                k, v = line.split(":", 1)
                m = norm(os.path.basename(k)[:-3])
                dep_map[m] = (k, [norm(os.path.basename(x)[:-3]) for x in v.split() if x])

    # Read Stage 1 seed module list
    seeds = []
    seed_cfg = os.path.join(_mk_dir, "cuscoi-stage1.modules")
    if os.path.exists(seed_cfg):
        with open(seed_cfg) as f:
            for line in f:
                line = line.split("#", 1)[0].strip()
                if line:
                    seeds.append(line)

    s1_order = []
    s1_set = set()
    def add_s1(m_raw):
        m = norm(m_raw)
        if m in s1_set or m in EXCLUDED or m not in dep_map:
            return
        rel_ko, deps = dep_map[m]
        for d in deps:
            add_s1(d)
        if os.path.exists(os.path.join(host_kdir, rel_ko)):
            s1_set.add(m)
            s1_order.append((m, rel_ko))

    for sm in seeds:
        add_s1(sm)

    # Gather all existing Stage 1 + Stage 2 modules (so Stage 2 gets everything non-Stage-1)
    s2_kdir = os.path.join(s2, "lib/modules", kver)
    os.makedirs(s2_kdir, exist_ok=True)

    all_kos = {}
    for root_base in (
        os.path.join(s1, "lib/modules", kver),
        os.path.join(s1, "usr/lib/modules", kver),
        os.path.join(s2, "lib/modules", kver),
        os.path.join(s2, "usr/lib/modules", kver),
    ):
        if os.path.isdir(root_base):
            for dp, _, fns in os.walk(root_base):
                for fn in fns:
                    if fn.endswith(".ko"):
                        m = norm(fn[:-3])
                        if m in EXCLUDED:
                            continue
                        rel = os.path.relpath(os.path.join(dp, fn), root_base)
                        all_kos[m] = (rel, os.path.join(dp, fn))

    # Build clean Stage 1 modules tree and remove duplicate usr/lib/modules in s1
    clean_s1_mod = os.path.join(s1, "lib/modules_clean")
    os.makedirs(os.path.join(clean_s1_mod, kver), exist_ok=True)
    for mf in ("modules.builtin", "modules.builtin.modinfo", "modules.order"):
        mp = os.path.join(host_kdir, mf)
        if os.path.exists(mp):
            shutil.copy2(mp, os.path.join(clean_s1_mod, kver, mf))
    for m, rel_ko in s1_order:
        src_ko = os.path.join(host_kdir, rel_ko)
        dst_ko = os.path.join(clean_s1_mod, kver, rel_ko)
        os.makedirs(os.path.dirname(dst_ko), exist_ok=True)
        shutil.copy2(src_ko, dst_ko)
    with open(os.path.join(clean_s1_mod, "initramfs.paths"), "w") as fp, \
         open(os.path.join(clean_s1_mod, "initramfs.load"), "w") as fl:
        for m, rel_ko in s1_order:
            fp.write(rel_ko + "\n")
            fl.write(m + "\n")

    # Build clean Stage 2 combined modules tree for depmod, then keep non-Stage-1 modules + combined metadata in s2
    comb_s2 = os.path.join(os.path.dirname(s2), "comb_s2_mods")
    os.makedirs(os.path.join(comb_s2, "lib/modules", kver), exist_ok=True)
    for mf in ("modules.builtin", "modules.builtin.modinfo", "modules.order"):
        mp = os.path.join(host_kdir, mf)
        if os.path.exists(mp):
            shutil.copy2(mp, os.path.join(comb_s2, "lib/modules", kver, mf))

    s2_only_rels = []
    for m, (rel, src_path) in all_kos.items():
        rel_use = dep_map[m][0] if m in dep_map else rel
        src_use = os.path.join(host_kdir, rel_use) if os.path.exists(os.path.join(host_kdir, rel_use)) else src_path
        dst_comb = os.path.join(comb_s2, "lib/modules", kver, rel_use)
        os.makedirs(os.path.dirname(dst_comb), exist_ok=True)
        shutil.copy2(src_use, dst_comb)
        if m not in s1_set:
            s2_only_rels.append((rel_use, src_use))

    shutil.rmtree(os.path.join(s1, "lib/modules"), ignore_errors=True)
    shutil.rmtree(os.path.join(s1, "usr/lib/modules"), ignore_errors=True)
    shutil.move(clean_s1_mod, os.path.join(s1, "lib/modules"))
    subprocess.run(["depmod", "-a", "-b", s1, kver], check=True)

    shutil.rmtree(os.path.join(s2, "lib/modules"), ignore_errors=True)
    shutil.rmtree(os.path.join(s2, "usr/lib/modules"), ignore_errors=True)
    os.makedirs(s2_kdir, exist_ok=True)
    subprocess.run(["depmod", "-a", "-b", comb_s2, kver], check=True)
    comb_kdir = os.path.join(comb_s2, "lib/modules", kver)
    for fn in os.listdir(comb_kdir):
        fp = os.path.join(comb_kdir, fn)
        if os.path.isfile(fp) and not fn.endswith(".ko"):
            shutil.copy2(fp, os.path.join(s2_kdir, fn))
    for rel_use, src_use in s2_only_rels:
        dst_s2 = os.path.join(s2_kdir, rel_use)
        os.makedirs(os.path.dirname(dst_s2), exist_ok=True)
        shutil.copy2(src_use, dst_s2)
    shutil.rmtree(comb_s2, ignore_errors=True)
PYEOF

# Repack Stage 2 (gzip -9) and Stage 1 (lz4 -l --best for abl/vendor_ramdisk00 concatenation)
if [ -d "$_tmp/s2" ] && [ -n "$(ls -A "$_tmp/s2" 2>/dev/null || true)" ]; then
	(cd "$_tmp/s2" && find . -print0 | LC_ALL=C sort -z | cpio -0 -o -H newc -R 0:0 2>/dev/null | gzip -9 > "$_extra")
fi
(cd "$_tmp/s1" && find . -print0 | LC_ALL=C sort -z | cpio -0 -o -H newc -R 0:0 2>/dev/null | lz4 -l --best -c > "$_initfs_path")

_s1_bytes="$(wc -c < "$_initfs_path")"
if [ "$_s1_bytes" -gt 8380416 ]; then
	echo "ERROR: Stage 1 lz4 -l ramdisk (${_s1_bytes} B) exceeds 8 MiB init_boot limit!" >&2
	exit 1
fi

# Build exact cmdline for standalone boot.img
_cmdline=""
if command -v generate-kernel-cmdline >/dev/null 2>&1; then
	_cmdline="$(generate-kernel-cmdline | tr '\n' ' ' | xargs || true)"
fi
if [ -z "$_cmdline" ] && [ -f "${CUSCOI_MKINITFS_DIR:-/usr/share/mkinitfs}/cuscoi-cmdline.conf" ]; then
	_cmdline="$(grep -v '^[[:space:]]*#' "${CUSCOI_MKINITFS_DIR:-/usr/share/mkinitfs}/cuscoi-cmdline.conf" | tr '\n' ' ' | xargs)"
fi
if [ -f /etc/fstab ]; then
	_boot_uuid="$(awk '$1 !~ /^#/ && $2 == "/boot" {print $1; exit}' /etc/fstab 2>/dev/null || true)"
	_root_uuid="$(awk '$1 !~ /^#/ && $2 == "/" {print $1; exit}' /etc/fstab 2>/dev/null || true)"
	_root_opts="$(awk '$1 !~ /^#/ && $2 == "/" {print $4; exit}' /etc/fstab 2>/dev/null || true)"
	case "$_boot_uuid" in
		UUID=*) _cmdline="$_cmdline pmos_boot_uuid=${_boot_uuid#UUID=}" ;;
	esac
	case "$_root_uuid" in
		UUID=*) _cmdline="$_cmdline pmos_root_uuid=${_root_uuid#UUID=}" ;;
	esac
	[ -n "$_root_opts" ] && _cmdline="$_cmdline pmos_rootfsopts=$_root_opts"
fi

# Rebuild standalone header v4 boot.img (kernel Image only, NO embedded/attached ramdisk)
mkbootimg \
	--kernel "$_kernel" \
	--header_version 4 \
	--os_version 16.0.0 \
	--os_patch_level 2026-06 \
	--cmdline "$_cmdline" \
	--base 0x00000000 \
	--kernel_offset 0x00008000 \
	--ramdisk_offset 0x01000000 \
	--tags_offset 0x00000100 \
	--dtb_offset 0x01f00000 \
	--pagesize 4096 \
	-o "$_work_dir/boot.img"

avbtool add_hash_footer \
	--image "$_work_dir/boot.img" \
	--partition_size 100663296 \
	--partition_name boot \
	--algorithm NONE

# Build header v4 init_boot.img (Stage 1 lz4 -l ramdisk) and install alongside boot.img in /boot
mkbootimg \
	--header_version 4 \
	--os_version 16.0.0 \
	--os_patch_level 2026-06 \
	--ramdisk "$_initfs_path" \
	--pagesize 4096 \
	-o "$_work_dir/init_boot.img"

avbtool add_hash_footer \
	--image "$_work_dir/init_boot.img" \
	--partition_size 8388608 \
	--partition_name init_boot \
	--algorithm NONE

_out_boot="${BOOT_OUTPUT_DIR:-/boot}"
mkdir -p "$_out_boot"
cp -f "$_work_dir/init_boot.img" "$_out_boot/init_boot.img"

# Do not leave a 96 MiB bogus vendor_boot.img wasting pmOS_boot space
: > "$_work_dir/vendor_boot.img"
