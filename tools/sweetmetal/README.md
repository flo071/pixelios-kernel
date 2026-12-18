# SweetMetal (cheetah, iOS 16.7): stage M0, discovery only

Metal.framework on the Pixel 7 Pro port currently finds no device: the kernel's
`IOAcceleratorES` node (xnu patch 0084) carries no `MetalPluginName`, so Metal passes over it and
CoreAnimation keeps using the working GLES path through `libsweetgl`/Mesa. This directory starts the
other route: a real Metal driver bundle, on top of the PanVK/panthor stack the port already has.

Stage **M0** proves the discovery chain and nothing else. It registers a `SweetMTLDevice` with Metal,
answers the queries a registration needs, logs every selector Metal sends that is not implemented, and
**refuses to create queues, buffers or pixels**. The reasoning, citations and the stages after M0 are in
`docs/research/46-metal-ios16-cheetah.md`.

**Observed on the phone 2026-12-06 (run `m0b-20261205T233100Z`):** Metal loaded the bundle, registered
the class in every Metal-using process, called `-initWithAcceleratorPort:`, and `_MTLAddDevice` called
`initLimits`/`initFeatureQueries`. The allow-listed `sweetprobe` got a device from
`MTLCreateSystemDefaultDevice()` (`device 0x104807f20`); all other processes were refused and the UI kept
running on GLES. No queue or buffer was created (by design).

Stage **M1** (does PanVK open a `VkDevice` on the G710?) lives in `vk/`, with its own README, build
scripts and the four Mesa port patches in `mesa/`.

Stage **M2** (`MTLBuffer`/queue/command buffer/blit over `VkBuffer`) is in `SweetMetal.m` +
`tools/sweetmetal/vk/sweet_vk.c`; the device opens the ICD for allow-listed clients. Stage **M3a** is `m3.comp`
(GLSL -> SPIR-V at build time, embedded) plus the Metal compute classes; the gate `buf[i]=i*3+7`
passed on hardware. Stage **M3b** translates the real CA Metal library on the host with the master
`metal2vulkan` CLI; `m3b-translate.py` does that and reports coverage. The taps for the plugin are
listed in `docs/research/46-metal-ios16-cheetah.md` sections 4c-4e.

## What is here

| File | What |
|---|---|
| `SweetMetal.m` | the bundle: a runtime subclass of the private `_MTLDevice` (size guard 528, iOS 16.7), `MTLDevice`/`MTLDeviceSPI` conformance, registration hooks, conservative queries, forwarding, process allow-list |
| `Info.plist` | `NSPrincipalClass = SweetMTLDevice` |
| `sweetmetaltest.m` | public-API smoke test: `MTLCreateSystemDefaultDevice`, queries, then a queue/buffer attempt that M0 refuses |
| `sweetmetal_log.h` | one log line to `/dev/console`, stderr and `/private/var/dev/sweetmetal.log` |
| `build.sh` | iOS arm64 build with the theos SDK, ad-hoc `ldid -S` for both binaries |
| `make-overlay.py` | stages a dev-overlay tree and adds the one-shot launchd job to a copy of the cached launchd plist |

Kernel side: patch **0456** sets `MetalPluginName`/`MetalPluginClassName` on the 0084 node, only with
boot-arg `sweetmetal=1`; `sweetmetalplugin` and `sweetmetalclass` override the names.

## Build (host only, no phone)

```sh
tools/sweetmetal/build.sh
# RESULT: PASS built .../out/SweetMetal.bundle (...) and .../out/sweetmetaltest (...)
```

Needs the local artifacts root the Mesa builds use (`PIXELIOS_ARTIFACTS`) with the theos iPhoneOS 16.5
SDK, ld64 and ldid; `CC` overrides the compiler.

## Try it on the phone (maintainer, phone free)

1. Stage the overlay with the phone root's cached launchd plist (a copy is enough, nothing is written
   back):

   ```sh
   tools/sweetmetal/make-overlay.py --out /tmp/sweetmetal-overlay \
       --launchd-plist PATH-TO-THE-CACHED-LAUNCHD-PLIST
   tools/mkdevoverlay.py --compress /tmp/sweetmetal-overlay /tmp/sweetmetal.overlay
   ```

2. Build the boot image as usual, adding the overlay and these boot args:

   ```
   sweetmetal=1 sweetmetalplugin=../../../usr/local/lib/SweetMetal \
   sweetdev=1 rootrw=1
   ```

   `sweetmetalplugin` with `..` is the macOS mechanism (NVMTL) for a bundle outside
   `/System/Library/Extensions`; the dev overlay may write `/usr/local/` and
   `/System/Library/LaunchDaemons/org.pixelios.*` without a kernel change.

3. Read the result: `/private/var/dev/sweetmetal.log` over USB (the console drops lines under load).
   For the full M0 check add `sweetprobe` to `/usr/local/etc/sweetmetal-clients` and use the existing
   `com.pixos.sweetprobe` job: it calls `MTLCreateSystemDefaultDevice()` at boot.

Expected, in order (the first two lines are from the 2026-12-06 run):

```
SWEET MTL: [pid backboardd] refusing: backboardd is not in /usr/local/etc/sweetmetal-clients ...
SWEET MTL: [pid sweetmetaltest] registered SweetMTLDevice on _MTLDevice (instance size 528)
SWEET MTL: [pid sweetmetaltest] initWithAcceleratorPort N in sweetmetaltest
SWEET MTL: [pid sweetmetaltest] device up: registryID N, discovery/census only ...
SWEET MTL: ... supportsFamily ...
SWEET MTL: ... newCommandQueue refused (M0 has no queue implementation)
```

If `registered` appears but no `initWithAcceleratorPort`, Metal said no to the bundle/class: the log then
also shows nothing between, so check the bundle path (`sweetmetalplugin`). On 20H392 the class-property
and the plugin name with three parent components both work (observed 2026-12-06, research 46 section 4a).

## Safety

* Default off. Without `sweetmetal=1` the kernel node is exactly as before.
* Only `/usr/local/etc/sweetmetal-clients` entries get a device; the default is just
  `sweetmetaltest`. **Do not add `backboardd`** until the device can create a queue: a registered device
  that fails a queue makes the window server abort (hakios, QEMU 2026-10-27).
* M0 does not open `SweetMaliCSF`, allocate GPU memory or submit a job.
