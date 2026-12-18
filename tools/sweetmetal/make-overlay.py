#!/usr/bin/env python3
"""Stage a dev-overlay tree for the stage-M0 SweetMetal bundle (tools/sweetmetal).

  tools/sweetmetal/make-overlay.py --out DIR [--launchd-plist /path/to/System/Library/xpc/launchd.plist]

Copies the built bundle and smoke test from tools/sweetmetal/out into the root-relative layout
the SWEETDEV overlay accepts (/usr/local/..., xnu patch 0117), writes the client allow-list, and
with --launchd-plist adds the one-shot job org.pixelios.sweetmetaltest to a copy of the cached
launchd plist (the file the phone's launchd reads when booted with launchd_unsecure_cache=1;
without that edit launchd does not know the job, userland note 2026-11-21). The per-job plist in
/System/Library/LaunchDaemons is staged too.

Then (on the host, phone not touched):
  tools/mkdevoverlay.py --compress DIR /tmp/sweetmetal.overlay
  tools/mkpayload.py --board cheetah --ramdisk /tmp/sweetmetal.overlay ...   # same args as the boot
and boot with sweetmetal=1 sweetmetalplugin=../../../usr/local/lib/SweetMetal sweetdev=1 rootrw=1.
The kernel allowlist accepts /usr/local/ and /System/Library/LaunchDaemons/org.pixelios.*, so no
xnu change is needed for the overlay itself.

Safety: the default client allow-list is only "sweetmetaltest". backboardd gets nil from the
device and keeps the working GLES path; do not add it until the device can create a queue.
"""
import argparse
import os
import plistlib
import shutil
import sys

LABEL = "org.pixelios.sweetmetaltest"
JOB_FILE = "/System/Library/LaunchDaemons/" + LABEL + ".plist"
JOB = {
    "Label": LABEL,
    "ProgramArguments": ["/usr/local/bin/sweetmetaltest"],
    "RunAtLoad": True,
    "StandardOutPath": "/dev/console",
    "StandardErrorPath": "/dev/console",
    "EnvironmentVariables": {"OS_ACTIVITY_DT_MODE": "YES", "CFLOG_FORCE_STDERR": "1",
                             "PANVK_DEBUG": "startup"},
}


def die(why):
    sys.exit("make-overlay: " + why)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True, help="root-relative overlay directory to create")
    ap.add_argument("--launchd-plist", help="the root's System/Library/xpc/launchd.plist (binary plist)")
    ap.add_argument("--client", action="append", default=[], metavar="NAME",
                    help="extra process name for sweetmetal-clients (repeatable; the test is always allowed)")
    ap.add_argument("--job-env", action="append", default=[], metavar="KEY=VALUE",
                    help="extra environment variable for the launchd job (repeatable; e.g. SWEET_DRM_TRACE=1)")
    a = ap.parse_args()
    job_env = {}
    for kv in a.job_env:
        key, sep, val = kv.partition("=")
        if not sep or not key:
            die("--job-env wants KEY=VALUE, got %r" % kv)
        job_env[key] = val

    here = os.path.dirname(os.path.abspath(__file__))
    src = os.path.join(here, "out")
    bundle = os.path.join(src, "SweetMetal.bundle")
    test = os.path.join(src, "sweetmetaltest")
    vk = os.path.join(here, "vk", "out", "libvulkan_panfrost.dylib")
    for need in (os.path.join(bundle, "SweetMetal"), os.path.join(bundle, "Info.plist"), test, vk):
        if not os.path.isfile(need):
            die("missing %s (run tools/sweetmetal/build.sh and tools/sweetmetal/vk/build-vk.sh first)" % need)

    out = os.path.abspath(a.out)
    if out in ("/", os.path.expanduser("~")):
        die("refusing %s as the overlay root" % out)
    os.makedirs(out, exist_ok=True)

    dst = os.path.join(out, "usr/local/lib/SweetMetal.bundle")
    shutil.rmtree(dst, ignore_errors=True)
    shutil.copytree(bundle, dst)
    for path in (os.path.join(out, "usr/local/bin"), os.path.join(out, "usr/local/etc")):
        os.makedirs(path, exist_ok=True)
    shutil.copy2(test, os.path.join(out, "usr/local/bin/sweetmetaltest"))
    os.chmod(os.path.join(out, "usr/local/bin/sweetmetaltest"), 0o755)
    shutil.copy2(vk, os.path.join(out, "usr/local/lib/libvulkan_panfrost.dylib"))
    with open(os.path.join(out, "usr/local/etc/sweetmetal-clients"), "w") as f:
        f.write("# processes that may see the stage-M0 Metal device (one name per line)\n")
        f.write("sweetmetaltest\n")
        for name in a.client:
            f.write(name + "\n")

    job = dict(JOB)
    if job_env:
        env = dict(job.get("EnvironmentVariables", {}))
        env.update(job_env)
        job["EnvironmentVariables"] = env
    os.makedirs(os.path.join(out, "System/Library/LaunchDaemons"), exist_ok=True)
    with open(os.path.join(out, "System/Library/LaunchDaemons/org.pixelios.sweetmetaltest.plist"), "wb") as f:
        plistlib.dump(job, f, fmt=plistlib.FMT_XML)

    if a.launchd_plist:
        with open(a.launchd_plist, "rb") as f:
            pl = plistlib.load(f)
        jobs = pl.get("LaunchDaemons")
        if not isinstance(jobs, dict):
            die("%s has no LaunchDaemons dictionary" % a.launchd_plist)
        jobs[JOB_FILE] = job
        os.makedirs(os.path.join(out, "System/Library/xpc"), exist_ok=True)
        with open(os.path.join(out, "System/Library/xpc/launchd.plist"), "wb") as f:
            plistlib.dump(pl, f, fmt=plistlib.FMT_BINARY)
    else:
        print("make-overlay: NOTE no --launchd-plist: the job is staged but the cached launchd "
              "plist does not list it, so launchd will not start it")

    print("RESULT: PASS staged %s" % out)
    print("next: tools/mkdevoverlay.py --compress %s /tmp/sweetmetal.overlay" % out)


if __name__ == "__main__":
    main()
