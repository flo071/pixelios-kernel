# AoC speaker timing (runs aud4-aud7, 2026-12-16)

PixOSAudio (userland tools/pixosaudio) keeps a 1 s FIFO between the HAL and the AoC ring and runs the HAL clock (zero time stamps)
on a PI servo over the frames buffered on our side. Recorded with the laptop microphone (pw-record, mic id 62), 440 Hz tone from
pixtone (44.1 kHz AudioQueue); slips found as phase jumps of the 440 Hz quadrature over 10 ms blocks.

| run | servo | slips | note |
|---|---|---|---|
| aud4 | Kp 1000 ppb/frame, Ki 10 | 92 in 237 s | each slip ~30 samples (mod one 440 Hz period); user heard crackle |
| aud5 tone 1 | same | ~18 in 60 s | A/B in one boot |
| aud5 tone 2 | off (nominal 48 kHz) | 3 in 60 s | 2 at the start |
| aud6 | Kp 100, Ki 1, <= 2 ppm per window, 2048-frame silence prefill, start +363 ppm | 1 in 120 s | level sank ~10 frames/s (start value wrong for that boot) |
| aud7 | Kp 300, Ki 1, <= 2 ppm per window, start 0 | 0 in 179 s | level 2035-2067 frames (ref 2051), correction within +-6 ppm |

HAL output-time continuity witness: 0 jumps in aud5-aud7, so the slips came from the clock steps (the client side resyncs when the
device rate jumps), not from lost IO. The AoC's rate against mach time differs between boots (read-position witness: -363 ppm over
242 s in aud4, -375/-192 in aud5, -44/+36 in aud6, -29 over 182 s in aud7); cause not known. The AoC became ready ~25-33 s after
pixtone started (exec timestamps, aud6).
