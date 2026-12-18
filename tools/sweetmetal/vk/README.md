# SweetMetal stage M1: PanVK on cheetah

The goal of M1 is the gate that decides the whole Metal route: **can Mesa's Vulkan driver open a
`VkDevice` on the Mali-G710 through our emulated panthor ABI?** If yes, Metal objects (M2+) can be built on
top of Vulkan. If no, Metal-over-Vulkan is closed on this port and the next option is a direct
`SweetMaliCSF` backend. See `docs/research/46-metal-ios16-cheetah.md`, stages M0-M6.

Nothing here is a Metal driver yet: `sweetvktest` opens the PanVK ICD directly (no Vulkan loader),
enumerates the fake DRM device, creates a `VkDevice` with one queue and destroys it. `SweetMetal.m`
(M0) is untouched; its allow-list still keeps Metal away from the window server.

## Pieces

| File | What |
|---|---|
| `setup-mesa.sh` | creates the PanVK worktree under the local artifacts root (a worktree of the patched Mesa 26.3.1 that the userland Mesa build made), applies this repo's 0004-0010 port patches (next rows), configures the Vulkan build dir |
| `build-vk.sh` | builds `libvulkan_panfrost.dylib` (heavy: run under `tools/heavy-job`), compiles the test, links it, stages the overlay tree |
| `panvk_drm_devices.c` | the libdrm device enumeration PanVK needs: one fake device whose render node is `/dev/null` (the fd is only a token; `sweet_drm_csf` emulates every panthor ioctl) |
| `sweetvktest.c` | the M1 test: `vkCreateInstance`, physical device, properties, queue family, `vkCreateDevice` |
| mesa/0004 | libdrm device declarations for the darwin shim (`drmGetDevices2`, `drmGetDevice2`, `drmDevicesEqual`, `DRM_NODE_*`, `DRM_BUS_*`) |
| mesa/0005 | keep `vk_image::drm_format_mod` on Apple (PanVK reads it unconditionally) |
| mesa/0006 | the Linux-only sysmacros header is guarded on Apple |
| mesa/0007 | Darwin link with `-undefined dynamic_lookup` (the drm shim lives in the embedding app) |
| mesa/0008 | accept the 16-byte Mach-O `LC_UUID` as the build id (first device run found the 20-byte GNU-note guard) |
| mesa/0009 | keep the weak libdrm stubs out of the ICD (they shadow the app's strong shim; second run found it) |
| mesa/0010 | no `CTR_EL0` read from EL0 on Apple: the `mrs` traps under XNU (third run found it in `util_cache_granularity`) |

## Build (host only, no phone)

```sh
tools/sweetmetal/vk/setup-mesa.sh

tools/heavy-job run --class build --label mesa-panvk -- \
    tools/sweetmetal/vk/build-vk.sh
# RESULT: PASS built .../out/sweetvktest and .../out/libvulkan_panfrost.dylib
```

`setup-mesa.sh` needs the Mesa tree that the userland Mesa build made once (it contains the darwin-drm
shim, the G710 model row and the Mach-O shader-cache patch). The drm emulation itself must include the
group-create fix for PanVK's three queues (userland branch wip/metal-m1-queues: group create with 3 queues, queue_index 0..7 and the
five-argument IOConnectUnmapMemory64):
rebuild it with the userland Mesa build script (build-dylib.sh) before running build-vk.sh, because the
test links the sweet_drm_csf.o that build writes. The build lives under the local artifacts
root and never enters git; the patches here are the only committed part.

## Run on the phone

The test needs a launchd job. The standard root's cached plist has no entry for it, and the dev-overlay
allowlist accepts `/usr/local/` but not `/usr/libexec/`, so the overlay has to bring a patched
`/System/Library/xpc/launchd.plist`:

1. Take the **current** root's cached plist (from the flashed root image, or from a copy you made), then:

   ```sh
   tools/sweetmetal/vk/make-overlay.py --out /tmp/sweetvk-overlay \
       --launchd-plist PATH-TO-CACHED-LAUNCHD-PLIST
   tools/mkdevoverlay.py --compress /tmp/sweetvk-overlay /tmp/sweetvk.overlay
   ```

2. Build a standard image with that overlay and boot it (`fastboot boot` only):

   ```
   sweetdev=1 rootrw=1
   ```

   The standard command line already has both.

3. Expected log (`/dev/console`, `/private/var/dev/sweetmetal.log`):

   ```
   SWEET MTL: [pid sweetvktest] ICD dlopen(/usr/local/lib/libvulkan_panfrost.dylib) ok
   SWEET VK: vkCreateInstance(1.2) -> 0 VK_SUCCESS
   SWEET VK: device "Mali-G710" api 1.x.y driver ... vendor 0x13b5 ...
   SWEET VK: vkCreateDevice -> 0 VK_SUCCESS
   SWEET VK: RESULT: PASS PanVK opened the G710 and created a VkDevice (stage M1)
   ```

   Failure modes worth distinguishing: `dlopen` failed (bundle path / signing), `vkCreateInstance`
   returns `VK_ERROR_INCOMPATIBLE_DRIVER` (PanVK refused the GPU/model — check `PANVK_DEBUG=startup`
   output and the `GPU_ID`), no physical device (the fake DRM device or `sweet_drm_csf_open` failed),
   `vkCreateDevice` fails (queue/group creation through `SweetMaliCSF`).

4. The launchd.plist overlay persists in `userdata` (the job would run on later boots). Revert it with a
   second boot carrying the same overlay archive and boot-arg `sweetdev=restore` (xnu patch 0117 renames
   every `.sweetorig` backup back). Note that the standard command line already sets `sweetdev=1` and
   XNU takes the first token: temporarily change that line to `sweetdev=restore` in the args file, build
   with the same overlay, boot, then revert the file. **Do not** use an overlay with a stale plist: the
   README of the standard image warns that it replaces the whole job list for that boot.

## Safety

* `fastboot boot` only; no partition is written. The overlay writes `/usr/local/lib`, `/usr/local/bin`
  and, with the job, the cached launchd plist under `rootrw=1`.
* The test owns the GPU user client for its short run. It does not draw and does not touch the panel; the
  UI can stay on the CPU renderer while it runs.
* The Metal discovery path of M0 is unaffected: `sweetmetal=0` (or a boot without the overlay) is the old
  state.
