#!/usr/bin/env python3
"""Packs the built Privileged Extension APK into a flashable Magisk/KernelSU module zip.

Usage: python tools/make_magisk_module.py [path-to-extension.apk] [output.zip]
Defaults: privileged-extension/build/outputs/apk/release/privileged-extension-release.apk
          -> fdroid-privileged-extension-own.zip
"""
import hashlib
import os
import sys
import zipfile

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
template = os.path.join(root, "tools", "magisk-module-template")
apk = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
    root, "privileged-extension", "build", "outputs", "apk", "release",
    "privileged-extension-release.apk")
out = sys.argv[2] if len(sys.argv) > 2 else os.path.join(root, "fdroid-privileged-extension-own.zip")

if not os.path.isfile(apk):
    sys.exit("APK not found: %s\nBuild it first: gradlew :privileged-extension:assembleRelease" % apk)

apk_in_module = "system/priv-app/F-DroidPrivilegedExtension/F-DroidPrivilegedExtension.apk"
xml = "system/etc/permissions/privapp-permissions-org.fdroid.fdroid.privileged.xml"
# Never ship local activation markers, logs or obsolete boot hooks.
installer = "META-INF/com/google/android/"
entries = (installer + "update-binary", installer + "updater-script", "module.prop",
           "post-mount.sh", "mount-lib.sh", xml)
hashes = []
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for arc in (*entries, apk_in_module):
        binary = arc == apk_in_module
        with open(apk if binary else os.path.join(template, arc), "rb") as f:
            data = f.read()
        if not binary:
            data = data.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
        if arc in (xml, apk_in_module):
            hashes.append(f"{hashlib.sha256(data).hexdigest()}  {arc}\n")
        info = zipfile.ZipInfo(arc)
        info.external_attr = (0o755 if arc in (installer + "update-binary", "post-mount.sh") else 0o644) << 16
        z.writestr(info, data, zipfile.ZIP_DEFLATED)
    z.writestr("payload.sha256", "".join(hashes))
print("Created", out)
