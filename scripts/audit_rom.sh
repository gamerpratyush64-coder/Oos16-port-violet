#!/usr/bin/env bash
set -u

WORK_DIR="${WORK_DIR:-$PWD/work}"
AUD="$WORK_DIR/audit_mnt"
rm -rf "$WORK_DIR/base" "$WORK_DIR/donor" "$WORK_DIR/extracted" "$AUD"
mkdir -p "$WORK_DIR/base" "$WORK_DIR/donor" "$WORK_DIR/extracted/base" "$WORK_DIR/extracted/donor" "$AUD"

echo "=== [0] Unpacking Base (AxionOS violet) & Donor (OOS 16) for Read-Only Audit ==="
unzip -q "$WORK_DIR/downloads/base.zip" -d "$WORK_DIR/base"
unzip -q "$WORK_DIR/downloads/donor.zip" -d "$WORK_DIR/donor"

if [ -f "$WORK_DIR/base/payload.bin" ]; then
  for bp in boot dtbo vbmeta vbmeta_system vendor odm system system_ext product; do
    payload-dumper-go -p "$bp" -o "$WORK_DIR/extracted/base" "$WORK_DIR/base/payload.bin" >/dev/null 2>&1 || true
  done
else
  for img in boot.img dtbo.img vbmeta.img vbmeta_system.img vendor.img odm.img; do
    found=$(find "$WORK_DIR/base" -maxdepth 3 -type f -name "$img" | head -n 1)
    [ -n "$found" ] && cp -f "$found" "$WORK_DIR/extracted/base/$img"
  done
  for bp in vendor odm system system_ext product; do
    [ -f "$WORK_DIR/base/${bp}.new.dat.br" ] && brotli -d -f "$WORK_DIR/base/${bp}.new.dat.br" -o "$WORK_DIR/base/${bp}.new.dat"
    if [ -f "$WORK_DIR/base/${bp}.new.dat" ] && [ -f "$WORK_DIR/base/${bp}.transfer.list" ]; then
      python3 - "$WORK_DIR/base/${bp}.transfer.list" "$WORK_DIR/base/${bp}.new.dat" "$WORK_DIR/extracted/base/${bp}.img" << 'PY_SDAT'
import sys
tl, dat, outp = sys.argv[1], sys.argv[2], sys.argv[3]
BS = 4096
def rset(s):
    v = [int(x) for x in s.split(",")]
    return [(v[i], v[i+1]) for i in range(1, len(v), 2)]
with open(tl) as f:
    ver = int(f.readline().strip()); f.readline()
    if ver >= 2: f.readline(); f.readline()
    cmds, mx = [], 0
    for ln in f:
        p = ln.strip().split(" ")
        if len(p) >= 2 and p[0] in ("new", "erase", "zero"):
            rs = rset(p[1])
            for b, e in rs: mx = max(mx, e)
            if p[0] == "new": cmds.append(rs)
with open(dat, "rb") as d, open(outp, "wb") as o:
    for rs in cmds:
        for b, e in rs:
            o.seek(b * BS); rem = (e - b) * BS
            while rem > 0:
                buf = d.read(min(rem, 4194304))
                if not buf: break
                o.write(buf); rem -= len(buf)
    o.truncate(mx * BS)
PY_SDAT
      rm -f "$WORK_DIR/base/${bp}.new.dat"
    fi
  done
fi

for fimg in "$WORK_DIR/extracted/base/"*.img; do
  [ -f "$fimg" ] || continue
  if file "$fimg" 2>/dev/null | grep -qi "Android sparse"; then
    simg2img "$fimg" "${fimg}.raw" && mv "${fimg}.raw" "$fimg"
  fi
done

payload-dumper-go -p system,system_ext,product,my_product,my_stock,my_manifest,my_region,my_heytap,my_bigball,my_carrier \
  -o "$WORK_DIR/extracted/donor" "$WORK_DIR/donor/payload.bin" >/dev/null 2>&1 || true

MOUNTED_DIRS=()
mount_or_extract() {
  local img="$1" dst="$2"
  [ -f "$img" ] || return 1
  mkdir -p "$dst"
  if mount -o ro,loop "$img" "$dst" 2>/dev/null || mount -t erofs -o ro,loop "$img" "$dst" 2>/dev/null; then
    MOUNTED_DIRS+=("$dst"); return 0
  fi
  extract.erofs -i "$img" -x -o "$dst" >/dev/null 2>&1 || return 1
}
cleanup() { for d in "${MOUNTED_DIRS[@]}"; do umount -l "$d" 2>/dev/null || true; done; }
trap cleanup EXIT

for p in vendor odm system system_ext product; do mount_or_extract "$WORK_DIR/extracted/base/${p}.img" "$AUD/base_${p}" || true; done
for p in system system_ext product my_product my_stock my_manifest; do mount_or_extract "$WORK_DIR/extracted/donor/${p}.img" "$AUD/donor_${p}" || true; done

BSYS="$AUD/base_system/system"; [ -d "$BSYS" ] || BSYS="$AUD/base_system"
DSYS="$AUD/donor_system/system"; [ -d "$DSYS" ] || DSYS="$AUD/donor_system"
BVEN="$AUD/base_vendor"

echo "==================== AUDIT REPORT START ===================="
echo "=== [1] FSTAB AUDIT (BOOT RAMDISK + VENDOR) ==="
RAMD="$WORK_DIR/ramdisk_audit"; mkdir -p "$RAMD"
python3 - "$WORK_DIR/extracted/base/boot.img" "$RAMD" << 'PY_BOOT'
import os, re, struct, subprocess, sys, zlib
bt, outd = sys.argv[1], sys.argv[2]
if not os.path.isfile(bt): print("BUG: base boot.img missing"); sys.exit(0)
data = open(bt, "rb").read()
if data[:8] != b"ANDROID!": print("BUG: boot.img bad magic"); sys.exit(0)
ksize, rsize, psize, hver = struct.unpack("<I", data[8:12])[0], struct.unpack("<I", data[16:20])[0], struct.unpack("<I", data[36:40])[0], struct.unpack("<I", data[40:44])[0]
print(f"boot.img header=v{hver} page={psize} kernel={ksize} ramdisk={rsize}")
koff, roff = psize, psize + ((ksize + psize - 1) // psize) * psize
kblob = data[koff:koff+ksize]; rawk = kblob
gi = kblob.find(b"\x1f\x8b\x08")
if gi != -1:
    try: rawk = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(kblob[gi:])
    except Exception: pass
for m in (b"\x02\x21\x4c\x18", b"\x04\x22\x4d\x18"):
    li = kblob.find(m)
    if li != -1 and rawk is kblob:
        p = subprocess.run(["lz4", "-dc"], input=kblob[li:], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if len(p.stdout) > 100000: rawk = p.stdout
vm = re.search(rb"Linux version [^\x00\n]{10,120}", rawk)
print("Kernel:", vm.group(0).decode("ascii", "ignore") if vm else "unknown")
for tok in (b"erofs_fill_super", b"userfaultfd", b"bpf_prog_load", b"f2fs_fill_super", b"blk_crypto"):
    print(f"  kernel_sym {tok.decode()}: {'YES' if tok in rawk else 'NO'}")
if rsize > 0:
    rblob = data[roff:roff+rsize]; dec = None
    if rblob[:2] == b"\x1f\x8b":
        try: dec = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(rblob)
        except Exception: pass
    elif rblob[:4] in (b"\x02\x21\x4c\x18", b"\x04\x22\x4d\x18"):
        dec = subprocess.run(["lz4", "-dc"], input=rblob, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout
    if dec: open(os.path.join(outd, "ramdisk.cpio"), "wb").write(dec)
PY_BOOT
if [ -f "$RAMD/ramdisk.cpio" ]; then
  (cd "$RAMD" && cpio -idm --quiet < ramdisk.cpio 2>/dev/null || true)
  echo "--- Ramdisk fstab ---"
  find "$RAMD" -type f -name "fstab*" -exec grep -HnE '^(system|system_ext|product|vendor|odm|/dev/block/.*userdata)' {} + 2>/dev/null || echo "  (no fstab in ramdisk)"
fi
echo "--- Vendor fstab ---"
find "$BVEN/etc" -maxdepth 2 -type f -name "fstab*" -exec grep -HnE '^(system|system_ext|product|vendor|odm|/dev/block/.*userdata)' {} + 2>/dev/null || echo "  (no fstab in vendor/etc)"

echo "=== [2] VNDK & API LEVEL AUDIT ==="
grep -E '^(ro\.vndk\.version|ro\.board\.api_level|ro\.product\.first_api_level|ro\.vendor\.build\.version\.(sdk|release))=' "$BVEN/build.prop" 2>/dev/null || true
echo "Base VNDK APEXes: $(ls "$AUD/base_system_ext/apex" 2>/dev/null | grep -i vndk | tr '\n' ' ' || echo NONE)"
echo "Donor VNDK APEXes: $(ls "$AUD/donor_system_ext/apex" 2>/dev/null | grep -i vndk | tr '\n' ' ' || echo NONE)"

echo "=== [3] 32-BIT vs 64-BIT ABI AUDIT ==="
grep -E '^(ro\.product\.cpu\.abilist|ro\.zygote)=' "$BSYS/build.prop" "$AUD/base_product/etc/build.prop" 2>/dev/null | sed 's/^/  BASE: /' | head -n 6 || true
grep -E '^(ro\.product\.cpu\.abilist|ro\.zygote)=' "$DSYS/build.prop" "$AUD/donor_my_product/build.prop" 2>/dev/null | sed 's/^/  DONOR: /' | head -n 6 || true
echo "Base vendor/bin/hw ELFs: 32-bit=$(find "$BVEN/bin/hw" -type f 2>/dev/null -exec file {} + | grep -c '32-bit' || true) | 64-bit=$(find "$BVEN/bin/hw" -type f 2>/dev/null -exec file {} + | grep -c '64-bit' || true)"
echo "Donor app_process32: $([ -f "$DSYS/bin/app_process32" ] && echo PRESENT || echo MISSING) | lib/*.so=$(ls "$DSYS/lib"/*.so 2>/dev/null | wc -l) | lib64/*.so=$(ls "$DSYS/lib64"/*.so 2>/dev/null | wc -l)"

echo "=== [4] MKFS.EROFS FILE-CONTEXTS TEST ==="
mkfs.erofs --version 2>&1 | head -n 1 || true
TDIR=$(mktemp -d); touch "$TDIR/testfile"; printf '/.* u:object_r:system_file:s0\n' > "$TDIR/fc"
if mkfs.erofs --mount-point="/" --file-contexts="$TDIR/fc" "$TDIR/t.img" "$TDIR" >/tmp/et.log 2>&1; then
  echo "mkfs.erofs --file-contexts: PASSED"
else
  echo "BUG: mkfs.erofs --file-contexts: FAILED"; head -n 4 /tmp/et.log || true
fi
rm -rf "$TDIR" /tmp/et.log

echo "=== [5] SEPOLICY (SECILC) AUDIT ==="
V_SEPOL=$(tr -d '[:space:]' < "$BVEN/etc/selinux/plat_sepolicy_vers.txt" 2>/dev/null || true)
echo "Vendor plat_sepolicy_vers: ${V_SEPOL:-UNKNOWN} | Donor mapping: $([ -f "$DSYS/etc/selinux/mapping/${V_SEPOL}.cil" ] && echo YES || echo NO) | Base mapping: $([ -f "$BSYS/etc/selinux/mapping/${V_SEPOL}.cil" ] && echo YES || echo NO)"
if command -v secilc >/dev/null 2>&1 && [ -n "$V_SEPOL" ]; then
  MAP_CIL="$DSYS/etc/selinux/mapping/${V_SEPOL}.cil"; [ -f "$MAP_CIL" ] || MAP_CIL="$BSYS/etc/selinux/mapping/${V_SEPOL}.cil"
  CIL_ARGS=()
  for cf in "$DSYS/etc/selinux/plat_sepolicy.cil" "$MAP_CIL" "$DSYS/etc/selinux/mapping/${V_SEPOL}.compat.cil" "$AUD/donor_system_ext/etc/selinux/system_ext_sepolicy.cil" "$AUD/donor_system_ext/etc/selinux/mapping/${V_SEPOL}.cil" "$AUD/donor_product/etc/selinux/product_sepolicy.cil" "$AUD/donor_product/etc/selinux/mapping/${V_SEPOL}.cil" "$BVEN/etc/selinux/vendor_sepolicy.cil" "$BVEN/etc/selinux/plat_pub_versioned.cil" "$BVEN/etc/selinux/nonplat_sepolicy.cil"; do
    [ -f "$cf" ] && CIL_ARGS+=("$cf")
  done
  if secilc "${CIL_ARGS[@]}" -m -M true -G -N -c 30 -o /tmp/as -f /dev/null >/tmp/asl.log 2>&1; then
    echo "secilc result: PASSED"
  else
    echo "BUG: secilc result: FAILED (first 25 lines):"; head -n 25 /tmp/asl.log
  fi
  rm -f /tmp/as /tmp/asl.log
fi

echo "=== [6] VENDOR HALs & MISSING /vendor/bin ==="
grep -hE '<name>android\.hardware\.(biometrics|camera|audio|radio|wifi|graphics\.composer|keymaster|keymint|bluetooth|sensors)' "$BVEN/etc/vintf/"*.xml "$BVEN/etc/vintf/manifest/"*.xml 2>/dev/null | sort -u || true
grep -rhE '^[[:space:]]*service[[:space:]]+[^[:space:]]+[[:space:]]+/vendor/bin/' "$DSYS/etc/init" "$AUD/donor_system_ext/etc/init" "$AUD/donor_my_product/etc/init" "$AUD/donor_my_stock/etc/init" 2>/dev/null | while read -r line; do
  bin=$(echo "$line" | awk '{print $3}'); [ -f "$BVEN/${bin#/vendor/}" ] || echo "  MISSING_VENDOR_BIN: $line"
done | head -n 20 || true

echo "=== [7] DAILY-DRIVER STACK (IMS/VoLTE, CAMERA, WIFI, CRYPTO) ==="
find "$AUD/base_system_ext" "$AUD/base_product" -maxdepth 3 \( -iname "*ims*" -o -iname "*qti*telephony*" -o -iname "*aperture*" -o -iname "*camera*" \) 2>/dev/null | sed "s|$AUD/|  BASE: |" | head -n 15 || true
find "$AUD/donor_system_ext" "$AUD/donor_my_stock" "$AUD/donor_my_product" -maxdepth 3 \( -iname "*ims*" -o -iname "*game*" -o -iname "*aod*" \) 2>/dev/null | sed "s|$AUD/|  DONOR: |" | head -n 15 || true
grep -iE '(concurr|stasap|sap|scc|mcc|band)' "$BVEN/etc/wifi/WCNSS_qcom_cfg.ini" 2>/dev/null | head -n 10 || true
grep -h '^ro\.crypto\.' "$BSYS/build.prop" "$BVEN/build.prop" 2>/dev/null | sed 's/^/  BASE: /' | head -n 8 || true
grep -h '^ro\.crypto\.' "$DSYS/build.prop" "$AUD/donor_my_product/build.prop" 2>/dev/null | sed 's/^/  DONOR: /' | head -n 8 || true
echo "==================== AUDIT REPORT END ===================="
