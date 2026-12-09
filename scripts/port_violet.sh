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
find "$SYS_ROOT/oplus" "$WORK_DIR/rootfs/product" "$WORK_DIR/rootfs/system_ext" -type d -name "del-app" -exec rm -rf {} + 2>/dev/null || true
for p in my_preload my_company my_carrier; do
  rm -rf "$SYS_ROOT/oplus/$p/app"/* "$SYS_ROOT/oplus/$p/priv-app"/* "$SYS_ROOT/oplus/$p/media"/* 2>/dev/null || true
done

# Note: GameSpace/OplusGames and AOD are intentionally preserved
BLOAT_LIST=(
  "OplusCamera" "HeyTap" "NearMe" "ColorDirect" "OplusBrowser"
  "KeKeMarket" "FinShellPay" "OplusMail" "ORoaming" "SmartEngine"
  "AIUnit" "Breeno" "OplusAI" "AIGC" "OCloud" "OplusStore" "OPStore"
  "GlobalSearch" "KidsSpace" "ZenSpace" "ClonePhone" "Feedback" "LogKit"
  "Community" "DeviceDiagnostics" "Diagnostics" "Pictorial" "OplusCast"
  "OShare" "DeepThinker" "Metis" "OplusVideo" "OplusMusic" "DocVault"
  "MyOnePlus" "RedCable" "Health" "Wallet" "Translate" "VoiceAssistant"
  "Sketch" "Compass" "LiveWallpaper" "OplusWallpaper" "BackupRestore"
  "DataMigration" "CarLink" "OCar" "QuickConnect" "Membership" "OplusLens"
  "OplusAON" "SmartSidebar" "OplusDirac" "OReality" "Dolby" "AudioEffectCenter"
  "Chrome" "YouTube" "Photos" "Gmail" "Maps" "Drive" "Docs" "Sheets"
  "Slides" "Videos" "YouTubeMusic" "Velvet" "Meet" "CalendarGoogle" "Keep"
  "FilesByGoogle" "Lens" "Wellbeing" "AndroidAuto" "TalkBack"
  "PersonalSafety" "SpeechServicesByGoogle" "SafetyHub" "GoogleRestore"
  "AndroidSwitch" "Turbo" "DeviceHealthServices" "Netflix" "Facebook"
  "Instagram" "LinkedIn" "Amazon" "Flipkart" "Snapchat" "Spotify"
  "PhonePe" "WPS"
)
for app in "${BLOAT_LIST[@]}"; do
  find "$SYS_ROOT/oplus" -maxdepth 4 -type d -iname "*${app}*" -exec rm -rf {} + 2>/dev/null || true
  find "$WORK_DIR/rootfs/product" -maxdepth 4 -type d -iname "*${app}*" -exec rm -rf {} + 2>/dev/null || true
  find "$WORK_DIR/rootfs/system_ext" -maxdepth 4 -type d -iname "*${app}*" -exec rm -rf {} + 2>/dev/null || true
done

# Remove heavy demo videos (>5MB) and standalone AI model blobs
find "$SYS_ROOT/oplus" "$WORK_DIR/rootfs/system_ext" -type f \( -name "*.mp4" -o -name "*.webm" \) -size +5M -delete 2>/dev/null || true
find "$SYS_ROOT/oplus" -type f \( -name "*.tflite" -o -name "*.onnx" -o -name "*.mnn" -o -name "*.gguf" \) -delete 2>/dev/null || true

# Strip prebuilt oat/ caches ONLY when classes.dex exists inside the APK
find "$WORK_DIR/rootfs/system" "$WORK_DIR/rootfs/system_ext" "$WORK_DIR/rootfs/product" -type d -name "oat" 2>/dev/null | while read -r oatdir; do
  appdir=$(dirname "$oatdir")
  apk=$(find "$appdir" -maxdepth 1 -type f -name "*.apk" | head -n 1)
  if [ -n "$apk" ] && unzip -l "$apk" 2>/dev/null | grep -q "classes\.dex"; then
    rm -rf "$oatdir"
  fi
done

echo "--- Rootfs sizes after debloat ---"
du -sh "$WORK_DIR/rootfs/system" "$WORK_DIR/rootfs/system_ext" "$WORK_DIR/rootfs/product" 2>/dev/null || true
echo "--- Top 25 largest directories ---"
du -h --max-depth=3 "$SYS_ROOT/oplus" "$WORK_DIR/rootfs/system_ext" 2>/dev/null | sort -hr | head -n 25 || true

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

# === 4b. START VIOLET HARDWARE & APP FIXES ===
echo "=== 4b. Applying violet Display/Cutout, Camera, Game Space, AOD, RIL, Audio & IR Fixes ==="

# A. Extract working Camera app & violet display/cutout/brightness overlays from AxionOS 2.9 base images
CAM_COPIED=""
for bpart in product system_ext system; do
  bimg="$WORK_DIR/extracted/base/${bpart}.img"
  [ -f "$bimg" ] || continue
  BMNT=$(mktemp -d)
  if mount -o ro,loop "$bimg" "$BMNT" 2>/dev/null; then
    for root_prefix in "$BMNT" "$BMNT/system" "$BMNT/system/product" "$BMNT/system/system_ext"; do
      [ -d "$root_prefix" ] || continue

      if [ -z "$CAM_COPIED" ]; then
        for cam_name in Aperture MiuiCamera Camera2 GoogleCamera; do
          for sub in priv-app app; do
            if [ -d "$root_prefix/$sub/$cam_name" ]; then
              mkdir -p "$WORK_DIR/rootfs/product/$sub"
              rm -rf "$WORK_DIR/rootfs/product/$sub/$cam_name"
              cp -a "$root_prefix/$sub/$cam_name" "$WORK_DIR/rootfs/product/$sub/"
              chown -R 0:0 "$WORK_DIR/rootfs/product/$sub/$cam_name"
              CAM_COPIED="$cam_name"
              echo "  [+] Injected working camera from base ($bpart/$sub/$cam_name)"
            fi
          done
        done
      fi

      if [ -d "$root_prefix/etc/permissions" ]; then
        mkdir -p "$WORK_DIR/rootfs/product/etc/permissions"
        find "$root_prefix/etc/permissions" -maxdepth 1 -type f \( -iname "*aperture*" -o -iname "*camera*" -o -iname "*consumerir*" \) -exec cp -a {} "$WORK_DIR/rootfs/product/etc/permissions/" \; 2>/dev/null || true
      fi

      if [ -d "$root_prefix/overlay" ]; then
        mkdir -p "$WORK_DIR/rootfs/product/overlay"
        find "$root_prefix/overlay" -maxdepth 2 -type f -name "*.apk" \
          \( -iname "*violet*" -o -iname "*cutout*" -o -iname "*notch*" -o -iname "*display*" -o -iname "*brightness*" -o -iname "*frameworksres*" -o -iname "*systemui*target*" -o -iname "*powerprofile*" -o -iname "*aperture*" \) \
          -exec cp -a {} "$WORK_DIR/rootfs/product/overlay/" \; 2>/dev/null || true
      fi
    done
    umount "$BMNT" || true
  fi
  rmdir "$BMNT" || true
done
chown -R 0:0 "$WORK_DIR/rootfs/product/overlay" "$WORK_DIR/rootfs/product/etc/permissions" 2>/dev/null || true
find "$WORK_DIR/rootfs/product/overlay" -type f -name "*.apk" -exec chmod 0644 {} + 2>/dev/null || true
[ -n "$CAM_COPIED" ] || echo "  [!] No camera APK found in base images (sideload Aperture or GCam after boot)"

# Remove conflicting Nord CE 4 AMOLED cutout, HBM & brightness curve overlays/configs
find "$SYS_ROOT/oplus/my_product/overlay" -type f \( -iname "*cutout*" -o -iname "*brightness*" \) -delete 2>/dev/null || true
find "$SYS_ROOT/oplus/my_product/etc" -type f \( -iname "*brightness*" -o -iname "*backlight*" -o -iname "*oreality*" -o -iname "*dirac*" -o -iname "*dolby*" \) -delete 2>/dev/null || true

# B. Verify preserved Game Space & AOD packages
echo "  [*] Checking preserved Game Space & AOD packages:"
find "$SYS_ROOT/oplus" "$WORK_DIR/rootfs/system_ext" "$WORK_DIR/rootfs/product" -maxdepth 4 \( -iname "*game*" -o -iname "*aod*" \) -type d 2>/dev/null | head -n 20 || true

# C. Strip incompatible Nord CE 4 AMOLED, 120Hz, optical FOD, HBM & OPLUS audio DSP XML flags
find "$SYS_ROOT/oplus" -type f -name "*.xml" -exec sed -i \
  -e '/fingerprint_optical/d' \
  -e '/udfp/d' \
  -e '/oplus\.hardware\.display\.aod_ram_support/d' \
  -e '/oplus\.software\.display\.dynamic_fps_switch/d' \
  -e '/oplus\.software\.display\.multi_device_decrease_refresh_rate/d' \
  -e '/oplus\.software\.display\.dcbacklight/d' \
  -e '/oplus\.software\.display\.hdr_enhance/d' \
  -e '/oplus\.software\.display\.hbm/d' \
  -e '/oplus\.software\.display\.multibits_dimming/d' \
  -e '/oplus\.software\.audio\.dirac/d' \
  -e '/oplus\.software\.audio\.oreality/d' \
  -e '/oplus\.software\.audio\.dolby/d' \
  {} + 2>/dev/null || true

# C2. Declare Ramless Software AOD & violet IR Blaster permissions
mkdir -p "$SYS_ROOT/etc/permissions"
cat << 'EOF_AOD_XML' > "$SYS_ROOT/etc/permissions/oplus.feature.aod_violet.xml"
<oplus-config>
  <oplus-feature name="oplus.software.display.aod_support" />
  <oplus-feature name="oplus.software.display.aod_ramless_support" />
  <oplus-feature name="oplus.software.display.aod_prevent_burn_support" />
</oplus-config>
EOF_AOD_XML

cat << 'EOF_IR_XML' > "$SYS_ROOT/etc/permissions/android.hardware.consumerir.xml"
<?xml version="1.0" encoding="utf-8"?>
<permissions>
  <feature name="android.hardware.consumerir" />
</permissions>
EOF_IR_XML
chown 0:0 "$SYS_ROOT/etc/permissions/oplus.feature.aod_violet.xml" "$SYS_ROOT/etc/permissions/android.hardware.consumerir.xml"
chmod 0644 "$SYS_ROOT/etc/permissions/oplus.feature.aod_violet.xml" "$SYS_ROOT/etc/permissions/android.hardware.consumerir.xml"

# D. Patch display, cutout, 60Hz LCD, Ramless AOD, Camera2, Game Space, 4G RIL, Audio & Battery props
PROP_TARGETS=("$SYS_ROOT/build.prop")
while IFS= read -r pfile; do
  [ -f "$pfile" ] && PROP_TARGETS+=("$pfile")
done < <(find "$SYS_ROOT/oplus/my_product" -maxdepth 2 -type f -name "build.prop" 2>/dev/null)

for pfile in "${PROP_TARGETS[@]}"; do
  sed -i -E \
    '/^(ro\.sf\.lcd_density|ro\.oplus\.display\.screenhole\.positon|ro\.oplus\.display\.screen\.heteromorphism|ro\.oplus\.display\.screenSizeInches\.primary|ro\.oplus\.display\.rc\.size|persist\.oplus\.display\.vrr|persist\.oplus\.display\.vrr\.adfr|debug\.oplus\.display\.dynamic_fps_switch|sys\.display\.vrr\.vote\.support|ro\.oplus\.display\.aod\.support|ro\.oplus\.display\.aod\.ramless|persist\.sys\.oplus\.aod\.enable|doze\.display\.supported|ro\.oplus\.battery\.capacity|persist\.vendor\.camera\.HAL3\.enabled|persist\.camera\.HAL3\.enabled|persist\.vendor\.camera\.expose\.aux|persist\.oplus\.display\.gamecustomfps|ro\.telephony\.default_network|telephony\.lteOnCdmaDevice|persist\.radio\.multisim\.config|ro\.oplus\.audio\.effect\.type|persist\.sys\.oplus\.ramboost\.enable|ro\.config\.max_starting_bg)=/d' \
    "$pfile"
  cat << 'EOF_VIOLET_FIXES' >> "$pfile"

# --- Redmi Note 7 Pro (violet) Full Hardware & Feature Fixes ---
ro.sf.lcd_density=440
ro.oplus.display.screenSizeInches.primary=6.3
ro.oplus.display.screenhole.positon=495,0:585,80
ro.oplus.display.screen.heteromorphism=495,0:585,80
ro.oplus.display.rc.size=64,64,64,64

# Lock 60Hz IPS LCD (disable Nord CE 4 120Hz AMOLED VRR/LTPO)
persist.oplus.display.vrr=0
persist.oplus.display.vrr.adfr=0
debug.oplus.display.dynamic_fps_switch=0
sys.display.vrr.vote.support=0

# Enable Ramless Software AOD on IPS LCD
ro.oplus.display.aod.support=1
ro.oplus.display.aod.ramless=1
persist.sys.oplus.aod.enable=1
doze.display.supported=true

# Camera2 / HAL3 + auxiliary sensor access for Aperture & GCam
persist.vendor.camera.HAL3.enabled=1
persist.camera.HAL3.enabled=1
persist.vendor.camera.expose.aux=1

# Game Space support
persist.oplus.display.gamecustomfps=1

# 4G LTE-only RIL (disable Nord CE 4 5G NR defaults)
ro.telephony.default_network=9,9
telephony.lteOnCdmaDevice=0
persist.radio.multisim.config=dsds

# Prevent OPLUS Dirac/OReality DSP crashes (preserves 3.5mm jack & BT LDAC/LHDC)
ro.oplus.audio.effect.type=none

# Battery (4000mAh) & 4GB RAM / eMMC 5.1 tuning
ro.oplus.battery.capacity=4000
ro.config.max_starting_bg=4
persist.sys.oplus.ramboost.enable=false
EOF_VIOLET_FIXES
done
# === 4b. END VIOLET HARDWARE & APP FIXES ===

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
echo "=== 6. Auto-detecting violet FS & repacking system, system_ext, product ==="
chmod 0644 "$SYS_ROOT/framework/services.jar" "$SYS_ROOT/framework/oplus-framework.jar" 2>/dev/null || true

USE_EROFS=0
if file "$WORK_DIR/extracted/base/system.img" 2>/dev/null | grep -qi "erofs"; then
  USE_EROFS=1
elif [ -f "$WORK_DIR/extracted/base/vendor.img" ]; then
  V_MNT=$(mktemp -d)
  if mount -o ro,loop "$WORK_DIR/extracted/base/vendor.img" "$V_MNT" 2>/dev/null; then
    grep -rqi "erofs" "$V_MNT/etc/fstab"* 2>/dev/null && USE_EROFS=1
    umount "$V_MNT" || true
  fi
  rmdir "$V_MNT" || true
fi
echo "Detected violet base filesystem: USE_EROFS=$USE_EROFS"

repack_img() {
  local label="$1" out_img="$2" src_dir="$3"
  rm -f "$out_img"
  if [ "$USE_EROFS" -eq 1 ] && command -v mkfs.erofs >/dev/null 2>&1; then
    mkfs.erofs -zlz4hc "$out_img" "$src_dir" || mkfs.erofs "$out_img" "$src_dir"
  else
    make_ext4fs -l 1024M -a "$label" "$out_img" "$src_dir"
  fi
}

repack_img "system" "$WORK_DIR/extracted/base/system.img" "$WORK_DIR/rootfs/system"
repack_img "system_ext" "$WORK_DIR/extracted/base/system_ext.img" "$WORK_DIR/rootfs/system_ext"
repack_img "product" "$WORK_DIR/extracted/base/product.img" "$WORK_DIR/rootfs/product"

echo "=== 7. Building Flashable OrangeFox Zip (streaming installer + fastbootd fallback) ==="
rm -rf "$WORK_DIR/flashable"
mkdir -p "$WORK_DIR/flashable/META-INF/com/google/android"
cp "$WORK_DIR/extracted/base/"*.img "$WORK_DIR/flashable/"
# === 7a. START VBMETA & SELINUX PATCH ===
echo "=== 7a. Patching vbmeta.img (disable AVB) & boot.img (SELinux permissive) ==="
chmod 0644 "$WORK_DIR/flashable/vbmeta.img" "$WORK_DIR/flashable/boot.img" 2>/dev/null || true
python3 - "$WORK_DIR/flashable" << 'EOF_BOOTPATCH'
import os, re, struct, sys

d = sys.argv[1]

# 1. Disable AVB verification & verity in vbmeta.img (flag byte 123 = 0x03)
vb = os.path.join(d, "vbmeta.img")
if os.path.isfile(vb):
    with open(vb, "r+b") as f:
        hdr = f.read(128)
        if len(hdr) >= 124 and hdr[:4] == b"AVB0":
            f.seek(123)
            f.write(b"\x03")
            print("  [+] Patched vbmeta.img AVB flags -> 0x03 (verity & verification disabled)")
        else:
            print("  [!] vbmeta.img missing AVB0 header; skipped")

# 2. Set androidboot.selinux=permissive in boot.img header v0/v1/v2 cmdline
bt = os.path.join(d, "boot.img")
if os.path.isfile(bt):
    with open(bt, "r+b") as f:
        hdr = f.read(640)
        if len(hdr) >= 576 and hdr[:8] == b"ANDROID!":
            hver = struct.unpack("<I", hdr[40:44])[0]
            if hver <= 2:
                raw_cmd = hdr[64:576].split(b"\x00", 1)[0].decode("ascii", "ignore")
                cleaned = re.sub(r"\s*androidboot\.selinux=\S+", "", raw_cmd).strip()
                new_cmd = (cleaned + " androidboot.selinux=permissive").strip().encode("ascii")
                if len(new_cmd) < 512:
                    f.seek(64)
                    f.write(new_cmd + b"\x00" * (512 - len(new_cmd)))
                    print(f"  [+] Patched boot.img (header v{hver}) -> androidboot.selinux=permissive")
                else:
                    print("  [!] boot.img cmdline full; skipped permissive patch")
            else:
                print(f"  [!] boot.img header v{hver} unsupported for inline cmdline patch; skipped")
        else:
            print("  [!] boot.img missing ANDROID! magic; skipped")
EOF_BOOTPATCH
# === 7a. END VBMETA & SELINUX PATCH ===


# Record exact byte sizes for dynamic partition resizing and print summary
: > "$WORK_DIR/flashable/image_sizes.txt"
TOTAL_SUPER_MB=0
for part in system system_ext product vendor odm; do
  if [ -f "$WORK_DIR/flashable/${part}.img" ]; then
    SZ=$(stat -c%s "$WORK_DIR/flashable/${part}.img")
    MB=$(( (SZ + 1048575) / 1048576 ))
    TOTAL_SUPER_MB=$(( TOTAL_SUPER_MB + MB ))
    echo "${part}=${SZ}" >> "$WORK_DIR/flashable/image_sizes.txt"
    echo "  ${part}.img: ${MB} MB (${SZ} bytes)"
  fi
done
echo "Total dynamic super footprint: ${TOTAL_SUPER_MB} MB (violet super limit ~5600 MB)"
ls -lh "$WORK_DIR/flashable/"*.img

cat << 'EOF_UB' > "$WORK_DIR/flashable/META-INF/com/google/android/update-binary"
#!/sbin/sh
OUTFD="$2"
ZIPFILE="$3"

ui_print() { echo -e "ui_print $1\nui_print" >> "/proc/self/fd/$OUTFD"; }
abort_msg() { ui_print "ERROR: $1"; exit 1; }

ui_print "========================================"
ui_print "  OxygenOS 16 Port for Redmi Note 7 Pro"
ui_print "========================================"

unzip -p "$ZIPFILE" image_sizes.txt > /tmp/oos16_sizes.txt || abort_msg "Missing image_sizes.txt"

for m in /system_root /system /system_ext /product /vendor /odm; do
  umount -l "$m" 2>/dev/null || true
done

LPTOOLS=$(command -v lptools || command -v lptools_static || true)
IS_DYNAMIC=0
[ -d /dev/block/mapper ] && IS_DYNAMIC=1

if [ "$IS_DYNAMIC" -eq 1 ]; then
  [ -n "$LPTOOLS" ] || abort_msg "Dynamic partitions detected but lptools missing in Recovery. Reboot to fastbootd and run flash_fastbootd.sh."
  ui_print "- Resizing retrofitted dynamic partitions..."
  while IFS='=' read -r part sz; do
    [ -n "$part" ] || continue
    "$LPTOOLS" unmap "$part" 2>/dev/null || true
    "$LPTOOLS" resize "$part" 0 2>/dev/null || true
  done < /tmp/oos16_sizes.txt

  while IFS='=' read -r part sz; do
    [ -n "$part" ] || continue
    ui_print "  Allocating $part ($((sz / 1048576)) MB)..."
    "$LPTOOLS" resize "$part" "$sz" || "$LPTOOLS" create "$part" "$sz" || abort_msg "Not enough space in super for $part!"
    "$LPTOOLS" map "$part" 2>/dev/null || true
  done < /tmp/oos16_sizes.txt
fi

while IFS='=' read -r part sz; do
  [ -n "$part" ] || continue
  if [ "$IS_DYNAMIC" -eq 1 ]; then
    DST="/dev/block/mapper/$part"
  else
    DST="/dev/block/by-name/$part"
  fi
  [ -e "$DST" ] || abort_msg "Target block device not found: $DST"
  ui_print "- Flashing ${part}.img..."
  unzip -p "$ZIPFILE" "${part}.img" | dd of="$DST" bs=4M || abort_msg "Failed writing ${part}.img"
done < /tmp/oos16_sizes.txt

for part in boot dtbo vbmeta; do
  if unzip -l "$ZIPFILE" "${part}.img" >/dev/null 2>&1; then
    DST="/dev/block/by-name/$part"
    if [ -e "$DST" ]; then
      ui_print "- Flashing ${part}.img..."
      unzip -p "$ZIPFILE" "${part}.img" | dd of="$DST" bs=4M || abort_msg "Failed writing ${part}.img"
    fi
  fi
done

rm -f /tmp/oos16_sizes.txt
ui_print "Done! Format Data in OrangeFox before first boot."
EOF_UB
chmod 0755 "$WORK_DIR/flashable/META-INF/com/google/android/update-binary"
echo "# Dummy updater-script" > "$WORK_DIR/flashable/META-INF/com/google/android/updater-script"

cat << 'EOF_FB' > "$WORK_DIR/flashable/flash_fastbootd.sh"
#!/usr/bin/env bash
set -e
echo "Boot Redmi Note 7 Pro into fastbootd (OrangeFox -> Reboot -> Fastboot) first."
for p in system system_ext product vendor odm; do
  [ -f "${p}.img" ] && fastboot flash "$p" "${p}.img"
done
for p in boot dtbo vbmeta; do
  [ -f "${p}.img" ] && fastboot flash "$p" "${p}.img"
done
echo "Done. Reboot to OrangeFox and Format Data before booting."
EOF_FB
chmod 0755 "$WORK_DIR/flashable/flash_fastbootd.sh"

mkdir -p "$OUT_DIR"
cd "$WORK_DIR/flashable"
ZIP_FILE="$OUT_DIR/OxygenOS-16-violet-v0.2-$(date +%Y%m%d).zip"
zip -r1 "$ZIP_FILE" ./*
if [ "$(stat -c%s "$ZIP_FILE")" -gt 1990000000 ]; then
  split -b 1900M -d --suffix-length=3 "$ZIP_FILE" "${ZIP_FILE}."
  rm -f "$ZIP_FILE"
fi
if [ -n "${SUDO_UID:-}" ]; then
  chown -R "$SUDO_UID:$SUDO_GID" "$OUT_DIR"
fi
echo "=== Build Complete: $OUT_DIR ==="
