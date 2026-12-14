/*
 * sweet_wlan_idle.h - the keep mode "powered, not associated" (xnu patches 0454/0455, boot-arg sweetwlanidle=1; cheetah 2026-12-05, user request:
 * no scan and no join at boot, iOS joins through the Settings/wifid path of patch 0434).
 *
 * Why [obs, user report 2026-12-05]: the boot join engine has a fixed event budget (ring 0 has no wrap there; cheetah cap 42, sweet_wlan_g2.h
 * SWG_E_MAX_CLM); a dense L23 scan used it up, the engine stopped, the undo ran and Wi-Fi stayed off for the boot. With sweetwlanidle=1 the boot
 * runs L20-L22 (firmware up, CLM, WLC_UP), then sets the join event mask, reads the station MAC and posts the rx buffers, and hands the radio to
 * the keep thread (sweet_wlan.c) with no association. The keep-phase scan has no such budget (ring-0 wrap, events re-posted: patches 0281/0292).
 *
 * PURE: no bus, no engine header, nothing but <stdint.h>. Included by sweet_wlan_l25_wl.h (the judge's event-mask row), sweet_wlan_g2.h and
 * sweet_wlan_l25_hs.h (the state rules), sweet_wlan_radio.h (the Set 20 route) and sweet_wlan.c (the boot-arg gate).
 * Host test: shim/wlan_idle_host_test.c (built by shim/build.sh on the headers as patched by 0454/0455, tools/wlan-idle-hdrs);
 * mutants: tools/test_wlan_idle_mutants.py. Tags: [src] read from the cited file, [obs] seen on hardware, [guess], [decision].
 */
#ifndef SWEET_WLAN_IDLE_H
#define SWEET_WLAN_IDLE_H

#include <stdint.h>

/* ---- the boot-arg gate (sweet_wlan.c sw_idle_pick). sweetwlanidle=1 is honoured only with sweetwlan=26, sweetwlankeep=1 and NO /chosen/memory-map
 * WLANCRED property: with a credential blob the boot join of today runs and a WIFI GAP line names the ignored knob [decision, user 2026-12-05].
 * Absent = today's path, silently. Any other value = today's path with a GAP. */
enum { SWI_OFF = 0, SWI_ON = 1, SWI_ARG_BAD = 2, SWI_NO_LEVEL = 3, SWI_NO_KEEP = 4, SWI_CRED = 5 };

static inline int
swi_gate(int arg_set, uint32_t arg, uint32_t level, int keep_set, uint32_t keep, int cred)
{
	if (!arg_set) {
		return SWI_OFF;
	}
	if (arg != 1u) {
		return SWI_ARG_BAD;
	}
	if (level != 26u) {
		return SWI_NO_LEVEL;
	}
	if (!keep_set || keep != 1u) {
		return SWI_NO_KEEP;
	}
	if (cred) {
		return SWI_CRED;
	}
	return SWI_ON;
}

/* the GAP text of a refused gate (<= 63 chars, swl_gap keeps 63); 0 for SWI_OFF / SWI_ON */
static inline const char *
swi_gate_why(int g)
{
	switch (g) {
	case SWI_ARG_BAD: return "sweetwlanidle ignored: only the value 1 is known";
	case SWI_NO_LEVEL: return "sweetwlanidle ignored: it needs sweetwlan=26";
	case SWI_NO_KEEP: return "sweetwlanidle ignored: it needs sweetwlankeep=1";
	case SWI_CRED: return "sweetwlanidle ignored: WLANCRED present, boot join runs";
	default: return 0;
	}
}

/* ---- the join event mask the idle boot sets (the store judge's exact-content row, sweet_wlan_l25_wl.h swl25w_chk_evmask). The same eight events the
 * L24 call 0 sets at sweetwlan >= 25 (sweet_wlan_g2.h swg_j_mask; the glue's L24 list sw_g2_d4j), written down here a second time on purpose: the judge
 * must not take its expectation from the engine (R107 #5). eventmsgs_ext_t: u8 ver = 1 (EVENTMSGS_VER), u8 command = 3 (EVENTMSGS_SET_MASK),
 * u8 len = 26 (mask bytes), u8 maxgetsize = 0, u8 mask[26] [src the glue constants of sw_g2_d4j "ver 1, command 3, len 26" and swg_j_mask arg[0..2];
 * bcmdhd wlioctl.h eventmsgs_ext_t]. Events [src bcmevent.h.new via swg_j_mask / T-924f]: SET_SSID 0, DEAUTH 5, DEAUTH_IND 6, DISASSOC 11,
 * DISASSOC_IND 12, LINK 16, PSK_SUP 46, ESCAN_RESULT 69. The ioctl is WLC_SET_VAR "event_msgs_ext" + these 30 bytes = 15 + 30 = 45 bytes. */
#define SWI_EVMASK_LEN   30u
#define SWI_EVMASK_IOLEN 45u
#define SWI_EVMASK_N     8u

static inline void
swi_evmask_want(uint8_t out[SWI_EVMASK_LEN])
{
	static const uint8_t ev[SWI_EVMASK_N] = { 0u, 5u, 6u, 11u, 12u, 16u, 46u, 69u };
	uint32_t i;

	for (i = 0; i < SWI_EVMASK_LEN; i++) {
		out[i] = 0u;
	}
	out[0] = 1u;
	out[1] = 3u;
	out[2] = 26u;
	for (i = 0; i < SWI_EVMASK_N; i++) {
		out[4u + ev[i] / 8u] |= (uint8_t)(1u << (ev[i] % 8u));
	}
}

/* ---- the keep-phase state rules. SWI_RJ_UP / SWI_RJ_IDLE are the values of sweet_wlan_g2.h SWG_RJ_UP / SWG_RJ_IDLE (_Static_assert there).
 * IDLE = the radio is up and not associated, nobody is joining: a scan may run (as in UP), the keep-alive and the RSSI refresh may not (they need an AP),
 * a link-loss event is no loss (there is no link), the re-join machine does not run. */
#define SWI_RJ_UP   0u
#define SWI_RJ_IDLE 4u

/* the keep-phase scan may be requested / started / kept running: no re-join owns the engine and the link is UP or IDLE */
static inline int
swi_scan_ok(uint32_t klink, uint32_t rj_state)
{
	return klink == 0u && (rj_state == SWI_RJ_UP || rj_state == SWI_RJ_IDLE);
}

/* a DOWN-class event (sweet_wlan_g2.h swg_ke_class) takes the detector UP -> DOWN only from UP; in IDLE there is no association to lose */
static inline int
swi_loss_counts(uint32_t klink, uint32_t rj_state)
{
	return klink == 0u && rj_state != SWI_RJ_IDLE;
}

/* A join that started from IDLE (Settings or wifid auto-join, the radio never associated or gave up before) is tried SWI_IDLE_TRIES times, then the machine
 * goes back to IDLE and iOS is told the join failed (ASSOC_DONE with SWI_ASSOC_FAIL). [decision] 1 (run idle-5, 2026-12-05: the second attempt after a wrong
 * passphrase got no ioctl answer from the firmware and stopped the re-join): one attempt is at most SWG_J_BUDGET_MS (10 s) for SET_SSID + LINK plus 10 s for the
 * 4-way, so a wrong passphrase is reported within ~20 s. In an idle boot every Settings join is bounded this way (swl25_rj.req_bound); an AP loss keeps the
 * endless backoff of patch 0282. */
#define SWI_IDLE_TRIES 1u
#define SWI_DISASSOC_WAIT_MS 6000u   /* run idle-11: the long wait for WLC_DISASSOC after a failed join of an idle boot (sweet_wlan_l25_hs.h) */

static inline int
swi_give_up(uint32_t from_idle, uint32_t attempts)
{
	return from_idle != 0u && attempts >= SWI_IDLE_TRIES;
}

/* ---- the Apple80211 side (sweet_wlan_radio.h). Set 20 in idle mode: 1 = hand it to the keep thread through the patch 0434 switch path (as a join of "another"
 * network: a key and a scan record whose RSN IE has the PSK AKM are required there). Only while the radio is idle, never joined, and no join is pending. */
static inline int
swi_join_route(int idle, int have_req, uint32_t kept_ssid_len, int kept_joined, int kept_down)
{
	return idle && have_req && kept_ssid_len == 0u && !kept_joined && !kept_down;
}

/* the ASSOC_DONE result for a join from IDLE that gave up: Get 21 then answers 36 = the generic failure 0xfffff0c2 [src sweet_wlan_sta.h swsta_assoc_code,
 * RE-B s.3]; which Apple code means "wrong password" is open [guess] */
#define SWI_ASSOC_FAIL 36

#endif /* SWEET_WLAN_IDLE_H */
