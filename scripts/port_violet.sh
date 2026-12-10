#!/usr/bin/env bash
export PATH="/usr/local/bin:$PATH"
set -e

WORK_DIR="$(pwd)/work"
OUT_DIR="$(pwd)/out"
mkdir -p "$WORK_DIR/base" "$WORK_DIR/donor" "$WORK_DIR/extracted" "$WORK_DIR/rootfs" "$OUT_DIR"

echo "=== 1. Extracting Base (violet) and Donor (OOS 16) payloads ==="
unzip -q "$WORK_DIR/downloads/base.zip" -d "$WORK_DIR/base"
unzip -q "$WORK_DIR/downloads/donor.zip" -d "$WORK_DIR/donor"

mkdir -p "$WORK_DIR/extracted/base"
echo "--- Base zip contents ---"
ls -la "$WORK_DIR/base"

if [ -f "$WORK_DIR/base/payload.bin" ]; then
  echo "Detected payload.bin in base.zip; extracting violet base partitions..."
  for bp in vendor odm boot dtbo vbmeta system system_ext product; do
    payload-dumper-go -p "$bp" -o "$WORK_DIR/extracted/base" "$WORK_DIR/base/payload.bin" 2>/dev/null || true
  done
else
  echo "Detected A-only / brotli OTA layout in base.zip; unpacking images..."
  for img in boot.img dtbo.img vbmeta.img vbmeta_system.img vendor.img odm.img; do
    found=$(find "$WORK_DIR/base" -maxdepth 3 -type f -name "$img" | head -n 1)
    [ -n "$found" ] && cp -f "$found" "$WORK_DIR/extracted/base/$img"
  done
  for bp in vendor odm system system_ext product; do
    if [ -f "$WORK_DIR/base/${bp}.new.dat.br" ]; then
      brotli -d -f "$WORK_DIR/base/${bp}.new.dat.br" -o "$WORK_DIR/base/${bp}.new.dat"
    fi
    if [ -f "$WORK_DIR/base/${bp}.new.dat" ] && [ -f "$WORK_DIR/base/${bp}.transfer.list" ]; then
      echo "  [+] Converting ${bp}.new.dat -> ${bp}.img"
      python3 - "$WORK_DIR/base/${bp}.transfer.list" "$WORK_DIR/base/${bp}.new.dat" "$WORK_DIR/extracted/base/${bp}.img" << 'EOF_SDAT'
import sys
tl_path, dat_path, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
BS = 4096
def rset(s):
    v = [int(x) for x in s.split(",")]
    return [(v[i], v[i + 1]) for i in range(1, len(v), 2)]
with open(tl_path, "r") as f:
    ver = int(f.readline().strip())
    _nb = int(f.readline().strip())
    if ver >= 2:
        f.readline(); f.readline()
    cmds, max_blk = [], 0
    for ln in f:
        p = ln.strip().split(" ")
        if len(p) >= 2 and p[0] in ("new", "erase", "zero"):
            rs = rset(p[1])
            for b, e in rs:
                if e > max_blk: max_blk = e
            if p[0] == "new":
                cmds.append(rs)
with open(dat_path, "rb") as dat, open(out_path, "wb") as out:
    for rs in cmds:
        for b, e in rs:
            out.seek(b * BS)
            rem = (e - b) * BS
            while rem > 0:
                buf = dat.read(min(rem, 4194304))
                if not buf: break
                out.write(buf); rem -= len(buf)
    out.truncate(max_blk * BS)
EOF_SDAT
      rm -f "$WORK_DIR/base/${bp}.new.dat"
    fi
  done
fi

# Convert any sparse base images to raw so loop mounts & streaming dd work
for fimg in "$WORK_DIR/extracted/base/"*.img; do
  [ -f "$fimg" ] || continue
  if file "$fimg" 2>/dev/null | grep -qi "Android sparse"; then
    simg2img "$fimg" "${fimg}.raw" && mv "${fimg}.raw" "$fimg"
  fi
done
echo "--- Extracted violet base images ---"
ls -lh "$WORK_DIR/extracted/base/"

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

# Preserved: SystemUI, Launcher, Settings, GameSpace/OplusGames, AOD, GMS/PlayStore, Dialer/SMS, WebView
BLOAT_LIST=(
  "OplusCamera" "GoogleTTS" "SoftwareUpdate" "OplusOta" "RetailDemo" "OPShelf" "OplusShelf" "ChildrenSpace" "SimpleMode" "OnePlusAccount" "OplusAccount" "UserCenter" "HeyFun" "AppMarket" "AppCenter" "OplusCare" "OnePlusCare" "ARCore" "OplusBugReport" "AonService" "FloatAssistant" "PrintSpooler" "PrintRecommendationService" "LiveTranscribe" "SoundAmplifier" "SwitchAccess" "VoiceAccess" "FamilyLink" "ParentalControls" "LinkToWindows" "YourPhone" "Instant" "OplusInstant" "QuickApp" "OppoGallery2" "OplusGallery" "Gallery" "Photos"
  "HeyTap" "NearMe" "ColorDirect" "OplusBrowser" "KeKeMarket" "KeKe"
  "FinShellPay" "OplusMail" "ORoaming" "SmartEngine" "AIUnit" "Breeno"
  "OplusAI" "AIGC" "AiEngine" "OCloud" "CloudService" "OplusStore"
  "OPStore" "OnePlusStore" "GlobalSearch" "KidsSpace" "ZenSpace"
  "ClonePhone" "Feedback" "LogKit" "Community" "OnePlusCommunity"
  "DeviceDiagnostics" "Diagnostics" "Pictorial" "LockScreenMagazine"
  "OplusCast" "Screencast" "MultiScreen" "PCConnect" "OShare"
  "DeepThinker" "Metis" "OplusVideo" "VideoEditor" "Soloop" "OplusMusic"
  "DocVault" "MyOnePlus" "RedCable" "Health" "Wallet" "Translate"
  "OplusTranslate" "OplusScan" "VoiceAssistant" "VoiceTrigger"
  "SpeechAssist" "OplusSpeech" "Sketch" "Compass" "OplusCompass"
  "ThemeStore" "OplusTheme" "GlobalTheme" "ArtPlus" "LiveWallpaper"
  "OplusWallpaper" "BackupRestore" "OplusBackup" "DataMigration"
  "CarLink" "OCar" "SmartDrive" "QuickConnect" "Membership" "OplusLens"
  "OplusAON" "SmartSidebar" "OplusDirac" "OReality" "Dolby"
  "AudioEffectCenter" "OplusWeather" "Weather2" "OplusNote" "ColorNote"
  "OplusCalendar" "SoundRecorder" "OplusRecorder" "OperationManual"
  "UserGuide" "CustomerService" "SOSHelper" "OplusSOS"
  "Chrome" "YouTube" "Gmail" "Maps" "Drive" "Docs" "Sheets" "Slides"
  "Videos" "YouTubeMusic" "Velvet" "Meet" "CalendarGoogle" "Keep"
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

# Remove heavy media/demo videos (>2MB) and standalone on-device AI model blobs
# Exact-match trim for short bloat directory names
for exact_app in UMS Olc OtaUi Shelf OplusShelf; do
  find "$SYS_ROOT/oplus" "$WORK_DIR/rootfs/product" "$WORK_DIR/rootfs/system_ext" -maxdepth 4 -type d -name "$exact_app" -exec rm -rf {} + 2>/dev/null || true
done
find "$SYS_ROOT/oplus" "$WORK_DIR/rootfs/system_ext" -type f \( -name "*.mp4" -o -name "*.webm" \) -size +1M -delete 2>/dev/null || true
find "$SYS_ROOT/oplus" -type f \( -name "*.png" -o -name "*.jpg" -o -name "*.webp" \) -size +2M -delete 2>/dev/null || true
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
echo "--- Top 20 largest remaining app folders ---"
du -sh "$SYS_ROOT/oplus/my_stock/priv-app"/* "$SYS_ROOT/oplus/my_stock/app"/* "$SYS_ROOT/oplus/my_product/priv-app"/* "$SYS_ROOT/oplus/my_product/app"/* "$WORK_DIR/rootfs/system_ext/priv-app"/* "$WORK_DIR/rootfs/system_ext/app"/* 2>/dev/null | sort -hr 2>/dev/null | head -n 20 || true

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
          \( -iname "*cutout*" -o -iname "*notch*" -o -iname "*powerprofile*" -o -iname "*aperture*" \) \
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
# === 5b. START BOOTLOOP & STABILITY FIXES ===
echo "=== 5b. Applying Bootloop Fixes (/my_* SAR root, 4.14 ART/FBE, Watchdogs, VINTF, Adreno 612, SEPolicy, Boot ADB) ==="

# 1. Promote OPLUS /my_* partitions to real directories at SAR root (/) with /system/oplus symlinks
for mypart in my_product my_stock my_heytap my_bigball my_manifest my_region my_carrier my_company my_preload my_engineering; do
  if [ -d "$SYS_ROOT/oplus/$mypart" ] && [ ! -L "$SYS_ROOT/oplus/$mypart" ]; then
    rm -rf "$WORK_DIR/rootfs/system/$mypart"
    mv "$SYS_ROOT/oplus/$mypart" "$WORK_DIR/rootfs/system/$mypart"
    ln -s "/$mypart" "$SYS_ROOT/oplus/$mypart"
    echo "  [+] Promoted /$mypart to SAR root (symlinked at /system/oplus/$mypart)"
  fi
done
if [ -f "$SYS_ROOT/etc/init/init.oplus_violet.rc" ]; then
  sed -i -E 's|^([[:space:]]*mount[[:space:]].*/my_)|# \1|' "$SYS_ROOT/etc/init/init.oplus_violet.rc"
fi

# 2. Disable OPLUS phoenix/theia/hang watchdogs that force-reboot non-OPLUS kernels
find "$WORK_DIR/rootfs/system" "$WORK_DIR/rootfs/system_ext" "$WORK_DIR/rootfs/product" \
  -type f -name "*.rc" \( -iname "*phoenix*" -o -iname "*theia*" -o -iname "*hang_oplus*" -o -iname "*critical_log*" \) \
  -exec sh -c 'for f; do echo "  [-] Removing OPLUS watchdog rc: $f"; rm -f "$f"; done' _ {} + 2>/dev/null || true

# 3. Relax donor VINTF matrices so missing OPLUS vendor HALs do not abort init
find "$WORK_DIR/rootfs/system" "$WORK_DIR/rootfs/system_ext" "$WORK_DIR/rootfs/product" \
  -path "*/etc/vintf/*.xml" -type f \
  -exec sed -i 's/optional="false"/optional="true"/g' {} + 2>/dev/null || true

# 4. Sync AxionOS base ro.crypto.* props, SEPolicy mapping CIL & run secilc diagnostic
BASE_CRYPTO_PROPS=""
V_SEPOL_VER=""
BASE_SYS_MNT=$(mktemp -d)
BASE_VEN_MNT=$(mktemp -d)
SYS_MOUNTED=0
VEN_MOUNTED=0

if [ -f "$WORK_DIR/extracted/base/vendor.img" ] && mount -o ro,loop "$WORK_DIR/extracted/base/vendor.img" "$BASE_VEN_MNT" 2>/dev/null; then
  VEN_MOUNTED=1
  if [ -f "$BASE_VEN_MNT/etc/selinux/plat_sepolicy_vers.txt" ]; then
    V_SEPOL_VER=$(tr -d '[:space:]' < "$BASE_VEN_MNT/etc/selinux/plat_sepolicy_vers.txt")
    echo "  [*] AxionOS vendor plat_sepolicy_vers: $V_SEPOL_VER"
  fi
fi

if [ -f "$WORK_DIR/extracted/base/system.img" ] && mount -o ro,loop "$WORK_DIR/extracted/base/system.img" "$BASE_SYS_MNT" 2>/dev/null; then
  SYS_MOUNTED=1
  for bs_prop in "$BASE_SYS_MNT/system/build.prop" "$BASE_SYS_MNT/build.prop"; do
    if [ -f "$bs_prop" ]; then
      BASE_CRYPTO_PROPS=$(grep -E '^ro\.crypto\.' "$bs_prop" 2>/dev/null || true)
      [ -n "$BASE_CRYPTO_PROPS" ] && break
    fi
  done
  if [ -n "$V_SEPOL_VER" ] && [ ! -f "$SYS_ROOT/etc/selinux/mapping/${V_SEPOL_VER}.cil" ]; then
    for map_src in "$BASE_SYS_MNT/system/etc/selinux/mapping/${V_SEPOL_VER}.cil" "$BASE_SYS_MNT/etc/selinux/mapping/${V_SEPOL_VER}.cil"; do
      if [ -f "$map_src" ]; then
        mkdir -p "$SYS_ROOT/etc/selinux/mapping"
        cp -a "$map_src" "$SYS_ROOT/etc/selinux/mapping/"
        chown 0:0 "$SYS_ROOT/etc/selinux/mapping/${V_SEPOL_VER}.cil"
        chmod 0644 "$SYS_ROOT/etc/selinux/mapping/${V_SEPOL_VER}.cil"
        echo "  [+] Copied missing SEPolicy mapping ${V_SEPOL_VER}.cil from AxionOS base"
        break
      fi
    done
  fi
fi

if [ "$VEN_MOUNTED" -eq 1 ] && command -v secilc >/dev/null 2>&1; then
  CIL_ARGS=()
  for cf in \
    "$SYS_ROOT/etc/selinux/plat_sepolicy.cil" \
    "$SYS_ROOT/etc/selinux/mapping/${V_SEPOL_VER}.cil" \
    "$SYS_ROOT/etc/selinux/mapping/${V_SEPOL_VER}.compat.cil" \
    "$WORK_DIR/rootfs/system_ext/etc/selinux/system_ext_sepolicy.cil" \
    "$WORK_DIR/rootfs/system_ext/etc/selinux/mapping/${V_SEPOL_VER}.cil" \
    "$WORK_DIR/rootfs/product/etc/selinux/product_sepolicy.cil" \
    "$WORK_DIR/rootfs/product/etc/selinux/mapping/${V_SEPOL_VER}.cil" \
    "$BASE_VEN_MNT/etc/selinux/vendor_sepolicy.cil" \
    "$BASE_VEN_MNT/etc/selinux/plat_pub_versioned.cil" \
    "$BASE_VEN_MNT/etc/selinux/nonplat_sepolicy.cil"; do
    [ -f "$cf" ] && CIL_ARGS+=("$cf")
  done
  if [ "${#CIL_ARGS[@]}" -gt 0 ]; then
    SEC_TMP=$(mktemp -d); SEC_CLEAN=()
    for cf in "${CIL_ARGS[@]}"; do
      out_cf="$SEC_TMP/$(echo "$cf" | tr "/" "_")"
      grep -vE "permissionx.*nlmsg|allowx.*nlmsg|nlmsg_xperm" "$cf" > "$out_cf" 2>/dev/null || cp "$cf" "$out_cf"
      SEC_CLEAN+=("$out_cf")
    done
    if secilc "${SEC_CLEAN[@]}" -m -M true -G -N -c 30 -o /tmp/test_sepolicy -f /dev/null >/tmp/secilc.log 2>&1; then
      echo "  [+] secilc SEPolicy compatibility check: PASSED"
    else
      echo "  [!] secilc SEPolicy compatibility warnings/errors (first 25 lines):"
      head -n 25 /tmp/secilc.log || true
    fi
    rm -rf "$SEC_TMP" /tmp/test_sepolicy /tmp/secilc.log
  fi
fi

[ "$SYS_MOUNTED" -eq 1 ] && umount "$BASE_SYS_MNT" || true
[ "$VEN_MOUNTED" -eq 1 ] && umount "$BASE_VEN_MNT" || true
rmdir "$BASE_SYS_MNT" "$BASE_VEN_MNT" 2>/dev/null || true

# 5. Inject Kernel 4.14 ART/FBE, Adreno 612 OpenGL RenderEngine & Forced Boot-Time ADB props
PROP_5B_TARGETS=()
for pf in \
  "$SYS_ROOT/build.prop" \
  "$WORK_DIR/rootfs/system/my_product/build.prop" \
  "$WORK_DIR/rootfs/system_ext/etc/build.prop" \
  "$WORK_DIR/rootfs/product/etc/build.prop"; do
  [ -f "$pf" ] && PROP_5B_TARGETS+=("$pf")
done

for pf in "${PROP_5B_TARGETS[@]}"; do
  sed -i -E \
    '/^(ro\.debuggable|ro\.adb\.secure|ro\.secure|persist\.sys\.usb\.config|persist\.service\.adb\.enable|persist\.service\.debuggable|ro\.dalvik\.vm\.enable_uffd_gc|debug\.renderengine\.backend|ro\.hwui\.use_vulkan|debug\.sf\.enable_hwc_vds|ro\.surface_flinger\.has_wide_color_display|ro\.surface_flinger\.has_HDR_display|ro\.surface_flinger\.use_color_management|ro\.crypto\.dm_default_key\.|ro\.crypto\.volume\.metadata\.|ro\.crypto\.metadata\.)/d' \
    "$pf"
  cat << 'EOF_BOOT_FIXES' >> "$pf"

# --- v0.4 Kernel 4.14, Adreno 612 Graphics & Forced Boot-Time ADB ---
ro.dalvik.vm.enable_uffd_gc=false
debug.renderengine.backend=skiaglthreaded
ro.hwui.use_vulkan=false
debug.sf.enable_hwc_vds=0
ro.surface_flinger.has_wide_color_display=false
ro.surface_flinger.has_HDR_display=false
ro.surface_flinger.use_color_management=false

# Force unauthenticated ADB on boot for immediate logcat capture
ro.debuggable=1
ro.adb.secure=0
ro.secure=0
persist.service.adb.enable=1
persist.service.debuggable=1
persist.sys.usb.config=mtp,adb
EOF_BOOT_FIXES
  if [ -n "$BASE_CRYPTO_PROPS" ] && [ "$pf" = "$SYS_ROOT/build.prop" ]; then
    printf "\n# Synced violet FBE props from AxionOS 2.9\n%s\n" "$BASE_CRYPTO_PROPS" >> "$pf"
  fi
done

# 6. Merge SELinux file_contexts for mkfs.erofs labeling
MERGED_FC="$WORK_DIR/merged_file_contexts"
: > "$MERGED_FC"
for fc in \
  "$SYS_ROOT/etc/selinux/plat_file_contexts" \
  "$WORK_DIR/rootfs/system_ext/etc/selinux/system_ext_file_contexts" \
  "$WORK_DIR/rootfs/product/etc/selinux/product_file_contexts" \
  "$WORK_DIR/rootfs/system"/my_*/etc/selinux/*file_contexts; do
  [ -f "$fc" ] && grep -vE '^[[:space:]]*(#|$)' "$fc" >> "$MERGED_FC" 2>/dev/null || true
done
echo "  [*] Merged file_contexts lines: $(wc -l < "$MERGED_FC")"
# === 5b. END BOOTLOOP & STABILITY FIXES ===

# === 5c. START DAILY-DRIVER PRE-FIXES ===
echo "=== 5c. Applying Daily-Driver Fixes (VoLTE/APNs, 4.14 Hotspot BPF, BT A2DP, Proximity, Video, Charging) ==="

# 1. Copy AxionOS base apns-conf.xml (clean 4G/VoLTE carrier APNs)
APN_COPIED=0
for bpart in product system; do
  bimg="$WORK_DIR/extracted/base/${bpart}.img"
  [ -f "$bimg" ] || continue
  AMNT=$(mktemp -d)
  if mount -o ro,loop "$bimg" "$AMNT" 2>/dev/null; then
    for apn_src in "$AMNT/etc/apns-conf.xml" "$AMNT/system/etc/apns-conf.xml" "$AMNT/system/product/etc/apns-conf.xml"; do
      if [ -f "$apn_src" ]; then
        mkdir -p "$WORK_DIR/rootfs/product/etc"
        cp -f "$apn_src" "$WORK_DIR/rootfs/product/etc/apns-conf.xml"
        chown 0:0 "$WORK_DIR/rootfs/product/etc/apns-conf.xml"
        chmod 0644 "$WORK_DIR/rootfs/product/etc/apns-conf.xml"
        APN_COPIED=1
        echo "  [+] Copied base apns-conf.xml from $bpart"
        break
      fi
    done
    umount "$AMNT" || true
  fi
  rmdir "$AMNT" || true
  [ "$APN_COPIED" -eq 1 ] && break
done

# 2. Strip incompatible Nord CE 4 XML flags (5G NR, Wi-Fi 6/6E, virtual proximity, stereo speaker, SUPERVOOC, OSIE/MEMC)
for odir in "$WORK_DIR/rootfs/system"/my_* "$SYS_ROOT/oplus"; do
  [ -d "$odir" ] && [ ! -L "$odir" ] || continue
  find "$odir" -type f -name "*.xml" -exec sed -i \
    -e '/support_5g/d' \
    -e '/5g_nr/d' \
    -e '/nr_always_sa/d' \
    -e '/wifi6/d' \
    -e '/wifi_6e/d' \
    -e '/80211ax/d' \
    -e '/wifi_band_6g/d' \
    -e '/virtual_proximity/d' \
    -e '/ultrasonic_proximity/d' \
    -e '/dual_speaker/d' \
    -e '/stereo_speaker/d' \
    -e '/oplus\.software\.audio\.spatial/d' \
    -e '/supervooc/d' \
    -e '/dual_cell/d' \
    -e '/video_osie/d' \
    -e '/video_sr/d' \
    -e '/display\.osie/d' \
    -e '/display\.memc/d' \
    -e '/display\.iris/d' \
    {} + 2>/dev/null || true
done

# 3. Disable Kernel 4.14 eBPF tethering offload at boot_completed (fixes Hotspot "Connected, no internet")
mkdir -p "$SYS_ROOT/etc/init"
cat << 'EOF_DAILY_RC' > "$SYS_ROOT/etc/init/init.violet_daily.rc"
on property:sys.boot_completed=1
    exec_background - root root -- /system/bin/settings put global tether_offload_disabled 1
EOF_DAILY_RC
chown 0:0 "$SYS_ROOT/etc/init/init.violet_daily.rc"
chmod 0644 "$SYS_ROOT/etc/init/init.violet_daily.rc"

# 4. Inject 4G VoLTE/VoWiFi, Hotspot, Bluetooth software A2DP & 4GB RAM background props
PROP_5C_TARGETS=("$SYS_ROOT/build.prop")
[ -f "$WORK_DIR/rootfs/system/my_product/build.prop" ] && PROP_5C_TARGETS+=("$WORK_DIR/rootfs/system/my_product/build.prop")

for pf in "${PROP_5C_TARGETS[@]}"; do
  sed -i -E \
    '/^(persist\.dbg\.ims_volte_enable|persist\.dbg\.volte_avail_ovr|persist\.dbg\.vt_avail_ovr|persist\.dbg\.wfc_avail_ovr|persist\.radio\.rat_on|net\.tethering\.noprovisioning|ro\.tethering\.noprovisioning|persist\.sys\.fflag\.override\.settings_tethering_bpf_offload|persist\.bluetooth\.a2dp_offload\.disabled|ro\.bluetooth\.a2dp_offload\.supported|persist\.sys\.oplus\.athena\.enable|ro\.oplus\.ramboost\.support)=/d' \
    "$pf"
  cat << 'EOF_DAILY_PROPS' >> "$pf"

# --- v0.4 Daily-Driver Props (VoLTE/VoWiFi, Hotspot, BT Audio, 4GB RAM) ---
persist.dbg.ims_volte_enable=1
persist.dbg.volte_avail_ovr=1
persist.dbg.vt_avail_ovr=1
persist.dbg.wfc_avail_ovr=1
persist.radio.rat_on=combine

net.tethering.noprovisioning=true
ro.tethering.noprovisioning=true
persist.sys.fflag.override.settings_tethering_bpf_offload=false

persist.bluetooth.a2dp_offload.disabled=true
ro.bluetooth.a2dp_offload.supported=false

persist.sys.oplus.athena.enable=false
ro.oplus.ramboost.support=false
EOF_DAILY_PROPS
done
# === 5c. END DAILY-DRIVER PRE-FIXES ===

# === 5d. START AUDIT-DRIVEN FIXES ===
echo "=== 5d. Applying Audit Fixes (Missing /vendor/bin RCs + violet 4G HIDL IMS Stack) ==="

# 1. Disable donor RC services referencing missing /vendor/bin/opex_postinstall.sh & cnss_diag
python3 - "$WORK_DIR/rootfs/system" "$WORK_DIR/rootfs/system_ext" "$WORK_DIR/rootfs/product" << 'PY_RC_CLEAN'
import os, re, sys

bad_bins = ("/vendor/bin/opex_postinstall.sh", "/vendor/bin/cnss_diag")
disabled_count = 0

for root_dir in sys.argv[1:]:
    if not os.path.isdir(root_dir):
        continue
    for dp, _, files in os.walk(root_dir):
        for fn in files:
            if not fn.endswith(".rc"):
                continue
            path = os.path.join(dp, fn)
            try:
                lines = open(path, "r", errors="ignore").readlines()
            except OSError:
                continue
            if not any(b in "".join(lines) for b in bad_bins):
                continue
            out = []
            skip_block = False
            changed = False
            for ln in lines:
                stripped = ln.strip()
                if stripped.startswith("service "):
                    if any(b in stripped for b in bad_bins):
                        skip_block = True
                        changed = True
                        disabled_count += 1
                        out.append("# [violet-port disabled] " + ln)
                        continue
                    else:
                        skip_block = False
                elif skip_block:
                    if stripped == "" or re.match(r"^(on |import |service )", stripped):
                        skip_block = False
                    else:
                        out.append("# [violet-port disabled] " + ln)
                        continue
                out.append(ln)
            if changed:
                open(path, "w").writelines(out)

print(f"  [+] Disabled {disabled_count} missing /vendor/bin service block(s) in donor .rc files")
PY_RC_CLEAN

# 2. Inject AxionOS 2.9 violet 4G HIDL IMS stack into system_ext (without clobbering existing donor files)
if [ -f "$WORK_DIR/extracted/base/system_ext.img" ]; then
  BSE_MNT=$(mktemp -d)
  if mount -o ro,loop "$WORK_DIR/extracted/base/system_ext.img" "$BSE_MNT" 2>/dev/null || mount -t erofs -o ro,loop "$WORK_DIR/extracted/base/system_ext.img" "$BSE_MNT" 2>/dev/null; then
    for rel_dir in app/QtiTelephonyService priv-app/ims; do
      if [ -d "$BSE_MNT/$rel_dir" ] && [ ! -d "$WORK_DIR/rootfs/system_ext/$rel_dir" ]; then
        mkdir -p "$(dirname "$WORK_DIR/rootfs/system_ext/$rel_dir")"
        cp -a "$BSE_MNT/$rel_dir" "$WORK_DIR/rootfs/system_ext/$rel_dir"
        chown -R 0:0 "$WORK_DIR/rootfs/system_ext/$rel_dir"
        echo "  [+] Injected violet 4G IMS component: system_ext/$rel_dir"
      fi
    done
    for jar in qti-telephony-hidl-wrapper.jar qti-telephony-utils.jar; do
      if [ -f "$BSE_MNT/framework/$jar" ] && [ ! -f "$WORK_DIR/rootfs/system_ext/framework/$jar" ]; then
        mkdir -p "$WORK_DIR/rootfs/system_ext/framework"
        cp -a "$BSE_MNT/framework/$jar" "$WORK_DIR/rootfs/system_ext/framework/"
        chown 0:0 "$WORK_DIR/rootfs/system_ext/framework/$jar"
        chmod 0644 "$WORK_DIR/rootfs/system_ext/framework/$jar"
        echo "  [+] Injected violet HIDL telephony jar: $jar"
      fi
    done
    if [ -d "$BSE_MNT/etc/permissions" ]; then
      mkdir -p "$WORK_DIR/rootfs/system_ext/etc/permissions"
      for xml in "$BSE_MNT/etc/permissions"/*qti* "$BSE_MNT/etc/permissions"/*ims*; do
        [ -f "$xml" ] || continue
        bn=$(basename "$xml")
        if [ ! -f "$WORK_DIR/rootfs/system_ext/etc/permissions/$bn" ]; then
          cp -a "$xml" "$WORK_DIR/rootfs/system_ext/etc/permissions/$bn"
          chown 0:0 "$WORK_DIR/rootfs/system_ext/etc/permissions/$bn"
          chmod 0644 "$WORK_DIR/rootfs/system_ext/etc/permissions/$bn"
        fi
      done
    fi
    umount "$BSE_MNT" || true
  fi
  rmdir "$BSE_MNT" || true
fi
# === 5d. END AUDIT-DRIVEN FIXES ===

# === 5e. START BLIND-BOOT HARDENING ===
echo "=== 5e. Blind-Boot Hardening (Dynamic /vendor & /odm RC Scrub, BPF/OPLUS Reboot Traps, ELF DT_NEEDED Audit) ==="

# 1. Inspect actual violet vendor.img & odm.img contents so we can scrub EVERY missing /vendor or /odm service
V_SCAN=$(mktemp -d)
O_SCAN=$(mktemp -d)
V_MNTED=0
O_MNTED=0

unpack_ro_scan() {
  local img="$1" dst="$2"
  [ -f "$img" ] || return 1
  if mount -o ro,loop "$img" "$dst" 2>/dev/null || mount -t erofs -o ro,loop "$img" "$dst" 2>/dev/null; then
    return 0
  fi
  extract.erofs -i "$img" -x -o "$dst" >/dev/null 2>&1 || return 1
  return 2
}

if unpack_ro_scan "$WORK_DIR/extracted/base/vendor.img" "$V_SCAN"; then
  V_MNTED=1
elif [ "$?" -eq 2 ]; then
  V_MNTED=0
fi
if unpack_ro_scan "$WORK_DIR/extracted/base/odm.img" "$O_SCAN"; then
  O_MNTED=1
elif [ "$?" -eq 2 ]; then
  O_MNTED=0
fi

python3 - "$V_SCAN" "$O_SCAN" "$WORK_DIR/rootfs/system" "$WORK_DIR/rootfs/system_ext" "$WORK_DIR/rootfs/product" << 'PY_HARDEN'
import os, re, sys

v_dir, o_dir = sys.argv[1], sys.argv[2]
roots = sys.argv[3:]

disabled_missing = 0
disarmed_reboot = 0
disarmed_oplus_traps = 0

def target_exists(exec_path):
    if exec_path.startswith("/vendor/"):
        rel = exec_path[len("/vendor/"):]
        return os.path.lexists(os.path.join(v_dir, rel))
    if exec_path.startswith("/odm/"):
        rel = exec_path[len("/odm/"):]
        return os.path.lexists(os.path.join(o_dir, rel))
    return True

def is_oplus_rc(path):
    low = path.lower()
    return any(k in low for k in ("oplus", "oppo", "heytap", "my_product", "my_stock", "my_bigball", "my_heytap", "my_region", "my_carrier", "my_manifest", "breeno", "coloros"))

def is_bpf_rc(path):
    low = os.path.basename(path).lower()
    return "bpf" in low or "netd" in low

for rdir in roots:
    if not os.path.isdir(rdir):
        continue
    for dp, _, files in os.walk(rdir):
        for fn in files:
            if not fn.endswith(".rc"):
                continue
            fp = os.path.join(dp, fn)
            try:
                lines = open(fp, "r", errors="ignore").readlines()
            except OSError:
                continue

            oplus_rc = is_oplus_rc(fp)
            bpf_rc = is_bpf_rc(fp)
            out = []
            skip_svc = False
            changed = False

            for ln in lines:
                st = ln.strip()
                if st.startswith("service "):
                    parts = st.split()
                    if len(parts) >= 3 and (parts[2].startswith("/vendor/") or parts[2].startswith("/odm/")):
                        if not target_exists(parts[2]):
                            skip_svc = True
                            changed = True
                            disabled_missing += 1
                            out.append("# [v0.4.2 missing-bin] " + ln)
                            continue
                    skip_svc = False
                elif skip_svc:
                    if st == "" or re.match(r"^(on |import |service )", st):
                        skip_svc = False
                    else:
                        out.append("# [v0.4.2 missing-bin] " + ln)
                        continue

                # Disarm reboot_on_failure in BPF/netd and OPLUS RC files so init does not panic-reboot
                if (bpf_rc or oplus_rc) and re.match(r"^reboot_on_failure\b", st):
                    changed = True
                    disarmed_reboot += 1
                    out.append("# [v0.4.2 disarm-reboot] " + ln)
                    continue

                # Disarm OPLUS-only critical / restart-zygote traps (keep core AOSP services untouched)
                if oplus_rc and (st == "critical" or st.startswith("critical ") or re.match(r"^onrestart\s+restart\s+(zygote|surfaceflinger)", st)):
                    changed = True
                    disarmed_oplus_traps += 1
                    out.append("# [v0.4.2 disarm-oplus-trap] " + ln)
                    continue

                out.append(ln)

            if changed:
                open(fp, "w").writelines(out)

print(f"  [+] Dynamically disabled {disabled_missing} missing /vendor|/odm service(s) across all .rc files")
print(f"  [+] Disarmed {disarmed_reboot} reboot_on_failure trigger(s) in BPF/OPLUS .rc files")
print(f"  [+] Disarmed {disarmed_oplus_traps} OPLUS critical/restart-zygote trap(s)")
PY_HARDEN

# 2. Check AxionOS 2.9 kernel for 4.14 BPF uname-spoof support (diagnostic log)
python3 - "$WORK_DIR/extracted/base/boot.img" << 'PY_BPF_CHECK'
import os, subprocess, sys, zlib

bt = sys.argv[1]
if not os.path.isfile(bt):
    sys.exit(0)
data = open(bt, "rb").read()
raw = data
gi = data.find(b"\x1f\x8b\x08")
if gi != -1:
    try:
        dec = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(data[gi:])
        if len(dec) > 100000:
            raw = dec
    except Exception:
        pass
for magic in (b"\x02\x21\x4c\x18", b"\x04\x22\x4d\x18"):
    li = data.find(magic)
    if li != -1 and raw is data:
        p = subprocess.run(["lz4", "-dc"], input=data[li:], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if len(p.stdout) > 100000:
            raw = p.stdout

hits = [t.decode() for t in (b"bpfloader", b"netbpfload", b"bpf_prog_load", b"5.4.274", b"5.10.") if t in raw]
print(f"  [*] Kernel BPF/spoof markers: {', '.join(hits) if hits else 'NONE'}")
PY_BPF_CHECK

# 3. Pre-pack ELF DT_NEEDED audit on core boot binaries (catches missing .so libs before flashing)
if command -v readelf >/dev/null 2>&1; then
  python3 - "$WORK_DIR/rootfs" "$V_SCAN" "$O_SCAN" << 'PY_ELF_AUDIT'
import os, re, subprocess, sys

rootfs, v_dir, o_dir = sys.argv[1], sys.argv[2], sys.argv[3]
sys_root = os.path.join(rootfs, "system", "system")
if not os.path.isdir(sys_root):
    sys_root = os.path.join(rootfs, "system")

def collect_libs(bit_dir):
    found = set()
    search_dirs = [
        os.path.join(sys_root, bit_dir),
        os.path.join(sys_root, bit_dir, "bootstrap"),
        os.path.join(rootfs, "system_ext", bit_dir),
        os.path.join(rootfs, "product", bit_dir),
        os.path.join(v_dir, bit_dir),
        os.path.join(o_dir, bit_dir),
    ]
    for d in os.listdir(os.path.join(rootfs, "system")):
        if d.startswith("my_"):
            search_dirs.append(os.path.join(rootfs, "system", d, bit_dir))
    for sd in search_dirs:
        if not os.path.isdir(sd):
            continue
        for root, _, files in os.walk(sd):
            for fn in files:
                if fn.endswith(".so"):
                    found.add(fn)
    return found

libs64 = collect_libs("lib64")
libs32 = collect_libs("lib")
apex_libs = {
    "libc.so", "libm.so", "libdl.so", "libdl_android.so", "libart.so", "libartbase.so",
    "libdexfile.so", "libnativehelper.so", "libnativeloader.so", "libandroidicu.so",
    "libicuuc.so", "libicui18n.so", "libz.so", "libcrypto.so", "libssl.so",
    "libnetd_resolv.so", "libbpf_bcc.so", "libcom.android.tethering.connectivity_native.so",
}

targets = [
    ("bin/surfaceflinger", libs64),
    ("bin/servicemanager", libs64),
    ("bin/app_process64", libs64),
    ("bin/app_process32", libs32),
    ("bin/netd", libs64),
    ("bin/audioserver", libs64),
    ("bin/cameraserver", libs64),
]

missing_any = False
for rel, libset in targets:
    bp = os.path.join(sys_root, rel)
    if not os.path.isfile(bp):
        continue
    out = subprocess.run(["readelf", "-d", bp], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout
    needed = re.findall(r"Shared library: \[([^\]]+)\]", out)
    miss = [lib for lib in needed if lib not in libset and lib not in apex_libs]
    if miss:
        missing_any = True
        print(f"  [!] MISSING DT_NEEDED for /{rel}: {', '.join(miss)}")
if not missing_any:
    print("  [+] ELF DT_NEEDED boot-binary audit: PASSED (no missing core .so libraries)")
PY_ELF_AUDIT
fi

[ "$V_MNTED" -eq 1 ] && umount "$V_SCAN" 2>/dev/null || true
[ "$O_MNTED" -eq 1 ] && umount "$O_SCAN" 2>/dev/null || true
rm -rf "$V_SCAN" "$O_SCAN"
# === 5e. END BLIND-BOOT HARDENING ===

echo "=== 6. Auto-detecting violet FS & repacking system, system_ext, product ==="
chmod 0644 "$SYS_ROOT/framework/services.jar" "$SYS_ROOT/framework/oplus-framework.jar" 2>/dev/null || true

KERNEL_EROFS=$(python3 - "$WORK_DIR/extracted/base/boot.img" << 'EOF_KCHECK'
import os, subprocess, sys, zlib

bt = sys.argv[1]
if not os.path.isfile(bt):
    print("0"); sys.exit(0)
data = open(bt, "rb").read()
needles = [b"erofs_fill_super", b"erofs_read_superblock", b"erofs_get_meta_page", b"CONFIG_EROFS_FS=y"]
def has_erofs(buf):
    return any(n in buf for n in needles)
if has_erofs(data):
    print("1"); sys.exit(0)
pos = 0
while True:
    idx = data.find(b"\x1f\x8b\x08", pos)
    if idx == -1: break
    try:
        dec = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(data[idx:])
        if len(dec) > 100000 and has_erofs(dec):
            print("1"); sys.exit(0)
    except Exception:
        pass
    pos = idx + 3
for magic in (b"\x02\x21\x4c\x18", b"\x04\x22\x4d\x18"):
    pos = 0
    while True:
        idx = data.find(magic, pos)
        if idx == -1: break
        try:
            p = subprocess.run(["lz4", "-dc"], input=data[idx:], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            if len(p.stdout) > 100000 and has_erofs(p.stdout):
                print("1"); sys.exit(0)
        except Exception:
            pass
        pos = idx + 4
print("0")
EOF_KCHECK
)

USE_EROFS=0
if [ "$KERNEL_EROFS" -eq 1 ] && command -v mkfs.erofs >/dev/null 2>&1; then
  USE_EROFS=1
fi
echo "Detected violet FS config: KERNEL_EROFS=$KERNEL_EROFS USE_EROFS=$USE_EROFS"

# Helper: sanitize and verify SELinux file_contexts against mkfs.erofs
validate_fc() {
  local mp="$1" fc_in="$2" fc_out="$3"
  awk 'NF>=2 && $1 ~ /^\// { if (!seen[$1]++) print }' "$fc_in" > "$fc_out" 2>/dev/null || true
  if [ ! -s "$fc_out" ]; then return 1; fi
  local tdir
  tdir=$(mktemp -d)
  touch "$tdir/probe"
  if mkfs.erofs -zlz4hc,12 -E legacy-compress --mount-point="$mp" --file-contexts="$fc_out" "$tdir/p.img" "$tdir" >/tmp/vfc.log 2>&1; then
    rm -rf "$tdir"
    return 0
  fi
  echo "  [!] validate_fc ($mp) mkfs.erofs error:"; head -n 6 /tmp/vfc.log || true
  rm -rf "$tdir" /tmp/vfc.log
  return 1
}

# Build verified SELinux file_contexts for system/system_ext/product
BASE_FC_RAW="$WORK_DIR/base_fc_raw"
FULL_FC_RAW="$WORK_DIR/full_fc_raw"
VERIFIED_FC="$WORK_DIR/verified_file_contexts"
: > "$BASE_FC_RAW"
for fc in \
  "$SYS_ROOT/etc/selinux/plat_file_contexts" \
  "$WORK_DIR/rootfs/system_ext/etc/selinux/system_ext_file_contexts" \
  "$WORK_DIR/rootfs/product/etc/selinux/product_file_contexts"; do
  [ -f "$fc" ] && grep -vE '^[[:space:]]*(#|$)' "$fc" >> "$BASE_FC_RAW" 2>/dev/null || true
done
cp "$BASE_FC_RAW" "$FULL_FC_RAW"
for fc in "$WORK_DIR/rootfs/system"/my_*/etc/selinux/*file_contexts; do
  [ -f "$fc" ] && grep -vE '^[[:space:]]*(#|$)' "$fc" >> "$FULL_FC_RAW" 2>/dev/null || true
done

USE_FC=0
if [ "$USE_EROFS" -eq 1 ]; then
  if validate_fc "/" "$FULL_FC_RAW" "$VERIFIED_FC"; then
    USE_FC=1
    echo "  [+] Verified full merged SELinux file_contexts ($(wc -l < "$VERIFIED_FC") entries)"
  elif validate_fc "/" "$BASE_FC_RAW" "$VERIFIED_FC"; then
    USE_FC=1
    echo "  [+] Verified core plat/system_ext/product SELinux file_contexts ($(wc -l < "$VERIFIED_FC") entries)"
  else
    echo "  [!] ERROR: mkfs.erofs --file-contexts validation failed! Active binary: $(which mkfs.erofs)"
    exit 1
  fi
fi

# Patch BOTH boot.img ramdisk fstab* AND vendor.img etc/fstab* so system/system_ext/product mount as EROFS
if [ "$USE_EROFS" -eq 1 ]; then
  echo "=== 6a. Patching boot.img ramdisk fstab & vendor.img fstab for EROFS system/system_ext/product ==="

  # 1) Patch boot.img first_stage_ramdisk fstab* (critical: first_stage_init reads this BEFORE /vendor mounts!)
  if [ -f "$WORK_DIR/extracted/base/boot.img" ]; then
    python3 - "$WORK_DIR/extracted/base/boot.img" << 'PY_BOOT_FSTAB'
import glob, hashlib, os, re, shutil, struct, subprocess, sys, tempfile, zlib

bt = sys.argv[1]
data = open(bt, "rb").read()
if len(data) < 1660 or data[:8] != b"ANDROID!":
    print("  [!] boot.img invalid header; skipped ramdisk fstab patch")
    sys.exit(0)

ksize = struct.unpack("<I", data[8:12])[0]
rsize = struct.unpack("<I", data[16:20])[0]
ssize = struct.unpack("<I", data[24:28])[0]
psize = struct.unpack("<I", data[36:40])[0]
hver  = struct.unpack("<I", data[40:44])[0]

if hver > 2 or rsize == 0:
    print(f"  [*] boot.img header v{hver} / ramdisk={rsize}; skipped ramdisk fstab patch")
    sys.exit(0)

def align(sz):
    return ((sz + psize - 1) // psize) * psize

koff = psize
roff = koff + align(ksize)
soff = roff + align(rsize)

dtbo_size = struct.unpack("<I", data[1632:1636])[0] if hver >= 1 else 0
dtb_size  = struct.unpack("<I", data[1648:1652])[0] if hver >= 2 else 0
dtbo_off  = soff + align(ssize)
dtb_off   = dtbo_off + align(dtbo_size)

rblob = data[roff:roff + rsize]
comp = None
if rblob[:2] == b"\x1f\x8b":
    comp = "gzip"
    cpio_bytes = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(rblob)
elif rblob[:4] == b"\x02\x21\x4c\x18":
    comp = "lz4_legacy"
    cpio_bytes = subprocess.run(["lz4", "-dc"], input=rblob, stdout=subprocess.PIPE, check=True).stdout
elif rblob[:4] == b"\x04\x22\x4d\x18":
    comp = "lz4_frame"
    cpio_bytes = subprocess.run(["lz4", "-dc"], input=rblob, stdout=subprocess.PIPE, check=True).stdout
else:
    print("  [!] Unknown ramdisk compression magic; skipped ramdisk fstab patch")
    sys.exit(0)

def patch_fstab_text(text):
    lines = text.splitlines(True)
    # Track which partitions already have an erofs entry
    has_erofs = set()
    for ln in lines:
        p = ln.split()
        if len(p) >= 3 and p[0] in ("system", "system_ext", "product") and p[2] == "erofs":
            has_erofs.add(p[0])
    out = []
    changed = False
    for ln in lines:
        p = ln.split()
        if len(p) >= 5 and p[0] in ("system", "system_ext", "product", "vendor", "odm"):
            # Strip avb / avb_keys flags from logical mount lines to prevent dm-verity boot panics
            new_ln = re.sub(r',avb_keys=[^,\s]+', '', ln)
            new_ln = re.sub(r',avb(=[^,\s]+)?', '', new_ln)
            new_ln = re.sub(r'\bavb(=[^,\s]+)?,', '', new_ln)
            if new_ln != ln:
                changed = True
                ln = new_ln
                p = ln.split()
        if len(p) >= 5 and p[0] in ("system", "system_ext", "product") and p[2] == "ext4" and p[0] not in has_erofs:
            erofs_ln = f"{p[0]}\t{p[1]}\terofs\tro\t{p[4]}\n"
            out.append(erofs_ln)
            has_erofs.add(p[0])
            changed = True
        out.append(ln)
    return "".join(out), changed

tdir = tempfile.mkdtemp(prefix="ramd_")
try:
    subprocess.run(["cpio", "-idm", "--quiet"], input=cpio_bytes, cwd=tdir, check=True)
    patched_files = 0
    for root, _, files in os.walk(tdir):
        for fn in files:
            if fn.startswith("fstab"):
                fp = os.path.join(root, fn)
                if not os.path.isfile(fp) or os.path.islink(fp):
                    continue
                txt = open(fp, "r", errors="ignore").read()
                ntxt, chg = patch_fstab_text(txt)
                if chg:
                    open(fp, "w").write(ntxt)
                    patched_files += 1
                    print(f"  [+] Patched boot ramdisk fstab: {os.path.relpath(fp, tdir)}")
    if patched_files == 0:
        print("  [*] No ext4-only fstab entries found in boot.img ramdisk")
        sys.exit(0)

    # Repack ramdisk cpio preserving root/permissions
    flist = subprocess.run(["find", "."], cwd=tdir, stdout=subprocess.PIPE, check=True).stdout
    new_cpio = subprocess.run(["cpio", "-H", "newc", "-o", "--quiet"], input=flist, cwd=tdir, stdout=subprocess.PIPE, check=True).stdout
    if comp == "gzip":
        new_rblob = subprocess.run(["gzip", "-9", "-c"], input=new_cpio, stdout=subprocess.PIPE, check=True).stdout
    elif comp == "lz4_legacy":
        new_rblob = subprocess.run(["lz4", "-l", "-9", "-c"], input=new_cpio, stdout=subprocess.PIPE, check=True).stdout
    else:
        new_rblob = subprocess.run(["lz4", "-9", "-c"], input=new_cpio, stdout=subprocess.PIPE, check=True).stdout

    hdr = bytearray(data[:psize])
    struct.pack_into("<I", hdr, 16, len(new_rblob))

    k_seg = data[koff:koff + align(ksize)]
    r_pad = new_rblob + b"\x00" * (align(len(new_rblob)) - len(new_rblob))
    s_seg = data[soff:soff + align(ssize)] if ssize > 0 else b""
    dtbo_seg = data[dtbo_off:dtbo_off + align(dtbo_size)] if dtbo_size > 0 else b""
    dtb_seg = data[dtb_off:dtb_off + align(dtb_size)] if dtb_size > 0 else b""

    new_dtbo_off = psize + len(k_seg) + len(r_pad) + len(s_seg)
    if hver >= 1 and dtbo_size > 0:
        struct.pack_into("<Q", hdr, 1636, new_dtbo_off)

    # Refresh boot.img SHA-1 ID field (offset 576, 32 bytes zero-padded)
    h = hashlib.sha1()
    h.update(data[koff:koff + ksize]); h.update(struct.pack("<I", ksize))
    h.update(new_rblob); h.update(struct.pack("<I", len(new_rblob)))
    h.update(data[soff:soff + ssize] if ssize > 0 else b""); h.update(struct.pack("<I", ssize))
    if hver >= 1 and dtbo_size > 0:
        h.update(data[dtbo_off:dtbo_off + dtbo_size]); h.update(struct.pack("<I", dtbo_size))
    if hver >= 2 and dtb_size > 0:
        h.update(data[dtb_off:dtb_off + dtb_size]); h.update(struct.pack("<I", dtb_size))
    digest = h.digest()
    hdr[576:608] = digest + b"\x00" * (32 - len(digest))

    out_bytes = bytes(hdr) + k_seg + r_pad + s_seg + dtbo_seg + dtb_seg
    open(bt, "wb").write(out_bytes)
    print(f"  [+] Rebuilt boot.img (header v{hver}, {comp} ramdisk {rsize} -> {len(new_rblob)} bytes)")
finally:
    shutil.rmtree(tdir, ignore_errors=True)
PY_BOOT_FSTAB
  fi

  # 2) Patch vendor.img etc/fstab* (supports EROFS vendor.img via extract.erofs + SELinux-labeled repack)
  VENDOR_IMG="$WORK_DIR/extracted/base/vendor.img"
  if [ -f "$VENDOR_IMG" ]; then
    V_WORK=$(mktemp -d)
    V_PATCHED=0
    if file "$VENDOR_IMG" 2>/dev/null | grep -qi "EROFS"; then
      echo "  [*] Unpacking EROFS vendor.img to patch etc/fstab*..."
      extract.erofs -i "$VENDOR_IMG" -x -o "$V_WORK" >/dev/null 2>&1
    else
      V_MNT=$(mktemp -d)
      if mount -o ro,loop "$VENDOR_IMG" "$V_MNT" 2>/dev/null; then
        cp -a "$V_MNT/." "$V_WORK/"
        umount "$V_MNT" || true
      fi
      rmdir "$V_MNT" || true
    fi

    if [ -d "$V_WORK/etc" ]; then
      python3 - "$V_WORK/etc" << 'PY_VEN_FSTAB'
import glob, os, re, sys

etc_dir = sys.argv[1]
patched = 0
for fp in sorted(glob.glob(os.path.join(etc_dir, "fstab*"))):
    if not os.path.isfile(fp) or os.path.islink(fp):
        continue
    lines = open(fp, "r", errors="ignore").readlines()
    has_erofs = set()
    for ln in lines:
        p = ln.split()
        if len(p) >= 3 and p[0] in ("system", "system_ext", "product") and p[2] == "erofs":
            has_erofs.add(p[0])
    out = []
    changed = False
    for ln in lines:
        p = ln.split()
        if len(p) >= 5 and p[0] in ("system", "system_ext", "product", "vendor", "odm"):
            new_ln = re.sub(r',avb_keys=[^,\s]+', '', ln)
            new_ln = re.sub(r',avb(=[^,\s]+)?', '', new_ln)
            new_ln = re.sub(r'\bavb(=[^,\s]+)?,', '', new_ln)
            if new_ln != ln:
                changed = True
                ln = new_ln
                p = ln.split()
        if len(p) >= 5 and p[0] in ("system", "system_ext", "product") and p[2] == "ext4" and p[0] not in has_erofs:
            out.append(f"{p[0]}\t{p[1]}\terofs\tro\t{p[4]}\n")
            has_erofs.add(p[0])
            changed = True
        out.append(ln)
    if changed:
        open(fp, "w").writelines(out)
        patched += 1
        print(f"  [+] Patched vendor fstab: {os.path.basename(fp)}")
print(f"  [*] Total vendor fstab files patched: {patched}")
PY_VEN_FSTAB

      # Repack vendor.img as EROFS with vendor_file_contexts
      VFC_RAW="$WORK_DIR/vendor_fc_raw"
      VFC_VER="$WORK_DIR/vendor_fc_verified"
      : > "$VFC_RAW"
      for fc in "$V_WORK/etc/selinux/vendor_file_contexts" "$SYS_ROOT/etc/selinux/plat_file_contexts"; do
        [ -f "$fc" ] && grep -vE '^[[:space:]]*(#|$)' "$fc" >> "$VFC_RAW" 2>/dev/null || true
      done
      rm -f "${VENDOR_IMG}.new"
      if validate_fc "/vendor" "$VFC_RAW" "$VFC_VER"; then
        mkfs.erofs -zlz4hc,12 -E legacy-compress -T 1230768000 --mount-point="/vendor" --file-contexts="$VFC_VER" "${VENDOR_IMG}.new" "$V_WORK"
        echo "  [+] Repacked vendor.img as EROFS with SELinux vendor_file_contexts"
      else
        mkfs.erofs -zlz4hc,12 -E legacy-compress -T 1230768000 "${VENDOR_IMG}.new" "$V_WORK"
        echo "  [!] Repacked vendor.img without file_contexts (fallback)"
      fi
      mv "${VENDOR_IMG}.new" "$VENDOR_IMG"
    fi
    rm -rf "$V_WORK"
  fi
fi

repack_img() {
  local label="$1" out_img="$2" src_dir="$3"
  local mp="/$label"
  [ "$label" = "system" ] && mp="/"
  rm -f "$out_img"
  if [ "$USE_EROFS" -eq 1 ] && command -v mkfs.erofs >/dev/null 2>&1; then
    if [ "$USE_FC" -eq 1 ] && [ -s "$VERIFIED_FC" ]; then
      mkfs.erofs -zlz4hc,12 -E legacy-compress -T 1230768000 --mount-point="$mp" --file-contexts="$VERIFIED_FC" "$out_img" "$src_dir"
      echo "  [+] Repacked ${label}.img (EROFS legacy-compress + SELinux file_contexts)"
    else
      mkfs.erofs -zlz4hc,12 -E legacy-compress -T 1230768000 "$out_img" "$src_dir" \
        || mkfs.erofs -zlz4hc "$out_img" "$src_dir"
      echo "  [!] Repacked ${label}.img (EROFS without file_contexts)"
    fi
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
for vbn in ("vbmeta.img", "vbmeta_system.img"):
    vb = os.path.join(d, vbn)
    if not os.path.isfile(vb): continue
    with open(vb, "r+b") as f:
        hdr = f.read(128)
        if len(hdr) >= 124 and hdr[:4] == b"AVB0":
            f.seek(123)
            f.write(b"\x03")
            print(f"  [+] Patched {vbn} AVB flags -> 0x03 (verity & verification disabled)")
        else:
            print(f"  [!] {vbn} missing AVB0 header; skipped")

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
# --- Size safety gate ---
MAX_SUPER_MB=4500
[ -f "$WORK_DIR/flashable/vendor.img" ] && MAX_SUPER_MB=5500
if [ "$TOTAL_SUPER_MB" -gt "$MAX_SUPER_MB" ]; then
  echo "ERROR: Total dynamic super footprint (${TOTAL_SUPER_MB} MB) exceeds safe violet limit (${MAX_SUPER_MB} MB)."
  echo "Stopping before zip/upload so you do not download an unflashable build."
  exit 1
fi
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
    "$LPTOOLS" resize "$part" "$sz" || "$LPTOOLS" create "$part" "$sz" || "$LPTOOLS" create "$part" "$sz" qti_dynamic_partitions || abort_msg "Not enough space in super for $part!"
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

for part in boot dtbo vbmeta vbmeta_system; do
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
for p in boot dtbo vbmeta vbmeta_system; do
  [ -f "${p}.img" ] && fastboot flash "$p" "${p}.img"
done
echo "Done. Reboot to OrangeFox and Format Data before booting."
EOF_FB
chmod 0755 "$WORK_DIR/flashable/flash_fastbootd.sh"

mkdir -p "$OUT_DIR"
cd "$WORK_DIR/flashable"
ZIP_FILE="$OUT_DIR/OxygenOS-16-violet-v0.4.2-$(date +%Y%m%d).zip"
zip -r1 "$ZIP_FILE" ./*
if [ "$(stat -c%s "$ZIP_FILE")" -gt 1990000000 ]; then
  split -b 1900M -d --suffix-length=3 "$ZIP_FILE" "${ZIP_FILE}."
  rm -f "$ZIP_FILE"
fi
if [ -n "${SUDO_UID:-}" ]; then
  chown -R "$SUDO_UID:$SUDO_GID" "$OUT_DIR"
fi
echo "=== Build Complete: $OUT_DIR ==="
