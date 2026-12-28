# 46 - Metal on iOS 16 for cheetah (Mali-G710): the discovery contract, what is already there, and a staged path to the first pixels

Desk research and stage-M0 code, 2026-12-05/06. No phone was touched for this note: the maintainer's
Claude Code agent has the device, and every hardware claim below is either marked **[repo-obs]** (a run
recorded in this repo) or taken from a cited external source. Tags follow AGENTS.md rule 5: **[src]** read
from the cited source, **[obs]** I ran it on the host, **[guess]** not verified.

Scope: the **userland Metal layer** and the one kernel hook it needs, on cheetah (Pixel 7 Pro, gs201,
Mali-G710). The GPU core itself is already up: CSF firmware, VMs, groups, submit/wait and the IOKit user
client `SweetMaliCSF` are hardware-observed (`device/google/cheetah/docs/GPU-G710-2026-11-21.md`, stages
a-d3), and the iOS UI is GPU-composited through Mesa/panthor + `libsweetgl` **[repo-obs, README
2026-11-29]**. Metal is the item the README lists as not done.

## 0. Summary

1. **Metal is a driver-bundle protocol, not a kernel GPU driver.** On iOS 16.7, `Metal.framework`'s
   `_MTLRegisterDevices` matches the IORegistry class `IOAcceleratorES`, reads `MetalPluginName` and
   `MetalPluginClassName` from the matching service, `dlopen`s
   `/System/Library/Extensions/<MetalPluginName>.bundle`, makes the class and calls
   `-initWithAcceleratorPort:` on it. `_MTLAddDevice` then requires the class to conform to `MTLDevice`
   **and** the private `MTLDeviceSPI`, and calls `-initLimits` and `-initFeatureQueries`. [src: ios-fuxi
   metal lane, 20H392 cache; NVMTL for the same `MetalPluginName` key on macOS]
2. **cheetah can take the route the Pixel 6a could not.** Mesa's real Vulkan target for panthor is
   Valhall v10+ CSF, which is exactly the G710; doc 18 section 6 closed "Metal over Vulkan" for the G78
   only because PanVK does not build for v9 [src: doc 18 s.6(b), `src/panfrost/vulkan/meson.build`].
   cheetah already has the panthor DRM ABI emulated in userland (`sweet_drm_csf.c` over
   `SweetMaliCSF`), so a **Metal plugin -> PanVK -> sweet_drm_csf -> SweetMaliCSF** stack needs no new
   kernel GPU machinery [repo-obs: userland `wip/cheetah-gpu`, GPU doc stages d2-d3].
3. **A Metal device that exists but cannot draw breaks the window server.** On a hosted XNU a partial
   device registered, then `backboardd` failed `[Metal] Failed to create MTLCommandQueue` and exited
   [src: hakios `docs/metal-plan.md`, QEMU 2026-10-27]. So the kernel advertisement is **opt-in**
   (`sweetmetal=1`), and the M0 plugin gives a device **only to an allow-listed process**
   (`sweetmetaltest` by default). `backboardd` keeps getting nil and keeps the working GLES path.
4. **Stage M0 is in this branch and observed on the phone (2026-12-06).** Kernel patch 0456 sets the two
   registry properties only with `sweetmetal=1`; `tools/sweetmetal/` builds a runtime-subclass
   `SweetMTLDevice` bundle. In run `m0b-20261205T233100Z` Metal loaded the bundle, registered the class
   in every Metal-using process, and `_MTLAddDevice` called `initLimits`/`initFeatureQueries`. The
   allow-listed `sweetprobe` got a device from `MTLCreateSystemDefaultDevice()`
   (`device 0x104807f20`); all other processes got nil and the UI kept rendering on GLES. The stage
   deliberately implements no queue and no resources (section 4a).
5. **The long pole is not discovery, it is the Metal object graph and shader translation.** A complete
   `MTLDevice` needs queues, command buffers, encoders, resources, pipeline states and libraries (53
   classes, ~1200 methods in Apple's own [src: hakios]); and QuartzCore's Metal renderer wants
   precompiled Metal libraries, i.e. AIR -> SPIR-V. The stages in section 4 order that so each one has a
   hardware-visible result.

## 1. Why cheetah and not bluejay

| Item | bluejay (gs101, Mali-G78) | cheetah (gs201, Mali-G710) | Source |
|---|---|---|---|
| GPU interface | JM (no firmware) | **CSF** (MCU + vendor firmware) | doc 17 s.1.1; GPU doc s.1.1 |
| Mesa Vulkan (PanVK) | **not built for v9** | v10+ is the real PanVK target | doc 18 s.6(b) |
| Driver seam in Mesa | panfrost (JM) | **panthor** (CSF), already emulated by `sweet_drm_csf.c` | GPU doc s.4.2 |
| Working UI path | GLES via Mesa, partly | GLES via Mesa at ~43-49 fps, standard image | README 2026-11-29 |
| Kernel GPU core in this tree | patches 0102-0105 | patches **0425/0426**, hardware-observed d0-d3 | GPU doc s.0a |

The consequence is the one doc 18 already stated: on bluejay a Metal-over-Vulkan plugin would first
need a v9 PanVK port; on cheetah the Vulkan driver is the supported one. This note therefore does not
revisit the GLES decision: `libsweetgl` stays the production renderer, Metal is an additional path.

## 2. The iOS 16 Metal discovery contract

All addresses are unslid and specific to the 20H392 (iOS 16.7) shared cache; they are **not constants to
ship**, only the map used to read the code. Our userland is 20H392, so the map applies to this port.

| Step | What happens | Evidence |
|---|---|---|
| 1 | `_MTLRegisterDevices` (0x181b144c8) calls `IOServiceMatching("IOAcceleratorES")` and iterates; for each service `_getMetalPluginClassForService` (0x181a3c7c8) runs | [src fuxi metal lane] |
| 2 | It reads the string properties `MetalPluginName` and `MetalPluginClassName` from the service | [src fuxi; NVMTL `kexts/NVRM/accel/Info.plist:37` for the same keys on macOS] |
| 3 | It loads `/System/Library/Extensions/<MetalPluginName>.bundle`, resolves the class by `MetalPluginClassName` (or the bundle's `NSPrincipalClass`), and checks it is a subclass of `_MTLDevice` | [src fuxi] |
| 4 | It allocates the class and calls `-initWithAcceleratorPort:` | [src fuxi, 0x181b14578..0x181b14580] |
| 5 | `_MTLAddDevice` (0x181a1b3b0) checks conformance to `MTLDevice` and `MTLDeviceSPI`, then calls `-initLimits` and `-initFeatureQueries` | [src fuxi] |
| 6 | `MTLCreateSystemDefaultDevice` returns the sole registered device | [src fuxi] |

Two details matter for the code:

* **The class may be created at runtime.** `NSBundle -classNamed:` requires the class to belong to that
  bundle; a class made with `objc_allocateClassPair` has no image owner. fuxi relies on the
  `NSPrincipalClass` fallback (`__NSBundleGetPrincipalClassFromInfoDict` resolves it with
  `NSClassFromString`), and passes `_MTLDevice` size guard 528 (not 536: 536 is iOS 17) [src fuxi].
* **The private base must not run uninitialised.** fuxi overrides every inherited method with
  `_objc_msgForward`, copies `NSObject` + its forwarding helper onto the runtime class, and answers
  unknown selectors with zeroes of the type encoding taken from the method/protocol [src
  `FuxiObject -forwardInvocation:`]. Stage M0 does the same, in a much smaller form.

fuxi's M4 reports the whole chain **PASS on device** for iOS 16.7 on a different GPU (Adreno), including
the `IOAcceleratorES` metaclass lookup and bundle registration [src fuxi `docs-lanes/metal.md`]. The
discovery half is therefore not speculative; what is unproven on our tree is the bundle path and the
iOS 16 sandbox/AMFI behaviour for a non-Apple plugin.

## 3. What this tree already provides

* **Kernel:** 0084 publishes an empty `IOAcceleratorES : IOService` under `AppleCLCD` (that is why
  QuartzCore's accelerator lookup succeeds quickly today). It has no Metal properties, so Metal passes
  over it and CA falls to GLES. Patch 0456 adds the properties, gated.
* **GPU core:** 0425 (CSF firmware, VM, groups, submit, wait) and 0426 (`SweetMaliCSF` user client:
  BOs, binds at user VAs, groups, submit, importSurface, cache sync). d2 ran 201 jobs through the user
  client from an iOS process; d3 got Mesa compute **compiled and queued** but not completed (open
  problems 1/2 in the GPU doc are about FLUSH_CACHE2 parking and a userland hang, not discovery).
* **Userland:** Mesa 26.3.1 panfrost/panthor static libs + `sweet_drm_csf.c` + `libsweetgl.dylib`
  (userland `wip/cheetah-gpu`, `tools/mesa-csf/`). The same `pan_kmod` panthor backend is what PanVK
  uses, so a Vulkan build is a build-system change, not a new kernel ABI.

## 4. Stages

Each stage has one result that can be read on the phone and one that can be read on the host; a stage
without both is not done. M0 is this branch.

| Stage | What | Seen on the phone | Host check |
|---|---|---|---|
| **M0 discovery** (this branch, **observed 2026-12-06**) | patch 0456 (opt-in properties) + `SweetMetal.bundle` runtime class + `sweetmetaltest` | `SWEET MTL: registered SweetMTLDevice ...`; `SweetMTLDevice ... device up: registryID N`; test prints the device and refuses queue/buffer | `tools/sweetmetal/build.sh`, `tools/test_sweetmetal.py`, `tools/mkdevoverlay.py` accepts the overlay |
| M1 Vulkan in the plugin | build PanVK (panthor, v10) for iOS + `libsweetvk` over `sweet_drm_csf`; open a `VkInstance`/`VkDevice` inside `SweetMTLDevice` for allow-listed clients | `SWEET MTL: VkDevice Mali-G710, queue family N, memory ...` | Mesa cross build (userland side), loader-less static link |
| M2 transfer-only Metal | `MTLBuffer`, `MTLCommandQueue`, `MTLCommandBuffer`, `MTLBlitCommandEncoder` fill/copy over `VkBuffer`; `MTLCreateSystemDefaultDevice` + a read-back | compute-free pattern is read back through the CPU mapping | unit test on the plugin's Metal-level logic where it is pure |
| M3 compute | AIR -> SPIR-V in process (metal2vulkan or an own subset) + `MTLComputePipelineState` | `buf[i]=i*3+7` on the G710 shader cores, checked by the CPU | translator corpus over the cache's CA metallibs (doc 18 s.6(a)) |
| M4 render + IOSurface | render pipeline, textures, `newTextureWithDescriptor:iosurface:plane:`, present through `AppleCLCD` | one triangle into an IOSurface that the panel shows | surface import/stride tests |
| M5 CA on Metal | allow `backboardd`, CA's `metal_new_context`; keep GLES as the fallback | `SWEET MTL: CA metal context`, frame rate vs `libsweetgl` | regression run on the standard image |
| M6 cleanup | remove the diagnostic allow-list and the stage logs; independent review; standard image | ship/no-ship decision | gate + review |

M1 is deliberately before any Metal object: if PanVK cannot open a G710 device on our emulated panthor
ABI, the whole route is wrong and no amount of `MTLDevice` code helps. M2 is deliberately transfer-only:
it gives a working queue and memory model without a shader compiler, the same cut fuxi used.

### 4a. M0 observed on hardware (2026-12-06)

Run `m0b-20261205T233100Z` (USB log `logs/m0b-20261205T233100Z.log`, logs are not in git). Image: the standard
cheetah command line, `--wdt 300`, `--kernel` = the `xnu-local-build` kernel of this branch (sha256
`d0be52c3...`), and a dev overlay with **only** `/usr/local/lib/SweetMetal.bundle` and
`/usr/local/etc/sweetmetal-clients` (no `launchd.plist`: the standard root's job list stays untouched).
Extra boot args: `sweetmetal=1 sweetmetalplugin=../../../usr/local/lib/SweetMetal`. The standard root
already boots with `rootrw=1 sweetdev=1`; `fastboot boot` only, no partition was flashed.

Observed, in this order:

* kernel: `SWEET METAL: IOAcceleratorES advertises MetalPluginName ../../../usr/local/lib/SweetMetal class SweetMTLDevice (sweetmetal=1, patch 0456)`
* overlay: `4 written, 0 skipped, 0 refused/failed`
* every Metal-using process registers the class: `registered SweetMTLDevice on _MTLDevice (instance size 528)`
  (backboardd, SpringBoard, chronod, FitnessWidget, CollectionsPoster, MapKit.SnapshotService, sweetprobe)
* Metal calls `-initWithAcceleratorPort:` in each of them; all names not in the allow-list are refused
  (`refusing: <name> is not in /usr/local/etc/sweetmetal-clients (default client only: sweetmetaltest)`)
* the allow-listed `sweetprobe` gets the device: `device up: registryID 4294967616`, then
  `initLimits` and `initFeatureQueries`, and the probe's public call logs
  `SWEETPROBE: MTLCreateSystemDefaultDevice fn 0x1bc6b7760 device 0x104807f20`
* no queue/buffer was requested, the UI kept running (SWEET FPS after the device-up, Wi-Fi up, no panic)

This answers open questions 1 and 2 for 20H392 and meets M0's acceptance. It does **not** prove a queue, a
buffer or any GPU work; that starts at M1.

### 4b. M1 host state: PanVK builds for iOS (2026-12-06)

M1 is the gate that decides the route: open a PanVK `VkDevice` on the emulated panthor ABI. The host
half is done and committed; the device run is the remaining step.

* Mesa 26.3.1 with `-Dvulkan-drivers=panfrost` configures and builds for `arm64-apple-ios16.0` from the
  already-patched userland tree (0001 darwin-drm, 0002 G710 model row, 0003 Mach-O shader cache) after
  four small port patches in `tools/sweetmetal/mesa/`:
  * **0004** adds libdrm device enumeration to the darwin shim (`drmGetDevices2`, `drmGetDevice2`,
    `drmFreeDevice(s)`, `drmDevicesEqual`, `DRM_NODE_*`, `DRM_BUS_*`), which `vk_instance.c` and
    `panvk_wsi.c` use. The definitions are in `tools/sweetmetal/vk/panvk_drm_devices.c`: one fake
    device whose render node is `/dev/null`, because `sweet_drm_csf` keys everything on its own client
    and PanVK only passes the fd around as a token [obs: `open("/dev/null", O_RDWR)` and `stat` work].
  * **0005** keeps `vk_image::drm_format_mod` on Apple (the Vulkan runtime compiles it only on
    Linux/BSD, PanVK reads it unconditionally).
  * **0006** guards `sys/sysmacros.h` (Linux-only header; Darwin has `major()`/`minor()` in
    `sys/types.h`).
  * **0007** links the ICD with `-undefined dynamic_lookup`: the drm shim lives in the embedding app and
    the WSI entrypoints that are not compiled here resolve to 0.
  * **0008** accepts the 16-byte Mach-O `LC_UUID` as the build id (`panvk_CreateInstance` required a
    20-byte GNU SHA1 note; Darwin's `util/build_id.c` returns the UUID, so every instance creation
    failed with `VK_ERROR_INITIALIZATION_FAILED`). Found by the first device run, see below.
  * **0009** stops compiling the weak `darwin_drm_weak.c` ENOSYS stubs into the ICD: they are defined
    inside the dylib, so dyld binds PanVK's `drm*` calls to them instead of the strong shim in the
    embedding app, and every physical device is skipped as incompatible. Found by the second run.
  * **0010** derives the cache line fields from `hw.cachelinesize` on Apple instead of reading
    `CTR_EL0`: the `mrs` traps from EL0 under XNU on this port (SIGILL). Found by the third run.
* The driver builds as `libvulkan_panfrost.dylib` (20.9 MB, arm64, `ldid -S`) and exports
  `vk_icdGetInstanceProcAddr`; `tools/sweetmetal/vk/sweetvktest` opens it directly (no Vulkan loader),
  enumerates the physical device, prints its properties and creates a `VkDevice` with one queue.
* Host results [obs]: `meson setup` OK, `ninja src/panfrost/vulkan/libvulkan_panfrost.dylib` PASS (all
  archs v6-v14, ~90 s at `-j4`), test binary links and is signed. The dylib keeps `drm*` and
  `darwin_drm_bo_map/unmap` undefined on purpose; the executable supplies them at load.
* **First device run 2026-12-06 (`m1-20261205T234759Z`) [repo-obs]:** the overlay applied (4 files,
  including the cached launchd plist), the job ran, and the test logged
  `ICD dlopen(/usr/local/lib/libvulkan_panfrost.dylib) ok`, `start ... opening the CSF user client`, then
  `vkCreateInstance(1.2) -> -3 VK_ERROR_INITIALIZATION_FAILED`. That is patch 0008's build-id guard, not
  a GPU/panthor failure.
* **Second device run 2026-12-06 (`m1b-20261206T083449Z`) [repo-obs]:** `vkCreateInstance` returns
  `VK_SUCCESS` (`MESA: info: Created an instance`), but `vkEnumeratePhysicalDevices` returns 0 devices:
  the ICD's internal weak `drmGetVersion`/`drmIoctl` stubs shadow the test's strong shim, so
  `pan_kmod_dev_create` fails and the device is skipped as incompatible. Patch 0009 removes those weak
  definitions from the Vulkan build; after that the dylib has undefined `drm*` symbols again (the test
  supplied them at load in the first run too). The next run is staged.
* **Fourth device run 2026-12-06 (`cycle-20261206T085730Z`) [repo-obs]:** with 0010 PanVK opens the
  GPU. The log shows `Found compatible device '/dev/null'`,
  `panvk (Mali-G710 MC7) Mesa 26.3.1 (git-682266c083)`, `vkEnumeratePhysicalDevices -> count 1`, the
  device properties `"Mali-G710 MC7" api 1.4.363 driver 26.3.1 vendor 0x13b5 device 0xa8620004 type 1`
  and two queue families (first flags `0xf`, 2 queues). Then launchd's jetsam killed the test at its
  6 MB per-process limit (footprint 11 MB, 10.4 MB IOKit-mapped BOs) before `vkCreateDevice`; the
  standard image's `sweetjetsam_skip` list did not name `sweetvktest`. The next image adds it, the same
  workaround `sweetcomputetest` needed (GPU doc d3).
* **Fifth device run 2026-12-06 (`cycle-20261206T091458Z`) [repo-obs]:** the `sweetjetsam_skip`
  addition worked (`limit 6 MB footprint 11 MB, not killed`). `vkCreateDevice` then failed in
  `PANTHOR_GROUP_CREATE`: PanVK creates one CSF group with **three** queues (vertex/tiler, fragment,
  compute), while the userland emulation accepted `queues.count == 1` (the Gallium path asks for one) and
  returned EINVAL. The error path (`cleanup_tiler` -> priv BO free -> `drmCloseBufferHandle`) then died
  with EXC_GUARD on the BO unmap (guard code 0xc, symbolized from the logged ICD base
  `0x105400000`). Three userland-emulation fixes followed (branch `wip/metal-m1-queues`):
  `PANTHOR_GROUP_CREATE` accepts 1..8 queue entries and still creates the one kernel CS group;
  `group_submit` accepts `queue_index` 0..7 (PanVK submits to the fragment/compute subqueue, the
  emulation knew only 0) and serializes them onto the one CS; and the shim's
  `IOConnectUnmapMemory64` call had only four arguments instead of five, so the kernel got a garbage
  unmap size and raised EXC_GUARD when a mapped BO was freed (the GL path rarely hit it because
  `SWEETGL_KEEPMAP` keeps mappings). Routing submissions to real hardware subqueues remains an M2 gap.
* **Sixth device run 2026-12-06 (`cycle-20261206T094420Z`) [repo-obs]:** `vkCreateDevice -> 0
  VK_SUCCESS`. With the three emulation fixes the trace shows `GROUP_CREATE group 1`, a submit to the
  fragment/compute subqueue, and a complete `VkDevice` on `Mali-G710 MC7`. **M1 is met: PanVK opens
  the G710 through the emulated panthor ABI and creates a device.**
* **Clean PASS run 2026-12-06 (`cycle-20261206T095246Z`) [repo-obs]:** the test logs
  `vkCreateDevice -> 0 VK_SUCCESS` and then
  `RESULT: PASS PanVK opened the G710 and created a VkDevice (stage M1)` (the PASS is recorded before
  the known teardown issue). The 300 s WDT returned the phone to fastboot by itself again.
* **Known teardown bug (M2 item):** `vkDestroyDevice` then dies with EXC_GUARD on the ring buffer's
  CPU mapping (`map bo 9 -> 0x107204000 size 0xa00000`; the guard object is that mapping). The M1 test
  now logs PASS before teardown and lets process exit tear the client down; fixing the BO mapping
  lifetime is part of the first Metal object work.
* **Next: M2** - `MTLBuffer`/`MTLCommandQueue`/`MTLCommandBuffer`/blit over `VkBuffer`, transfer-only,
  with the CPU read-back test. The Vulkan device gate is open; no further discovery work is needed.
* **Cleanup after M1 (2026-12-06, `cycle-20261206T100201Z`) [repo-obs]:** the M1 overlay was reverted
  with a boot carrying the same archive and `sweetdev=restore`; the log shows
  `SWEET DEV: restore 4 entries` and the cached launchd.plist back to the standard root's job list
  (the `sweetvktest` job no longer runs). The same 300 s WDT returns the phone to fastboot.

The M1 run needs a launchd job, and this root's launchd only reads the monolithic cached plist, so the
overlay carries a patched copy of the **flashed root's** `System/Library/xpc/launchd.plist`
(`tools/sweetmetal/vk/make-overlay.py`); `sweetdev=restore` with the same archive reverts it. The
standard image README's warning about stale plists applies: never build that copy from an older root.

### 4c. M2 implementation (transfer-only Metal, 2026-12-06)

M2 is the first real Metal object layer: buffers, a queue, a command buffer and a blit encoder over
`VkBuffer`. It lives in the same bundle (`SweetMetal.m`), with a small Vulkan seam in
`tools/sweetmetal/vk/sweet_vk.{h,c}` that the stage-M1 gate and the plugin share.

* `SweetOwner` now holds a `struct sweet_vk` (instance, device, queue, command pool). It is opened in
  `-initWithAcceleratorPort:` for allow-listed clients only, after the registry-id check; every other
  process still gets nil and keeps the GLES path.
* `SweetMTLBuffer` owns a `VkBuffer` + host-visible/coherent `VkDeviceMemory` and a permanent CPU map;
  `newBufferWithLength:options:` / `newBufferWithBytes:...` create it, `contents`/`length` are the
  Metal views, `didModifyRange:` is a no-op because the memory is coherent.
* `SweetMTLQueue` / `SweetMTLCommandBuffer` / `SweetMTLBlitEncoder` run `vkCmdFillBuffer` and
  `vkCmdCopyBuffer`; `status` reports Completed. Each blit is its own submit + `vkQueueWaitIdle`
  (`sweet_vk_fill`/`sweet_vk_copy`), so a fill is complete before a later copy reads the same bytes.
  Unknown private selectors fall through the existing forwarder (log + zero), so no private Metal base
  classes are needed for this path.
* **Two hazards found on hardware:** (1) run `cycle-20261206T102534Z` put a fill and its copy into one
  command buffer without a barrier and the destination's last 1 KiB stayed zero - the copy raced the
  fill; (2) adding a transfer-to-transfer `vkCmdPipelineBarrier` inside one job then parked at the
  known CSF `FLUSH_CACHE2` stall (`cycle-20261206T103507Z`, the 20 ms doorbell kicks did not advance
  it). Separate submit+wait per blit avoids both: it orders the operations by queue submission and
  never puts a barrier in the job.
* **M2 PASS run `cycle-20261206T104348Z` [repo-obs]:** `MTLCommandBuffer: commit Completed`, status 4,
  `fill+copy verified: src=0x5a dst=0x5a: yes`, `newBufferWithBytes verified`,
  `RESULT: PASS Metal buffers and blit fill/copy work over PanVK (stage M2)`.
* Teardown (`vkDestroyDevice`) remains the known EXC_GUARD; the M2 test does not destroy the device and
  records its result before process exit.

### 4d. M3 start: pre-translated SPIR-V compute (2026-12-06)

M3 has two halves. **M3a** is the Metal compute object graph over Vulkan with a **pre-translated**
SPIR-V shader; **M3b** is the AIR -> SPIR-V translator that turns Apple's `.metallib`/AIR into SPIR-V.
M3a is implemented first because it proves descriptors, dispatch, shader cores and read-back without
the (large) translator dependency.

* `tools/sweetmetal/m3.comp` is the gate shader: one 64-invocation workgroup, `data[i] = i*3+7`.
  `build.sh` runs `glslangValidator -V --target-env vulkan1.2` and embeds the SPIR-V as
  `sweet_m3_spv[]` in the bundle; `spirv-val` validates it on the host.
* `sweet_vk` gained compute: `sweet_vk_compute_create` (shader module, one storage-buffer binding at
  set 0/binding 0, pipeline layout, compute pipeline, descriptor pool/set), `_bind` (updates the
  descriptor with the VkBuffer) and `_run` (bind pipeline/set, `vkCmdDispatch`, submit + wait).
  Buffers now carry `VK_BUFFER_USAGE_STORAGE_BUFFER_BIT` as well.
* Metal classes: `SweetMTLLibrary` (`functionNames` = `buf_i3p7`), `SweetMTLFunction`,
  `SweetMTLComputePipeline` and `SweetMTLComputeEncoder` (`setComputePipelineState:`,
  `setBuffer:offset:atIndex:`, `dispatchThreadgroups:threadsPerThreadgroup:`). The device implements
  `newLibraryWithFile:error:`, `newLibraryWithData:error:`, `newLibraryWithSource:options:error:` and
  `newComputePipelineStateWithFunction:error:`; the library APIs do **not** read the file/source yet -
  M3a uses the embedded SPIR-V and logs that.
* The gate (`sweetmetaltest`): create the library/function/pipeline, a 64-word shared buffer, dispatch
  1x1x1 groups of 64 threads, wait, and check every word equals `i*3+7`.

* **M3a PASS run `cycle-20261206T110455Z` [repo-obs]:** after the M2 PASS the test logs
  `library functions: buf_i3p7`, `newComputePipelineState: M3 pipeline (buf_i3p7) ready`, a 256-byte
  buffer, `compute status 4 error none` and
  `RESULT: PASS Metal compute (buf[i]=i*3+7) over PanVK (stage M3)`. Every one of the 64 words read
  back as `i*3+7` from the G710 shader cores.
* **M3b (AIR -> SPIR-V) is the next large piece:** M4/M5 need it because Apple's CA Metal libraries are
  precompiled AIR. M3b can reuse the same `sweet_vk_compute_*` seam and Metal classes; only the
  library/function translation changes (metal2vulkan or an own subset, licensing decision from doc 18
  s.6(c)).

### 4e. M3b: AIR -> SPIR-V for the real CA Metal library (2026-12-06)

The library CA's Metal renderer loads is `/System/Library/Extensions/AppleMetalGLRenderer.bundle/
default.metallib` in the root (20H392). It holds **274 functions**: `clearVertex`, `texturedVertex2D/3D`,
256 `clearFragmentNN` variants and 15 `texturedFragment*` variants (2D/3D float/int/uint, depth,
stencil, multisample). That is the actual M4/M5 input, not a toy shader.

* **The crates.io translator cannot read this AIR.** `metal2vulkan` 0.1.0 shells out to `llvm-dis`;
  LLVM 21 rejects the iOS 16.7 AIR with `Malformed block` (the bitcode is older than what LLVM 21
  accepts). The MTLB container itself is parseable (274 modules, cumulative `MDSZ` from the first
  `BC C0 DE` at 0xAFD4).
* **The master translator can.** `metal2vulkan` 0.2.x (steelbrain, HEAD `9e3ded3`, built with
  `cargo build --release -p metal2vulkan --features cli`) has the native `metal2vulkan-air` front end
  (MTLB container + bitcode reader, no `llvm-dis`). On the host:
  `metal2vulkan AppleMetalGLRenderer.metallib out.spv --profile runtime-floor.json --function
  clearVertex --fragment clearFragment00 --color-format 0:BGRA8Unorm` writes `out.vert.spv` and
  `out.frag.spv`, and both pass `spirv-val` for vulkan1.2 and vulkan1.3 [obs].
* **Coverage (host, `runtime-floor.json`, BGRA8Unorm):** 128/256 clear variants and 7/15 textured
  variants translate with valid SPIR-V. The failures are pipeline-descriptor mismatches
  (`ColorAttachment { index: 0, metal: NilWithError }`), i.e. the variant is specialized for another
  color format, not a translation failure; the float/BGRA display path (the one CA uses for the
  screen) translates. Mapping CA's per-format pipeline table is an M4 detail.
* **Decision (M4/M5):** translate **offline at build time** for the pinned iOS build, as
  `tools/sweetmetal/m3b-translate.py` does, and have the plugin load the generated SPIR-V. This avoids
  needing `llvm-dis`/`spirv-val` binaries on the phone and keeps the LGPL translator a build tool,
  not a linked part of the MIT tree. The alternative (the translator as an iOS dylib) would work with
  the native AIR front end but adds a large binary and optional validation.
* Plugging the generated modules into `SweetMTLLibrary`/`newRenderPipelineState:` and presenting
  through IOSurfaces is M4.

### 4f. M4a: the first Metal render triangle (2026-12-06)

M4 splits like M3: **M4a** is the Metal render object graph over Vulkan with a plain RGBA8 target and
a CPU read-back; **M4b** is the IOSurface import and the present path through `AppleCLCD`.

* `m4.vert`/`m4.frag`: one triangle from `gl_VertexIndex`, RGB corners; `build.sh` compiles both to
  SPIR-V and embeds them as `sweet_m4_vert_spv[]`/`sweet_m4_frag_spv[]`.
* `sweet_vk_triangle`: creates an RGBA8 image (color attachment + transfer src), a render pass with a
  clear, a framebuffer, a graphics pipeline (no vertex input, dynamic-free viewport/scissor), records
  the draw, copies the image to a host-visible buffer and returns the pixels.
* Metal objects: `SweetMTLTexture` (CPU pixels + `getBytes`/`replaceRegion`),
  `SweetMTLRenderPipeline`, `SweetMTLRenderEncoder`; the device implements
  `newTextureWithDescriptor:` and `newRenderPipelineStateWithDescriptor:error:`, and the command buffer
  `renderCommandEncoderWithDescriptor:`. `commit` runs the triangle and stores the pixels in the
  texture.
* The gate (`sweetmetaltest`): 256x256 RGBA8 texture, clear to (0.1,0.2,0.3), draw the triangle,
  `waitUntilCompleted`, `getBytes`, then check the corner is the clear colour and the centre is not.
* **M4a device run `cycle-20261206T113823Z` [repo-obs]:** the Metal objects and the M4 test reach the
  render submit, then `vkQueueWaitIdle` hangs. The kernel log repeats
  `SWEET CSF: kick N group 1 seq 2: extract 0xa8 insert 0x100 stalled 20 ms, ... evts 0`: the graphics
  job parks at a `FLUSH_CACHE2` and the 20 ms queue-doorbell kicks do not advance it. This is the
  CSF stall the GPU doc lists as open problem 1 (M2 fill/copy and M3 compute complete; the
  graphics/tiler job stream is the one that hits it). The M4a code is in place; the render gate needs
  that kernel-side stall fixed before the triangle can be read back.
* **Fix attempt 0457 (2026-12-06):** the dump's CS line (`cmd_ptr 0`, `req 0x501 / ack 0x1`, `JOB_RAW=0`) shows a
  CS-level IRQ pending while 0425 serviced `cs_irq_ack` only inside the per-group loop gated on the CSG
  `JOB_RAW` bit. 0457 acks `cs_irq_req` for every used group, services CSG events when pending even without
  the raw bit, and rings the CSG doorbell in the 20 ms stall kick (the queue doorbell alone did not wake the
  idle group). HARDWARE WRITER, unreviewed (rule 8); the M4a rerun is the hardware check.
* **Root cause of the render stall: one CS for three subqueues [repo-obs + src].** PanVK creates a
  CSF group with three queues (`PANVK_SUBQUEUE_VERTEX_TILER`, `_FRAGMENT`, `_COMPUTE`,
  `panvk_vX_gpu_queue.c create_group`) and submits the vertex/tiler and fragment command streams
  separately. The kernel user client created one CS per group and routed every `queue_index` to it
  (kernel 0426), so the tiler stream's `cs_vt_end(cs_defer(..., SB_ID(DEFERRED_SYNC)))` — a wait for a
  scoreboard the *fragment* queue signals — could never be satisfied: the fragment stream was queued
  behind the tiler stream on the same CS. That is exactly the observed dump (CSG idle, `JOB_RAW=0`,
  `blocked 0`, extract frozen at the `CALL` of the tiler job, `cmd_ptr 0`), and it is why compute-only
  workloads (M2/M3) worked.
* **Kernel 0458 (2026-12-06): one CS slot per queue.** `csf_group` now holds `ncs` (1..`CORE_CS_MAX`
  3) CS slots, each with its own ring page, sync page, io line (`io in/out +0`, one 64-byte line per
  CS), `insert`/`submitted` counters and stall timer; `csf_group_create(vm, ncs)` programs each slot
  from the CSG `stream_stride` (`CSG_CTL + 0x40 + cs*stride`), maps ring+sync per CS at
  `CORE_KVA + slot*0x10000 + cs*0x2000` and toggles all queue bits of the CSG doorbell.
  `csf_submit`/`csf_wait`/`csf_dump_stuck` take the CS index, and the IOUserClient (0426) passes the
  queue count on group create (selector 5) and the queue index on submit/wait (selectors 7/8);
  `fLastSeq` is per (group, queue). The userland `sweet_drm_csf` shim passes `queues.count`,
  `queue_index` and the queue in every sync point. HARDWARE WRITER, unreviewed (rule 8): local wip.
* **Run `cycle-20261206T122212Z` (kernel 0458, shim with queue indices) [repo-obs]:** group 1 comes up
  with three CS slots (`group 1 started with 3 of 8 CS slots`), the three PanVK init streams complete
  on queues 0/1/2 (seqno 1 each) and the M2 blit submits to queue 2 as seqno 3. The wait then spins in
  userspace: Vulkan's fence arrives through a `SYNCOBJ_TRANSFER` from the queue's syncobj, and the
  shim's transfer copied `grp`/`seq` but not the new queue index, so the kernel saw
  `(group 1, queue 0, seq 3)` against queue 0's counter 2 and answered `EINVAL` in a tight loop. The
  shim now carries the queue through transfer/query/export/import and fails instead of spinning when
  the kernel refuses a point; the next run is the render check.
* **Run `cycle-20261206T125725Z` (0458/0459 + shim) [repo-obs]:** the draw's GPU work now *finishes*.
  With `sweetcsfloud=1` the kernel prints `wait group 0 cs 2 seq 6 start ... kick 0 ... stalled 20 ms`
  and then `done in 217 us (sync 6)`, followed by `cs 0 seq 6 ... done in 29 us`: the 20 ms kick still
  covers the known `FLUSH_CACHE2` parking, but the tiler/fragment/compute streams complete. The test then
  dies with `EXC_GUARD` (VM deallocate over a gap, subcode = a BO's user address) before it can print the
  pixel check: the shim's BO CPU mappings overlap — `map bo 21 at 0x1056cc000 OVERLAPS bo 20 (sizes
  0x40000/0x44000)` — so freeing the image walks a mapping range with a hole. The M4a gate now logs the
  corner/centre pixels inside `sweet_vk_triangle` and keeps the Vulkan objects (the leak is the gate's
  workaround for that teardown crash); the shim's BO map is the open item.
* **M4a PASS on hardware, run `cycle-20261206T134451Z` [repo-obs]:** the M4 gate logs
  `clear-image 256x256 corner 102,128,153,255` (a `vkCmdClearColorImage` + copy bisect that proves the
  image/copy path) and `triangle pixels 256x256: corner 26,51,76,255 centre 63,64,128,255`, then
  `RESULT: PASS Metal render triangle over PanVK (stage M4a)`: the corner is the clear colour, the
  centre is the rasterized, interpolated triangle. The draw's three streams (vertex/tiler, fragment,
  copy) run on their own CS slots and all complete; the copy's 20 ms kick is still the known
  `FLUSH_CACHE2` parking (one kick, then done in ~200 us).
* **Open shim item [repo-obs]:** two live BO CPU mappings land on one user address
  (`map bo 23 at 0x103f40000 OVERLAPS bo 22`), so freeing an image BO walks a VM range with a gap and
  the process dies with `EXC_GUARD` at exit. The M4a gate therefore keeps its Vulkan objects (the
  process exits right after); fixing the BO map (own VA reservation or a correct unmap) is required
  before per-frame rendering in M4b.
* **BO CPU mappings: own arena in the shim [repo-obs + fix]:** `IOConnectMapMemory64(kIOMapAnywhere)`
  handed two live BOs the same user address (run `cycle-20261206T144810Z`: image 0x44000 and readback
  0x40000 both at 0x107770000, no close in between) - the task's mmap arena and the IOKit submap do not
  see each other. The shim now takes each BO's address from its own monotonic arena (`0x600000000`,
  probed with mmap, mapped with a fixed address) and unmaps with the length IOKit returned. Run
  `cycle-20261206T150402Z`: every BO gets its own address (0x6016...), no OVERLAPS line, and the M4a
  triangle passes again (corner 26,51,76,255, centre 63,64,128,255).
* **M4b-1 scaffolding works, render result open [repo-obs]:** `newTextureWithDescriptor:iosurface:plane:`
  wraps an IOSurface (id 2, 256x256, row 1024) and the commit copies the readback rows into it. The
  gate's own pixels are wrong in that run: of the commit's two render passes, the first (clear-only)
  wrote only the centre tile (corner 0, centre 64,128,191) and the second wrote nothing - the image is
  tiled and the second render pass / tiler heap is the open item (same class as the missing
  `TILER_OOM` heap growth: the kernel never sets `heap_start/heap_end` nor acks CS event 26).
* **Render path loses part of the frame, independent of tiling and heap size [repo-obs]:** scanning the
  readback for the first non-pattern byte after the copy (run `cycle-20261206T154734Z`) shows the first
  render pass writing only from offset 0x8000 on, and the second pass writing nothing; the same happens
  with a *linear* image (`cycle-20261206T160330Z`, first written pixel at 0x16080, second pass empty).
  A 32-chunk (64 MB) tiler heap instead of 5 chunks changes nothing (`cycle-20261206T155531Z`), the
  queried tiler features are `0x809` (bin 512 B, 8 levels), every GPU-VA binding is distinct and returns
  0, and no `TILER_OOM` (CS `req 0x501`) is seen. The vertex/tiler -> fragment handoff (how many
  fragment jobs a render pass spawns) is the remaining suspect; the next step is a CS-stream dump
  (PANVK_DEBUG) decoded with pandecode rather than more device probes.
* **The partial frames were a cross-subqueue ordering race [repo-obs, fix]:** the copy runs on the
  compute subqueue while the render pass runs on the vertex/tiler + fragment subqueues. With both in
  one command buffer the copy read the image before the fragment job had written it (first pass lost
  part, later passes all of it). Submitting the render pass alone, waiting, and copying in a second
  command buffer makes every pass complete: run `cycle-20261206T163824Z` gives 64,128,191 for the
  clear bisect, 26,51,76 / 63,64,128 for the triangle, and the same pixels *in the IOSurface* ->
  **RESULT: PASS Metal render triangle into an IOSurface (stage M4b-1)**. The proper fix belongs in the
  kernel/firmware path (the scoreboard dependency PanVK puts in the copy stream must be honoured);
  the split submit is the gate's workaround.
* **M4b-2 PASS on hardware (run `cycle-20261206T170643Z`) [repo-obs]:** kernel 0460 exports the
  framebuffer's panel surface id in the CSF query (`panel surface id 1`, 1440x3120 BGRA, row 5760);
  the shim imports it through the existing surface path and the bundle exposes it as
  `-sweetPanelSurfaceID`. The gate renders the triangle into an IOSurface made from that surface and
  reports `M4b-2: rendered 1440x3120 into the panel surface (status 4)` /
  `RESULT: PASS Metal render into the panel surface`. The bytes reach the scanout buffer (BGRA vs the
  RGBA shader output swaps red/blue; the display then repaints with WindowServer's next present, so the
  integration into the twin/direct path is M5's CA work, not this gate).
* **Per-frame path: reusable target + Metal Y flip (run `cycle-20261206T194942Z`) [repo-obs]:** the
  1440x3120 per-frame path allocated an image + readback per frame (18 MB each) and killed the process
  after ~200 frames (`EXC_GUARD`, arena > 15 GB). `sweet_vk_triangle` now caches the render target per
  size (image, view, render pass, framebuffer, pipeline, readback); the same run renders 200 panel
  frames without a fault, and the pipeline uses a negative viewport height so Metal's +Y-up clip space
  maps correctly (the M4b-2 demo triangle pointed down before).
* **M4b-3 PASS: present through the framebuffer swap (run `cycle-20261206T215615Z`) [repo-obs]:** a
  client opens `AppleCLCD`, renders into its own 1440x3120 IOSurface and presents it as layer 0
  (`SwapBegin` 4 -> `SwapEnd` 5 with the 0x46c record: swap id, surface id, rect a/b, layer mask 1),
  which copies the surface into the panel memory. Log: `M4b-3: framebuffer swap of surface 563
  1440x3120 -> ok` / `RESULT: PASS Metal surface presented through the framebuffer swap`. That is the
  same path CoreAnimation drives through WindowServer, so M5 can reuse it.
* **Per-frame leak is PanVK's command-pool churn [repo-obs]:** with the render target and the command
  buffers reused, the shim's mapping arena still grows ~328 KB/frame (run cycle-20261206T223750Z:
  frame 150 -> 112.9 MB, 200 -> 129.3, 250 -> 145.7, 300 -> 162.1; then EXC_GUARD at an address inside
  the arena). `vkResetCommandPool` before each recording did not change it: PanVK frees and re-allocates
  the per-command-buffer chunk BOs (the 1440x3120 tiler descriptor is ~320 KB), so the shim's monotonic
  VA arena fills up and its old mappings leave holes. A VA free-list in the shim (reuse a fully
  unmapped range) or a PanVK pool fix is the M5 prerequisite.
* **The per-frame arena growth is PanVK pool leak, not mapping churn [repo-obs]:** the shim's new VA
  free-list (reuse a fully unmapped range) changed nothing, and the close log shows only a single BO
  closed in the whole 600-frame run (run cycle-20261206T234907Z, same arena curve 112.9/129.3/145.7/
  162.1 MB). PanVK therefore keeps the per-command-buffer BOs alive (pool growth), and the crash is the
  rare close of an old 16 KB BO whose range has a hole. Fixing this needs PanVK's command pool to
  recycle (or a shim that maps all BOs from one arena BO); the gate stays at 200 frames.
* **M5 shader path is precompiled like M3b:** `gen-ca-spv.py` translated the eleven QuartzCore
  pipelines CA asked for (downsample_blur_vert_lph + {downsample_4,8,narrow_blur_7..27,
  single_pass_blur_3}, path_blit_vert_lph + attachment_clear_frag_lph, std_vert1_lph +
  home_affordance_base_lph, all BGRA8Unorm) into 14 SPIR-V modules (metal2vulkan, generic four-Float4
  vertex descriptor, `spirv-val` PASS). The header is generated into out/ when `CA_METALLIB` and
  `METAL2VULKAN` are set; the bundle-side table and real VkPipelines are the next step.
* **CA's Metal pipelines build on our device (run `cycle-20261207T011113Z`) [repo-obs]:** CA loads its
  functions, our table returns translated SPIR-V, and `sweet_vk_ca_pipeline` creates real VkPipelines
  (`M5: pipeline downsample_blur_vert_lph + narrow_blur_23_frag_lph -> VkPipeline 0x10701d200 (vk format
  97)`). The pieces that made it work: the known-good selftest (same builder with the M4 modules) and a
  pipeline layout that matches the translated modules - set 0 empty, set 1 with a 32-entry sampled-image
  array at binding 0 and a 32-entry sampler array at binding 2, 64 bytes of push constants (the modules
  use 36). Without that layout the builder crashed with SIGSEGV inside vkCreateGraphicsPipelines.
* The next crash is the shim's mapping arena again: backboardd dies with `EXC_GUARD` at 0x601600000
  (22 MB into the arena) while creating/closing CA's BOs. The arena free-list alone does not help; the
  unmap must not leave a hole (per-page bookkeeping, or a single arena BO for all mappings).
* M5 next: fix the mapping/close bookkeeping for CA's BO churn, then the encoder subset (CA's draws,
  textures from IOSurfaces), present through the M4b-3 swap, and the cross-subqueue dependency.

### 4g. M5 probe: what CoreAnimation asks the Metal device for (2026-12-06 night)

With `backboardd` and `SpringBoard` added to `sweetmetal-clients` (`make-overlay.py --client`),
backboardd opens the device and drives CA's Metal renderer initialization. The probe logs what used to
be forwarded silently (run `cycle-20261206T230209Z`):

* `MTLCommandQueue setSubmissionQueue:` / `setCompletionQueue:` - CA's IOGPU wiring; accepted as no-ops
  because we have no IOGPU submission path.
* `newDepthStencilStateWithDescriptor:` - still unsupported.
* `newLibraryWithURL: /System/Library/Frameworks/QuartzCore.framework/default.metallib` - CA's own Metal
  library (141 functions: `std_vert0_lpf`, `upsample_frag_lpf`, `asg_frag_lpf`, ...). The library
  object is returned (bound to the path) and `newFunctionWithName:` logs every requested name, but CA
  creates the library 18 times and never asks for a function in that run: the next probe is why (a
  `functionNames`/metadata check, or it gives up after the library).
* Import pins: `make-overlay.py --client NAME`, the arena readout
  `sweet_drm_csf_arena_used`/`-sweetMappingArenaUsed`, and the command-buffer reuse (pre-allocated
  buffers + `vkResetCommandPool`) which still leaves PanVK's ~328 KB/frame chunk-BO churn
  (run `cycle-20261206T223750Z`: 112.9 MB arena at frame 150, 162.1 MB at 300, then EXC_GUARD).
* **Why the UI looked blurry on some boots [repo-obs]:** CA picks its renderer at startup. During our
  `sweetmetal=1` test boots it tries Metal first, gets `nil` for backboardd, and falls back to the
  CPU renderer. In the restore boot (no `sweetmetal=1`) CA's first `EAGLContext initWithAPI:` ran
  before `libsweetgl` installed its swizzle (`-> 0x0`, then "swizzles installed"), so it also stayed on
  the CPU. The 2026-12-03 boots won that race -> GLES + GPU-scaled panel twin -> sharp UI. M5 removes
  the race by giving backboardd a working Metal device.

### 4h. M5: CoreAnimation loads, builds pipelines, and what stopped it (2026-12-07 night)

Sequence of hardware runs (`sweetmetal=1`, `backboardd` + `SpringBoard` in `sweetmetal-clients`,
300 s watchdog image, root restored after each):

1. **Function lookup is by descriptor.** CA calls `newFunctionWithDescriptor:error:`
   (`MTLFunctionDescriptor`), not `newFunctionWithName:`; while that was forwarded, backboardd aborted
   with "Metal failed to load fragment function" (SIGABRT, restart loop, run `cycle-20261206T232109Z`).
2. **Libraries report their own functions.** CA opens `QuartzCore.framework/default.metallib` (141
   functions) and `HDRProcessing.framework/default.metallib` (166). `SweetMTLLibrary` now parses the
   MTLB container at runtime (`smtl_metallib_names()`, same walk as `tools/sweetmetal/gen-ca-names.py`)
   and `functionNames` returns exactly those names. Run `cycle-20261207T020731Z` logs both counts on
   the device.
3. **Pipelines need CA's set-1 layout.** The translated modules use set 1, binding 0 = runtime array of
   sampled images, binding 2 = runtime array of samplers, and 36 bytes of push constants. With an
   empty pipeline layout `vkCreateGraphicsPipelines` SIGSEGVs inside the bundle; the layout (set 0
   empty, set 1 with 32+32 entries, 64-byte push-constant range) fixed it. Since then CA's pipelines
   are created for real: `M5: pipeline downsample_blur_vert_lph + narrow_blur_23_frag_lph ->
   VkPipeline ... (vk format 97)`.
4. **Textures: every format CA allocates.** It asked for 23 R16Uint, 25 R16Float, 43 BGR5A1Unorm, 55
   R32Float, 80 BGRA8Unorm and 105 RG32Float, and only RGBA8Unorm was accepted; the refusal was what
   stopped CA. `smtl_format_bpp()` gives each a pixel size, textures size their rows from it, and the
   blit encoder now does `copyFromTexture:` (row copy) and `generateMipmapsForTexture:` (no-op).
5. **Capability answers decided the renderer.** With `supportsFamily:`/`supportsFeatureSet:` returning
   NO for everything (the M0 default) CA finished its shader setup (blur tables, HDR library) and never
   encoded a frame. Claiming MTLGPUFamilyApple1..3 + Common1..3 and
   MTLFeatureSet_iOS_GPUFamily{1,2,3}_vN changed nothing observable yet (run
   `cycle-20261207T021527Z`), but the queries are now logged: CA asks 1001-1008, feature set 4, 11, 16,
   17.
6. **SpringBoard cannot open the device.** Its `MTLCreateSystemDefaultDevice` returns nil because
   0426's user-client check allows only `backboardd` by name ("SWEET VK: no physical device (.., count
   0)" in `cycle-20261207T020731Z`), so SpringBoard runs CA's CPU renderer and the window server has
   nothing to composite. Patch 0461 extends the check to a two-name table (`backboardd`,
   `SpringBoard`); the kernel builds with it (`sha 8fbc92d1...`) and the next run boots it.
7. **The shim must keep BO mappings on close.** Closing a CPU-mapped BO ended in `EXC_GUARD` with the
   subcode at that BO's mapping address, deterministically on the first close of each process (16 KB
   BOs from CA's churn, run `cycle-20261207T013007Z`). XNU's `IOMemoryDescriptor::doUnmap` skips the
   deallocation for `kIOMapOverwrite` mappings (ours are `MAP_OPTS_FIXED`), so the guard comes out of
   `vm_map_delete` finding a sentinel (`GUARD_TYPE_VIRT_MEMORY`, `kGUARD_EXC_DEALLOC_GAP`), most likely
   one of the task's guard-object slabs. Keeping the mapping until the user client closes removes the
   crash (run `cycle-20261207T014628Z`: backboardd and CA stay up for the whole boot), at the cost of a
   monotonic arena that never gets the range back - a probe workaround, not the fix.

Next: the draw path itself (VkImages for CA's textures, descriptor sets for set 1, vertex buffers,
push constants, and the buffer device addresses CA's shaders read), then present through the M4b-3
swap.

### 4i. M5: the GPU draw path works; CA still has nobody to draw for (2026-12-07 night)

Kernel/shim/bundle state that booted cleanly at the end of the night (run `cycle-20261207T034844Z`, no
crash in backboardd, SpringBoard or the gate, all M3/M4 gates PASS):

* **0461** lets SpringBoard open the CSF user client (the kernel was rebuilt locally with
  `tools/gate-xnu-build --label cheetah-metal-m0`, `sha 68d3fded...`; the first 0461 body had a malformed
  hunk and was silently skipped by the stack, which cost one run). With it SpringBoard gets a real Metal
  device: it loads its bundle's `default.metallib` (new `newDefaultLibraryWithBundle:`), SiriUICore's
  library and creates `siriChipVert + siriChipFrag` pipelines.
* **Capabilities decide the renderer.** Claiming MTLGPUFamilyApple1..3 + Common1..3 and
  MTLFeatureSet_iOS_GPUFamily{1,2,3}_vN is what made CoreAnimation use its Metal renderer at all; before
  that it built its shader library and stopped. The queries CA makes are logged
  (`supportsFamily 1001-1008`, `supportsFeatureSet 4/11/16/17`).
* **PanVK has everything the translated CA shaders need**: `bufferDeviceAddress 1
  runtimeDescriptorArray 1 sampledImageArrayNonUniform 1 descriptorIndexing 1` on a Mali-G710 MC7
  (Vulkan 1.4.363), so the device create enables them.
* **The draw path is verified on hardware** (`M5: selftest: ca_draw (image, render pass, download) ->
  PASS`, `M5: selftest draw 64x64 -> 1352 pixels changed`): VkImage creation, staging upload/download,
  a render pass with dynamic viewport/scissor, push constants, descriptor set 1 (32 sampled images + 32
  samplers), vertex/index buffers and `draw`/`drawIndexed`.
* **Three device-only bugs, found with `-g` + `llvm-addr2line` against the logged bundle base**: the
  shared CA pipeline layout was destroyed with the first pipeline (object-type assertion), upload and
  download submitted a command buffer that was still recording (abort inside the ICD), and the per-draw
  framebuffer is now cached per target/pass.
* **Still missing: a drawable for CA.** Neither backboardd nor SpringBoard ever calls
  `renderCommandEncoderWithDescriptor:` in these runs: CA completes its Metal setup (queues, libraries,
  pipelines, textures, blit copies) and waits. The display path we have is the M4b one (the panel
  IOSurface imported through the shim plus the AppleCLCD `SwapBegin`/`SwapEnd` swap), and CA does not
  know about it: on a real device CA asks IOMobileFramebuffer/IOGPU for the display surface. Giving CA
  that surface (or presenting CA's own layer surfaces ourselves) is the next M5 step, then the draws
  already recorded by the encoder run through `sweet_vk_ca_draw`.

### 4j. M5: what iOS 16 actually does with Metal, and the blurry-UI race (2026-12-07 morning)

Two answers from the last hardware runs (clients `backboardd`, `SpringBoard`; run
`cycle-20261207T073223Z` with the full M5 bundle):

* **CoreAnimation does not composite through Metal on iOS 16.** With a working device in both
  processes, CA completes its Metal setup (queues, QuartzCore/HDRProcessing/SiriUICore libraries,
  pipelines, ~220 textures) and SpringBoard commits 14 command buffers - every one of them contains
  only blit copies (CA's 8x8 texture uploads), never a render encoder. backboardd never commits at all.
  The display composite continues to run on the GLES path (`libsweetgl` -> PanVK) into CA's
  1125x2436 surfaces 3/4 and through the AppleCLCD swap; the Metal device's role is CA's helper
  machinery (texture tables, blur/downsample pipelines, and real Metal clients like AegirPoster).
  The 14 pipelines CA builds are its shader library, not a per-frame composite.
* **The blurry UI was a startup race in `libsweetgl`, now fixed.** The dylib's constructor probed the
  SweetMali user client first (up to 2 s of ENODEV retries) and only then swapped `EAGLContext`'s
  methods. CA creates its first `EAGLContext` during early initialization, so on the losing boots CA
  ran before the swizzles were in place, got no context and stayed on the CPU renderer. Evidence:
  run `cycle-20261207T073223Z` logs `SweetMali user client open` before `swizzles installed` and has
  **0** `create ctx ok` / **0** `attach surface`; after moving `sweet_eagl_install()` to the top of the
  constructor (userland commit `a235661`), run `cycle-20261207T074301Z` logs `swizzles installed` ->
  `user client open` -> `create ctx ok` -> 23 `attach surface`, and the GPU panel twin runs
  (`SWEET FB: panel twin ON: surface .. -> twin ..`, `panel twin check .. display centre 0xff.. ==
  twin centre 0xff..`). That is the sharp path, deterministically.

Consequence for M5: "the UI renders through Metal" is not what the system does; the Metal work's value
is (a) real Metal clients (apps, widgets, AegirPoster - all still refused by the allow-list), and (b) CA's
Metal helpers, whose blit uploads should land in the VkImages (they currently only update the CPU
mirror). The UI sharpness comes from the GLES + panel-twin path, which is now race-free.

### 4k. M5: the first real Metal client, and the working configuration (2026-12-07 morning)

* **A real system client draws on our command path.** With kernel 0462 (the CSF client table also names
  `AegirPoster` and `FitnessWidget`), run `cycle-20261207T082218Z` shows the widget extension opening
  the device and recording draws: `M5: drawIndexed 180 indices ... vertex buffers 1 [1920 bytes]`,
  `fragment textures 1 [..]`. They still paint nothing: FitnessWidget's pipelines come from
  `ActivityRingsUI.framework/ARUIPrecompiledPipeline.pipelinelib` (a binary pipeline archive), and
  `newPipelineLibraryWithFilePath:` returns nil (we have no archive reader), so the draws carry a nil
  pipeline. Everything around it works: device, queue, command buffer, encoder, vertex/texture/sampler
  binding, push constants.
* **Sampler states were the next gap** (`newSamplerStateWithDescriptor:`, 18 calls) plus
  `-[SweetMTLRenderEncoder device]` and the `supportsVertexAmplificationCount:` /
  `supportsExtendedXRNFormats:` answers; all implemented (commit `e0824fe`).
* **The gate no longer leaves its triangle on the display.** M4b-2/M4b-3 draw into the real scanout
  buffer and CA repaints a static screen only on change, so the triangle used to stay for the rest of
  the boot (user report). The gate now saves the panel content before its first write and restores it
  after the swap stage (`M4b-2c: panel content restored`, run `cycle-20261207T082218Z`).
* **Working configuration (run `cycle-20261207T083447Z`, 15 framebuffer swaps, UI alive):**
  `sweetmetal-clients` = `sweetmetaltest` + the real Metal clients (`AegirPoster`, `FitnessWidget`),
  but **not** `backboardd`/`SpringBoard`: CA's display path is GLES (`libsweetgl`, 1 context, 22 surface
  attaches) and its composite goes through the GPU panel twin (`panel twin ON: panel 1440x3120,
  logical 1125x2436`). Giving backboardd/SpringBoard the Metal device makes CA prefer Metal for a
  composite it never encodes (no drawable), which stalls the display - see 4j.
* Remaining for app content through Metal: the pipeline archive reader (`.pipelinelib`) or translating
  the app libraries' vertex/fragment pairs offline and serving them from `ca_spv[]`.

### 4l. M5: the app-drawer blur is CA's Metal compositor, and CA will not encode it (2026-12-07)

The missing app-drawer blur (black backdrop) was traced to its cause, with five hardware runs:

* `SWEETGL_TRACE=1` while the drawer was open (`cycle-20261207T101557Z`) shows **no blur pass at all**:
  137 draws into a 194x237 target (icons), LUT draws into 256x1, and full-frame draws that sample small
  textures. CoreAnimation's GLES/CPU renderer never runs a downsample/blur chain.
* With a Metal device for backboardd it builds exactly those pipelines (`downsample_blur_vert_lph` with
  `downsample_4/8`, `narrow_blur_7..27`, `single_pass_blur_3`) and **encodes no render pass**; with the
  device for SpringBoard too it builds `siriChip`, `sphere`, `shadowGen`, `quadGen` pipelines and also
  encodes nothing. The only process that ever encoded CA draws is a widget with its own precompiled
  `.pipelinelib` archive.
* Disabling the GLES shim (`SWEETGL_DISABLE=1`) and giving both processes Metal does not change that:
  16 swaps (the CPU renderer keeps the UI alive), 0 Metal draws - CA does not fall back to our Metal
  compositor either.
* Answering **every** private `supports…` query with YES (probe, `cycle-20261207T112543Z`) still gives 0
  draws and crashes SpringBoard (it then uses features we do not have). **The blocker is not a
  capability flag but the interface** CA expects for its Metal compositor - the display-surface /
  drawable hand-over (the IOMFB selectors whose structures we do not map yet: CA calls 5 with a
  1132-byte record, 17 with 3084 bytes, 79 with a 1580-byte reply, 84 with 4 bytes).

So: blurs (and any Metal compositing) need that display-surface path, not more `supports…` answers.
Until then the GLES + panel-twin path is the UI: sharp, race-free, no leftover triangle, and smooth
(15-16 swaps with no CSF stalls) - but without CA's backdrop blur.

### 4m. UI quality: the surface pitch is the blur switch (2026-12-07 afternoon)

The missing app-drawer/folder blur was **not** a Metal problem at all: it was the IOSurface row pitch.

* The standard boot-args carried `sweetsurf_rowalign=0`, an old escape hatch that disables patch 0159's
  64-byte rounding. CoreAnimation's surfaces then kept pitches Mali cannot import as linear resources
  (1x1 pitch 32, 650x683 pitch 2608, 1125x2436 pitch 4512, 18 distinct shapes in
  `cycle-20261207T120953Z`). libsweetgl copied every one of them, and the copies are exactly the
  backdrop/blur targets - so CA rendered its blur into a copy while the presented surface stayed black.
* With the rounding on (`sweetsurf_rowalign=1`, run `cycle-20261207T123604Z`): 0 unaligned creates, 0
  import failures, 0 copy fallbacks, 16 swaps and 39-46 swaps per FPS window with 165-510 ms worst gaps
  (was up to 8.8 s). User confirms the App Library and folder views show the blurred wallpaper.
* Rounding *everything* broke the lock-screen Control Center: its glyph/LUT atlases are CPU-filled and
  were sheared by the new stride. Skipping every client-memory surface (0466) removed the blur again -
  the backdrop targets carry `IOSurfaceAddress` too. **Size separates them** (0467): blur/backdrop
  targets are 650x683..1440x3120, atlases/LUTs 1x1..256x1. Only surfaces >= 512 KiB get the rounded
  pitch; smaller ones keep theirs and take the copy path with the true stride. Glyphs and blur are both
  correct now (`cycle-20261207T130157Z`).
* Blank virtual-address-space drawing after the fix: the folder view still shows a black band across the
  status-bar area; the presented surfaces are full-frame (`a 0,0 .. b 0,0`, no source offset), so the
  band is inside CA's GLES composite, and the panel-twin refusals ("surface created by pid 26, not by
  the caller", patch 0443) are the next candidate.

### 4n. M6: Apple's binary pipeline archives, and the first Metal pixels from a system client (2026-12-17 night)

FitnessWidget's rings come from `ActivityRingsUI.framework/ARUIPrecompiledPipeline.pipelinelib`, and
`newPipelineLibraryWithFilePath:` returned nil, so every pipeline was nil (4k). Five hardware runs
(`cycle-20261216T223845Z` .. `cycle-20261216T235210Z`, all `--no-flash`) took it to drawn pixels:

* **The archive format is readable** [obs: ARUI and PencilKit archives, 20H392]. A `.pipelinelib` is a
  directory: `pipelines.desc` plus per-GPU binaries (`pipelines.g13p`, ...) we cannot use. `pipelines.desc`
  is `u32 n` + `n` section offsets; a section is `u32 count` + relative offsets. Section 0 names the source
  library (`default.metallib` next to the archive), section 3 the render pipeline names, section 7 the render
  pipeline records (sections 1/5: specialized functions, 6: compute pipelines; not read). A record is a
  property list (`u8 count`, then `{u8 key, u8 size, value}`): key 0 name, 1 vertex function, 2 fragment
  function, 8 color attachments; an attachment's keys 1-4/6/7 are pixel format, blending, RGB and alpha blend
  factors as Metal enum values (meanings inferred from the ARUI states [guess]). PencilKit's archive uses
  specialized functions (function constants) and is not served yet.
* **Translation per function** (`tools/sweetmetal/gen-app-spv.py`): the AIR of each function is cut out of
  the MTLB container (bitcode section offset at header 0x48, function tags NAME/TYPE/OFFT/MDSZ) and translated
  alone by the crates.io metal2vulkan 0.1.0 CLI with `METAL2VULKAN_LLVM_DIS=llvm-dis-21`: all 10 ARUI
  functions pass `spirv-val` (Vulkan 1.3). That CLI's convention differs from the master build used for CA
  (push constants, set 1): buffer arguments are storage buffers in set 0 at binding = index, texture/sampler 0
  at 32/33; fragment buffer bindings are moved up by 16 so vertex and fragment buffer 0 can coexist. The
  plugin's second pipeline layout (`app_pipeline_layout` in `vk/sweet_vk.c`) matches it; `setVertexBytes`/
  `setFragmentBytes` of such pipelines become small buffers bound at their index.
* **`SweetMTLPipelineLibrary`** serves `newRenderPipelineStateWithName:options:reflection:error:` from the
  archive and the generated SPIR-V. Archives without generated SPIR-V (QuartzCore's own) still get nil, so CA
  keeps compiling from descriptors as before. Run `223845Z`: 7 pipelines read, the 5 used ones become
  VkPipelines, every draw binds vertex buffers 0/1 and fragment buffer 0 (mask `0x10003`).
* **Three plugin bugs found on the way** (all in code that predates M6):
  1. `MTLPrimitiveType` -> `VkPrimitiveTopology` was off by one (triangle list -> 4 = TRIANGLE_STRIP), so lists
     were drawn as strips; the 3-vertex self-test could not tell. Variants are now cached per topology.
  2. `sweet_vk_ca_draw` began its render pass with `fci.renderPass`, which is only set when the framebuffer is
     created: the second draw into a cached framebuffer began a NULL pass (FitnessWidget SIGSEGV, far 0x48).
  3. A pass that clears instead of loading never set `gpu_clean`, so `syncFromGpu` skipped the read-back and
     the app saw an empty texture (an opaque red test clear read back as 0 non-zero pixels, run `233758Z`).
* **Result, run `cycle-20261216T235210Z`:** FitnessWidget commits 3 ring draws per pass into its 386x386
  target; 77181 of 148996 pixels (52 %) are covered, centre row `0x26262626` (the translucent grey track of
  empty activity rings). 0 CS fatal. The widget processes end with SIGKILL after their snapshot (as before);
  AegirPoster's SIGABRT loop is unchanged from 2026-12-07 and not related.

Not verified: that the widget's pixels reach the screen (a person looking at the lock-screen/Today widget),
the attachment keys 5/8/9 (blend operations, write mask; logged, not applied), and the final bundle without
the red test clear (only the diagnostic was removed after the last run).

### 4o. M6: the rings on screen - one GPU hang and four memory bugs (2026-12-17 day)

After 4n the widget stayed white: it died at its 30 MB jetsam limit, then hung the GPU, then died at the limit
again. About fifteen `--no-flash` runs took it to rings a person saw on the Today view (run
`cycle-20261217T135126Z`; user: "ringe sehen gut aus" after `cycle-20261217T140434Z`).

* **GPU hang (CSF shim, `tools/mesa-csf/sweet_drm_csf.c`).** The 10th group submit stalled for good, all three
  PanVK subqueues blocked in `SYNC_WAIT64` on each other (with `CSG_STATUS_UPDATE`, local patch 0516: fragment
  waited for compute > 8 with compute at 7). Cause: the shim kept one pending (group, queue, seqno) per syncobj.
  PanVK signals the queue syncobj from all three subqueues per submit and waits for its last point, so
  `vkQueueWaitIdle` returned when the last-signalled subqueue was done while another still ran; `sweet_vk` reset
  its command pool and PanVK rewrote a stream the GPU was executing. The shim now keeps the earlier pending
  signals of other queues and reports the point only when all have landed (a DRM timeline point waits for its
  fence chain). Neither the 2-chunk tiler heap cap nor a lock around the Vulkan entry points was the cause
  (both tried, runs `rings5-20261217T075353Z`, `cycle-20261217T102156Z`); the earlier commit e5ebb14 blamed the
  cap wrongly.
* **Jetsam (30 MB, FitnessWidget):**
  1. The tiler heap's 5 x 2 MiB initial chunks stay CPU-mapped (iokit_mapped 12192 KB): capped at 2 again
     (`sweet_drm_csf_heap_small`; the shim still has no heap growth path).
  2. `SweetMTLCommandBuffer` never released its render target and pipelines: every 386x386 target stayed alive
     with its CPU mirror, VkImage and staging buffer. Released after the commit and in `dealloc`.
  3. Every `newLibraryWithFile:`/`newLibraryWithURL:`/`newDefaultLibraryWithBundle:` read the whole file into an
     autoreleased NSData; the widget's render thread never drains its pool, so each pass kept another 3104 KB
     copy of ActivityRingsUI's `default.metallib` (`MTLB` magic in the in-use malloc blocks). Files are mapped
     now and released at once.
  4. Result: ~0.8 MB growth per pass instead of ~5 MB; footprint 12-20 MB in `140434Z`.
* **SIGSEGV in `objc_release` under an autorelease pool pop** (libobjc + 0x3aa4, called from CoreFoundation /
  Foundation / libxpc; symbolized with `tools/symbolicate-cache.py` and the 20H392 cache): `newSamplerState`,
  `newHeap` and `newDepthStencilState` returned autoreleased objects, and ARC callers released them once more.
  The sprite pass (one sampled texture) crashed every time. `new*` now returns +1; 0 widget crashes in `140434Z`.
* **Diagnostics left in, off by default:** `SWEETMTL_MEMDIAG=1` (footprint, malloc zones, large in-use blocks at
  commit points), `SWEET_MQ_TRACE=1` in the shim (per-submit streams and syncobj values; it slows submission
  enough to hide timing bugs). The shim's stall dump of all subqueue syncobjs stays on: it costs nothing until
  a job is pending for 3 s.

Open: the home indicator (likely a CA layer CA renders only with Metal), PencilKit's specialized functions, a
heap growth path in the shim, and `activityawardsd` crashing three times in `140434Z` (not looked at).

### 4p. Metal census: who uses Metal once everyone may (2026-12-17 afternoon)

Census images: kernel patch 0517 (`sweetcsfany=1`, local, off by default) lets every process open the CSF user client,
and a `*` line in `/usr/local/etc/sweetmetal-clients` gives every process a device except backboardd, SpringBoard,
chronod and `com.apple.MapKit.SnapshotService` (each must be named on its own line). Runs `cycle-20261217T142921Z`,
`144651Z`, `152100Z` (no flash, 0 CS fatal):

* Without interaction only widget/poster processes ask: chronod, PosterBoard, CollectionsPoster, PridePosterExtension,
  AegirPoster, FitnessWidget; opening Maps adds Maps and the MapKit snapshot service.
* **A process with its own untranslated shaders turns black with a device.** chronod (widget host) renders the widgets
  through CA's Metal pipelines (`mask__vertex`, `plane__vertex`, ... with no SPIR-V: draws stay stubs), every widget
  went black (user, `144651Z`); in `142921Z` chronod failed at depth format 260 and fell back, widgets looked normal
  (the user found the weather gradient smoother there; not explained). MapKit's snapshot service and Maps draw with
  VectorKit's shaders: the Maps widget went black (user, census3). Hence the exclusions above; the standard list stays
  `sweetmetaltest`, `AegirPoster`, `FitnessWidget`.
* Filled from the census: depth/stencil formats 250/253/260-262 (MTLPixelFormat.h), texture `storageMode`/
  `cpuCacheMode`/`hazardTrackingMode`/`setPurgeableState:`, command buffer `waitUntilScheduled`,
  `commitAndWaitUntilSubmitted`, `GPUStartTime`/`GPUEndTime` (0), `commandBufferWithDescriptor:`, render encoder
  `setVertexBufferOffset:`/`setFragmentBufferOffset:`, compute encoder debug markers, device
  `iosurfaceTextureAlignmentBytes` (64, the pitch of xnu 0159/0467), `supportsExtendedXR10Formats` (NO),
  `maxThreadsPerThreadgroup` (PanVK's maxComputeWorkGroupSize), `newFence`, and the private
  `newFunctionWithName:constantValues:pipelineLibrary:error:`.
* Still missing: PosterBoard's private `newTextureLayoutWithDescriptor:isHeapOrBufferBacked:` (hundreds of calls per
  boot, no crash), compute for PridePoster, and much of the render encoder for Maps (depth bias, fill mode,
  `setFragmentBuffers:offsets:withRange:`, reflection pipelines). AegirPoster aborts 17-50 times per boot,
  activityawardsd crashes 1-4 times; neither looked at yet.

### 4q. The home indicator: a CA filter the GLES renderer does not draw (2026-12-17 evening)

The pill at the bottom was invisible in apps (shown on the lock screen). Not a Metal client problem:

* `homeAffordanceBase` is a CAFilter type in QuartzCore (it sits in the filter-name table next to `luminanceToAlpha`,
  `gaussianBlur`, `colorMatrix` [obs: 20H392 shared cache strings, QuartzCore + 0x2f939d]); CA's Metal library has the
  matching `home_affordance_base_lph`.
* A SpringBoard probe dylib (`CALayer setFilters:` hook) shows the pill is `MTLumaDodgePillView`: a `CABackdropLayer`
  with no background colour, no contents and no sublayers, filter `homeAffordanceBase`, 134x5 pt (run
  `cycle-20261217T154043Z`). Its whole look is that filter; CA's GLES renderer skips it, and with the filter removed the
  layer shows the unchanged backdrop (still invisible, user).
* Fix (stand-in): userland `tools/pixhome` (SpringBoard dylib via `sweetenv`) disables the backdrop and gives the layer a
  mid-grey rounded background. Checked without a person with kernel patch 0518 (read-only pill probe) and a
  `sweetscript` that unlocks and opens Safari: pill band 180 vs 224 around it, 217/310 mid-grey samples
  (`cycle-20261217T170203Z`, `173501Z`); without pixhome the band equals its surroundings (`172029Z`). The lock-screen
  pill keeps its own look. The real luma dodge (dark pill on light content, light on dark) would need the filter in CA's
  GLES path or CA's Metal compositor.

### 4r. CA's own Metal compositor: where it stops (2026-12-17 night)

Goal (user decision): draw CoreAnimation's materials (home indicator `home_affordance_base`, backdrop blurs, the
App Library platters/search field, the black band behind the status bar in folders) with CA's own Metal
compositor instead of the GLES path. Runs with `backboardd` + `SpringBoard` in `sweetmetal-clients`
(`cycle-20261217T191133Z`, `192149Z`, `195124Z`); the display stays on the boot logo (CA presents surface 3, all
black: 0518 pill probe reads luminance 0).

* **The IOMFB selectors are not the blocker** (corrects 4l): backboardd calls 5 (SwapEnd, 1132 bytes), 17/27
  (gamma table, 3084 bytes), 79 (GetBlock 77, 1580 bytes) and 84 identically on the GLES path
  (`cycle-20261217T183844Z`).
* CA builds its full Metal pipeline set, including `home_affordance_base_lph`, `luma_boost_lph`, `harmony_lph`,
  `p3_clamp_lph`, `display_overdrive_*` and all blur stages, for formats 80, 550 (private, not in the SDK header),
  552 and 554 (BGRA10_XR / BGR10_XR: the display formats).
* **A call trace of every method of our Metal classes** (SweetMetal, `/usr/local/etc/sweetmetal-trace` names the
  process; first 3 calls per selector) shows the whole conversation: device setup, 2 queues, **one** command
  buffer with three render passes that end without a draw (CA's start-up clears), blit uploads, ~40 pipelines,
  LUT textures - and then nothing. **`commit` is never called and `newTextureWithDescriptor:iosurface:plane:` is
  never called**: CA never wraps a display surface as a Metal texture, so it never reaches a frame. No forwarded
  (unsupported) call and no `respondsToSelector:` NO in backboardd (run `192149Z`); its threads sit idle in
  mach_msg/run loops (sampler, `191133Z`).
* So CA's Metal display path waits for something outside our Metal objects before its first frame - most likely
  the display/frame trigger (IOMFB notification port, selector 72, or the IOSurface/IOGPU side of the display
  surfaces). Next: symbolicate CA's render-server thread in the Metal run against the GLES run, and see which
  object CA asks for the display surfaces.

**Found (same night, with CA's symbols).** The shared cache's `.symbols` file is LZBITMAP-compressed (7-Zip could not
extract it); decoded with apfs-fuse's `DecompressLZBITMAP` (user-approved local build, scratch only) it gives 8.7 M
local symbols. With them: in the GLES run CA's frames come from `CA::WindowServer::IOMFBServer::vsync_callback ->
Server::render_for_time -> IOMFBDisplay::finish_update -> kern_SwapEnd`, and in the Metal run the same loop swaps
surfaces 2/3 - so the frame clock was never the problem. `CA::OGL::MetalContext::get_surface` rejects a display
surface whose width or height exceeds the device's 2D texture limit (`MetalContext+0xa20`) and logs "Ignoring [%d x
%d] invalid surface dimensions"; `sweetoslog`'s backboardd filter (brightness bring-up) had hidden that line. With the
filter widened, run `cycle-20261217T203924Z` logs it 29 times: **our `maxTextureWidth2D`/`maxTextureHeight2D` returned
0** (an M0 placeholder). They now return PanVK's `maxImageDimension2D` (65536 on the G710, logged at device open).

Run `cycle-20261217T205559Z`: CA's Metal compositor runs - `newTextureWithDescriptor:iosurface:plane:` for the display
surfaces, render encoders with viewport 1125x2436, ~1900 draws, `commit`/`waitUntilCompleted` - and the display is still
black, because **every draw is a stub**: CA composites with one uber-shader pair, `fixed_vert_lph_spc` +
`fixed_frag_lph_cph`, specialised by Metal function constants, and we have SPIR-V only for the 11 blur/clear/home pairs
of `gen-ca-spv.py`. Three surfaces (client IOSurfaces) also fail "Failed to allocate MTLTexture from IOSurface".
Next: capture the function-constant values CA passes for `fixed_*` and translate those specialisations (or the
generic module with specialisation constants), then the client-surface textures.
Build note: `tools/sweetmetal/build.sh` needs `CA_SPV_H`, `CA_NAMES_H` and `APP_METALLIBS` (see 4n/4o); without them it
builds empty SPIR-V tables (no rings, no CA shaders) - the evening's test bundles were built that way.

### 4s. M7: CA's uber shaders on the GPU (2026-12-17/18)

CA composites with `fixed_vert_lph_spc` + `fixed_frag_lph_cph`, specialised by ~60 named function constants
(`fc_has_image_0A`, `fc_blend_function`, `fc_framebuffer_fetch`, ...); the first log of their values had to be
reassembled from 200-character pieces and crashed backboardd (an autoreleased set in the MRC build). Translated
without constants the fragment module has no texture access (the translator folds the undefined constants), so
every set CA uses is translated on its own: SweetMetal logs each new set as an `FCV` line keyed by an FNV-1a hash,
`tools/sweetmetal/gen-ca-variants.py` collects them from cycle logs and translates every vertex x fragment pair
with the metal2vulkan master CLI (rebuilt at 9e3ded3 in `~/pixelios-artifacts/m2v-master`; the fragment's push
fields start where the vertex's end, hence pairs). 4 vertex x 27 fragment sets = 108 pairs, all `spirv-val` PASS.

The modules use metal2vulkan's identity domains (its `docs/API.md` section 5, `docs/RESOURCE-ID.md`): buffer slots
are pushed as device address - 2^31, textures/samplers as indices into set 1's arrays plus their resource words,
constexpr samplers and framebuffer fetch as element indices. SweetMetal fills that push block from the encoder
state; `newBufferWithBytesNoCopy:` (CA's vertex arena, unsupported until now - no draw had geometry) and linear
textures over buffers (`newLinearTextureWithDescriptor:offset:bytesPerRow:bytesPerImage:`, CA's layer images)
were added. Sampler address modes were passed to Vulkan raw (Metal's clamp-to-edge is Vulkan's repeat): fixed.

Run `cycle-20261218T001235Z` [obs]: backboardd stable, ~3700 CA draws on the GPU. The first eleven passes target
the display surfaces 2 and 3 (13-14k of 43k sampled pixels coloured, opaque); later passes each target a fresh
1125x2436 IOSurface (38, 40, 54, ...: snapshots or detached layers, not yet identified), and the panel gets about
one present per 10 s - the screen is not yet CA-on-Metal. Next: why CA stops presenting after the first frames
(the remaining "Failed to allocate MTLTexture from IOSurface" lines are a lead), what those fresh surfaces are,
and a look at the panel by the user.

### 4t. M7: iOS's own UI composited by CA on Metal (2026-12-18)

Runs `cycle-20261218T061058Z` .. `064111Z` [obs, photos by the user]: after the fixes in kernel commits e2b798a and
f68ede4 the panel shows CA's own Metal compositing - lock screen with clock and date, SpringBoard with widgets
(Weather, Calendar, Fitness), the App Library with its category platters, Settings (About page readable), the
original home indicator; text renders, backboardd stays up (0 crashes, 0 allocation failures). What it took:
setVertexBytes data bound as a vertex buffer by slot (fans from CA's origin before), the M4 test triangle kept to
sweetmetaltest, small buffers suballocated (the Mali client allows 1024 buffer objects per process), A8Unorm held as
R8_UNORM with an alpha-from-red sampled view (metal2vulkan's `FormatEmulation::AlphaInRed`; an identity view made
every label a solid rectangle), log lines limited per call site (the flood ended the USB capture).

Open: the blur and material passes (`downsample_blur_vert_lph` + `downsample_*`/`narrow_blur_*`/`variable_blur_*`,
`std_vert1_lph` + `luma_boost_lph`/`inplace_copy_lph`/`home_affordance_base_lph`, `shadowGenVert`) still run as
stubs: Control Center modules and App Library platters lack their blurred backgrounds. Next: translate those pairs
through the same identity-domain path (gen-ca-variants.py PAIRS), then the remaining fixed_* variants (20 missing
in the last run).

## 5. Safety and defaults

* `sweetmetal=0` (absent) is byte-identical to today: no properties, no bundle load, GLES path.
* With `sweetmetal=1`, only processes in `/usr/local/etc/sweetmetal-clients` get a device
  (`sweetmetaltest` by default). Everyone else, including `backboardd` and SpringBoard, gets nil from
  `-initWithAcceleratorPort:` and Metal continues as if the service had no plugin.
* The bundle lives under `/usr/local/` for the dev-overlay path (the kernel allowlist already accepts
  it, patch 0117) and the kernel names it with `sweetmetalplugin=../../../usr/local/lib/SweetMetal`.
  The no-override default `SweetMetal` is the eventual `/System/Library/Extensions/SweetMetal.bundle`.
* No hardware register access, no GPU job, no new user client in M0. The risky writers remain 0425/0426
  and keep their review state.

## 6. The M0 code in this branch

* `xnu/patches/0456-cheetah-metal-plugin.patch`: two `setProperty` calls on the 0084 node, three boot
  args (`sweetmetal`, `sweetmetalplugin`, `sweetmetalclass`), one log row. Off by default.
* `tools/sweetmetal/SweetMetal.m`: the bundle. Runtime subclass of `_MTLDevice` (size guard 528),
  protocol conformance, registration hooks, conservative device queries, forwarded unknown selectors,
  process allow-list, logging to console/stderr/`/private/var/dev/sweetmetal.log`.
* `tools/sweetmetal/sweetmetaltest.m`: public-API smoke test.
* `tools/sweetmetal/build.sh`: iOS arm64 build + `ldid -S` (the SWEET AMFI patch panics on unsigned jobs).
* `tools/sweetmetal/make-overlay.py`: stages the overlay tree and adds the one-shot
  `org.pixelios.sweetmetaltest` job to a copy of the cached launchd plist.
* `tools/sweetmetal/README.md`: the run recipe and how to read the result.
* `tools/test_sweetmetal.py`: host checks of the patch text, the property/class names, the allow-list
  default and the boot-arg rows.

## 7. Open questions

1. ~~**Does `MetalPluginClassName` + `NSPrincipalClass` behave as fuxi describes on our 20H392 cache?**~~
   **Answered 2026-12-06 (m0b): yes.** The runtime class is found, Metal calls
   `-initWithAcceleratorPort:` in every process, and `_MTLAddDevice` calls the two registration hooks.
2. ~~**Does Metal on iOS 16 accept a bundle from `/usr/local` through a `../../../` plugin name?**~~
   **Answered 2026-12-06 (m0b): yes.** `../../../usr/local/lib/SweetMetal` resolved and the bundle loaded
   (`registered SweetMTLDevice ...`). The no-override default (`SweetMetal` under
   `/System/Library/Extensions`) is still untested, but no longer needed for development.
3. **What does CA's Metal renderer require beyond a device?** fuxi's next wall was
   `metallib_url != nil` in `ogl-metal.mm` and then a library from `AppleMetalGLRenderer.bundle`
   [src fuxi]. Our CA may pick a different first requirement; log it.
4. **AIR -> SPIR-V licensing.** metal2vulkan is LGPL-3.0-or-later; linking it dynamically is allowed,
   copying it into the MIT tree is not (doc 18 s.6(c)). Decide before M3: dynamic dependency on a
   separately distributed translator, or an own subset for the specific CA shaders.
5. **IOSurface into PanVK.** `sweet_drm_csf` imports IOSurfaces for panfrost by KMS handle; PanVK's
   image import wants a DRM prime fd. The libdrm shim needs a matching prime emulation; not examined.
6. **Sandbox and library validation for `backboardd`.** The bundle is ad-hoc signed and loaded into a
   platform process. The port already marks signed root binaries as platform (0035) and injects
   `libsweetgl` into backboardd, but Metal's dlopen is a different path; test at M5, not before.

## 8. Sources

| Short | What | Pin / date |
|---|---|---|
| `fuxi` | ios-fuxi, Metal lane M4/M9 notes and frontend | `github.com/bangprovn/ios-fuxi`, `docs-lanes/metal.md`, read 2026-12-05 (addresses are 20H392) |
| `nvmtl` | NullMoth NVIDIA macOS driver; the `MetalPluginName`/`MetalPluginClassName` bundle mechanism and the "Metal plugin is the driver" model | `github.com/nullmoth/nvidia-macos-driver`, summarised at `ai.satyajit.si/articles/nvidia-macos-driver` (2026-10-09), read 2026-12-05 |
| `hakios` | hakios-xnu-kernel, `docs/metal-plan.md`: what happens when a partial device reaches `backboardd`/CA | `github.com/oosexgang/hakios-xnu-kernel`, read 2026-12-05 |
| `unixnu` | UniXNU NativeMetal, the runtime-class/forwarding technique and CA requirements (BSD-2-Clause-Patent) | `github.com/UniXNU/UniXNU`, `drivers/AdrenoMetal/`, read via fuxi's citations |
| `doc18` | GPU userland study: CA renderer order, NVMTL structure, PanVK v9 gap, licensing | `docs/research/18-gpu-userland.md` |
| `gpudoc` | cheetah G710 CSF bring-up, stages a-d3, PanVK/panthor facts | `device/google/cheetah/docs/GPU-G710-2026-11-21.md` |
| `mesa` | PanVK archs `[6,7,10,11,12,13,14]`, panthor uAPI | doc 18 s.6(b), Mesa 26.3.1 `src/panfrost/vulkan/meson.build` |
