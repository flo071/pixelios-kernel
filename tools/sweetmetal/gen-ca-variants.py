#!/usr/bin/env python3
"""Generate ca_var.h: SPIR-V of CoreAnimation's specialised uber shaders and how to push their arguments.

  tools/sweetmetal/gen-ca-variants.py --from-log LOG... --variants VARIANTS.json
      collect the function-constant sets CA asked for ("FC <n> <function> @<offset>: ..." lines that
      SweetMetal logs per process) into VARIANTS.json (merged with what is already there)
  tools/sweetmetal/gen-ca-variants.py --variants VARIANTS.json --metal2vulkan BIN --metallib FILE
      --profile FILE --out HEADER [--workdir DIR]
      translate every vertex x fragment variant pair of PAIRS and write the header

CA composites with one pair, fixed_vert_lph_spc + fixed_frag_lph_cph, specialised by ~60 named Metal
function constants (fc_has_image_0A, fc_blend_function, ...). Translated without them the fragment module
has no texture access at all, so each set CA uses is translated on its own. A fragment module's push
fields start where its vertex module's end, so modules are made per pair (cross product of the variants
seen for each function).

A variant is keyed by the FNV-1a 64 hash of its canonical constant string: the constants sorted by name,
each "name=Type:value;" with Type the MTLDataType suffix and value without spaces - the same string
SweetMetal builds from [MTLFunctionConstantValues description] at run time (smtl_fc_hash).

The modules use metal2vulkan's identity binding domains (docs/API.md section 5, docs/RESOURCE-ID.md of the
translator): buffer slots are device addresses in push constants, textures and samplers indices into set
1's arrays. Each pair's push fields (offset, kind, slot) come from the translator's --emit-meta and land in
the header; a pair with a field kind SweetMetal does not fill, or with set-1 bindings other than the
sampled-image (0) and sampler (2) arrays, is left out with a note.

The header and the variants file are generated from the user's own root image and device logs, never
committed.
"""

import argparse
import json
import os
import re
import subprocess
import sys

PAIRS = [('fixed_vert_lph_spc', 'fixed_frag_lph_cph', 'BGRA8Unorm')]
# Pairs whose fields pass the 128-byte push window of the runtime floor: translated with --wide-profile, the
# floor with maxPushConstantsSize 256 (PanVK's value, mesa src/panfrost/vulkan/panvk_vX_physical_device.c), so
# they push everything and need no parameter block in memory (PushField::ArgumentTableAddress, which SweetMetal
# does not fill). SweetMetal's CA pipeline layout pushes 256 bytes.
WIDE_PAIRS = {('variable_blur_vert_lph', 'variable_blur_frag_lph')}
# CA's pairs without function constants (backboardd's blur, material and display passes, run
# cycle-20261218T064111Z): one translation each, keyed by hash 0 on both sides.
PLAIN_PAIRS = [(v, f, 'BGRA8Unorm') for v, f in (
    ('downsample_blur_vert_lph', 'downsample_4_frag_lph'),
    ('downsample_blur_vert_lph', 'downsample_8_frag_lph'),
    ('downsample_blur_vert_lph', 'single_pass_blur_3_lph'),
    ('downsample_blur_vert_lph', 'narrow_blur_7_frag_lph'),
    ('downsample_blur_vert_lph', 'narrow_blur_11_frag_lph'),
    ('downsample_blur_vert_lph', 'narrow_blur_15_frag_lph'),
    ('downsample_blur_vert_lph', 'narrow_blur_19_frag_lph'),
    ('downsample_blur_vert_lph', 'narrow_blur_23_frag_lph'),
    ('downsample_blur_vert_lph', 'narrow_blur_27_frag_lph'),
    ('variable_blur_vert_lph', 'variable_blur_frag_lph'),
    ('downsample_blur_vert_lph', 'variable_blur_downsample_frag_lph'),
    ('std_vert1_lph', 'luma_boost_lph'),
    ('std_vert1_lph', 'inplace_copy_lph'),
    ('std_vert1_lph', 'home_affordance_base_lph'),
    ('std_vert1_lph', 'display_overdrive_srgb_sampler_lph'),
    ('std_vert1_lph', 'display_overdrive_lut_gen_lph'),
    ('std_vert0_lph', 'p3_clamp_lph'),
    ('std_vert0_lph', 'harmony_lph'),
    ('path_blit_vert_lph', 'attachment_clear_frag_lph'),
)]

# Four Float4 attributes at 16-byte steps: a translated module's input location L reads the attribute at
# offset 16*k, i.e. Metal attribute k (the translator numbers the locations it keeps densely).
VERTEX_DESCRIPTOR = {
    'layouts': {'0': {'stride': 64, 'step_function': 'PerVertex', 'step_rate': 1}},
    'attributes': {str(k): {'format': 'Float4', 'offset': 16 * k, 'buffer_index': 0} for k in range(4)},
}

FIELD_KINDS = {'SlotGuestBase': 0, 'FetchedColor': 1, 'ConstexprSampler': 2, 'ZeroAddress': 3, 'SlotBounds': 4}
SLOT_CLASSES = {'Buffer': 0, 'Texture': 1, 'Sampler': 2}
STAGES = {'Vertex': 0, 'Fragment': 1}

LINE = re.compile(r'\[(\d+) ([\w.-]+)\] FC (\d+) (\S+) @(\d+): (.*)$')
FCV = re.compile(r'\[(\d+) ([\w.-]+)\] FCV ([0-9a-f]{16}) (\S+) n=(\d+)( full)? @(\d+): (.*)$')
ENTRY = re.compile(r'(\w+)=(\w+):([^;]*);')
CONST = re.compile(r'name: (\w+); type: MTLDataType(\w+); value: \(([^)]*)\)')


def canon(values):
    return ''.join('%s=%s:%s;' % (n, t, v.replace(' ', '')) for n, (t, v) in sorted(values.items()))


def fnv1a64(s):
    h = 0xcbf29ce484222325
    for b in s.encode():
        h = ((h ^ b) * 0x100000001b3) & 0xffffffffffffffff
    return h


def collect(logs, path):
    known = json.load(open(path)) if os.path.exists(path) else {}
    for log in logs:
        pieces, fcv = {}, {}
        for line in open(log, errors='replace'):
            if line.startswith('|'):
                continue
            m = FCV.search(line.rstrip('\n'))
            if m:
                pid, _proc, h, fn, n, full, off, txt = m.groups()
                fcv.setdefault((pid, h, fn, int(n), bool(full)), {})[int(off)] = txt
                continue
            m = LINE.search(line.rstrip('\n'))
            if m:
                pid, _proc, i, fn, off, txt = m.groups()
                pieces.setdefault((pid, i, fn), {})[int(off)] = txt
        for (_pid, _i, fn), d in pieces.items():
            # only an unbroken run from offset 0 to the end of the description counts: a lost log line
            # would otherwise give a variant with constants missing
            text, want = '', 0
            for off in sorted(d):
                if off != want:
                    break
                text += d[off]
                want += 200
            if ' | newIndexedConstantArray' not in text:
                continue
            values = {n: (t, v) for n, t, v in CONST.findall(text.split(' | newIndexedConstantArray')[0])}
            if not values:
                continue
            known.setdefault(fn, {})[canon(values)] = values
        # compact FCV lines (SweetMetal smtl_fc_hash): the first variant of a function per process lists every
        # constant, later ones only the non-zero values; the rest are zeros of the template's shape. A variant
        # whose rebuilt canonical string does not hash to the logged value is dropped.
        texts = {}
        for (_pid, h, fn, n, full), d in fcv.items():
            text, want = '', 0
            for off in sorted(d):
                if off != want:
                    break
                text += d[off]
                want += 200
            texts.setdefault((h, fn, n, full), set()).add(text)
        templates = {}
        for (h, fn, n, full), ts in texts.items():
            for t in ts:
                vals = {k: (ty, v) for k, ty, v in ENTRY.findall(t)}
                if full and len(vals) == n and '%016x' % fnv1a64(canon(vals)) == h:
                    templates[fn] = vals
                    known.setdefault(fn, {})[canon(vals)] = vals
        for fn, vals in known.items():	# a template from an earlier log
            if fn not in templates and vals:
                templates[fn] = max(vals.values(), key=len)
        bad = 0
        for (h, fn, n, full), ts in texts.items():
            if full or fn not in templates:
                continue
            for t in ts:
                vals = {k: (ty, '0' if ',' not in v else ','.join('0' * (v.count(',') + 1)))
                        for k, (ty, v) in templates[fn].items()}
                vals.update({k: (ty, v) for k, ty, v in ENTRY.findall(t)})
                if len(vals) == n and '%016x' % fnv1a64(canon(vals)) == h:
                    known.setdefault(fn, {})[canon(vals)] = vals
                    break
            else:
                bad += 1
        if bad:
            print('gen-ca-variants: %s: %u compact variants did not rebuild' % (log, bad), file=sys.stderr)
    json.dump(known, open(path, 'w'), indent=1, sort_keys=True)
    for fn in sorted(known):
        print('gen-ca-variants: %s: %u variants' % (fn, len(known[fn])))


def args_of(values):
    a = []
    for n, (t, v) in sorted(values.items()):
        a += ['--constant', '%s:%s:%s' % (n, t.lower(), v.replace(' ', ''))]
    return a


def words(path):
    b = open(path, 'rb').read()
    return [int.from_bytes(b[i:i + 4], 'little') for i in range(0, len(b), 4)]


def emit_words(f, ident, w):
    f.write('static const uint32_t %s[] = {\n' % ident)
    for i in range(0, len(w), 8):
        f.write('\t' + ', '.join('0x%08x' % x for x in w[i:i + 8]) + ',\n')
    f.write('};\n')


def fields_of(meta):
    out = []
    for p in meta['interface']['push']:
        for x in p['fields']:
            if isinstance(x['field'], str):
                kind, body = x['field'], {}
            else:
                (kind, body), = x['field'].items()
            if kind not in FIELD_KINDS or 'Push' not in x['loc']:
                return None, 'push field %s at %s' % (kind, x['loc'])
            stage = STAGES[p['stage']]
            cls, index, extra = 0, 0, 0
            if kind in ('SlotGuestBase', 'SlotBounds'):
                if body['class'] not in SLOT_CLASSES:
                    return None, 'slot class %s' % body['class']
                cls, index = SLOT_CLASSES[body['class']], body['index']
            elif kind == 'FetchedColor':
                if body.get('texels') != 'Float':
                    return None, 'FetchedColor texels %s' % body.get('texels')
                index = body['color']
            elif kind == 'ConstexprSampler':
                constexpr = body['sampler'].get('Constexpr')
                if constexpr is None or body.get('compare') or body.get('integer'):
                    return None, 'ConstexprSampler %s' % json.dumps(body)
                extra = constexpr[0] & 0xffffffff	# address modes and filters (sampler.rs of the translator)
            out.append((stage, FIELD_KINDS[kind], cls, index, x['loc']['Push']['offset'], x['size'], extra))
    return out, None


def translate(a, work, vd, vname, vvals, fname, fvals, fmt, base):
    if a.no_dither and fvals.get('fc_has_noise_tex', ('', '0'))[1] == '1':
        # CA's dither (a 32x32 noise texture times a noise scale) left out: the variant keeps its hash, so the
        # draw runs the same pass without it (diagnosis of the checker pattern of run cycle-20261218T065428Z)
        fvals = dict(fvals)
        fvals['fc_has_noise_tex'] = (fvals['fc_has_noise_tex'][0], '0')
        if 'fc_has_noise_scale' in fvals:
            fvals['fc_has_noise_scale'] = (fvals['fc_has_noise_scale'][0], '0')
        if 'fc_noise_width' in fvals:
            fvals['fc_noise_width'] = (fvals['fc_noise_width'][0], '0')
    wide = (vname, fname) in WIDE_PAIRS and a.wide_profile
    cmd = [a.metal2vulkan, a.metallib, base + '.spv', '--profile', a.wide_profile if wide else a.profile,
           '--function', vname,
           '--fragment', fname, '--color-format', '0:' + fmt, '--vertex-descriptor', vd,
           '--emit-meta', base + '.json'] + args_of(vvals) + args_of(fvals)
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0 or 'PASS' not in (r.stdout + r.stderr):
        return None, (r.stdout + r.stderr).strip().splitlines()[-1:]
    meta = json.load(open(base + '.json'))
    for s in meta['layout']['sets']:
        for b in s['bindings']:
            if b.get('variables', 0) and not (s['set'] == 1 and b['binding'] in (0, 2)):
                return None, 'set %u binding %u' % (s['set'], b['binding'])
    fields, why = fields_of(meta)
    if fields is None:
        return None, why
    end = 0
    for p in meta['interface']['push']:
        if p['push_range'] is not None:
            end = max(end, p['push_range'][0] + p['push_range'][1])
        if p['tail_word'] is not None:
            end = max(end, p['tail_word'] + 4)
    if end > (256 if wide else 128):
        return None, 'push end %u' % end
    loc = [-1] * 16
    for at in meta['vertex_input']['attributes']:
        loc[at['offset'] // 16] = at['location']
    return (fields, end, loc), None


def generate(a):
    known = json.load(open(a.variants))
    work = a.workdir or (a.out + '.work')
    os.makedirs(work, exist_ok=True)
    vd = os.path.join(work, 'vertex.json')
    json.dump(VERTEX_DESCRIPTOR, open(vd, 'w'))
    entries, skipped = [], 0
    with open(a.out + '.tmp', 'w') as f:
        f.write('/* generated by tools/sweetmetal/gen-ca-variants.py from %s; do not edit */\n' % a.metallib)
        f.write('struct ca_var_field { uint8_t stage, kind, cls, index; uint16_t offset, size; uint32_t extra; };\n')
        jobs = [(vname, vkey, vvals, fname, fkey, fvals, fmt)
                for vname, fname, fmt in PAIRS
                for vkey, vvals in sorted(known.get(vname, {}).items())
                for fkey, fvals in sorted(known.get(fname, {}).items())]
        jobs += [(vname, None, {}, fname, None, {}, fmt) for vname, fname, fmt in PLAIN_PAIRS]
        if True:
            for vname, vkey, vvals, fname, fkey, fvals, fmt in jobs:
                vh = fnv1a64(vkey) if vkey is not None else 0
                fh = fnv1a64(fkey) if fkey is not None else 0
                if True:
                    n = len(entries)
                    base = os.path.join(work, 'v%u' % n)
                    res, why = translate(a, work, vd, vname, vvals, fname, fvals, fmt, base)
                    if res is None:
                        skipped += 1
                        print('gen-ca-variants: skipped %s %016x + %s %016x: %s' %
                              (vname, vh, fname, fh, why), file=sys.stderr)
                        continue
                    fields, end, loc = res
                    emit_words(f, 'ca_var_v%u' % n, words(base + '.vert.spv'))
                    emit_words(f, 'ca_var_f%u' % n, words(base + '.frag.spv'))
                    f.write('static const struct ca_var_field ca_var_fields%u[] = {\n' % n)
                    for fl in fields:
                        f.write('\t{ %u, %u, %u, %u, %u, %u, 0x%x },\n' % fl)
                    if not fields:
                        f.write('\t{ 0, 0, 0, 0, 0, 0, 0 },\n')
                    f.write('};\n')
                    entries.append((vname, vh, fname, fh, n, len(fields), end, loc))
        f.write('struct ca_var_entry { const char *vname; uint64_t vhash; const char *fname; uint64_t fhash;\n'
                '\tconst uint32_t *vw; unsigned vsz; const uint32_t *fw; unsigned fsz;\n'
                '\tconst struct ca_var_field *fields; unsigned field_count; unsigned push_end; int8_t loc[16]; };\n')
        f.write('static const struct ca_var_entry ca_var[] = {\n')
        for vname, vh, fname, fh, n, nf, end, loc in entries:
            f.write('\t{ "%s", 0x%016xull, "%s", 0x%016xull, ca_var_v%u, sizeof(ca_var_v%u), ca_var_f%u, '
                    'sizeof(ca_var_f%u), ca_var_fields%u, %u, %u, { %s } },\n' %
                    (vname, vh, fname, fh, n, n, n, n, n, nf, end, ', '.join(str(x) for x in loc)))
        if not entries:
            f.write('\t{ 0 },\n')
        f.write('};\n')
        f.write('static const unsigned ca_var_count = %u;\n' % len(entries))
    os.replace(a.out + '.tmp', a.out)
    print('gen-ca-variants: %u pairs (%u skipped) -> %s' % (len(entries), skipped, a.out))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--from-log', nargs='+')
    ap.add_argument('--variants', required=True)
    ap.add_argument('--metal2vulkan')
    ap.add_argument('--metallib')
    ap.add_argument('--profile')
    ap.add_argument('--wide-profile', help='profile with a 256-byte push window, for WIDE_PAIRS')
    ap.add_argument('--out')
    ap.add_argument('--workdir')
    ap.add_argument('--no-dither', action='store_true',
                    help='translate the variants that sample the noise texture without it, under the same hash')
    a = ap.parse_args()
    if a.from_log:
        collect(a.from_log, a.variants)
        return
    if not (a.metal2vulkan and a.metallib and a.profile and a.out):
        sys.exit('gen-ca-variants: --metal2vulkan, --metallib, --profile and --out are needed to generate')
    generate(a)


if __name__ == '__main__':
    main()
