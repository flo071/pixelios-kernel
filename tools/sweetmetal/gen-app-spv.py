#!/usr/bin/env python3
"""Generate app_spv.h: SPIR-V for every function of app/framework Metal libraries (stage M6).

  tools/sweetmetal/gen-app-spv.py --metal2vulkan BIN --llvm-dis BIN --out HEADER --workdir DIR TAG=METALLIB...

TAG names the library the functions come from (the framework directory, e.g. ActivityRingsUI.framework); the
plugin matches it against the path of the library a pipeline archive (.pipelinelib) names, so generic names
such as `vertex_shader` cannot collide between libraries.

Each function's AIR bitcode is cut out of the MTLB container (function list tags NAME/TYPE/OFFT/MDSZ; the
bitcode section offset is the u64 at header offset 0x48 [obs: ActivityRingsUI default.metallib, 20H392]) and
translated alone with the crates.io metal2vulkan 0.1.0 CLI (`metal2vulkan in.air out.spv --stage vertex|fragment`;
it needs METAL2VULKAN_LLVM_DIS, llvm-dis 21 reads this AIR). That CLI puts Metal buffer arguments in set 0 at
binding = buffer index and texture/sampler 0 at bindings 32/33; a vertex and a fragment buffer may share an index,
so fragment modules get their buffer bindings (< 32) moved up by 16 here (OpDecorate Binding rewrite). The
plugin's app layout (vk/sweet_vk.c app_pipeline_layout) has exactly these bindings.

The header lands in the build's out/ directory and is not committed (generated from the user's own root image).
"""
import argparse
import os
import struct
import subprocess
import sys

FRAG_BUF_BASE = 16
TYPE_STAGE = {0: 'vertex', 1: 'fragment'}	# MTLB TYPE tag: 0 vertex, 1 fragment, 2 kernel [obs]


def mtlb_functions(path):
    d = open(path, 'rb').read()
    if d[:4] != b'MTLB':
        sys.exit('gen-app-spv: %s is not an MTLB container' % path)
    bc0 = struct.unpack_from('<Q', d, 0x48)[0]
    out = []
    i = d.find(b'NAME')
    while 0 <= i < len(d) and d[i:i + 4] == b'NAME':
        o = i
        name = ftype = offt = size = None
        while True:
            tag = d[o:o + 4]
            if tag == b'ENDT':
                o += 8	# ENDT, then the next entry's u32 length
                break
            n = struct.unpack_from('<H', d, o + 4)[0]
            v = d[o + 6:o + 6 + n]
            if tag == b'NAME':
                name = v.split(b'\0')[0].decode('latin1')
            elif tag == b'TYPE':
                ftype = v[0]
            elif tag == b'OFFT':
                offt = struct.unpack_from('<3Q', v)
            elif tag == b'MDSZ':
                size = struct.unpack_from('<Q', v)[0]
            o += 6 + n
        if name is not None and offt is not None and size is not None:
            out.append((name, ftype, d[bc0 + offt[2]:bc0 + offt[2] + size]))
        i = o
    return out


def remap_fragment_bindings(words):
    """OpDecorate (opcode 71) <id> Binding (33) <n>: n < 32 -> n + FRAG_BUF_BASE."""
    w = list(words)
    i = 5
    moved = 0
    while i < len(w):
        op = w[i] & 0xffff
        cnt = w[i] >> 16
        if cnt == 0:
            break
        if op == 71 and cnt == 4 and w[i + 2] == 33 and w[i + 3] < 32:
            w[i + 3] += FRAG_BUF_BASE
            moved += 1
        i += cnt
    return w, moved


def emit(f, ident, w):
    f.write('static const uint32_t %s[] = {\n' % ident)
    for i in range(0, len(w), 6):
        f.write('\t' + ', '.join('0x%08xu' % x for x in w[i:i + 6]) + ',\n')
    f.write('};\n')


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--metal2vulkan', required=True)
    ap.add_argument('--llvm-dis', required=True)
    ap.add_argument('--out', required=True)
    ap.add_argument('--workdir', required=True)
    ap.add_argument('libs', nargs='*', help='TAG=METALLIB')
    a = ap.parse_args()

    os.makedirs(a.workdir, exist_ok=True)
    env = dict(os.environ, METAL2VULKAN_LLVM_DIS=a.llvm_dis,
               METAL2VULKAN_REPRO_DIR=os.path.join(a.workdir, 'repros'))
    entries = []	# (tag, name, stage, ident, words)
    failed = 0
    for spec in a.libs:
        tag, _, path = spec.partition('=')
        for name, ftype, bc in mtlb_functions(path):
            stage = TYPE_STAGE.get(ftype)
            if stage is None:
                continue
            base = os.path.join(a.workdir, '%s.%s' % (tag, name))
            open(base + '.air', 'wb').write(bc)
            r = subprocess.run([a.metal2vulkan, base + '.air', base + '.spv', '--stage', stage],
                               capture_output=True, text=True, env=env)
            msg = (r.stdout + r.stderr).strip().splitlines()
            if r.returncode != 0 or not msg or 'PASS' not in msg[-1]:
                failed += 1
                print('gen-app-spv: %s %s (%s) failed: %s' % (tag, name, stage, msg[-1:]), file=sys.stderr)
                continue
            d = open(base + '.spv', 'rb').read()
            w = [struct.unpack_from('<I', d, i)[0] for i in range(0, len(d), 4)]
            if stage == 'fragment':
                w, _moved = remap_fragment_bindings(w)
            entries.append((tag, name, 0 if stage == 'vertex' else 1, 'app_spv_%u' % len(entries), w))

    with open(a.out, 'w') as f:
        f.write('/* generated by tools/sweetmetal/gen-app-spv.py; do not edit, do not commit */\n')
        f.write('struct app_spv_entry { const char *lib; const char *name; int stage; const uint32_t *words; unsigned size; };\n')
        for _t, _n, _s, ident, w in entries:
            emit(f, ident, w)
        f.write('static const struct app_spv_entry app_spv[] = {\n')
        for tag, name, stage, ident, _w in entries:
            f.write('\t{ "%s", "%s", %d, %s, sizeof(%s) },\n' % (tag, name, stage, ident, ident))
        if not entries:
            f.write('\t{ 0, 0, 0, 0, 0 },\n')
        f.write('};\n')
        f.write('static const unsigned app_spv_count = %u;\n' % len(entries))
    print('gen-app-spv: %u modules, %u failed -> %s' % (len(entries), failed, a.out))


if __name__ == '__main__':
    main()
