# Starting the AoC audio DSP from our own kernel (cheetah / gs201)

Sources: kernel/google-modules {trusty a246a43, aoc cda4de7, soc/gs 057ab18, amplifiers aba0cca} @ android-gs-pantah-6.1-android16 (cloned to ~/pixelios-artifacts/src-gm, not in git); citations are path:line relative to that clone. Written by a research subagent and spot-checked (GSA cmd 90 path, GSA_AOC_START at aoc.c:647, trusty-smc-v1 node, API version 4/5) on 2026-12-15. Desk research only.

Desk research only, 2026-12-15. No network access, no builds, no device runs.
Tags:
- **RS** means read from source. Citations are `path:line`, relative to `~/pixelios-artifacts/src-gm/`.
- **DTS** means read from `~/Development/PixeliOS/wt-cheetah-merge/device/google/cheetah/hardware/kernel-devicetree.dts`, cited as `dts:line`.
- **guess** means not proven by any source.

Sources: branch android-gs-pantah-6.1-android16 of `aoc/`, `soc_gs/` (gsa, pkvm-s2mpu), `trusty/` and `amplifiers/`.
`google-modules/aoc_ipc` is **not** in the clone. It holds the control-block layout, `AOC_MAGIC` and the service rings.

---

## 0. Short answer

Starting AoC needs three channels, in this order:

1. **Plain MMIO.** Write `aoc_req`, copy the firmware into the carveout with `memcpy`, and write a parameter block.
2. **Plain GSA mailbox.** One command, `LOAD_AOC_FW_IMG` (90), with 4 arguments.
3. **Trusty IPC.** One request/response pair, `HWMGR_CMD_STATE_CMD(GSA_AOC_START)`, sent to the port `com.android.trusty.gsa.hwmgr.aoc`.

Steps 1 and 2 are small. Step 3 needs a minimal Trusty client: SMC calls, virtio over shared memory and TIPC. It is the main cost, probably 700 to 1000 LOC.
- No secure-only register writes are needed for the AoC start itself.
- `pd-aoc` (`need_smc`) is `status = "disabled"` in the DTS, and the Linux AoC driver never uses it.

---

## 1. Linux AoC boot sequence on gs201 (in order)

Probe (`aoc_platform_probe`, aoc/aoc.c:2477-2713). It writes nothing that matters for the boot:
- It maps `blk_aoc` 0x19000000 (16 MiB), the carveout and `aoc_req` (aoc/aoc.c:2605-2630).
  - `reg`: `blk_aoc` 0x19000000/0x1000000, `aoc_req` 0x181d0000, `aoc_s2mpu` 0x1a0b0000, `ssmt_aoc` 0x1a060000 (dts:12919, dts:12936).
- The carveout gets a **write-combine** mapping, `devm_ioremap_wc` (aoc/aoc.c:2614).
  - The carveout is `reserved-memory/aoc@94000000`, `no-map`, size 0x3000000 (dts:17658-17661, `memory-region = <0x5d>` dts:12922).
- `aoc_configure_ssmt()` is an empty stub on everything but GS101 (aoc/aoc_v1.c:316-344). On gs201 no SSMT writes happen.
- `aoc_configure_hardware()` only clears a GPIO interrupt if `GPIO_INTERRUPT` is defined (aoc/aoc_v1.c:233-249). Nothing in the tree defines it (RS, grep), so on gs201 it does nothing.
- It creates the DMA heaps at the top of the carveout: sensor 4 MiB, playback 16 KiB, capture 64 KiB (aoc/aoc.c:2338-2368, sizes aoc/aoc.h:42-44).
- The AoC device is left runtime-suspended, so the AP does not enable the AoC sysmmu (aoc/aoc.c:2642-2647).
- It registers an ACPM channel, used only for the reset-done callback during watchdog restarts (aoc/aoc_v1.c:211-222, aoc/aoc_v1.c:58-68). The boot does not need it.
- The firmware is not loaded at probe: `aoc_autoload_firmware = false` (aoc/aoc.c:103). Userspace starts the load by writing the `firmware` sysfs node (aoc/aoc.c:917-937, 898-906).

Firmware callback (`aoc_fw_callback`, aoc/aoc.c:472-674). This is the real sequence:

| # | Action | Channel | Source |
|---|---|---|---|
| 1 | `iowrite32(1, aoc_req)` at 0x181d0000. Linux does **not** wait for the ack at +0x40 here. | AP MMIO | aoc/aoc.c:557, aoc/aoc_v1.c:87-90 (the ack poll exists only in the restart path, aoc/aoc_v1.c:93-105) |
| 2 | Validate `aoc.bin`. The 4 KiB auth header has magic 0x00434F41, generation 1 or 2. The superbin header has magic 0xaabbccdd. Unsigned images are refused. | CPU | aoc/aoc.c:564-604, aoc/aoc_firmware.c:13, 116-182 |
| 3 | `ipc_offset = superbin.image_size`. `aoc_control` = carveout + `ipc_offset`. | CPU | aoc/aoc.c:569, 610, aoc/aoc_firmware.c:268-272 |
| 4 | **The AP copies the firmware body** (the file minus its 4 KiB header) into the carveout at offset `AOC_BINARY_DRAM_OFFSET` = 0, so at PA **0x94000000**. It uses a plain `memcpy` through the WC mapping. | AP memcpy | aoc/aoc.c:613, aoc/aoc_firmware.c:286-293, aoc/aoc.h:318-320 |
| 5 | `dma_alloc_coherent(gsa_dev, 4096)` and copy the 4 KiB auth header into it. | AP RAM | aoc/aoc.c:441-457 |
| 6 | `gsa_load_aoc_fw_image(hdr_dma, 0x94000000)`: GSA mailbox command 90, args `{hdr_lo, hdr_hi, body_lo, body_hi}`. GSA authenticates the image and locks the body. | **GSA mailbox** | aoc/aoc.c:459-460, soc_gs/drivers/soc/google/gsa/gsa_core.c:82-95, 169-175 |
| 7 | Free the header buffer. | | aoc/aoc.c:468 |
| 8 | `aoc_pass_fw_information`: the AP writes a parameter block at carveout+`ipc_offset`. Layout: `AOC_PARAMETER_MAGIC` 0x0a0cda7a, count, size, then {key, 4, value} triplets. There are 22 keys: board id/rev, carveout base/size, heap addresses in AoC view, chip rev/type/product, random seed, and others. | AP MMIO into the carveout | aoc/aoc.c:384-399, 503-526, 635-636, keys aoc/aoc.h:324ff |
| 9 | `disable_power_mode(SYSTEM)` for 2 s. This is Linux cpupm only. | none for us | aoc/aoc.c:642, 663-665 |
| 10 | `gsa_send_aoc_cmd(GSA_AOC_START)` sends `{hdr.cmd=HWMGR_CMD_STATE_CMD(1), req.cmd=GSA_AOC_START(1)}`. The expected reply is `{cmd=1\|0x80000000, err=0, state}`, where state 2 = RUNNING. | **Trusty IPC** | aoc/aoc.c:646-651, soc_gs/drivers/soc/google/gsa/gsa_core.c:97-131, 187-193, soc_gs/include/linux/gsa/gsa_aoc.h:65-86 |
| 11 | Enable the watchdog IRQ. Arm a 5 s "not online" monitor. | AP | aoc/aoc.c:656-661, aoc/aoc_v1.c:347-355 |
| 12 | AoC writes `AOC_MAGIC` into the control block and rings an `aoc2ap` mailbox channel. The rx callback checks `aoc_control->magic == AOC_MAGIC`, then the online work runs: `request_aoc_on(false)`, enumerate the services. | AoC mailbox | aoc/aoc.c:336-347, 201-204, 1322-1398 |

Address details:
- AoC sees the carveout at 0x98000000 (`AOC_BINARY_DRAM_BASE`). Heap addresses passed in step 8 are translated with `aoc_dram_translate_to_aoc()` (aoc/aoc.c:187-199, aoc/aoc.h:318).
- For this DTS the values are (computed from aoc/aoc.c:2338-2368, not run):

  | Heap | AP PA | AoC address |
  |---|---|---|
  | carveout end | 0x97000000 | |
  | sensor | 0x96C00000 | 0x9AC00000 |
  | playback | 0x96BFC000 | 0x9ABFC000 |
  | capture | 0x96BEC000 | 0x9ABEC000 |

- Board id 0x30301 and rev 0x10000 come from the DTS (dts:12924, dts:12945).

The non-GSA branch is not used on cheetah: `gsa-enabled` is set (dts:12948).
- That branch would write a reset trampoline into AoC SRAM, map the AoC IOMMU table and set PCU bit 0 (aoc/aoc.c:630-633, 652-653, aoc/aoc_v1.c:70-85).
- With GSA, the AP does **none** of this. It does not program the AoC sysmmu either; `aoc_configure_iommu` is skipped (aoc/aoc.c:621-633).

### Who writes the firmware, and from which memory
- **The AP writes the body itself**, with `memcpy` straight into the carveout (aoc/aoc.c:613). GSA does not copy the body.
  - GSA only DMA-reads the 4 KiB header from an AP buffer. It then authenticates the body in place and locks it.
  - From the API comment (soc_gs/include/linux/gsa/gsa_aoc.h:24-41): the body "should be loaded into physically contiguous memory region with base address matching the AOC load address specified within AOC image header".
- **Header buffer:** any physically contiguous 4 KiB below **2^36** (GSA DMA mask is 36 bits, soc_gs/drivers/soc/google/gsa/gsa_core.c:823-830). It is allocated with `dma_alloc_coherent` on the GSA device and can be freed after the call.
- **Body address:** must equal the load address in the image header. For our image that is carveout + 0 = 0x94000000. RS: `AOC_BINARY_LOAD_ADDRESS == AOC_BINARY_DRAM_BASE` gives offset 0 (aoc/aoc.h:318-320). The exact header field is in `image_config.fw_start` (aoc/aoc_firmware.c:80-96).

### Is the carveout AP-accessible?
- **Before the GSA load: yes, in Android.** Linux maps it WC and memcpys 0x94000000+ (aoc/aoc.c:2614, 613). No unlock, protect or S2MPU call comes before this in aoc.c (RS, grep: none).
- **After the load:**
  - The **firmware body** `[0, image_size)` becomes inaccessible. From the API comment: "This buffer becomes inaccessible for duration of this call and remains inaccessible after if load operation is successful" (soc_gs/include/linux/gsa/gsa_aoc.h:31-33).
  - The **IPC region** at `image_size` onward stays AP-writable. Linux writes the parameter block there after the load (aoc/aoc.c:635) and later reads and writes rings and the control block there.
- `gsa_unload_aoc_fw_image()` (Trusty `HWMGR_CMD_UNLOAD_IMG` = 2) unlocks the body again (soc_gs/include/linux/gsa/gsa_aoc.h:48-57, gsa_core.c:133-164, 178-184). Linux calls it only on teardown, after `GSA_AOC_SHUTDOWN` (4) (aoc/aoc.c:1579-1600).
- The DTS has `no-map` (dts:17659). This only keeps Linux out of its linear map; Linux still ioremaps it.
- **Our on-device hang when reading 0x94000000 is not explained by the Linux source** (guess). Candidates:
  - (a) Something before us (ABL, or a warm reboot from Android) left an AoC image GSA-loaded and locked. Linux has `aoc_take_offline` → SHUTDOWN + UNLOAD for that case (aoc/aoc.c:1542-1600).
  - (b) Our XNU mapping of a range that is not in its physmap, or with the wrong attributes. Linux uses Normal-NC (WC).
  - (c) The boot died for an unrelated reason.
- The safe way to decide is to ask GSA over Trusty (`GSA_AOC_GET_STATE` = 0) **before** touching the carveout again.

---

## 2. GSA mailbox

- **Node** `gsa-ns`, compatible `google,gs101-gsa-v1`. Registers at **0x17c90000** size 0x1000. Interrupt SPI 0x16b, level high. Phandle 0x62 (dts:15111-15126).
  - Its S2MPU is `s2mpu_gsa@17c60000`, marked `off-at-boot` (dts:6552-6559).
- **Registers** (soc_gs/drivers/soc/google/gsa/gsa_mbox.c:22-57):

  | Offset | Register | Use |
  |---|---|---|
  | 0x20 | INTGR0 | |
  | 0x24 | INTCR0 | AP clears the response IRQ |
  | 0x28 | INTMR0 | AP masks the response IRQ (Linux writes 0xFFFF at init, gsa_mbox.c:235-236) |
  | 0x2C | INTSR0 | |
  | 0x30 | INTMSR0 | bit 0 = response |
  | 0x40 | INTGR1 | AP raises the request IRQ |
  | 0x80 + 4n | SR0..SR15 | 16 shared registers |

- **Request** (gsa_mbox.c:287-301):
  1. Write SR0 = cmd, SR1 = argc, SR2.. = args (argc + 2 ≤ 16).
  2. Write INTCR0 = 1 and unmask bit 0 in INTMR0.
  3. Write INTGR1 = 1.
- **Response** (gsa_mbox.c:303-325, check at 362-401):
  1. Wait for INTMSR0 bit 0. Linux uses the IRQ; polling INTSR0 bit 0 should also work (guess).
  2. Read SR0 = cmd | 0x80000000, SR1 = err, SR2 = argc, SR3.. = results.
  3. Clear and mask again (gsa_mbox.c:329-332).
- **Error codes:** 0 OK, 1 INVALID_ARGS, 2 AUTH_FAILED, 3 BUSY, 4 ALREADY_RUNNING, 5 OUT_OF_RESOURCES, 6 BAD_HANDLE, 128+ firmware errors (gsa_mbox.c:345-360).
- **Commands used for AoC** (gsa_mbox.h:14-74):
  - `GSA_MB_CMD_LOAD_AOC_FW_IMG` = **90**, args `{hdr_da_lo, hdr_da_hi, body_pa_lo, body_pa_hi}` (gsa_mbox.h:90-96, gsa_core.c:82-95). This is the **only AoC command on the plain mailbox** in this driver.
  - 91 `GSA_MB_CMD_AOC_CMD` and 92 `UNLOAD_AOC_FW_IMG` are defined but **not used**. The driver sends AoC state and unload commands over Trusty instead (gsa_core.c:178-193).
  - With `CONFIG_GSA_PKVM` only, every data-transfer command (90 is one, gsa_mbox.c:435-462) is wrapped in `WAKELOCK_ACQUIRE` (150) / `WAKELOCK_RELEASE` (151) plus a runtime resume of the GSA S2MPU (gsa_mbox.c:464-559).
    - Whether gs201 builds with `GSA_PKVM` is not in the clone (no defconfig). The bootargs load `pkvm_s2mpu` (dts:6575), so it probably does (guess).
    - Sending 150 before and 151 after is cheap and probably harmless without pKVM (guess).
- **Commands over Trusty IPC**, port **`com.android.trusty.gsa.hwmgr.aoc`** (hwmgr-ipc.h:10, channel set up at gsa_core.c:851):

  | Request | Meaning | Reply |
  |---|---|---|
  | `{cmd=1 STATE_CMD, arg}` | arg ∈ {0 GET_STATE, 1 START, 4 SHUTDOWN, 5 RELEASE_RESET, 6 RESET} | `{cmd\|0x80000000, err, state}`, 12 bytes. State: 0 INACTIVE, 1 LOADED, 2 RUNNING. |
  | `{cmd=2 UNLOAD_IMG}` | unload the image | `{cmd\|0x80000000, err}` |
  | `{cmd=3 GET_IMG_CONFIG}` | defined, unused | |

  Sources: hwmgr-ipc.h:14-37, gsa_core.c:97-164, gsa_aoc.h:65-86. Timeouts used by Linux: connect 5 s, reply 10 s (gsa_tz.c:13-15).
  - aoc.c's own comment says `SHUTDOWN` must be 4 (aoc/aoc.c:1580-1583). The header agrees (gsa_aoc.h:83).

---

## 3. Minimal Trusty client

### ABI
- **Legacy Trusty SMC ABI** for calls. DTS `/trusty` has compatible `android,trusty-smc-v1` (dts:14552-14553) with children `virtio` `android,trusty-virtio-v1` and `irq` `android,trusty-irq-v1` (ipi-range 8..15) (dts:14612-14619). There is no `arm,ffa` node in the DTS (grep).
- **Memory sharing is FF-A** if Trusty negotiates API version 5 (`TRUSTY_API_VERSION_MEM_OBJ`). Linux asks for 5 (trusty/include/linux/trusty/smcall.h:137-143, trusty/drivers/trusty/trusty.c:773-793). With version 5 it uses `FFA_MEM_SHARE` (trusty/drivers/trusty/trusty.c:352-470, 605-709).
- **Below version 5, there is no FF-A.** The share "id" is just `PA | (MAIR attr << 48)` and no SMC is made (trusty/drivers/trusty/trusty.c:352-355, trusty/drivers/trusty/trusty-mem.c:73-138).
  - Whether gs201 Trusty still accepts version 4 or lower is a guess. The protocol allows a lower request (smcall.h:121-135).
  - Asking for 4 first is the cheapest experiment, because it removes all FF-A code.
- Under Android the FF-A calls pass through pKVM's FF-A proxy (comment at trusty/drivers/trusty/trusty.c:655-662). Without pKVM they go straight to EL3.
  - That EL3 supports FF-A memory ABI is implied, because pKVM forwards to it (guess).
  - Our NS endpoint id comes from `FFA_ID_GET`, probably 0 without a hypervisor (guess). The Trusty endpoint id is hardcoded 0x8000 (trusty.c:652-653).

### SMC function IDs
All are 32-bit SMCs: x0 = id, x1..x3 = args, return in x0. FF-A calls use x0..x7. Sources: trusty/include/linux/trusty/smcall.h, trusty/include/linux/trusty/arm_ffa.h. Values are computed from `SMC_NR()`, smcall.h:20-29.

| Name | ID | Kind | Needed |
|---|---|---|---|
| SMC_FC_GET_VERSION_STR | 0xBC00000A | fast | optional (trusty.c:725-754) |
| SMC_FC_API_VERSION | 0xBC00000B | fast | yes, first call (trusty.c:773-793) |
| SMC_SC_RESTART_LAST | 0x3C000000 | std | yes, on SM_ERR_INTERRUPTED / CPU_IDLE (trusty.c:272-278) |
| SMC_SC_LOCKED_NOP | 0x3C000001 | std | no |
| SMC_SC_RESTART_FIQ | 0x3C000002 | std | yes, on SM_ERR_FIQ_INTERRUPTED (trusty.c:127-128) |
| SMC_SC_NOP | 0x3C000003 | std | yes, gives Trusty CPU time (trusty.c:936-956) |
| SMC_SC_SCHED_SHARE_REGISTER | 0x3C000004 | std | no, optional (trusty.c:1171-1174) |
| SMC_FC_GET_NEXT_IRQ | 0xBC000003 | fast | only if forwarding IRQs (trusty-irq.c:445-450) |
| SMC_SC_VIRTIO_GET_DESCR | 0x32000014 | std | yes (trusty-virtio.c:161-176) |
| SMC_SC_VIRTIO_START | 0x32000015 | std | yes (trusty-virtio.c:194-209) |
| SMC_SC_VIRTIO_STOP | 0x32000016 | std | teardown |
| SMC_SC_VDEV_RESET | 0x32000017 | std | teardown |
| SMC_SC_VDEV_KICK_VQ | 0x32000018 | std | yes, args (vdev notifyid, vq notifyid) (trusty-virtio.c:109-124) |
| SMC_NC_VDEV_KICK_VQ | 0x32000019 | passed as SMC_SC_NOP arg0 when api ≥ 3 | alternative to the above (trusty-virtio.c:144-159, 490-491) |
| FFA_VERSION | 0x84000063 | fast | only if api = 5 (trusty.c:616) |
| FFA_FEATURES | 0x84000064 | fast | only if api = 5 (trusty.c:627) |
| FFA_ID_GET | 0x84000069 | fast | only if api = 5 (trusty.c:643) |
| FFA_RXTX_MAP (64-bit) | 0xC4000066 | fast | only if api = 5; maps 1 page TX + 1 page RX (trusty.c:685-686, arm_ffa.h:408-410) |
| FFA_MEM_SHARE | 0x84000073 | fast | per shared buffer if api = 5 (trusty.c:403-408) |
| FFA_MEM_FRAG_TX / _RX | 0x8400007B / 0x8400007A | fast | only if a descriptor exceeds one page; not for single-page buffers |
| FFA_MEM_RECLAIM | 0x84000077 | fast | teardown (trusty.c:531) |
| FFA_SUCCESS / FFA_ERROR (return codes) | 0x84000061 / 0x84000060 | | |

Return codes are in trusty/include/linux/trusty/sm_err.h:12-26:

| Code | Value |
|---|---|
| BUSY | -5 |
| INTERRUPTED | -3 |
| PANIC | -11 |
| FIQ_INTERRUPTED | -12 |
| CPU_IDLE | -13 |
| NOP_INTERRUPTED | -14 |
| NOP_DONE | -15 |

Linux masks DAIF around every std call (trusty.c:140-150, 176, 204).

### Minimal sequence: open one port, one request, one reply (all RS unless marked)
1. `SMC_FC_API_VERSION(5 or 4)` (trusty.c:777).
2. If 5: `FFA_VERSION`, `FFA_FEATURES(MEM_SHARE)`, `FFA_ID_GET`, then `FFA_RXTX_MAP(tx_pa, rx_pa, 1)` (trusty.c:605-694).
3. Allocate one page for the descriptor and share it (`FFA_MEM_SHARE` → 64-bit handle, or the PA-based id). Call `SMC_SC_VIRTIO_GET_DESCR(id_lo, id_hi, 4096)`; it returns the descriptor size (trusty-virtio.c:612-644).
4. Parse the remoteproc-style `resource_table`: `RSC_VDEV` entries, each with `fw_rsc_vdev`, `fw_rsc_vdev_vring[]` and a config area (trusty-virtio.c:513-592).
   - The TIPC vdev has 2 vrings, **rx = 0, tx = 1** (trusty-ipc.c:2143-2182).
   - Its config is `{msg_buf_max_size, msg_buf_alignment, dev_name}` (trusty-ipc.c:55-59, 2163-2169).
5. For each vring: allocate a zeroed, page-aligned `vring_size(num, align)` and share it. Store the share id in `vr_descr->da` (low 32 bits) and `vr_descr->pa` (high 32 bits) (trusty-virtio.c:346-373).
6. Fill the rx vring with buffers, `msg_buf_max_size` each (default one page). **Each buffer is shared on its own.**
   - **The vring descriptor `addr` holds the share id (`buf_id`), not a PA** (trusty-ipc.c:224-254, 2188-2203, trusty-virtio.c:707-716).
7. Set virtio status DRIVER_OK in the vdev descriptor, inside the shared page (trusty-virtio.c:269-281). Then call `SMC_SC_VIRTIO_START(id_lo, id_hi, descr_sz)` (trusty-virtio.c:664-669).
8. Wait for the control message `GO_ONLINE` on rx (trusty-ipc.c:1945-1966). Polling: after each SMC returns, check the used rings; Linux does exactly this from the call notifier (trusty-virtio.c:95-107). Call `SMC_SC_NOP` in a loop until something arrives (guess that pure polling is enough; Trusty can also signal through IPIs 8-15).
9. Send `CONN_REQ` on tx. Header and body:
   - `tipc_msg_hdr{src=local addr ≥1024, dst=53, reserved=0, shm_cnt=0, len, flags=0}`
   - `tipc_ctrl_msg{type=3, body_len=256}` followed by `name[256] = "com.android.trusty.gsa.hwmgr.aoc"`
   - Sources: trusty-ipc.c:38-47, 67-102, 809-850.
   - Then kick with `SMC_SC_VDEV_KICK_VQ(vdev_notifyid, txvq_notifyid)`.
10. Receive `CONN_RSP{target, status=0, remote, max_msg_size, max_msg_cnt}` (trusty-ipc.c:96-102, 1840-1877).
11. Send the data message `hdr{src=local, dst=remote, len=8}` plus the 8-byte `{1, 1}` (STATE_CMD, START). Kick. Receive 12 bytes `{0x80000001, err, state}` (gsa_core.c:97-131).
12. Return each used rx buffer to the rx ring and kick (trusty-ipc.c:2085-2113).

### Pieces and size estimate (guess, C in our kernel)

| Piece | Linux reference | Est. LOC |
|---|---|---|
| SMC wrappers, std-call loop (BUSY / INTERRUPTED / FIQ / CPU_IDLE / NOP) | trusty/drivers/trusty/trusty.c:72-290, 903-961 | 120-150 |
| Memory share: PA-encoding path (api ≤ 4) | trusty-mem.c:73-138 | 30 |
| Memory share: FF-A path (api 5, single page, no fragments), RXTX_MAP, reclaim | trusty.c:302-479, 503-555, 605-709; arm_ffa.h structs | 200-250 |
| Virtio: descriptor fetch/parse, two split virtqueues (desc/avail/used), status, start, kick | trusty-virtio.c, plus Linux virtio_ring | 300-400 |
| TIPC: control messages (GO_ONLINE, CONN_REQ/RSP, DISC), one channel, send/recv | trusty-ipc.c:67-110, 809-860, 1840-2113 | 200-250 |
| hwmgr client (STATE_CMD, UNLOAD) | soc_gs/.../gsa/gsa_core.c:97-164, gsa_tz.c | 50 |
| **Total** | | **~700 (api 4) to ~1000 (api 5)** |

Not needed for one synchronous exchange: trusty-irq forwarding, sched-share, per-CPU NOP threads, trusty-log (guess; Linux treats sched-share as optional, trusty.c:1171-1174).

---

## 4. Preconditions, and which need secure access

| Item | What Linux does | Secure? |
|---|---|---|
| AoC power | `aoc_req` 0x181d0000 ← 1 (aoc/aoc.c:557). Ack bit at +0x40 (aoc/aoc_v1.c:99), polled only in the restart/offline paths (aoc/aoc.c:1568-1576). | NS. Linux ioremaps and writes it directly (aoc/aoc.c:2617-2629). |
| `pd-aoc` @0x18061880 | `status = "disabled"` (dts:5350-5358). Not referenced by the AoC driver. | `need_smc` = secure (it SErrored for us). **Not needed.** |
| Clocks / ACPM | No clock or ACPM call in the boot path. ACPM is only the reset-done callback (aoc/aoc_v1.c:58-68, 211-222). AoC is always-on and manages itself (guess). | none needed |
| AoC sysmmu (ASOC @0x1a090000, dts:6282-6290) | Not programmed by the AP when `gsa-enabled` (aoc/aoc.c:621-633). | n/a |
| SSMT_AOC | gs201: no-op (aoc/aoc_v1.c:316-344) | n/a |
| GSA S2MPU (0x17c60000, off-at-boot) | Under pKVM the hypervisor configures it, plus wakelock (gsa_mbox.c:468-517). The pkvm driver says "Most S2MPUs are in an allow-all state at boot" (soc_gs/drivers/soc/google/pkvm-s2mpu/common/pkvm_s2mpu.c:359-369). | Without pKVM: probably allow-all, so GSA can DMA our header (guess). If not, LOAD fails with an error code; it should not hang. |
| Carveout DRAM | Linux needs nothing before the memcpy. | Unknown why our read hung (see section 1). |
| `chipid` values (rev, type, product id) for the parameter block | `gs_chipid_get_*()` (aoc/aoc.c:489-491) | Chipid block, NS (guess). The AoC firmware's tolerance for wrong values is unknown (guess). |

---

## 5. After the start (brief)

- **Online detection:**
  - AoC rings one of the `aoc2ap` channels: mailbox 0x18300000, IRQ SPI 0x4b, 16 channels (dts:3032-3041). Also `aoc_f1_ap` 0x18320000 / SPI 0x4c (dts:7251-7260) and `aoc_p6_ap` 0x18340000 (dts:6616-6621). That is 48 channels in all (`mbox-channels = 0x30`, dts:12941).
  - The AP reads `aoc_control->magic` at carveout + `image_size` (aoc/aoc.c:201-204, 336-347).
  - The `AOC_MAGIC` value is in the missing `aoc_ipc`. Earlier notes give 0xA0C00A0C (cda4de77).
  - The AP then de-asserts `aoc_req` (aoc/aoc.c:1335) and enumerates the services by name (aoc/aoc.c:1333-1394).
  - Linux treats no answer within 5 s as a failure (aoc/aoc.c:658-661, 1305-1320).
- **Mailbox registers** (aoc/mailbox-wc.c:23-34, 91-175):
  - RX: read INTSR1, clear with INTCR1 (bit i = channel i), shared regs at 0x80+.
  - TX to AoC: INTGR0 bit i.
  - `aoc_service_write` writes the ring in the carveout, then signals channel i (aoc/aoc_service_core.c:104-203, 560-563).
- **Playback** (aoc/alsa/aoc_alsa_hw.c):
  1. `CMD_AUDIO_OUTPUT_SOURCE` (on, source) on service `audio_output_control` (1256-1315).
  2. `CMD_AUDIO_OUTPUT_BIND2` (bind=1, src endpoint → dst sink) (1322-1340).
  3. PCM goes into the `audio_playbackN` ring (service names aoc/alsa/aoc_alsa_drv.c:35-71).
- **Capture:** `CMD_AUDIO_INPUT_AP_INPUT_START` / `MIC_RECORD_AP_START_DATA` on `audio_input_control` (aoc/alsa/aoc_alsa_hw.c:359-446, 1505-1530). Data arrives on `audio_capture0`.
- The command structs and IDs are in `aoc/aoc-interface-gs201.h`. The ring and service layout needs `aoc_ipc` (**not in the clone, so fetch it before coding**).

---

## 6. CS35L41 amplifiers

- **The AP configures them over SPI.**
  - `cs35l41` is an AP-side ASoC codec driver with an SPI front end (amplifiers/cs35l41/cs35l41-spi.c:112-123).
  - Both amps sit on `spi@10960000`, reg 0 (left) and 1 (right, `cirrus,right-channel-amp`) (dts:5954, dts:5964-6032).
  - AoC only supplies the TDM audio and clocks (from earlier notes; guess for the clock master).
- We need our own Exynos USI-SPI driver plus the amp init: OTP unpack (cs35l41.c:1856ff), errata patches (cs35l41.c:3643-3735), boost config (cs35l41.c:2917-3050), ASP/TDM setup.
- **Risky parts:**
  - **Boost converter.**
    - The DTS gives inductor 1000 nH (`0x3e8`), cap 30 µF (`0x1e`), peak current 3500 mA (`0xdac`) (dts:5969, 5973, 5982).
    - These pick the K1/K2/slope tables and `BST_LBST_VAL`; the valid peak range is 1600-4500 mA (cs35l41.c:2917-3005).
    - A wrong inductor value or peak current can overstress the boost stage or the inductor. Copy the DTS values exactly and never "tune" them.
  - **Speaker protection.** It is unclear whether excursion and thermal protection runs in AoC or in Cirrus DSP firmware (guess). Without it, keep the volume low and the tests short.
  - Leave `hibernate-enable` and the noise-gate settings as in the DTS. Reset GPIOs: gpp17-1 (left), gpp25-2 (right), from earlier notes.

---

## 7. Assessment

### Blockers
1. **Trusty client (hard requirement).** `GSA_AOC_START` exists only on the Trusty port. The mailbox command 91 is defined but the driver never uses it, and its argument format is unknown (soc_gs/.../gsa/gsa_mbox.h:51). Trying it blindly is a guess. It is probably reversible: GSA should reject unknown arguments.
2. **FF-A or not.** If Trusty insists on API 5, we need FF-A memory sharing straight to EL3, without pKVM. That path is untested and adds about 300 LOC.
3. **Carveout access hang.** Must be understood before writing the firmware. Plan: Trusty `GET_STATE` first. If the state is LOADED or RUNNING, send SHUTDOWN + UNLOAD (Linux teardown order, aoc/aoc.c:1579-1600). Then map the carveout Normal-NC like Linux does and test one write/read at a high offset away from the firmware, inside the IPC/heap area.
4. **`aoc_ipc` source missing.** It holds the control block, service table and rings. It is needed for anything after "online".
5. **Firmware blob.** `aoc.bin` must come from the phone's own vendor partition, read-only. It must never go into git. Use **exactly the installed build**: the auth header carries `rollback_info` (aoc/aoc_firmware.c:31). Loading a newer image might raise an anti-rollback counter and then break the installed Android's AoC (guess, but cheap to avoid).
6. **Exynos SPI and CS35L41 driver** for the speaker. No AoC IPC replaces this.

### Brick risk
- **Low.** Everything is runtime: MMIO, the mailbox, SMCs and a DRAM carveout. A reboot reverts it all. No partition writes are involved.
- Worst realistic cases:
  - SError or watchdog reset (seen already).
  - Trusty panic (`SM_ERR_PANIC`), needs a reboot.
  - GSA refuses the load.
  - A possible anti-rollback bump if a mismatched `aoc.bin` is used. It is persistent but does not brick (guess).
- **Never send:** GSA KDN (70-75), SJTAG (100-106), `LOAD_APP_PKG` (180), GSC (60-65) and TPU/DSP commands. Restrict our GSA code to 90, 150 and 151.
- **Hardware damage risk:** CS35L41 boost misconfiguration and unprotected speaker drive. See section 6.

### Effort (guess, one person, with on-device iteration)

| Piece | LOC | Time |
|---|---|---|
| GSA mailbox (polled) | ~80 | 0.5 d |
| Trusty SMC core plus std-call loop | ~150 | 1-2 d |
| Memory share, api ≤ 4 path | ~30 | 0.5 d |
| Memory share, FF-A path (if needed) | ~250 | 2-3 d |
| Trusty virtio plus vrings | ~350 | 3-5 d |
| TIPC plus hwmgr client | ~300 | 2 d |
| AoC loader: parse `aoc.bin`, memcpy, header DMA buffer, parameter block, START, wait for magic | ~250 | 2-3 d |
| AoC IPC services and rings (after fetching `aoc_ipc`) | 600-1000 | 1-2 wk |
| Audio playback/capture commands | ~300 | ~1 wk |
| Exynos USI-SPI plus CS35L41 init | ~800 | 1-2 wk |
| **Up to "AoC reports online"** | ~1.2-1.5 k | **~2 wk** |
| **Up to sound from the speaker** | | **~5-8 wk** |

### Suggested first on-device step (read-only towards AoC)
Bring up the Trusty client only, as far as **`GSA_AOC_GET_STATE` (0)**. This involves no carveout and no AoC registers. It proves the whole SMC, virtio and TIPC chain and tells us whether something already left AoC loaded.

## On-device results, 2026-12-16 (xnu patch 0483, boot-arg sweettrusty)
- Trusty answers our kernel. Version string: "Project: cloudripper, Build: 16121595, Built: 17:33:44 Aug 19 2026".
- SMC_FC_API_VERSION(4) returns 5, so there is no physical-address sharing and FF-A is required.
  - FF-A 1.0 works directly against EL3/Trusty, with no pKVM in between: FFA_FEATURES(MEM_SHARE), ID_GET (our id 0),
    RXTX_MAP and MEM_SHARE all succeed. Handles count down from 0xffffffc0.
- The resource table has one vdev: trusty-ipc (id 13, notifyid 0).
  - Two vrings: vring 0 = host rx, notifyid 1; vring 1 = host tx, notifyid 2. Each has num 32 and align 4096, so it needs 4358
    bytes, which is 2 FF-A pages.
  - Config: msg_buf_max_size 4096, dev_name dev0.
- Pitfalls found in the runs:
  - The vdev status must be exactly 7 (ACK|DRIVER|DRIVER_OK; trusty/lk/trusty lib/trusty/tipc_virtio_dev.c:1152).
    `virtio_start` ignores a failed probe, so the only symptom was -7 on every kick.
  - SMC_SC_VDEV_KICK_VQ is not the path at API version 5. Kick with SMC_SC_NOP(SMC_NC_VDEV_KICK_VQ, vdev, vring).
- **Run tr6:** GO_ONLINE, then CONN_RSP (remote 1000, max_msg_size 4096, max_msg_cnt 1). hwmgr.aoc answered
  GET_STATE with err 0 and **state 0 (inactive)**: the ABL leaves the AoC unloaded.

## AoC load attempts, 2026-12-16 (runs tr8-tr15, sweettrusty=4/5)
- **Carveout.** Late in boot the AP can read the carveout through a device mapping, and the write-combine copy works (tr8, tr11).
  - Mapping all 48 MiB at once panics in kmem_alloc (tr9).
  - ml_io_map mappings are permanent, and ml_io_unmap of one panics (tr10).
  - Fix: 1 MiB IOMemoryDescriptor windows.
- **Chip id** (0x10000000 +0 / +0x10): 09855000 / 00100000, so product 0x9855000 (GS201), revision 0x10, type 0x1.
- **aoc.bin** from vendor.img CP3A.261005.002.A1 (vendor build 16269273):
  - auth header gen 1, rollback 0, length 0x1456240
  - fw_start 0x94000000, fw_size 0x1600000
  - superbin magic aabbccdd, ipc_offset 0x1600000
- **GSA command 90 is refused at once:** SR0 0x8000005a, err 1 INVALID_ARGS, within the first 10 ms poll.
  - This happened with a header page at PA 0x885xxxxxx (tr11, tr13, tr14) and with a copy at 0x96000000 below 4 GiB (tr15).
  - A non-cached readback confirmed the header is in DRAM.
  - A page below 4 GiB cannot be allocated, not even early (kr 3).
- **Open.** The phone reports bootloader cloudripper-17.0-16334835 and baseband g5300q-260818-260904-B-16264617. That is newer than
  the factory zip this aoc.bin comes from (bootloader 15902555).
  - Suspected, unverified: GSA (part of the bootloader image) rejects this aoc.bin.
  - Next: an aoc.bin from the build matching bootloader 16334835. Web hint, unverified: Android 17 QPR3 Beta 1 DP11.260918.006.
    Alternatively, read the phone's own vendor partition.

## Firmware from the phone's own vendor partition, 2026-12-16 (runs tr16-tr17, patch 0484, sweetaocsrc=2)
- Patch 0484 reads `/firmware/aoc.bin` read-only straight out of `super`: liblp metadata, then ext4.
  - Host check: through a synthetic super image it returns the factory vendor.img file byte-identical to `debugfs dump`.
- Fastboot: `current-slot:b`, version-bootloader cloudripper-17.0-16334835.
- **LP metadata, identical in slots 0, 1 and 2** (12 partitions):
  - Every `_a` partition has data: system_a 1055 MiB, vendor_a 790 MiB, product_a 4158 MiB, and so on.
  - Of the `_b` partitions only system_b has data (137 MiB, the usual system_other).
  - vendor_b, product_b, system_ext_b, system_dlkm_b and vendor_dlkm_b have **0 extents**.
- **vendor_a:/firmware/aoc.bin** (21328448 bytes, header +0 d5343057 fea461f8 ...) is the same build as the overlay file used in tr11-tr15 (CP3A.261005.002.A1).
- **Conclusion (measured layout, unverified cause):**
  - The Android on this phone (CP3A) lives entirely in slot a.
  - The active slot b only has bootloader-side images; by version, these come from an earlier beta.
  - No aoc.bin matching slot b's GSA exists on the phone.
  - Next, needs the user: either boot from slot a (its bootloader should match vendor_a, unverified), or get the aoc.bin of the slot-b build.

## Slot a and GSA argument tests, 2026-12-16 (runs tr18-tr22, patch 0485)
- **Slot a.** The user switched to slot a and restored its factory boot images.
  - Slot a runs bootloader cloudripper-17.0-15902555, Trusty 15729144 and baseband g5300q-260604-260807-B-16036236, all matching CP3A.
  - The Trusty client works there unchanged.
  - Command 90 with the matching `vendor_a` aoc.bin still answers **err 1** at once (tr18). The build mismatch was not the cause.
- **Wakelock.** WAKELOCK_ACQUIRE 150 and WAKELOCK_RELEASE 151 answer err 0. Command 90 between them still answers err 1 (tr19).
- **Header address.** Command 90 answered err 1 for every address tried:
  - a buffer in the kernel image at 0x88249e000 (tr20; XNU only manages the 0x880000000 bank)
  - the allocated page at 0x885/0x886xxxxxx
  - the carveout copy at 0x96000000
  - a low-bank page at 0xc1000000, in a reserved-memory gap (tr21; a guess that the page is free)
- **AoC power ack.** The AoC power-up ack at aoc_req+0x40 reads 0x1 at once (tr22). Command 90 is refused anyway.
- **Unchanged.** Every reply comes within the first 10 ms poll, so GSA rejects before it could have read and authenticated 21 MB.
- **Open hypotheses (unverified):**
  - The GSA S2MPU (`s2mpu_gsa@17c60000`, off-at-boot) is not configured. Linux pKVM programs it; we do not.
  - GSA refuses requests that do not come from a pKVM host.
  - A precondition that is not visible in the GPL sources.
- **Possible diagnostic:** GSA_MB_CMD_DBG_GET_BOOT_CRUMBS (5). It is not on the user's allowed command list.

## AoC running, 2026-12-16 (runs tr23-tr26, patch 0486)
- **tr23.** DBG_GET_BOOT_CRUMBS (5) with no arguments answers err 1. Not used further.
- **tr24.** TEST_ECHO (34) answers err 1 for argc 1 and for argc 4.
- **tr25 (cause found).** A read-only dump of the GSA S2MPU at `s2mpu_gsa@17c60000` showed:
  - Before command 90: ctrl0 0x1 (enabled), version 0x11000002 (v1), no fault.
  - After command 90: fault status 0x1, **vid0 pa 0xc1000000** (the header page), info 0x470004.
  - So the S2MPU stops GSA from reading the header, and GSA answers INVALID_ARGS.
  - On Android, pKVM opens host memory in this S2MPU (soc/gs pkvm-s2mpu/common/hyp/s2mpu.c, io-mpt-s2mpu.c); here nobody does.
- **tr26 (fix).** The L1 attributes of gigabytes 2, 3, 34 and 35 read 0 (closed) for all 8 VIDs.
  - With boot-arg `sweetgsas2=1`, while GSA holds its wakelock:
    - set L1ENTRY_ATTR(vid, 3) = 0x6 (1G RW) for VIDs 0-7, then ALL_INVALIDATION plus the sysmmu_sync at 0x17c70000;
    - send command 90 with the header at 0xc1000000;
    - restore the attributes.
  - **Command 90 answered err 0** (after 30 ms), with no S2MPU fault.
  - The parameter block was written. **GSA_AOC_START over Trusty answered state 2 (RUNNING).**
- The body at 0x94000000 sits in gigabyte 2, which stays closed. GSA seems to reach it without the S2MPU, or the body path is
  not filtered (unverified).
- **Next:** check that the AoC firmware has booted (its control block or mailboxes), then the AoC IPC channels for audio, then the
  CS35L41 amplifiers.

## Patch 0487: service list (run tr27, cycle-20261216T083527Z)

The AoC reports firmware `AOC sha: 003f22c5...`, status 0, 82 services of 92 bytes at control block + 0xc0. Index 9 is
`audio_output_control`, 11 `audio_input_control`, 24-30 `audio_playback0`-`6`, 57-60 `audio_capture0`-`3` (full list in the run
log). These are the services the Linux ALSA driver (kernel/google-modules/aoc alsa/) uses for speaker playback and mic capture.

## Patch 0488: first AoC IPC exchange (run tr28, cycle-20261216T084423Z)

`audio_output_control` (svc 9) is a queue: flags 0x800000 (irq 16 = mbox 0x18320000 bit 0), up and down 64 slots of 64 bytes
at ipc + 0xbb000 / 0xba000. CMD_AUDIO_OUTPUT_GET_DSP_STATE (id 233) sent with a doorbell got its reply after 1 ms: 9 bytes
`00 00 09 00 e9 00 00 00 00` (id echoed, reply 0, mode 0 = AUDIO_OUTPUT_MODE_IDLE). Indices afterwards tx 1 rx 1 in both
directions. `audio_playback0` (svc 24) is a pull ring (flags 0xa10000: ring, not push, irq 20), down region 15360 bytes at
ipc + 0xe8000, so PCM written there needs no doorbell (aoc_service_core.c:194-195).

## Patch 0489: speaker path on the AoC (run tr29, cycle-20261216T090959Z)

EP_SETUP (ep0, s16 stereo 48 kHz), EP_SETUP2 (buffer 15360, period 3840), BIND2 ep0 -> SINK_SPEAKER, SOURCE on, SOURCE off and
unbind were all answered within 1 ms with reply 0 (the AoC echoes the command). With the source on, the AoC pulled PCM from the
audio_playback0 ring at a steady rate: about 107 000 bytes per 500 ms log step, 657 216 bytes during the feed loop (the loop's
IODelay timing runs long, so this is consistent with 192 000 B/s = 48 kHz s16 stereo). The ring ended drained (tx = rx = 672 576).
The amplifiers were not set up, so there was no sound; the AoC side of playback works.

## Patch 0490: CS35L41 identification over SPI (run tr30, cycle-20261216T091816Z)

State left by the bootloader: USI7 mode 0 (not configured), clock mux 0x10 (bit 4 set, not OSCCLK), divider 0, gpp14/gpp17/gpp22
unconfigured (CON 0), gpp25 CON 0x22 DAT 0x3. After the bring-up in sweet_amp.c both amps answered on the first read:
IRQ1_STATUS4 0x3 (OTP_BOOT_DONE), IRQ1_STATUS3 0x20000000 (OTP_BOOT_ERR clear), DEVID 0x35a40 (CS35L41), REVID 0xb2 (rev B2,
so the B2 errata table applies). The AoC playback test in the same run behaved as in tr29.

## Patch 0491: first sound from the speakers (run tr31, cycle-20261216T093450Z)

Both amps set up without SPI errors (98 OTP fields unpacked, SP_FORMAT 0x20180000, RX slot 0 left / 1 right, PLL 0x510, digital
volume -20 dB). Powered up after the AoC source was on: IRQ1_STATUS1 0x01400000 (PUP_DONE, no AMP_SHORT / TEMP / BST errors),
IRQ1_STATUS3 0x2000002f (bit 1 = PLL lock, the bit Linux unmasks as CS35L41_INT3_UNMASK_PLL_LOCK), PWR_CTRL2 0x3321, not muted;
power-down reached PDN_DONE at once. The user heard sound from the phone for the 3 s of playback, but as noise ("eher ein
Rauschen"), not as a 1 kHz tone. Patch 0492 plays silence / sine / square / louder sine segments to find out why.

## Patch 0492: segment test (run tr32, cycle-20261216T094451Z)

The AoC pulled 2 320 128 bytes in 11 996 ms (193 400 B/s, 48 kHz s16 stereo). Heard by the user: segment 2 (1 kHz sine, amp
-20 dB) noise; segment 3 (250 Hz square) louder; segment 4 (sine, amp 0 dB) a short high tone, then nothing. After power-down
both amps showed IRQ1_STATUS1 0x01400200 and IRQ1_STATUS3 0x2000803f: bit 9 of STATUS1 and bit 15 of STATUS3 are new against
the start of playback; the Linux driver does not name either bit. The data path is right (the tone is audible at 0 dB); the
playback stops on its own at higher level. Patch 0493 tests the VMON/IMON feedback path Android enables.

## Patch 0493: feedback test (run tr33, cycle-20261216T095305Z)

Both 3 s passes (amp 0 dB, VMON/IMON feedback off, then on) played the full 3 s, heard as noise, not as a tone. IRQ1_STATUS1 bit 9
is already set at the start of playback, so it is not a shutdown marker. Together with tr32 (silence silent, square louder) the
output follows the signal but is garbled: a frame format mismatch is the next suspect (patch 0494).

## Patch 0494: ASP format variants (run tr34)

dsp_a NB_NF, dsp_a SCLK inverted, dsp_a LRCLK inverted and i2s NB_NF were audibly different but all noise, none a tone. A wrong
per-sample format keeps a periodic input periodic (a distorted tone or buzz), so the time structure is broken before the amps:
next suspect is the ring feeding (patch 0495).

## Patch 0495: static ring (run tr35)

Static sine ring, static square ring and the write-while-playing sine all sounded like stuttering noise; only at the very end of
the third segment, after the feeder stopped, a short clean high tone was heard and then silence. The static segments advanced
tx/wp to keep the ring full as well, so the common factor is a ring kept full to the last byte (wp == rp). Patch 0496 keeps it at
most half full.

## Patch 0496: ring at most half full (run tr36, rerun tr36b recorded)

Still heard as stutter. The AoC kept pulling 192 000 B/s with the ring at most half full. A recording with the laptop microphone
(tr36b, phone next to the laptop) holds 6 s of sound; the sine part (0-3 s) and the square part (3-6 s) have nearly the same
spectrum: lines 12.5 Hz apart (the 80 ms ring length), strongest near 950, 1012, 3388 and 5488 Hz, nothing at 1000 Hz or at the
250 Hz square's odd harmonics. So the speaker output does not follow the ring data. Patch 0497 sweeps silence / sine / square and
the amp RX slot.

## Patch 0497: silence / sine / square and RX slot sweep (run tr37, recorded)

The recording holds sound only in the first 6 s (amp RX slots 0/1): silence, sine and square sound alike, an exact 80.000 ms
loop (autocorrelation 0.97 at 80 ms and 160 ms) - the ring length - independent of the data written. RX slots 2-7 are silent.
The AoC audio DMA therefore reads a ring-sized buffer from another address. The AoC sees its carveout at 0x98000000 through its
IOMMU (sysmmu@1A090000), which Linux maps from the aoc.bin image table (aoc.c:1229-1283) and the port never set up. Patch 0498.

## Patch 0498: AoC IOMMU (run tr38)

The kernel panicked with "Unhandled implementation specific error" (SError) right after the service list, i.e. at the first
read-only dump of the AoC sysmmu registers, before any write. Patch 0499 prints the CMU_AOC gates of the sysmmu and reads its
registers one at a time.

## Patch 0499: AoC IOMMU probe (run tr39)

CMU_AOC sysmmu gates 0x200000 (clock on), Q-channels 0x3f0002. Sysmmu CTRL 0x24: MMU_ENABLE clear, so it passes the AoC's DMA
addresses (carveout at 0x98000000 in the AoC view) untranslated, which explains the ring-independent 80 ms loop. CFG 0, STATUS 0.
Reading +0xc (FLPT_BASE of the non-VM register set) raised the SError; patch 0500 skips it.

## Patch 0500: AoC IOMMU enabled (run tr40, recorded)

Sysmmu before: CTRL 0x24, VERSION 0x80200001, CAPA0 0x41085800, CAPA1 0xe051 (VM set, no block mode), CTRL_VM 0, CFG_VM 0x20000.
After enabling VID 0 with the firmware table: CTRL 0x25, CFG 0xf80, CTRL_VM 0x9, FLPT 0x8824be; no fault (+0x1000/+0x1004 0)
during or after playback. The recording is unchanged: 6 s of the 80.000 ms loop for silence, sine and square alike. After the
feeding loop ended the speaker went on for 3.7 s with a waveform of exact 1 ms period (harmonics 1-6 kHz). Patch 0501 tests a
static full ring.

## Patch 0501: static full sine ring (run tr41, recorded)

All 15360 bytes prefilled with 80 periods of the 1 kHz sine and never rewritten (only tx/wp advanced; AoC read 1 160 064 bytes).
The recording is again the 80.000 ms loop, no 1 kHz line, with other lines than in tr40 (4838-5888 Hz, 1862, 1950 Hz). After
the feeding stops a 1 ms periodic tail follows for about 4 s, its harmonics differ from tr40's. Patch 0502 dumps the untranslated
alias of the ring address.

## Patch 0502: alias dump (run tr42, recorded)

With the AoC IOMMU left as found (bypass in the non-secure view), the 15360 bytes at PA 0x98000000 + ipc + 0xe8000 were dumped
(kernel-like words, 27 % zero). Their spectrum (as s16 stereo, looped) does not match the recorded loop (log-spectrum correlation
0.07). Since gsa-enabled Linux never programs the AoC IOMMU itself (aoc.c:619-632; GSA handles it), the bypass reading of CTRL
may not be the whole picture. Patch 0503 pre-fills the ring place before the AoC starts.

## Patch 0503: ring place pre-filled before AoC start (run tr43, recorded; user heard "stutter, then beep, then off")

No 250 Hz square in the recording: about 5.5 s of the 80.000 ms loop (lines 912, 950, 1012, 2338, 2962, 3050 Hz), then about
3.5 s of the 1 ms periodic tail, then silence. The AoC does not play a boot-time copy of the ring place. Patch 0504 halves the
EP_SETUP2 buffer size.

## Patch 0504: EP_SETUP2 buffer 7680 / period 1920 (run tr44, recorded; user: "stutter/noise, then beep, then off")

The loop stays exactly 80.000 ms (ring length 15360 bytes), so it is not the endpoint buffer. Per-millisecond analysis of the
averaged loop shows the 1 kHz of the static sine in most blocks, but with jumping phase and amplitude. Patch 0505 cleans the ring
from the AP data cache after every write.

## Patch 0505: ring cleaned from the AP data cache (run tr45, recorded; user: "stutter, beep, off")

By physical address flush_dcache64 panicked (phystokv_range: illegal PA 0x956e8000, the carveout is outside the kernel's
physical map); by virtual address it ran. No change: about 5.5 s of the 80.000 ms loop (lines 800, 838, 912, 950, 1000, 2338 Hz),
then the 1 ms periodic tail, then silence. AP cache is not the cause. Next idea (not run yet): the AoC signal generator
(EP_SETUP mode ENTRYPOINT_MODE_SIGGEN + CMD_AUDIO_OUTPUT_CFG_SIGGEN 225) to split the ring read path from the TDM/amp path.

## Patches 0506-0508: AoC signal generator (runs tr46-tr48, recorded)

EP_SETUP with mode ENTRYPOINT_MODE_SIGGEN (5, aoc-interface-gs201.h:978-989) and CMD_AUDIO_OUTPUT_CFG_SIGGEN (225,
aoc-interface-gs201.h:1232-1237) are accepted (reply 0); wf_type order DC, Square, Triangular, Sawtooth from the firmware's own
strings "SigGen (DC)" .. "SigGen (Sawtooth)". The AoC does not read the ring in this mode (rx stays 0). Six settings (square /
triangle / sawtooth, periods 48-480, amplitudes 0x1000-0x40000000) gave no sound at all. tr46 and tr47 were recorded by the wrong
microphone (the laptop's default source had changed to a USB camera), so 0508 adds a control in the same boot: after the
generator, the normal ring playback. tr48, all three microphones: the generator stays silent, the control is the loud 80 ms loop.

## Patch 0509: AoC S2MPU (run tr49)

Read-only: the AoC's own S2MPU at 0x1a0b0000 (google,aoc.yaml "aoc_s2mpu", untouched by Linux) is enabled (ctrl0 0x5, version
0x11000002), gigabyte 2 (the carveout) is open 1G RW (attr 0x6) for all eight VIDs, no fault recorded. Not the cause.

## Patch 0510: 750 Hz in the ring (run tr50, recorded)

All earlier runs wrote 1 kHz. With a 750 Hz sine (64-sample period, 60 whole periods per ring) the loop has no 750 Hz at all
(0.2 % of the energy) and the same lines as before: 1000, 2000, 3000, 4000 Hz, i.e. harmonics of a 1 ms block period (1 kHz
holds 36 % in both tr49 and tr50). The AoC plays 1 ms blocks that are not the ring data; the "pieces of 1 kHz" seen in tr41-tr45
were these harmonics, not the written sine. It still advances rx at exactly 192000 B/s. Patch 0511 scans the carveout for AoC
log text and for copies of the 750 Hz frames.

## Patch 0511: carveout scan (run tr51)

Read-only scan of all 48 MiB after playback: the 750 Hz frames exist only in the ring itself (60 periods at carveout +0x16e8000),
nowhere else; no formatted AoC log text in DRAM (every text hit is the firmware image: entry point class names, "SigGen (...)",
"ALSA_ULL ALSA_0 .. ALSA_3"). The data is in DRAM where the AoC should read it, but no AoC-side copy of it exists in DRAM.

## Patch 0512: entry point 1 - first clean tone (run tr52, recorded)

audio_playback0 / entry point 0 is Linux's AAudio MMAP service (AOC_MMAP_PLAYBACK_SERVICE "audio_playback0", aoc_alsa.h:46;
device 0 is MMAPED in aoc_alsa_hw.c:170-176) and Android uses it only for UC_MMAP_PLAYBACK (1 ms periods); normal playback is
device 1 (UC_LOW_LATENCY_PLAYBACK, vendor audio_platform_configuration.xml). With sweetaocep=1 the same commands go to
audio_playback1 (ring 16384 bytes at ipc +0xec000) and entry point 1. Result, laptop microphone: a steady 750 Hz tone for about
6 s, 99 % of the energy at 750 Hz, constant level, no stutter, no 80 ms loop. All of tr22-tr51's "stutter" was the MMAP entry
point playing 1 ms blocks from somewhere other than the ring. Open: the AoC's rx advanced about 213 000 B/s during the static-ring
test (more than 192 000); the next run streams changing data (silence, sine, square) to check pacing and that the sound follows
the data.

## Patch 0513: streaming on entry point 1 (run tr53, recorded)

Data written as the AoC reads (ring at most half full). The recording follows the data: about 3.75 s of 750 Hz sine (99 % of the
energy, level constant within +-7 % in 4 ms windows, phase continuous within 0.044 rad per 20 ms, no measurable drift, i.e.
gapless at 48 kHz), then the 250 Hz square (odd harmonics 250/750/1250 Hz, the small speaker attenuates 250 Hz), switching
exactly at the data change. The intended 2 s of silence before the sine was not written (st_zero stays 0 outside SIGGEN since
patch 0506), so segment 0 played the sine as well. The loop's "t ms" counter runs slow (each 5 ms step takes longer), which
explains the apparent 213 000 B/s; the phase measurement shows the real rate is 48 kHz. Speaker playback from the AP works.

## Patch 0514: SweetAoCAudio, sound from iOS (run tr54, recorded)

Kernel service SweetAoCAudio (boot-arg sweetaocaudio=1, with sweetamp=1 sweetampplay=1 and the AoC bring-up args; no boot test
tone) plus PixOSAudio (userland tools/pixosaudio): the plug-in's "Speaker" device opens the user client at StartIO, converts each
WriteMix (float32 x master volume -> s16) and hands it over in chunks of at most 1024 frames; the last StopIO stops the speaker.
The dev overlay ov-aud1 adds the pixtone job (440 Hz, 5 s every 30 s, 4 times, MediaPlayback session, no Bluetooth pick).
Result: the session routes to "Speaker/Speaker", the kernel logs "start #1 ok (ring 16384 bytes, amps on)" for every tone and
"written 1372160 bytes, dropped 0" per stop; the laptop microphone recorded all four tones at 140.5, 170.5, 200.5 and 231 s,
5.0 s each, 440.00 Hz, 90-96 % of the energy at 440 Hz. The first sound on cheetah's built-in speaker that iOS produced itself.
Open: the HAL clock is mach time, not the AoC's read position (drift over long playback not measured); amps and source are
started and stopped per IO session; mediaserverd started IO once before the AoC was ready (discarded); microphone path not built.

## Listening runs aud2 / aud3 (user at the phone, 2026-12-16)

aud2 (0514 + PixOSAudio a7cbc40): test tone and ringtone heard; Safari stuttered. Log: "ring full", 2.6 of 17 MB dropped:
media playback renders 4096-frame IO cycles (16 KiB), the ring takes at most 12 KiB per write window. aud3 (userland: 1 s FIFO
and a 4 ms feeder thread): user heard no stutter in Safari; fifo max fill 5632 frames, 0 frames dropped. mediaserverd still
aborts (sig 6) when Safari prepares a video track (known, not the plug-in); the restarted mediaserverd reopened the speaker.
The timing witness windows (4 and 11 s, read position steps of ~1024 frames) give -1695 / +709 ppm: too coarse to measure drift.
