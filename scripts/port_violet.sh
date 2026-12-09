#!/usr/bin/env bash
set -e

WORK_DIR="$(pwd)/work"
OUT_DIR="$(pwd)/out"
mkdir -p "$WORK_DIR/base" "$WORK_DIR/donor" "$WORK_DIR/extracted" "$WORK_DIR/rootfs" "$OUT_DIR"

echo "=== 1. Extracting Base (violet) and Donor (OOS 16) payloads ==="
unzip -q "$WORK_DIR/downloads/base.zip" -d "$WORK_DIR/base"
unzip -q "$WORK_DIR/downloads/donor.zip" -d "$WORK_DIR/donor"

if [ -f "$WORK_DIR/base/payload.bin" ]; then
    payload-dumper-go -p vendor,odm,boot,dtbo -o "$WORK_DIR/extracted/base" "$WORK_DIR/base/payload.bin"
fi

payload-dumper-go -p system,system_ext,product,my_product,my_stock,my_heytap,my_bigball,my_manifest,my_region,my_carrier \
    -o "$WORK_DIR/extracted/donor" "$WORK_DIR/donor/payload.bin"

rm -rf "$WORK_DIR/downloads" "$WORK_DIR/donor"

echo "=== 2. Unpacking EROFS system and OPLUS partitions ==="
for part in system system_ext product; do
    mkdir -p "$WORK_DIR/rootfs/$part"
    extract.erofs -i "$WORK_DIR/extracted/donor/${part}.img" -x -o "$WORK_DIR/rootfs/$part" || true
done

SYS_ROOT="$WORK_DIR/rootfs/system/system"
mkdir -p "$SYS_ROOT/oplus"

for mypart in my_product my_stock my_heytap my_bigball my_manifest my_region my_carrier; do
    if [ -f "$WORK_DIR/extracted/donor/${mypart}.img" ]; then
        mkdir -p "$SYS_ROOT/oplus/$mypart"
        extract.erofs -i "$WORK_DIR/extracted/donor/${mypart}.img" -x -o "$SYS_ROOT/oplus/$mypart" || true
    fi
done

rm -rf "$WORK_DIR/extracted/donor"

echo "=== 3. Debloating OPLUS apps for violet 4GB RAM / 64GB Storage ==="
BLOAT_LIST=(
    "OplusCamera"
    "HeyTapCloud"
    "OplusBrowser"
    "GameSpace"
    "OplusGames"
    "KeKeMarket"
    "FinShellPay"
    "OplusMail"
    "ORoaming"
    "SmartEngine"
    "AIUnit"
)
for app in "${BLOAT_LIST[@]}"; do
    find "$SYS_ROOT/oplus" -type d -iname "*${app}*" -exec rm -rf {} + 2>/dev/null || true
    find "$WORK_DIR/rootfs/product" -type d -iname "*${app}*" -exec rm -rf {} + 2>/dev/null || true
done

echo "=== 4. Injecting violet hardware configs & init bind-mounts ==="
cp device_violet/init.oplus_violet.rc "$SYS_ROOT/etc/init/init.oplus_violet.rc"
chmod 0644 "$SYS_ROOT/etc/init/init.oplus_violet.rc"

find "$SYS_ROOT/oplus" -type f -name "*.xml" -exec sed -i '/fingeprint_optical/d;/udfps/d' {} + 2>/dev/null || true

cat << 'EOF_PROP' >> "$SYS_ROOT/build.prop"

# Redmi Note 7 Pro (violet) Hardware & Bring-up Overrides
ro.sf.lcd_density=440
ro.oplus.display.rc.size=1080,2340
persist.oplus.display.pixelworks=0
ro.surface_flinger.use_content_detection_for_refresh_rate=false
ro.min_refresh_rate=60
ro.peak_refresh_rate=60

# 4GB RAM LMKD & ZRAM Tuning
ro.lmk.low=1001
ro.lmk.medium=800
ro.lmk.critical=0
ro.lmk.critical_upgrade=true
ro.lmk.upgrade_pressure=40

# First-Boot ADB Debugging
persist.sys.usb.config=mtp,adb
ro.adb.secure=0
ro.debuggable=1
EOF_PROP

echo "=== 5. Patching services.jar and oplus-framework.jar ==="
mkdir -p "$WORK_DIR/smali_work"
if [ -f "$SYS_ROOT/framework/services.jar" ]; then
    set +e # guard apktool
  apktool d -f "$SYS_ROOT/framework/services.jar" -o "$WORK_DIR/smali_work/services"
    python3 scripts/patch_smali.py "$WORK_DIR/smali_work/services" services
    apktool b "$WORK_DIR/smali_work/services" -o "$SYS_ROOT/framework/services.jar"
fi

if [ -f "$SYS_ROOT/framework/oplus-framework.jar" ]; then
    apktool d -f "$SYS_ROOT/framework/oplus-framework.jar" -o "$WORK_DIR/smali_work/oplus"
    python3 scripts/patch_smali.py "$WORK_DIR/smali_work/oplus" oplus
    apktool b "$WORK_DIR/smali_work/oplus" -o "$SYS_ROOT/framework/oplus-framework.jar"
fi

set -e
echo "=== 6. Repacking system, system_ext, product as ext4 images ==="
make_ext4fs -s -l 4800M -a system "$WORK_DIR/extracted/base/system.img" "$WORK_DIR/rootfs/system"
make_ext4fs -s -l 1200M -a system_ext "$WORK_DIR/extracted/base/system_ext.img" "$WORK_DIR/rootfs/system_ext"
make_ext4fs -s -l 1800M -a product "$WORK_DIR/extracted/base/product.img" "$WORK_DIR/rootfs/product"

echo "=== 7. Building Flashable OrangeFox Zip ==="
mkdir -p "$WORK_DIR/flashable"
cp -r "$WORK_DIR/base/META-INF" "$WORK_DIR/flashable/"
cp "$WORK_DIR/extracted/base/"*.img "$WORK_DIR/flashable/"

cd "$WORK_DIR/flashable"
mkdir -p "$OUT_DIR"
ZIP_FILE="$OUT_DIR/OxygenOS-16-violet-ALPHA-$(date +%Y%m%d).zip"
zip -r1 "$ZIP_FILE" ./*
if [ "$(stat -c%s "$ZIP_FILE")" -gt 1990000000 ]; then
  split -b 1900M -d --suffix-length=3 "$ZIP_FILE" "${ZIP_FILE}."
  rm -f "$ZIP_FILE"
fi
echo "=== Build Complete: $OUT_DIR ==="
