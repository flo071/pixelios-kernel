# AoC load and start: implementation spec (cheetah / gs201)

Desk research, 2026-12-16. Nothing was built or run on a device.
Citations are `path:line`, relative to `~/pixelios-artifacts/src-gm/`.
`dts:N` means `~/Development/PixeliOS/wt-cheetah-merge/device/google/cheetah/hardware/kernel-devicetree.dts` line N.
`fw:` marks a value parsed from `/firmware/aoc.bin` in `~/pixelios-artifacts/cheetah-fw/vendor.img`, using a local python3 -I parser. Only header fields are given.
**guess** means no source proves the claim.

Code paths that only run without GSA are skipped here: IOMMU table mapping, reset trampoline, PCU release. cheetah has `gsa-enabled` (dts:12948), so Linux takes the GSA branch (aoc/aoc.c:619-633, 646-651).

---

## 1. aoc.bin layout

| Item | Source | This file (fw:) |
|---|---|---|
| File size | | 21328448 = 0x1457240 |
| Auth header size | `AOC_AUTH_HEADER_SIZE 4096` (aoc/aoc_firmware.h:16). It is present only when the image is signed (aoc/aoc_firmware.c:98-104) | 4096 |
| Auth header struct | `signature[512]`, `key[512]`, then a union (aoc/aoc_firmware.c:24-51). So magic is at file offset 0x400 | |
| `magic` @0x400 | must be `0x00434F41` "AOC" (aoc/aoc_firmware.c:13, 163-177) | 0x00434F41 |
| `generation` @0x404 | 1: hash[32]. 2: hash[64] (aoc/aoc_firmware.c:27-50) | **1** |
| `rollback_info` @0x408 | | 0x0 |
| `length` @0x40C | | 0x1456240 (= body length) |
| `flags[16]` @0x410 | | byte1 = 0x04, the rest 0 |
| `image_config` | v1: file offset 0x560 = 0x400+16+16+32+32+256. Layout: `version, fw_start, fw_size, privilege_level, u16 bl_offset, bl_size, iommu_offset, iommu_size` (aoc/aoc_firmware.c:80-96, 184-197) | version 0, **fw_start 0x94000000**, **fw_size 0x1600000**, privilege 1, bl 0x40/0x80, iommu 0xc0/0x30 |
| image_config IOMMU table (used only without GSA, aoc/aoc.c:1231-1285; decoded with aoc/aoc_firmware.h:23-25) | | entry 0: AoC VA 0x98000000 → PA 0x94000000, size 0x3000000. This confirms `AOC_BINARY_DRAM_BASE` (aoc/aoc.h:318) |
| Superbin header | at file offset 4096 = body offset 0 (aoc/aoc_firmware.c:112-114, 53-78). 160 bytes | |
| `magic` | must be `0xaabbccdd` (aoc/aoc_firmware.c:128-130) | 0xaabbccdd |
| `release_type` | 1 = release (aoc/aoc_firmware.c:156-161). Release builds trigger the UUID table check `AocInterfaceCheck`, which is AP-side only (aoc/aoc_firmware.c:243-260) | 1 |
| `image_size` = **ipc_offset** | `_aoc_fw_ipc_offset` (aoc/aoc_firmware.c:268-272) | **0x1600000** |
| `bootloader_low/high/offset/size` | validity check only (aoc/aoc_firmware.c:144-151) | 0 / 0x98000000 / 0x1000 / 0x7000 |
| `uuid_table_offset/size` | validity check (aoc/aoc_firmware.c:136-142) | 0x8000 / 0x2200 |
| `version_string[64]` | must be NUL-terminated (aoc/aoc_firmware.c:275-284) | "14022723-polygon" |
| Validity rule | each region must satisfy `start+len < fw_size-4096` (aoc/aoc_firmware.c:106-110, 116-154) | passes |

Implementer checks: auth magic and generation in {1,2}, superbin magic, NUL-terminated version string.
Refuse unsigned images, as Linux does (aoc/aoc.c:600-604).
Require `image_config.fw_start == carveout base`. The GSA API requires the body to sit at the load address given in the header (soc_gs/include/linux/gsa/gsa_aoc.h:29-31).

## 2. Committing the body to the carveout (`_aoc_fw_commit`)

- **Carveout.** `reserved-memory/aoc@94000000`, `no-map`, reg 0x94000000 size **0x3000000** (dts:17658-17661), referenced by `memory-region = <0x5d>` (dts:12922). Linux takes the whole range as `dram_resource` (aoc/aoc.c:2550, 2607).
- **Mapping.** Linux uses `devm_ioremap_wc(start, 0x3000000)` (aoc/aoc.c:2614). On arm64 that is Normal Non-cacheable, so the memcpy reaches DRAM without cache maintenance.
  - If our kernel maps the carveout cacheable, clean+invalidate to PoC after the copy and after the parameter write (guess, equivalent behaviour).
- **Copy.** `memcpy(dram_virt + AOC_BINARY_DRAM_OFFSET, file + 4096, file_size - 4096)` (aoc/aoc_firmware.c:286-294, called at aoc/aoc.c:613).
  - `AOC_BINARY_DRAM_OFFSET = 0x98000000 - 0x98000000 = 0` (aoc/aoc.h:318-320).
  - For this file: source offset 0x1000, length **0x1456240**, destination PA **0x94000000..0x95456240**.
  - Linux leaves `[0x95456240, 0x95600000)` untouched. It does not zero it.
- **Order.** The copy happens before the GSA load (aoc/aoc.c:613 before 625).

## 3. Parameter block (`aoc_pass_fw_information`)

- **Location.** `dram_virt + ipc_offset` (aoc/aoc.c:635-636, with `aoc_dram_translate` at aoc/aoc.c:167-174), so PA **0x95600000** (AoC view 0x99600000).
  - This is the same address as `aoc_control` (aoc/aoc.c:610), just past the GSA-locked range [fw_start, fw_start+fw_size) (guess about the exact lock range).
- **When.** After GSA LOAD succeeds and before START (aoc/aoc.c:625-636, 646).
- **Layout.** Little-endian u32 words, each written with `writel_relaxed` (aoc/aoc.c:384-399):
  - `[0] = 0x0a0cda7a` (AOC_PARAMETER_MAGIC, aoc/aoc.h:322)
  - `[1] = num` (22)
  - `[2] = 12 + num*12` (= 276 = 0x114)
  - then `num` triplets `{key, 4, value}`
  - Total size 276 bytes.
- **Order and keys.** Keys are listed in array order (aoc/aoc.c:503-526). Key values are in aoc/aoc.h:324-348.
- **Not passed.** `kAOCASVTableVersion` (0x1004) is defined but Linux never sends it.

| # | Key | Id | Value for cheetah | How Linux computes it |
|---|---|---|---|---|
| 1 | BoardID | 0x1001 | **0x30301** | DT `aoc-board-id` (dts:12945), via `aoc_board_config_parse`, which first needs `aoc-board-cfg` = "C10" (dts:12947) (aoc/aoc.c:401-439). It is patched into the array after parsing (aoc/aoc.c:538, 550-555). Default without the DT property: 0x20202 (aoc/aoc.c:56) |
| 2 | BoardRevision | 0x1002 | **0x10000** | DT `aoc-board-rev` (dts:12924). Default 0x10000 (aoc/aoc.c:57) |
| 3 | SRAMRepaired | 0x1003 | **0** | `aoc_sram_was_repaired()` is a stub that returns `false` (aoc/aoc.c:366). No register is read |
| 4 | CarveoutAddress | 0x1005 | **0x94000000** | `dram_resource.start` (aoc/aoc.c:478). This is the AP PA, not the AoC view |
| 5 | CarveoutSize | 0x1006 | **0x3000000** | `dram_size` (aoc/aoc.c:479, 2607) |
| 6 | SensorDirectHeapAddress | 0x1007 | **0x9AC00000** | `aoc_dram_translate_to_aoc(end - 4M)`. The translation is `0x98000000 + (pa - 0x94000000)`, or 0 if the address is outside the carveout (aoc/aoc.c:187-199). The base comes from constants: heaps sit top-down from the carveout end 0x97000000 (aoc/aoc.c:2338-2368, sizes aoc/aoc.h:42-44). PA 0x96C00000 |
| 7 | SensorDirectHeapSize | 0x1008 | **0x400000** | SZ_4M (aoc/aoc.h:42) |
| 8 | PlaybackHeapAddress | 0x100C | **0x9ABFC000** | PA 0x96BFC000 (aoc/aoc.c:2353-2356) |
| 9 | PlaybackHeapSize | 0x100D | **0x4000** | SZ_16K (aoc/aoc.h:43) |
| 10 | CaptureHeapAddress | 0x100E | **0x9ABEC000** | PA 0x96BEC000 (aoc/aoc.c:2360-2363) |
| 11 | CaptureHeapSize | 0x100F | **0x10000** | SZ_64K (aoc/aoc.h:44) |
| 12 | ForceVNOM | 0x1009 | **0** | 1 if DT `force-vnom` != 0, **or if the property is absent** (dt_property returns 0xffffffff), or if the ioctl flag is set (aoc/aoc.c:480-481, 373-381). DT has `force-vnom = <0>` (dts:12928) |
| 13 | DisableMM | 0x100A | **0** | probe sets 0 (aoc/aoc.c:2518). Only an ioctl changes it |
| 14 | EnableUART | 0x100B | **0** | probe sets 0 (aoc/aoc.c:2519) |
| 15 | ForceSpeakerUltrasonic | 0x1010 | **0** | kzalloc'd field (aoc/aoc.c:2498). Only an ioctl changes it (aoc/aoc.c:2058) |
| 16 | RandSeed | 0x1011 | any 32-bit random value, e.g. from CNTPCT | `get_random_u32()` (aoc/aoc.c:488) |
| 17 | ChipRevision | 0x1012 | read on device, `(major<<4)\|minor` | `gs_chipid_get_revision()` (aoc/aoc.c:489). chipid base **0x10000000** (dts:144-147). gs201: `major = (r[0x10]>>20)&0xF`, `minor = (r[0x10]>>16)&0xF` (soc_gs/drivers/soc/google/gs-chipid.c:127-137, 390-395) |
| 18 | ChipType | 0x1013 | read on device | `(r[0x0] \| ((r[0x10] & 0x00F00000)>>20)) & 0xFF`, applied when product_id == GS201 (gs-chipid.c:381-385, masks gs-chipid.c:77-79) |
| 19 | GnssType | 0x1014 | **0** | DT `gnss-type` is absent, so 0 (aoc/aoc.c:492-493; not in dts:12915-12953) |
| 20 | VolteReleaseMif | 0x1015 | **0** | kzalloc'd field. Only an ioctl changes it (aoc/aoc.c:2068-2076) |
| 21 | ChipProductId | 0x1016 | expected **0x09855000** | `r[0x0] & 0xFFFFF000` (gs-chipid.c:381, 75). GS201_SOC_ID = 0x09855000 (gs-chipid.c:72). Read it and verify |
| 22 | WifiChip | 0x1017 | **0** | DT `wifi-chip` is absent, so 0 (aoc/aoc.c:494-495) |

- **Chipid access.** Linux reads the chipid with plain `of_iomap` + `readl_relaxed` from EL1 (gs-chipid.c:366-412, 547), so the block is non-secure readable.
- **Bad chipid values.** How the firmware reacts to wrong chip values is unknown (guess). Read the real registers.

## 4. AoC registers touched by the driver (GSA path)

DT `reg` (dts:12919, 12936):
- `blk_aoc` 0x19000000/0x1000000
- `aoc_req` 0x181d0000/0x1000
- `aoc_s2mpu` 0x1a0b0000/0x1000
- `ssmt_aoc` 0x1a060000/0x5000

| Register | Access in the GSA boot path | Source |
|---|---|---|
| `aoc_req` +0x0 (PA 0x181d0000) | **write 1** at the start of the firmware callback, before validation, copy and GSA load. **Write 0** once AoC is online | aoc/aoc.c:557, aoc/aoc_v1.c:87-90, aoc/aoc.c:1335 |
| `aoc_req` +0x40 (PA 0x181d0040) | ack bit. The boot path does **not** poll it. Restart and offline paths poll for `!!readl == 1` every 100 ms, for up to 2 s. The comment there says "wakeup AOC before calling GSA" | aoc/aoc_v1.c:93-105, aoc/aoc.c:1567-1576 |
| `blk_aoc` (SRAM, PCU at +0xa00000, dts:12920) | mapped only. **Not touched** with GSA. PCU writes exist only in the non-GSA and restart paths. BLK_AOC can be powered off (comment at aoc/aoc.c:2643-2645), so **do not touch it** | aoc/aoc_v1.c:70-85, 109-208, aoc/aoc.c:739 |
| `ssmt_aoc` | written only on GS101. gs201 has an empty stub | aoc/aoc_v1.c:316-344 |
| `aoc_s2mpu` | never accessed. `AOC_S2MPU_*` are defined but not used (aoc/aoc.h:36-38). No `s2mpu` DT node covers 0x1a0b0000 (grep dts) | |
| AoC mailboxes 0x18300000 / 0x18320000 / 0x18340000 | probe writes INTMR1 = 0xFFFF. Requesting a channel unmasks bit i of INTMR1 | aoc/mailbox-wc.c:351-352, 218-228; dts:3032-3041, 7251-7260, 6616-6625 |

- **Power.** Linux writes `aoc_req` and the mailbox mask with no power precondition (aoc/aoc.c:557, aoc/mailbox-wc.c:352). Both are therefore reachable from the AP while AoC sleeps.
- **`pd-aoc`.** It is not used by the driver.
- **Recommendation (guess, read-only and harmless).** After writing `aoc_req = 1`, poll +0x40 for 2 s and log the result. Do not fail on a timeout, because the Linux boot path does not wait.

## 5. GSA mailbox command 90, `GSA_MB_CMD_LOAD_AOC_FW_IMG`

- **Device.** `gsa-ns`, reg **0x17c90000**/0x1000, IRQ SPI 0x16b level-high (dts:15111-15118). The DT node has no `dma-coherent` and no `iommus`.
- **Registers** (soc_gs/drivers/soc/google/gsa/gsa_mbox.c:22-57):

  | Offset | Register |
  |---|---|
  | 0x20 | INTGR0 |
  | 0x24 | INTCR0 |
  | 0x28 | INTMR0 |
  | 0x2C | INTSR0 (raw) |
  | 0x30 | INTMSR0 (masked) |
  | 0x40 | INTGR1 |
  | 0x80 + 4n | SR0..SR15 |

- **Init.** Write INTMR0 = 0xFFFF (gsa_mbox.c:234-236).
- **Request** (gsa_mbox.c:287-301). `argc + 2 <= 16` (gsa_mbox.c:279):
  1. SR0 = 90, SR1 = 4
  2. SR2 = hdr_pa[31:0], SR3 = hdr_pa[63:32]
  3. SR4 = 0x94000000, SR5 = 0
  4. INTCR0 = 1 (clear the response bit)
  5. INTMR0 &= ~1 (unmask)
  6. INTGR1 = 1 (raise the request)
- **Argument indices.** `{HDR_LO, HDR_HI, BODY_LO, BODY_HI}` (gsa_mbox.h:90-96, soc_gs/drivers/soc/google/gsa/gsa_core.c:82-95). The body address is `dram_resource.start + 0` (aoc/aoc.c:459-460).
- **Wait.** Linux uses the IRQ. The handler tests **INTMSR0 bit 0** (gsa_mbox.c:150-155).
  - Polling INTSR0 or INTMSR0 bit 0 instead is a guess but equivalent.
  - **Linux has no timeout**: `wait_for_completion` (gsa_mbox.c:304). Pick one yourself, for example 10 s (guess). Authenticating 21 MB can take a while.
  - On a timeout, send no further GSA command.
- **Response** (gsa_mbox.c:307-325):
  - SR0 = 90 | 0x80000000
  - SR1 = err
  - SR2 = argc (the AoC load expects 0; Linux passes a 0-sized result buffer, gsa_core.c:94)
  - SR3.. = results
  - Afterwards: INTCR0 = 1, then INTMR0 |= 1 (gsa_mbox.c:329-332).
- **Error codes** (gsa_mbox.c:345-399):

  | Code | Meaning | Linux maps it to |
  |---|---|---|
  | 0 | OK | |
  | 1 | INVALID_ARGS | -EINVAL |
  | 2 | AUTH_FAILED | -EACCES |
  | 3 | BUSY | -EBUSY |
  | 4 | ALREADY_RUNNING | -EEXIST |
  | 5 | OUT_OF_RESOURCES | -ENOMEM |
  | 6 | BAD_HANDLE | -EINVAL |
  | 128 | GENERIC | |
  | 129 | INTERNAL | |
  | 130 | TIMED_OUT | -ETIMEDOUT |
  | 131 | BAD_STATE | |

  A wrong SR0 echo is treated as -EIO.
- **Header buffer.**
  - 4096 bytes, a copy of file bytes `[0, 4096)` (aoc/aoc.c:449-457).
  - Physically contiguous and page-aligned (`dma_alloc_coherent`).
  - DMA address below **2^36** (`DMA_BIT_MASK(36)`, gsa_core.c:823-830).
  - DA = PA, because the node has no IOMMU (guess).
  - The GSA is non-coherent (no `dma-coherent`), so clean the buffer to PoC before ringing (guess, matching Linux's NC coherent buffer).
  - Use ordinary DRAM outside the AoC carveout (Linux uses the GSA device's coherent pool).
  - The buffer can be freed after the reply (aoc/aoc.c:468, gsa_aoc.h:27-29).
- **Wakelock (pKVM builds only).** Linux sends `WAKELOCK_ACQUIRE` 150 before command 90 and `WAKELOCK_RELEASE` 151 after it, and resumes the GSA S2MPU (gsa_mbox.c:435-559).
  - We run without a hypervisor. Without pKVM, Linux sends neither (gsa_mbox.c:561-568), so start without them.
  - If command 90 fails with an S2MPU-related error or hangs, retry with 150/151 around it (guess).
  - The S2MPU of `s2mpu_gsa@17c60000` is `off-at-boot` (dts:6552-6559). "Most S2MPUs are in an allow-all state at boot" (soc_gs/drivers/soc/google/pkvm-s2mpu/common/pkvm_s2mpu.c:359-369).
- **Effect.** GSA authenticates the header, locks the body region, authenticates the body and prepares the AoC. The body stays inaccessible to the AP after a successful load (gsa_aoc.h:21-41).

## 6. Start and "AoC up" detection

1. Trusty `com.android.trusty.gsa.hwmgr.aoc`: request `{u32 cmd=1 (STATE_CMD), u32 arg=1 (GSA_AOC_START)}`.
   - The reply must be exactly 12 bytes `{0x80000001, err=0, state}` (gsa_core.c:97-131, hwmgr-ipc.h:14-37, gsa_aoc.h:65-86).
   - Linux fails only on rc < 0 (aoc/aoc.c:646-651). Expected state: 2 = RUNNING (guess from gsa_aoc.h:61-63, 74-75).
   - Linux timeouts: connect 5 s, message 10 s (soc_gs/drivers/soc/google/gsa/gsa_tz.c:13-15).
2. Linux then waits for an AoC→AP mailbox interrupt on **any** of the 48 channels.
   - The channels are 3 mailboxes × 16: `mboxes` (dts:12941-12943), all with the same `aoc_mbox_rx_callback` (aoc/aoc.c:2561-2578).
   - In state FIRMWARE_LOADED the callback checks `aoc_control->magic == AOC_MAGIC` (aoc/aoc.c:336-347, 201-204).
   - `aoc_control` = carveout + ipc_offset = **PA 0x95600000** (aoc/aoc.c:610).
   - If nothing arrives within **5 s**, `aoc_monitor_online` declares a failure (aoc/aoc.c:658-661, 1305-1319).
3. **The value of `AOC_MAGIC` and the offset of `magic` inside `struct aoc_control_block` are in `google-modules/aoc_ipc`.** That repo is not in the clone (aoc/Kbuild:3, 11).
   - Older notes give 0xA0C00A0C. That value is unverified.
   - Offset 0 is a guess.
4. **Recommended polled detection.** It needs no aoc_ipc and no IRQ.
   - Every 10 ms for 5 s, read the u32 at PA 0x95600000 through the NC mapping.
   - We wrote 0x0a0cda7a there, and AoC overwrites the control block when it comes up.
   - If the value is neither 0x0a0cda7a nor 0, print "AoC up, magic=0x%08x". If it equals 0xA0C00A0C, it also matches the old notes.
   - Also log INTSR1 (offset 0x4C) of 0x18300000, 0x18320000 and 0x18340000. Linux reads INTSR1 and clears with INTCR1 = 1<<i (offset 0x44) (aoc/mailbox-wc.c:150-175).
5. After "up", write `aoc_req = 0`, as Linux does in `aoc_did_become_online` (aoc/aoc.c:1335).

## 7. Things our kernel could miss

- **Prior state.** Call `GSA_AOC_GET_STATE` (arg 0) first. Do so on every boot, because GSA state survives our own warm resets (guess).
  - State 1 LOADED: send `HWMGR_CMD_UNLOAD_IMG` (`{u32 cmd=2}`, reply `{0x80000002, err}`, gsa_core.c:133-164).
  - State 2 RUNNING: send `STATE_CMD(4 SHUTDOWN)` (expect state 1), then UNLOAD.
  - This is Linux's order in `aoc_take_offline`, with `aoc_req = 1` before it (aoc/aoc.c:1567-1600).
  - Touch the carveout only when the state is 0.
- **IOMMU fault handler.** It only logs and returns -EAGAIN (aoc/aoc.c:1208-1229, called at 624). Skipping it costs nothing.
  - The AP does **not** program the AoC sysmmu (`sysmmu@1A090000` "ASOC", dts:6282-6294) in GSA mode (aoc/aoc.c:621-633).
  - Linux even keeps the AoC device runtime-suspended so that the sysmmu is not activated (aoc/aoc.c:2642-2647). **Do not touch it.**
- **S2MPU / SSMT.** The AoC driver configures neither on gs201 (section 4).
  - The GSA S2MPU is handled only under pKVM (section 5).
- **`disable_power_mode(0, SYSTEM)` for 2 s around START.** "AOC needs DRAM while booting" (aoc/aoc.c:640-642, 663-665).
  - For us: do not enter system-level deep idle or DRAM self-refresh states in the first ~2 s. Plain WFI should be fine (guess).
- **Watchdog IRQ.** Linux enables AoC watchdog IRQ SPI 0x74 after START (dts:12937, 12950; aoc/aoc_v1.c:347-355). Its handler triggers SSR.
  - Optional for us. Leave it disabled unless we handle it.
- **Regulators.** Probe enables `sensor_1v8` (S2MPG13 LDO7S) and `sensor_3v3` (LDO5S) (aoc/aoc.c:2664-2687, 1503-1540; dts:12918, 12946, 12952).
  - Both are `regulator-boot-on` (dts:16273-16294). Nothing to do as long as the bootloader leaves them on (guess).
  - There is no `dmic_power_list` in the DT.
- **Pinctrl `default`.** `aoc-vsync-pins` gpp3-1/5-1/7-1/9-1, function 2 (dts:12931, 16916-16920). Not needed for boot (guess).
- **ACPM channel 0x0d.** Used only for the reset-done callback in watchdog restart (aoc/aoc_v1.c:58-68, 211-222). Not needed.
- **Barriers.** Put a DSB after the memcpy and before command 90, and after the parameter block and before START. Linux gets these implicitly from `writel` and the mailbox and IPC paths (guess).
- **Rollback.** This file has `rollback_info = 0` (fw:). The risk of bumping an anti-rollback counter looks low (guess). Still use only the image from the phone's own vendor partition.

## Numbered sequence

1. Map chipid 0x10000000 (Device-nGnRE). Read +0x0 and +0x10, compute product id, type and revision (section 3). Unmap.
2. Read aoc.bin from vendor and validate it (section 1). Require `fw_start == 0x94000000`, and require `image_size + 276 <= 0x3000000 - 0x414000` (below the heaps).
3. Trusty GET_STATE. If it is not 0, clean up as in section 7, or abort.
4. Write `aoc_req` 0x181d0000 = 1. Optionally poll +0x40 for 2 s (log only).
5. Map the carveout 0x94000000/0x3000000 **Normal-NC**. Copy file[0x1000 .. end] to offset 0. DSB.
6. Allocate a 4 KiB page-aligned buffer below 2^36, outside the carveout. Copy file[0..0x1000) into it. Clean it to PoC.
7. GSA mailbox command 90 `{hdr_lo, hdr_hi, 0x94000000, 0}`. Poll INTSR0 bit 0, with a timeout of 10 s (guess). Check that SR0 == 0x8000005A and SR1 == 0. Then clear and mask. Free the buffer.
8. Write the 22-entry parameter block at carveout + 0x1600000 (section 3 table). DSB.
9. Trusty `STATE_CMD(START)`. Expect err 0 (state 2).
10. Poll PA 0x95600000 for up to 5 s (section 6). Print "AoC up" plus the value, or a timeout with the last value and the INTSR1 values.
11. On success, write `aoc_req = 0`.

## Blockers and open points

- **`aoc_ipc` is missing**, so `AOC_MAGIC`, the control-block layout and the field offsets are unknown. The step 10 heuristic avoids depending on them.
- **Chip revision and type** have to be read from the device. Their values are not in any available source.
- **Carveout access.** An earlier run hung reading 0x94000000. GET_STATE was 0 on the last run, and Linux needs nothing before its memcpy. Use the Normal-NC mapping, and do steps 3-5 in that order.
- **No Linux timeout for GSA command 90**, and the wakelock (150/151) need without pKVM is uncertain (section 5).
