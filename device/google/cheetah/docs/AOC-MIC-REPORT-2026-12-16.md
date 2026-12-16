# AoC built-in microphone: capture runs mic1-mic7 (2026-12-16)

Patch: `xnu/patches/0515-cheetah-aoc-mic-capture.patch` (kernel API `sweet_aoc_mic_start/read/stop/power` and a boot
test that runs only with `sweetaocmictest=<s>`; `sweetaocmich=1..3` channels, `sweetaocmicgain=<dB+100>`). Off in the
standard image (no boot-arg). Command sequence follows Linux `aoc_alsa` (aoc_alsa_hw.c, aoc_alsa_path.c) [code].

## Result: the stream runs, every sample is zero

| Run | Change | Commands | Data |
|---|---|---|---|
| mic1 | 1 ch, mic list {0} | all reply 0 | ring advances 96 KB/s, all samples 0 [log] |
| mic2 | 3 ch, MIC_POWER_ON 0..2, GET_PARAMETER block 139 keys 0..17 | all 0; block 139 replies -1 except key 16 | 288 KB/s, every read an overrun [log] |
| mic3 | ring pointer prints | - | AoC never moves rx/rp; wp = tx mod size, so rx 0 made every read an overrun [log] |
| mic4 | AP keeps its own read position | - | 3.58 MB read in 12 s, 1 overrun; all bytes 0, whole 92160-byte ring 0 [log] |
| mic5 | mic ids 0,3,2 (cheetah `handset-mic` path) + MIC Record Soft Gain 22 dB (block 136/30/16) | all 0; gain read back 0 dB before set | all 0 [log] |
| mic6 | + SET_AP_MIC_INDEX 319 {0 = RAW} + START_DATA again | all 0 | all 0 [log] |
| mic7 | carveout text scan for mic/PDM words after capture | - | only firmware string tables, no runtime log lines in the first 60 hits [log] |

Sources for mic5: cheetah `mixer_paths.xml` lines 236-239, 260-265, 721-731 (device/google/pantah, audio/cheetah/config)
[web]; gain command aoc_alsa_hw.c:2236-2255 [code].

## What is ruled out
- Ring handling: data arrives at the configured rate (3 ch x 2 B x 48 kHz = 288 KB/s) and the AP reads all of it.
- Quiet room / gain rounding: the full ring is exactly 0 also at +22 dB soft gain; a real PDM path has a noise floor.

## Open hypotheses (unverified)
1. The PDM block is not clocked or not configured: firmware strings name `/dev/pdm base_clk_hz=24576000`,
   "Override PDM CLK Configuration" and `AUD_CAP_PDM [DISABLED]` [log]. Something that Android's audio HAL or the AoC
   boot path does (e.g. a mic bias / PDM power vote through the AoC control service) may be missing.
2. ~~Missing source selection~~ ruled out: "Audio Capture Mic Source" = Builtin_MIC only becomes AP_INPUT_START
   {mic_input_source = AP_INPUT_PROCESSOR_MIC_INPUT_INDEX = 1} (aoc_alsa_hw.c:405-440, aoc-interface-gs201.h:1831-1838)
   [code], which every run already sent.
3. Hardware mic supply rail outside the AoC (PMIC LDO) not on under PixOS.

Next step when resumed: trace "Mic Spatial Module Enable" (aoc_alsa_ctl.c:1565) to its AoC command; look for the PMIC
rail / mic bias the PDM mics use (DT, AoC `/dev/pdm` config); compare with what the AoC boot does on Android.
