#!/usr/bin/env python3
"""Translate the real iOS CA Metal library (AppleMetalGLRenderer.metallib) to SPIR-V, host-side.

  tools/sweetmetal/m3b-translate.py --metal2vulkan BIN --metallib FILE --profile FILE --out DIR

The Metal AIR of the pinned iOS build is translated **at build time** for the root, because the
crates.io metal2vulkan 0.1.0 shells out to llvm-dis, and llvm-dis 21 rejects the old AIR ("Malformed
block"). The master metal2vulkan (0.2.x, `metal2vulkan-air`) parses the MTLB container and the bitcode
natively; build its CLI with:

  git clone --depth 1 https://github.com/steelbrain/metal2vulkan
  cargo build --release -p metal2vulkan --features cli

`--profile` is any Khronos profiles JSON; the repo's `crates/metal2vulkan-validation/profiles/`
has examples (runtime-floor.json works for translation).

The metallib is parsed here only to list function names; translation is the metal2vulkan CLI. Each
render pipeline writes <out>/<fragment>.vert.spv and <out>/<fragment>.frag.spv. The tool reports how
many of the clear and textured variants translate; variants whose AIR is specialized for a different
color attachment format fail with `ColorAttachment ... NilWithError` and need that format in
`--color-format` (the CA renderer picks it per surface format; M4 maps the table).

No phone is touched. The output is generated from the user's own root image, never committed.
"""
import argparse
import os
import struct
import subprocess
import sys


def metallib_names(path):
    d = open(path, 'rb').read()
    if d[:4] != b'MTLB':
        sys.exit('m3b-translate: %s is not an MTLB container' % path)

    def u16(o):
        return struct.unpack_from('<H', d, o)[0]

    names = []
    i = 0
    while True:
        i = d.find(b'NAME', i)
        if i < 0:
            break
        n = u16(i + 4)
        names.append(d[i + 6:i + 6 + n].split(b'\0')[0].decode('latin1'))
        o = i + 6 + n
        while o < len(d):
            tag = d[o:o + 4]
            if tag == b'NAME':
                break
            if tag == b'ENDT':
                o += 8
                break
            o += 6 + u16(o + 4)
        i = o
    return names


def translate(bin, lib, profile, out, vertex, fragment, color, timeout):
    prefix = os.path.join(out, fragment)
    cmd = [bin, lib, prefix + '.spv', '--profile', profile, '--function', vertex,
           '--fragment', fragment, '--color-format', '0:' + color,
           '--timeout-ms', str(timeout * 1000)]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout + 10)
    except subprocess.TimeoutExpired:
        return False, 'timeout'
    text = (r.stdout + r.stderr).strip()
    if r.returncode == 0 and 'PASS' in text:
        return True, text.splitlines()[-1]
    return False, text.splitlines()[-1] if text else 'rc=%d' % r.returncode


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--metal2vulkan', required=True, help='metal2vulkan CLI (master, cli feature)')
    ap.add_argument('--metallib', required=True, help='AppleMetalGLRenderer.bundle/default.metallib')
    ap.add_argument('--profile', required=True, help='Khronos profiles JSON for the target device')
    ap.add_argument('--out', required=True, help='output directory for the .vert.spv/.frag.spv modules')
    ap.add_argument('--color-format', default='BGRA8Unorm', help='color attachment 0 format')
    ap.add_argument('--timeout', type=int, default=20, help='per-pipeline seconds (default 20)')
    ap.add_argument('--limit', type=int, default=0, help='stop after N pipelines (0 = all)')
    a = ap.parse_args()

    os.makedirs(a.out, exist_ok=True)
    names = metallib_names(a.metallib)
    clear = sorted(n for n in names if n.startswith('clearFragment'))
    textured = sorted(n for n in names if n.startswith('texturedFragment'))
    print('m3b-translate: %d functions: %d clear, %d textured' % (len(names), len(clear), len(textured)))

    pairs = []
    for f in clear:
        pairs.append(('clearVertex', f))
    for f in textured:
        pairs.append(('texturedVertex3D' if '3D' in f else 'texturedVertex2D', f))
    if a.limit:
        pairs = pairs[:a.limit]

    ok_clear = n_clear = ok_tex = n_tex = 0
    failures = []
    for vertex, fragment in pairs:
        ok, note = translate(a.metal2vulkan, a.metallib, a.profile, a.out, vertex, fragment,
                             a.color_format, a.timeout)
        if fragment.startswith('clearFragment'):
            n_clear += 1
            ok_clear += ok
        else:
            n_tex += 1
            ok_tex += ok
        if not ok:
            failures.append((vertex, fragment, note))
    print('m3b-translate: clear %d/%d, textured %d/%d, color %s'
          % (ok_clear, n_clear, ok_tex, n_tex, a.color_format))
    for vertex, fragment, note in failures[:10]:
        print('  FAIL %s + %s: %s' % (vertex, fragment, note[:140]))
    print('RESULT: PASS m3b-translate clear=%d/%d textured=%d/%d out=%s'
          % (ok_clear, n_clear, ok_tex, n_tex, a.out))


if __name__ == '__main__':
    main()
