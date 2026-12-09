import os
import re
import sys

def patch_file(filepath, pattern, replacement, label):
    if not os.path.exists(filepath):
        return False
    with open(filepath, "r", encoding="utf-8", errors="ignore") as f:
        content = f.read()
    new_content, count = re.subn(pattern, replacement, content, flags=re.MULTILINE)
    if count > 0:
        with open(filepath, "w", encoding="utf-8") as f:
            f.write(new_content)
        print(f"[PATCHED] {label} in {filepath} ({count} occurrences)")
        return True
    return False

def patch_services(smali_root):
    for root, _, files in os.walk(smali_root):
        for file in files:
            path = os.path.join(root, file)
            if file == "PackageManagerServiceUtils.smali":
                patch_file(
                    path,
                    r"(\.method public static verifySignatures\([^\)]+\)Z\s+\.locals \d+)",
                    r"\1\n    const/4 v0, 0x1\n    return v0",
                    "verifySignatures bypass"
                )
            if file == "PackageManagerService.smali":
                patch_file(
                    path,
                    r"(\.method public static checkDowngrade\([^\)]+\)V\s+\.locals \d+)",
                    r"\1\n    return-void",
                    "checkDowngrade bypass"
                )

def patch_oplus_framework(smali_root):
    for root, _, files in os.walk(smali_root):
        for file in files:
            path = os.path.join(root, file)
            if "TriState" in file or "OplusAlertSlider" in file:
                patch_file(
                    path,
                    r"(\.method public getTriState\(\)I\s+\.locals \d+)",
                    r"\1\n    const/4 v0, 0x3\n    return v0",
                    "TriStateKey stub"
                )

if __name__ == "__main__":
    target = sys.argv[1]
    mode = sys.argv[2]
    if mode == "services":
        patch_services(target)
    elif mode == "oplus":
        patch_oplus_framework(target)
