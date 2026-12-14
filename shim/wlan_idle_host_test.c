/* wlan_idle_host_test.c - host test of the idle keep mode (xnu patches 0454/0455, boot-arg sweetwlanidle=1, cheetah 2026-12-05).
 * Compiled by shim/build.sh on the headers AS THE WHOLE PATCH STACK LEAVES THEM (tools/wlan-stack-hdrs: the 0174/0201/0206 new-file hunks plus the
 * hand-written hunks of 0433/0434/0439/0441/0442/0454/0455), not on shim/ (shim keeps the frozen bytes of 0174/0206/0201):
 *   A  sweet_wlan_idle.h: the boot-arg gate (every input alone), the GAP texts, the expected event-mask bytes (known answer written out by hand from
 *      the event numbers), the state rules (scan, loss, give-up), the Set 20 route.
 *   B  sweet_wlan_l25_wl.h, the store judge: row 24 (SET event_msgs_ext) accepts exactly the idle mask and only with w->idle; every byte flipped,
 *      the 3-bit L24 mask, other lengths are refused with the reason that names them; the SET join row accepts the wildcard, the known AP and the
 *      request's BSSID (w->jbssid) and nothing else; the table still holds every row of before (23) plus this one.
 *   C  sweet_wlan_radio.h: the idle radio (power on, not joined), Set 20 routed to the keep thread only with a key and a PSK RSN IE of a scan record
 *      (the strongest AP's BSSID handed over, patch 0442), the failure report (ASSOC_DONE 36, idle again), a second join, UP; a radio that is not
 *      idle keeps the old answers.
 * No hardware. Last line: RESULT: PASS|FAIL wlan_idle_host_test. */
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include "sweet_wlan_idle.h"
#include "sweet_wlan_l25_wl.h"
#include "sweet_wlan_sta.h"
#include "sweet_wlan_radio.h"

static unsigned fails, checks;
#define CHECK(c, ...) do { checks++; if (!(c)) { fails++; printf("FAIL %s:%d ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

/* ---------------------------------------------------------------- A: the pure header */
static void
test_pure(void)
{
	/* the hand-written known answer: ver 1, SET_MASK 3, len 26, maxget 0; events 0 5 6 -> byte 4 = 0x61, 11 12 -> byte 5 = 0x18, 16 -> byte 6 = 0x01, 46 -> byte 9 = 0x40, 69 -> byte 12 = 0x20 */
	static const uint8_t ka[SWI_EVMASK_LEN] = { 1, 3, 26, 0, 0x61, 0x18, 0x01, 0, 0, 0x40, 0, 0, 0x20 };
	uint8_t m[SWI_EVMASK_LEN];
	uint32_t i;
	int g;

	CHECK(swi_gate(0, 1u, 26u, 1, 1u, 0) == SWI_OFF, "absent arg is OFF");
	CHECK(swi_gate(0, 0u, 0u, 0, 0u, 1) == SWI_OFF, "absent arg is OFF whatever else");
	CHECK(swi_gate(1, 1u, 26u, 1, 1u, 0) == SWI_ON, "all inputs right is ON");
	CHECK(swi_gate(1, 0u, 26u, 1, 1u, 0) == SWI_ARG_BAD, "value 0 is refused");
	CHECK(swi_gate(1, 2u, 26u, 1, 1u, 0) == SWI_ARG_BAD, "value 2 is refused");
	CHECK(swi_gate(1, 1u, 25u, 1, 1u, 0) == SWI_NO_LEVEL, "sweetwlan=25 is refused");
	CHECK(swi_gate(1, 1u, 27u, 1, 1u, 0) == SWI_NO_LEVEL, "sweetwlan=27 is refused");
	CHECK(swi_gate(1, 1u, 26u, 0, 1u, 0) == SWI_NO_KEEP, "no sweetwlankeep is refused");
	CHECK(swi_gate(1, 1u, 26u, 1, 0u, 0) == SWI_NO_KEEP, "sweetwlankeep=0 is refused");
	CHECK(swi_gate(1, 1u, 26u, 1, 2u, 0) == SWI_NO_KEEP, "sweetwlankeep=2 is refused");
	CHECK(swi_gate(1, 1u, 26u, 1, 1u, 1) == SWI_CRED, "a WLANCRED blob keeps the boot join");
	for (g = SWI_OFF; g <= SWI_CRED; g++) {
		const char *w = swi_gate_why(g);
		CHECK((g == SWI_OFF || g == SWI_ON) ? w == NULL : (w != NULL && strlen(w) <= 63u && strncmp(w, "sweetwlanidle ignored", 21) == 0), "gate %d why text", g);
	}
	memset(m, 0xA5, sizeof m);
	swi_evmask_want(m);
	for (i = 0; i < SWI_EVMASK_LEN; i++) {
		CHECK(m[i] == ka[i], "event mask byte %u is %#x, want %#x", i, m[i], ka[i]);
	}
	CHECK(SWI_EVMASK_IOLEN == 15u + SWI_EVMASK_LEN, "ioctl length = event_msgs_ext + NUL + 30");
	CHECK(swi_scan_ok(0u, SWI_RJ_UP) && swi_scan_ok(0u, SWI_RJ_IDLE), "scan in UP and IDLE");
	CHECK(!swi_scan_ok(1u, SWI_RJ_UP) && !swi_scan_ok(1u, SWI_RJ_IDLE) && !swi_scan_ok(0u, 1u) && !swi_scan_ok(0u, 2u) && !swi_scan_ok(0u, 3u), "no scan while a re-join owns the engine");
	CHECK(swi_loss_counts(0u, SWI_RJ_UP) && !swi_loss_counts(0u, SWI_RJ_IDLE) && !swi_loss_counts(1u, 1u), "a loss counts only from UP");
	CHECK(!swi_give_up(0u, 1u) && !swi_give_up(0u, 100u), "a join from UP never gives up");
	CHECK(!swi_give_up(1u, 0u) && !swi_give_up(1u, SWI_IDLE_TRIES - 1u) && swi_give_up(1u, SWI_IDLE_TRIES) && swi_give_up(1u, SWI_IDLE_TRIES + 1u), "a join from IDLE gives up after SWI_IDLE_TRIES");
	CHECK(SWI_IDLE_TRIES == 1u, "one attempt (the decision in the header, run idle-5)");
	CHECK(swi_join_route(1, 1, 0u, 0, 0), "idle, never joined: routed");
	CHECK(!swi_join_route(0, 1, 0u, 0, 0) && !swi_join_route(1, 0, 0u, 0, 0) && !swi_join_route(1, 1, 3u, 0, 0) && !swi_join_route(1, 1, 0u, 1, 0) && !swi_join_route(1, 1, 0u, 0, 1),
	      "not routed: not idle, no keep thread, an SSID kept, joined, or a join pending");
	CHECK(SWI_ASSOC_FAIL >= 36, "the failure code is past the Apple table (Get 21 answers 36)");
}

/* ---------------------------------------------------------------- B: the store judge's two idle rules */
#define HOST_WORDS 0x2000u
static uint32_t hostmem[HOST_WORDS];
#define RING0 0x1000u
#define IOCT 0x4000u

static int
host_rd(void *ctx, int space, uint32_t off, uint32_t *v)
{
	(void)ctx;
	if (space != SWL25W_SP_HOST || (off & 3u) != 0u || off / 4u >= HOST_WORDS) {
		return -1;
	}
	*v = hostmem[off / 4u];
	return 0;
}

static void
put_payload(const uint8_t *p, uint32_t n)
{
	uint32_t i;

	memset((uint8_t *)hostmem + IOCT, 0, SWL25W_IOCT_WORDS * 4u);
	for (i = 0; i < n; i++) {
		((uint8_t *)hostmem)[IOCT + i] = p[i];
	}
}

/* ring-0 item at slot 0: cmd at +8, in length << 16 at +12, out length at +16 (sweet_wlan_l25_wl.h swl25w_ioct_ok) */
static const char *
judge(struct swl25w *w, uint32_t cmd, const uint8_t *p, uint32_t n)
{
	put_payload(p, n);
	hostmem[RING0 / 4u + 2u] = cmd;
	hostmem[RING0 / 4u + 3u] = n << 16;
	hostmem[RING0 / 4u + 4u] = n;
	return swl25w_ioct_ok(w, 0u);
}

static void
wl_reset(struct swl25w *w)
{
	memset(w, 0, sizeof *w);
	memset(hostmem, 0, sizeof hostmem);
	w->ring[0] = RING0;
	w->ioctbuf = IOCT;
	w->rd = host_rd;
}

static uint32_t
mk_evmask(uint8_t *b, uint32_t vlen)
{
	memset(b, 0, 64);
	memcpy(b, "event_msgs_ext", 15);
	swi_evmask_want(b + 15);
	return 15u + vlen;
}

static uint32_t
mk_join(uint8_t *b, const uint8_t bssid[6])
{
	uint32_t i;

	memset(b, 0, 96);
	memcpy(b, "join", 5);
	b[5 + 4] = 4u;                          /* SSID_len 4 */
	memcpy(b + 5 + 8, "home", 4);
	b[5 + 40] = 0xFFu;                      /* scan_type -1, 3 zero bytes */
	for (i = 44u; i < 60u; i++) {
		b[5 + i] = 0xFFu;               /* four -1 words */
	}
	memcpy(b + 5 + 64, bssid, 6);
	return 81u;
}

static int
has(const char *why, const char *needle)
{
	return why != NULL && strstr(why, needle) != NULL;
}

static void
test_judge(void)
{
	static const uint8_t wild[6] = { 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
	static const uint8_t apx[6] = { 0x02, 0x11, 0x22, 0x33, 0x44, 0x55 };
	static const uint8_t apy[6] = { 0x02, 0x11, 0x22, 0x33, 0x44, 0x66 };
	static const uint8_t boot[6] = { 0x02, 0x99, 0x22, 0x33, 0x44, 0x55 };
	struct swl25w w;
	uint8_t b[96];
	uint32_t n, i, r, found = 0u, old = 0u, dis = 0u;
	const char *why;

	for (r = 0; r < SWL25W_NIOVARS; r++) {
		if (swl25w_iovars[r].chk == SWL25W_CHK_EVMASK) {
			found++;
			CHECK(strcmp(swl25w_iovars[r].name, "event_msgs_ext") == 0 && swl25w_iovars[r].cmd == SWL25W_WLC_SET_VAR && swl25w_iovars[r].len == 45u, "row 24 is SET event_msgs_ext 45 B");
		} else if (swl25w_iovars[r].chk == SWL25W_CHK_IDLE) {
			dis++;
			CHECK(swl25w_iovars[r].name[0] == '\0' && swl25w_iovars[r].cmd == SWL25W_WLC_DISASSOC && SWL25W_WLC_DISASSOC == 52u && swl25w_iovars[r].len == 12u, "row 25 is WLC_DISASSOC (52), no name, 12 B");
		} else {
			old++;
		}
	}
	CHECK(found == 1u && dis == 1u && old == 23u && SWL25W_NIOVARS == 25u, "two new rows (%u, %u) next to the 23 of before (%u)", found, dis, old);

	wl_reset(&w);
	n = mk_evmask(b, SWI_EVMASK_LEN);
	why = judge(&w, SWL25W_WLC_SET_VAR, b, n);
	CHECK(has(why, "only the idle boot"), "event mask refused without w->idle: %s", why ? why : "(accepted)");
	w.idle = 1u;
	why = judge(&w, SWL25W_WLC_SET_VAR, b, n);
	CHECK(why == NULL, "the idle event mask is accepted: %s", why ? why : "");
	for (i = 0; i < SWI_EVMASK_LEN; i++) {
		uint8_t m[96];

		memcpy(m, b, sizeof m);
		m[15u + i] ^= 0x01u;
		why = judge(&w, SWL25W_WLC_SET_VAR, m, n);
		CHECK(has(why, "not the idle join mask"), "byte %u bit 0 flipped: %s", i, why ? why : "(accepted)");
		memcpy(m, b, sizeof m);
		m[15u + i] ^= 0x80u;
		why = judge(&w, SWL25W_WLC_SET_VAR, m, n);
		CHECK(has(why, "not the idle join mask"), "byte %u bit 7 flipped: %s", i, why ? why : "(accepted)");
	}
	{       /* the 3-bit mask of the sweetwlan=24 L24 (69, 0, 16) is not the idle one */
		uint8_t m[96];

		memcpy(m, b, sizeof m);
		m[15 + 4] = 0x01u; m[15 + 5] = 0u; m[15 + 9] = 0u;
		why = judge(&w, SWL25W_WLC_SET_VAR, m, n);
		CHECK(has(why, "not the idle join mask"), "3-bit L24 mask: %s", why ? why : "(accepted)");
	}
	why = judge(&w, SWL25W_WLC_SET_VAR, b, n - 1u);
	CHECK(has(why, "not one of the L25 calls"), "44 B: %s", why ? why : "(accepted)");
	why = judge(&w, SWL25W_WLC_SET_VAR, b, n + 1u);
	CHECK(has(why, "not one of the L25 calls"), "46 B: %s", why ? why : "(accepted)");
	why = judge(&w, 262u, b, n);
	CHECK(has(why, "not one of the L25 calls"), "GET_VAR event_msgs_ext: %s", why ? why : "(accepted)");

	/* the SET join row: wildcard, the known AP, the request's BSSID */
	wl_reset(&w);
	n = mk_join(b, wild);
	CHECK(judge(&w, SWL25W_WLC_SET_VAR, b, n) == NULL, "wildcard join accepted");
	n = mk_join(b, apx);
	why = judge(&w, SWL25W_WLC_SET_VAR, b, n);
	CHECK(has(why, "neither the wildcard nor the known AP"), "a named AP with no known AP and no request: %s", why ? why : "(accepted)");
	memcpy(w.jbssid, apx, 6);
	w.jbssid_set = 1u;
	CHECK(judge(&w, SWL25W_WLC_SET_VAR, b, n) == NULL, "the request's AP accepted");
	n = mk_join(b, apy);
	why = judge(&w, SWL25W_WLC_SET_VAR, b, n);
	CHECK(has(why, "neither the wildcard nor the known AP"), "another AP than the request's: %s", why ? why : "(accepted)");
	memcpy(w.bssid, boot, 6);
	w.bssid_set = 1u;
	n = mk_join(b, boot);
	CHECK(judge(&w, SWL25W_WLC_SET_VAR, b, n) == NULL, "the known AP still accepted with a request set");
	n = mk_join(b, apx);
	CHECK(judge(&w, SWL25W_WLC_SET_VAR, b, n) == NULL, "the request's AP accepted next to a known AP");
	w.jbssid_set = 0u;
	why = judge(&w, SWL25W_WLC_SET_VAR, b, n);
	CHECK(has(why, "neither the wildcard nor the known AP"), "jbssid bytes without jbssid_set are not used: %s", why ? why : "(accepted)");
	for (i = 0; i < 6u; i++) {
		uint8_t x6[6];

		memcpy(w.jbssid, apx, 6);
		w.jbssid_set = 1u;
		memcpy(x6, apx, 6);
		x6[i] ^= 0x04u;
		n = mk_join(b, x6);
		why = judge(&w, SWL25W_WLC_SET_VAR, b, n);
		CHECK(has(why, "neither the wildcard nor the known AP"), "request BSSID byte %u differs: %s", i, why ? why : "(accepted)");
	}
}

/* ---------------------------------------------------------------- C: the Apple80211 radio */
static unsigned n_log, n_gap, n_req, n_ev;
static struct swsta_rev last_ev;
static struct swsta_join last_req;
static uint32_t last_rlen;
static int req_rc;

static void r_log(void *cx, const char *l) { (void)cx; (void)l; n_log++; }
static void r_gap(void *cx, const char *t) { (void)cx; (void)t; n_gap++; }
static void r_up(void *cx, const struct swsta_rev *ev) { (void)cx; last_ev = *ev; n_ev++; }
static int
r_req(void *cx, const struct swsta_join *j, const uint8_t *rsne, uint32_t rlen)
{
	(void)cx;
	(void)rsne;
	n_req++;
	last_req = *j;
	last_rlen = rlen;
	return req_rc;
}

static void
add_bss(struct swr *s, const char *ssid, const uint8_t bssid[6], int32_t rssi, uint8_t akm)
{
	/* RSNE: 30 14 | ver 1 | group CCMP 00-0f-ac-4 | 1 pairwise CCMP | 1 AKM 00-0f-ac-akm | caps 0 (IEEE 802.11-2016 9.4.2.25) */
	const uint8_t rsn[22] = { 48, 20, 1, 0, 0x00, 0x0f, 0xac, 4, 1, 0, 0x00, 0x0f, 0xac, 4, 1, 0, 0x00, 0x0f, 0xac, akm, 0, 0 };
	struct swsta_bss *b = &s->bss[s->n++];

	memset(b, 0, sizeof *b);
	b->ssid_len = (uint8_t)strlen(ssid);
	memcpy(b->ssid, ssid, b->ssid_len);
	memcpy(b->bssid, bssid, 6);
	b->rssi = rssi;
	memcpy(b->ie, rsn, sizeof rsn);
	b->ie_len = sizeof rsn;
}

static void
mk_req(struct swsta_join *j, const char *ssid, int kind)
{
	memset(j, 0, sizeof *j);
	j->ssid_len = (uint8_t)strlen(ssid);
	memcpy(j->ssid, ssid, j->ssid_len);
	j->key_kind = kind;
	if (kind == SWSTA_KEY_PASSPHRASE) {
		memcpy(j->key, "secret-pass", 11);
		j->key_len = 11u;
	}
}

static void
radio_idle(struct swr *s, int idle)
{
	static const struct swr_cb cb = { r_log, r_gap, NULL };

	swr_init(s, NULL, &cb);
	swr_switch_set(s, r_req, NULL);
	s->radio.up = r_up;
	s->radio.up_ctx = NULL;
	if (idle) {
		swr_idle_set(s);
	}
	n_req = n_ev = 0u;
	req_rc = 0;
	memset(&last_ev, 0, sizeof last_ev);
}

static void
test_radio(void)
{
	static const uint8_t ap1[6] = { 0x02, 0, 0, 0, 0, 1 }, ap2[6] = { 0x02, 0, 0, 0, 0, 2 };
	static struct swr s;
	struct swsta_status st;
	struct swsta_join j;
	int on = -1, rc;

	radio_idle(&s, 1);
	CHECK(swr_power(&s, SWSTA_PWR_GET, &on) == 0 && on == 1, "idle radio answers power on (%d)", on);
	memset(&st, 0xA5, sizeof st);
	CHECK(swr_status(&s, &st) == 0 && st.joined == 0 && st.ssid_len == 0u, "idle radio answers not joined");
	mk_req(&j, "home", SWSTA_KEY_PASSPHRASE);
	rc = swr_join(&s, &j);
	CHECK(rc != 0 && n_req == 0u && s.kept_down == 0u, "no scan record: refused, nothing handed (rc %d, req %u)", rc, n_req);
	add_bss(&s, "home", ap1, -70, 2u);
	add_bss(&s, "home", ap2, -50, 2u);
	add_bss(&s, "other", ap1, -30, 8u);
	mk_req(&j, "home", SWSTA_KEY_NONE);
	rc = swr_join(&s, &j);
	CHECK(rc != 0 && n_req == 0u, "no key: refused (rc %d)", rc);
	mk_req(&j, "other", SWSTA_KEY_PASSPHRASE);
	rc = swr_join(&s, &j);
	CHECK(rc != 0 && n_req == 0u, "a SAE-only RSN IE (AKM 8): refused (rc %d)", rc);
	req_rc = 16;
	mk_req(&j, "home", SWSTA_KEY_PASSPHRASE);
	rc = swr_join(&s, &j);
	CHECK(rc != 0 && n_req == 1u && s.kept_down == 0u && s.kept.ssid_len == 0u, "the keep thread refused: the radio stays idle (rc %d)", rc);
	req_rc = 0;
	rc = swr_join(&s, &j);
	CHECK(rc == 0 && n_req == 2u, "idle join handed to the keep thread (rc %d, req %u)", rc, n_req);
	CHECK(last_req.has_bssid && memcmp(last_req.bssid, ap2, 6) == 0 && last_rlen == 22u, "the strongest AP of the SSID and its RSN IE are handed over (0442)");
	CHECK(s.kept_down == 1u && s.kept.joined == 0 && s.kept.ssid_len == 4u && s.kept.sec == SWSTA_SEC_WPA2_PSK && s.idle_joins == 1u, "join pending: SSID kept, WPA2-PSK, not joined");
	CHECK(!swi_join_route(s.idle, 1, s.kept.ssid_len, s.kept.joined, s.kept_down), "a pending join is not routed as idle again");
	CHECK(swr_idle_fail(&s) == 1 && n_ev == 1u && last_ev.kind == SWSTA_REV_ASSOC_DONE && last_ev.result == SWI_ASSOC_FAIL, "give-up: ASSOC_DONE failure posted");
	CHECK(s.kept_down == 0u && s.kept.ssid_len == 0u && s.sw_active == 0u && s.idle_fails == 1u, "give-up: idle again");
	CHECK(swr_idle_fail(&s) == 0 && n_ev == 1u, "a second failure report is refused, nothing posted");
	rc = swr_join(&s, &j);
	CHECK(rc == 0 && n_req == 3u && s.kept_down == 1u, "a new join after the failure is routed again (rc %d)", rc);
	CHECK(swr_kept_up(&s, ap2, 36u, -50, 0xFu) == 1 && s.kept.joined == 1 && n_ev == 2u && last_ev.result == 0, "UP: joined, ASSOC_DONE success");
	CHECK(swr_status(&s, &st) == 0 && st.joined == 1 && st.sec == SWSTA_SEC_WPA2_PSK, "joined status with WPA2-PSK");
	CHECK(swr_idle_fail(&s) == 0, "a joined radio refuses the idle failure report");

	radio_idle(&s, 0);       /* not idle (the radio of patch 0434 before a kept link): the old answer */
	add_bss(&s, "home", ap1, -70, 2u);
	mk_req(&j, "home", SWSTA_KEY_PASSPHRASE);
	rc = swr_join(&s, &j);
	CHECK(rc != 0 && n_req == 0u && s.kept_down == 0u, "a radio that is not idle does not route (rc %d)", rc);
	CHECK(swr_idle_fail(&s) == 0, "a radio that is not idle refuses the failure report");
}

int
main(void)
{
	test_pure();
	test_judge();
	test_radio();
	if (fails != 0u) {
		printf("RESULT: FAIL wlan_idle_host_test (%u of %u checks failed)\n", fails, checks);
		return 1;
	}
	printf("RESULT: PASS wlan_idle_host_test (%u checks)\n", checks);
	return 0;
}
