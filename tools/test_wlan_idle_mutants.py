#!/usr/bin/env python3
"""CR-02 for the idle keep mode (xnu patches 0454/0455, boot-arg sweetwlanidle=1, cheetah 2026-12-05): the pure header sweet_wlan_idle.h, the two store-judge rules of
sweet_wlan_l25_wl.h (row 24 SET event_msgs_ext, the request BSSID of the SET join row) and the idle radio of sweet_wlan_radio.h (Set 20 route, failure report, idle set).
The headers are taken AS THE WHOLE PATCH STACK LEAVES THEM (tools/wlan-stack-hdrs), because 0454/0455 are hand-written hunks on top of the frozen 0174/0201/0206 bytes
in shim/. shim/wlan_idle_host_test.c must pass on the real stacked headers (null mutant, must SURVIVE) and each mutant must make it FAIL (plain build).
A mutant is ONE exact-string edit of ONE stacked header (the pattern must occur exactly once there, else the runner fails: no silent hole); every mutant keeps
the parameters it touches in use, so it is killed by a check of the test, not by -Wunused-parameter.
No row for an equivalent mutant: `s->kept.joined` in the guard of swr_idle_fail (kept_down and kept.joined are never both set: swr_kept_up clears kept_down when it sets joined).
No row for the engine and glue hunks (sweet_wlan_g2.h, sweet_wlan_l25_hs.h, sweet_wlan_l25_glue.h, sweet_wlan_en0_bus.h, sweet_wlan.c, sweet_wlan_a80211.c): they call
these rules and need the XNU build (tools/xnu-local-build) and a phone run; the decisions they make are the pure functions mutated here.
Usage: tools/test_wlan_idle_mutants.py. No hardware."""
if __import__("sys").argv[1:2] in (["-h"], ["--help"]):  # T-7dff:help: usage before any import or side effect
    print("usage: " + __file__.rsplit("/", 1)[-1] + "\n" + (__doc__ or "").strip()); raise SystemExit(0)
import concurrent.futures
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SHIM = os.path.join(ROOT, "shim")
TOOL = os.path.join(HERE, "wlan-stack-hdrs")
I = "sweet_wlan_idle.h"
W = "sweet_wlan_l25_wl.h"
R = "sweet_wlan_radio.h"
HDR_FILES = (I, W, "sweet_wlan_sta.h", R)
TEST = "wlan_idle_host_test.c"

MUTANTS = [
    # the boot-arg gate
    ("gate", "any-value", I, "\tif (arg != 1u) {\n\t\treturn SWI_ARG_BAD;", "\tif (arg == 0u) {\n\t\treturn SWI_ARG_BAD;"),
    ("gate", "any-level", I, "\tif (level != 26u) {", "\tif (level < 25u) {"),
    ("gate", "keep-value-ignored", I, "\tif (!keep_set || keep != 1u) {", "\tif (!keep_set || keep == 0u) {"),
    ("gate", "keep-ignored", I, "\tif (!keep_set || keep != 1u) {", "\tif (keep != 1u && keep_set) {"),
    ("gate", "cred-ignored", I, "\tif (cred) {\n\t\treturn SWI_CRED;", "\tif (cred && level == 0u) {\n\t\treturn SWI_CRED;"),
    ("gate", "why-cred-missing", I, "\tcase SWI_CRED: return \"sweetwlanidle ignored: WLANCRED present, boot join runs\";\n", ""),
    # the expected event mask
    ("mask", "ver", I, "\tout[0] = 1u;", "\tout[0] = 2u;"),
    ("mask", "set-mask-cmd", I, "\tout[1] = 3u;", "\tout[1] = 1u;"),
    ("mask", "len", I, "\tout[2] = 26u;", "\tout[2] = 25u;"),
    ("mask", "event-46-lost", I, "{ 0u, 5u, 6u, 11u, 12u, 16u, 46u, 69u }", "{ 0u, 5u, 6u, 11u, 12u, 16u, 69u, 69u }"),
    ("mask", "event-0-lost", I, "{ 0u, 5u, 6u, 11u, 12u, 16u, 46u, 69u }", "{ 5u, 5u, 6u, 11u, 12u, 16u, 46u, 69u }"),
    ("mask", "bit-order", I, "(uint8_t)(1u << (ev[i] % 8u))", "(uint8_t)(0x80u >> (ev[i] % 8u))"),
    ("mask", "byte-offset", I, "out[4u + ev[i] / 8u]", "out[3u + ev[i] / 8u]"),
    # the state rules
    ("state", "scan-not-in-idle", I, "(rj_state == SWI_RJ_UP || rj_state == SWI_RJ_IDLE)", "(rj_state == SWI_RJ_UP)"),
    ("state", "scan-while-down", I, "return klink == 0u && (rj_state == SWI_RJ_UP", "return klink <= 1u && (rj_state == SWI_RJ_UP"),
    ("state", "loss-in-idle", I, "return klink == 0u && rj_state != SWI_RJ_IDLE;", "return klink == 0u && rj_state != 99u;"),
    ("state", "give-up-late", I, "attempts >= SWI_IDLE_TRIES", "attempts > SWI_IDLE_TRIES"),
    ("state", "give-up-from-up", I, "return from_idle != 0u && attempts", "return from_idle <= 1u && attempts"),
    ("state", "tries-3", I, "#define SWI_IDLE_TRIES 2u", "#define SWI_IDLE_TRIES 3u"),
    ("route", "route-with-ssid", I, "return idle && have_req && kept_ssid_len == 0u &&", "return idle && have_req && kept_ssid_len < 64u &&"),
    ("route", "route-while-pending", I, "&& !kept_joined && !kept_down;", "&& !kept_joined && kept_down <= 1;"),
    ("route", "route-when-joined", I, "&& !kept_joined && !kept_down;", "&& kept_joined <= 1 && !kept_down;"),
    ("route", "route-not-idle", I, "return idle && have_req", "return (idle || have_req) && have_req"),
    # the store judge
    ("judge", "evmask-without-idle", W, "\tif (!w->idle) {\n\t\treturn \"L2 event_msgs_ext: only", "\tif (0) {\n\t\treturn \"L2 event_msgs_ext: only"),
    ("judge", "evmask-last-byte-free", W, "\t\tif (b != want[i]) { return \"L2 event_msgs_ext payload", "\t\tif (b != want[i] && i + 1u < SWI_EVMASK_LEN) { return \"L2 event_msgs_ext payload"),
    ("judge", "evmask-offset", W, "swl25w_pbyte(w, 15u + i, &b)", "swl25w_pbyte(w, 14u + i, &b)"),
    ("judge", "evmask-row-len", W, "SWI_EVMASK_IOLEN, SWL25W_CHK_EVMASK }", "46u, SWL25W_CHK_EVMASK }"),
    ("judge", "evmask-unchecked", W, "\t\t\tcase SWL25W_CHK_EVMASK: return swl25w_chk_evmask(w);\n", ""),
    ("judge", "join-any-bssid-with-request", W, "\t\treq &= b == w->jbssid[i];\n", ""),
    ("judge", "join-request-ignored", W, "\tif (!wild && !known && !req) {", "\tif (!wild && !known) {"),
    ("judge", "join-request-without-flag", W, "known = w->bssid_set, req = w->jbssid_set;", "known = w->bssid_set, req = 1u;"),
    # the idle radio
    ("radio", "route-as-same", R, "const int rc = swr_join_switch(s, j, 0);", "const int rc = swr_join_switch(s, j, 1);"),
    ("radio", "no-wpa2-sec", R, "\t\t\ts->kept.sec = SWSTA_SEC_WPA2_PSK;\t/* the only security", "\t\t\t(void)0;\t/* the only security"),
    ("radio", "idle-not-powered", R, "\ts->idle = 1;\n\ts->on = 1;", "\ts->idle = 1;"),
    ("radio", "fail-posts-success", R, "ev.result = SWI_ASSOC_FAIL;", "ev.result = 0;"),
    ("radio", "fail-without-join", R, "\tif (!s->idle || !s->kept_down || s->kept.joined) {", "\tif (!s->idle || s->kept.joined) {"),
    ("radio", "fail-keeps-pending", R, "\ts->kept_down = 0;\n\ts->sw_active = 0;\n\ts->left = 0;\n\ts->idle_fails++;", "\ts->sw_active = 0;\n\ts->left = 0;\n\ts->idle_fails++;"),
    ("radio", "fail-keeps-ssid", R, "\tSWSTA_MEMSET(&s->kept, 0, sizeof s->kept);\n\ts->kept_down = 0;\n\ts->sw_active = 0;", "\ts->kept_down = 0;\n\ts->sw_active = 0;"),
]


def run(cmd, timeout=300):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)


def stacked(work):
    """The four headers as the whole stack leaves them (dict name -> text); raises on a tool failure."""
    d = os.path.join(work, "stack")
    r = run([sys.executable, "-I", TOOL, "--out", d] + list(HDR_FILES))
    if r.returncode != 0:
        raise RuntimeError("wlan-stack-hdrs: " + (r.stdout + r.stderr).strip().splitlines()[-1])
    return {h: open(os.path.join(d, h), encoding="utf-8").read() for h in HDR_FILES}


def build_and_run(hdrs, tag, work):
    d = os.path.join(work, tag)
    os.makedirs(d)
    for name, text in hdrs.items():
        with open(os.path.join(d, name), "w", encoding="utf-8") as fh:
            fh.write(text)
    shutil.copy(os.path.join(SHIM, TEST), d)
    exe = os.path.join(d, "t")
    c = run(["gcc", "-O1", "-Wall", "-Wextra", "-Werror", "-D_GNU_SOURCE", "-I" + d, "-o", exe, os.path.join(d, TEST)])
    if c.returncode:
        return "build", next((x for x in c.stderr.splitlines() if "error" in x), "build failed")[-110:]
    r = run([exe])
    if r.returncode != 0 or "RESULT: PASS" not in r.stdout:
        first = next((x for x in (r.stderr + r.stdout).splitlines() if "FAIL" in x or "runtime error" in x), "rc=%d" % r.returncode)
        return "run", first.strip()[:100]
    return "", ""


def main():
    with tempfile.TemporaryDirectory(prefix="idlemut-") as work:
        try:
            srcs = stacked(work)
        except RuntimeError as e:
            print("RESULT: FAIL wlan_idle_mutants (%s)" % e)
            return 1
        lane, msg = build_and_run(srcs, "real", work)
        if lane:
            print("RESULT: FAIL wlan_idle_mutants (the unmutated test does not pass: %s: %s)" % (lane, msg))
            return 1
        jobs = []
        for clause, name, hdr, old, new in MUTANTS:
            if srcs[hdr].count(old) != 1:
                print("RESULT: FAIL wlan_idle_mutants (mutant %s: pattern occurs %d times in the stacked %s, must be exactly once)" % (name, srcs[hdr].count(old), hdr))
                return 1
            mut = dict(srcs)
            mut[hdr] = srcs[hdr].replace(old, new)
            jobs.append((clause, name, mut, "m%03d" % len(jobs)))
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, os.cpu_count() or 2)) as ex:
            results = list(ex.map(lambda j: build_and_run(j[2], j[3], work), jobs))
    survived = []
    for (clause, name, _t, _tag), (lane, msg) in zip(jobs, results):
        print("%-8s %-34s %s" % ("KILLED" if lane else "SURVIVED", name, ("%s: %s" % (lane, msg)) if lane else ""))
        if not lane:
            survived.append(name)
    if survived:
        print("RESULT: FAIL wlan_idle_mutants (%d of %d mutants survived: %s)" % (len(survived), len(jobs), ", ".join(survived)))
        return 1
    print("RESULT: PASS wlan_idle_mutants (null mutant survives; all %d mutants killed)" % len(jobs))
    return 0


class TestWlanIdleMutants(unittest.TestCase):
    """The gate's unit step discovers test_*.py with unittest: one test = the whole table; the RESULT line is on stdout."""

    def test_every_mutant_fails_the_host_test(self):
        self.assertEqual(main(), 0)


if __name__ == "__main__":
    sys.exit(main())
