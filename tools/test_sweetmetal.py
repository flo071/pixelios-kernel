#!/usr/bin/env python3
"""Host checks for the stage-M0 SweetMetal bundle and its kernel hook (docs/research/46). No phone.

Checks: the patch exists and sets the two Metal properties only behind sweetmetal=1; its three boot
args are in tools/bootargs-known.txt under patch:0456; the plugin's class name matches the Info.plist
principal class and the kernel default; the device subclass is guarded by the iOS 16.7 size; the bundle
is only handed to an allow-listed process with sweetmetaltest as the default; both binaries are signed;
and the overlay paths are ones tools/mkdevoverlay.py accepts.
"""
import os
import plistlib
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HERE = os.path.join(ROOT, "tools", "sweetmetal")
PATCH = os.path.join(ROOT, "xnu", "patches", "0456-cheetah-metal-plugin.patch")


def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


class T(unittest.TestCase):
    def setUp(self):
        self.patch = read(PATCH)
        self.plugin = read(os.path.join(HERE, "SweetMetal.m"))
        self.build = read(os.path.join(HERE, "build.sh"))
        self.test = read(os.path.join(HERE, "sweetmetaltest.m"))

    def test_patch_is_the_metal_hook(self):
        self.assertIn("patch 0456", self.patch, "the patch header names the stage")
        self.assertIn("docs/research/46", self.patch)
        self.assertIn('PE_parse_boot_argn("sweetmetal", &wantMetal', self.patch)
        self.assertRegex(self.patch, r"if \(wantMetal != 0\) \{", "the advertisement is opt-in")
        for prop in ("MetalPluginName", "MetalPluginClassName"):
            self.assertIn('setProperty("%s"' % prop, self.patch)
        # Nothing but the two properties and the log may be added in that branch.
        added = [l[1:] for l in self.patch.splitlines() if l.startswith("+") and not l.startswith("+++")]
        for line in added:
            self.assertNotRegex(line, r"write32|read32|out32|mmio", "M0 must not touch hardware")

    def test_boot_args_are_known(self):
        known = read(os.path.join(ROOT, "tools", "bootargs-known.txt"))
        for arg in ("sweetmetal", "sweetmetalplugin", "sweetmetalclass"):
            self.assertIn("%s\tpatch:0456\n" % arg, known, arg)

    def test_class_names_agree(self):
        self.assertIn('#define SMTL_DEVICE_CLASS "SweetMTLDevice"', self.plugin)
        with open(os.path.join(HERE, "Info.plist"), "rb") as f:
            plist = plistlib.load(f)
        self.assertEqual(plist["NSPrincipalClass"], "SweetMTLDevice")
        self.assertEqual(plist["CFBundleExecutable"], "SweetMetal")
        self.assertIn('char klass[64] = "SweetMTLDevice";', self.patch)

    def test_runtime_subclass_is_guarded(self):
        self.assertIn("#define SMTL_MTLDEVICE_SIZE 528", self.plugin)
        self.assertIn('objc_getClass("_MTLDevice")', self.plugin)
        self.assertIn("objc_allocateClassPair(base, SMTL_DEVICE_CLASS, 0)", self.plugin)
        self.assertIn('"MTLDevice", "MTLDeviceSPI"', self.plugin)
        self.assertIn("(IMP)_objc_msgForward", self.plugin)
        self.assertIn("forwardInvocation:", self.plugin)
        # The runtime device class must never call the private base initialiser. The M2 resource
        # classes are plain NSObject subclasses and may call it, so check only the device donor.
        device = self.plugin.split("@implementation SweetDeviceMethods", 1)[1].split("@end", 1)[0]
        self.assertNotIn("[super init]", device)
        self.assertIn("initWithAcceleratorPort:(uint32_t)port", self.plugin)
        for hook in ("initLimits", "initFeatureQueries"):
            self.assertIn("- (void)%s" % hook, self.plugin)

    def test_client_allow_list(self):
        self.assertIn('#define SMTL_DEFAULT_CLIENT "sweetmetaltest"', self.plugin)
        self.assertIn('#define SMTL_CLIENTS      "/usr/local/etc/sweetmetal-clients"', self.plugin)
        self.assertIn("sweet_client_allowed(proc)", self.plugin)
        self.assertIn("sweetmetaltest", self.test)
        # The plugin must refuse a process it does not know instead of defaulting to yes.
        self.assertIn("refusing: %s is not in %s", self.plugin)
        self.assertIn("return 0;", self.plugin)

    def test_outputs_are_signed(self):
        self.assertEqual(self.build.count('"$TC/ldid" -S'), 2, "both binaries must be ad-hoc signed")
        self.assertIn("RESULT: PASS built", self.build)

    def test_overlay_paths_are_packable(self):
        sys.path.insert(0, os.path.join(ROOT, "tools"))
        import importlib.util

        spec = importlib.util.spec_from_file_location("mkdevoverlay", os.path.join(ROOT, "tools", "mkdevoverlay.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        for path in ("/usr/local/lib/SweetMetal.bundle/SweetMetal",
                     "/usr/local/bin/sweetmetaltest",
                     "/usr/local/etc/sweetmetal-clients",
                     "/System/Library/LaunchDaemons/org.pixelios.sweetmetaltest.plist",
                     "/System/Library/xpc/launchd.plist"):
            self.assertIsNone(mod.path_check(path), path)

    def test_research_note_pins_the_contract(self):
        doc = read(os.path.join(ROOT, "docs", "research", "46-metal-ios16-cheetah.md"))
        for needle in ("IOAcceleratorES", "MetalPluginName", "MetalPluginClassName", "_MTLDevice",
                       "528", "PanVK", "backboardd"):
            self.assertIn(needle, doc)

    def test_m1_panvk_port_is_complete(self):
        mesa = os.path.join(HERE, "mesa")
        patches = {
            "0004": ("drmGetDevices2", "DRM_NODE_RENDER", "drmDevicesEqual"),
            "0005": ("drm_format_mod", "DETECT_OS_APPLE"),
            "0006": ("sysmacros", "#ifndef __APPLE__"),
            "0007": ("dynamic_lookup", "panvk_link_args"),
            "0008": ("build_id_len", "LC_UUID"),
            "0009": ("darwin_drm_weak", "vulkan-drivers"),
            "0010": ("ctr_el0", "hw.cachelinesize"),
        }
        for num, needles in patches.items():
            names = [n for n in os.listdir(mesa) if n.startswith(num + "-")]
            self.assertEqual(len(names), 1, num)
            text = read(os.path.join(mesa, names[0]))
            for needle in needles:
                self.assertIn(needle, text, "%s: %s" % (num, needle))
        vk = os.path.join(HERE, "vk")
        for need in ("panvk_drm_devices.c", "sweetvktest.c", "build-vk.sh", "setup-mesa.sh",
                     "make-overlay.py", "README.md"):
            self.assertTrue(os.path.isfile(os.path.join(vk, need)), need)
        build = read(os.path.join(vk, "build-vk.sh"))
        self.assertIn("libvulkan_panfrost.dylib", build)
        self.assertIn("ldid\" -S", build)
        test = read(os.path.join(vk, "sweetvktest.c"))
        self.assertIn("vk_icdGetInstanceProcAddr", test)
        self.assertIn("vkCreateDevice", test)
        self.assertIn("RESULT: PASS PanVK", test)
        overlay = read(os.path.join(vk, "make-overlay.py"))
        self.assertIn("org.pixelios.sweetvktest", overlay)
        self.assertIn("launchd-plist", overlay)


if __name__ == "__main__":
    unittest.main(verbosity=2)
