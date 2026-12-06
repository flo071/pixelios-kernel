#!/usr/bin/env python3
"""Stage a dev-overlay tree for the stage-M1 PanVK gate (tools/sweetmetal/vk).

  tools/sweetmetal/vk/make-overlay.py --out DIR --launchd-plist /path/to/System/Library/xpc/launchd.plist

Copies out/libvulkan_panfrost.dylib and out/sweetvktest into the root-relative layout the SWEETDEV
overlay accepts (/usr/local/, xnu patch 0117), stages the org.pixelios.sweetvktest job file, and adds
that job to a copy of the cached launchd plist. The cached plist is required: launchd on this root reads
the monolithic cache (launchd_unsecure_cache=1) and does not scan LaunchDaemons/. Use the plist of the
CURRENTLY FLASHED root (extract it from the root image, or from a copy you kept); a stale plist replaces
the whole job list for that boot (standard/README.md, overlay47).

Then:
  tools/mkdevoverlay.py --compress DIR /tmp/sweetvk.overlay
and boot a standard image with --overlay /tmp/sweetvk.overlay (the standard args already carry
sweetdev=1 rootrw=1). After the run, a boot with the same archive and boot-arg sweetdev=restore puts
the original plist back (xnu patch 0117).
"""
import argparse
import os
import plistlib
import shutil
import sys

LABEL = "org.pixelios.sweetvktest"
JOB_FILE = "/System/Library/LaunchDaemons/" + LABEL + ".plist"
JOB = {
    "Label": LABEL,
    "ProgramArguments": ["/usr/local/bin/sweetvktest"],
    "RunAtLoad": True,
    "StandardOutPath": "/dev/console",
    "StandardErrorPath": "/dev/console",
    "EnvironmentVariables": {"OS_ACTIVITY_DT_MODE": "YES", "CFLOG_FORCE_STDERR": "1",
                             "PANVK_DEBUG": "startup", "SWEET_DRM_TRACE": "1"},
}


def die(why):
    sys.exit("make-overlay: " + why)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True, help="root-relative overlay directory to create")
    ap.add_argument("--launchd-plist", required=True, help="the flashed root's System/Library/xpc/launchd.plist")
    a = ap.parse_args()

    here = os.path.dirname(os.path.abspath(__file__))
    src = os.path.join(here, "out")
    for need in (os.path.join(src, "libvulkan_panfrost.dylib"), os.path.join(src, "sweetvktest")):
        if not os.path.isfile(need):
            die("missing %s (run tools/sweetmetal/vk/build-vk.sh first)" % need)

    out = os.path.abspath(a.out)
    if out in ("/", os.path.expanduser("~")):
        die("refusing %s as the overlay root" % out)
    os.makedirs(out, exist_ok=True)

    for rel, mode in (("usr/local/lib", 0o755), ("usr/local/bin", 0o755),
                      ("System/Library/LaunchDaemons", 0o755), ("System/Library/xpc", 0o755)):
        os.makedirs(os.path.join(out, rel), exist_ok=True)
    shutil.copy2(os.path.join(src, "libvulkan_panfrost.dylib"),
                 os.path.join(out, "usr/local/lib/libvulkan_panfrost.dylib"))
    shutil.copy2(os.path.join(src, "sweetvktest"), os.path.join(out, "usr/local/bin/sweetvktest"))
    os.chmod(os.path.join(out, "usr/local/bin/sweetvktest"), 0o755)

    with open(os.path.join(out, "System/Library/LaunchDaemons/" + LABEL + ".plist"), "wb") as f:
        plistlib.dump(JOB, f, fmt=plistlib.FMT_XML)

    with open(a.launchd_plist, "rb") as f:
        pl = plistlib.load(f)
    jobs = pl.get("LaunchDaemons")
    if not isinstance(jobs, dict):
        die("%s has no LaunchDaemons dictionary" % a.launchd_plist)
    jobs[JOB_FILE] = JOB
    with open(os.path.join(out, "System/Library/xpc/launchd.plist"), "wb") as f:
        plistlib.dump(pl, f, fmt=plistlib.FMT_BINARY)

    print("RESULT: PASS staged %s (%d jobs in the cached plist)" % (out, len(jobs)))
    print("next: tools/mkdevoverlay.py --compress %s /tmp/sweetvk.overlay" % out)


if __name__ == "__main__":
    main()
