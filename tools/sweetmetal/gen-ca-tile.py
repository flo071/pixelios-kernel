#!/usr/bin/env python3
"""Tile-image framebuffer fetch for the CA variants (2026-12-27).

Reads a generated ca_var.h (gen-ca-variants.py) and writes ca_var_tile.h: for every fragment module whose variant
reads colour attachment 0 (a FetchedColor push field: metal2vulkan's shader fetches the texel at gl_FragCoord from
the sampled-image element whose index that push field holds, SweetMetal index 30, a copy of the target made before
the draw), a copy in which that fetch is a tile image read instead (SPV_EXT_shader_tile_image,
OpColorAttachmentReadEXT of colour attachment `color`). The draw then reads the pixel from the tile buffer in
rasterization order (VK_EXT_shader_tile_image: colour reads are coherent), so it needs no copy and no end of its
render pass. Only an OpImageFetch whose image comes from an access chain indexed by a value derived (through
OpSelect) from the FetchedColor push member is replaced; a module where none is found is left out.

usage: gen-ca-tile.py ca_var.h ca_var_tile.h   (prints RESULT: PASS/FAIL)
"""
import re
import struct
import subprocess
import sys
import tempfile

OP_CAPABILITY, OP_EXTENSION, OP_EXTINSTIMPORT, OP_ENTRYPOINT = 17, 10, 11, 15
OP_DECORATE, OP_MEMBERDECORATE, OP_TYPEFLOAT, OP_TYPEIMAGE, OP_TYPEPOINTER = 71, 72, 22, 25, 32
OP_VARIABLE, OP_LOAD, OP_ACCESSCHAIN, OP_INBOUNDSACCESSCHAIN, OP_SELECT, OP_IMAGEFETCH = 59, 61, 65, 66, 169, 95
OP_CONSTANT, OP_FUNCTION, OP_COPYOBJECT = 43, 54, 83
OP_COLORATTACHMENTREADEXT = 4160
CAP_TILEIMAGECOLORREAD = 4166
DIM_TILEIMAGEDATA = 4173
SC_TILEIMAGE, SC_PUSHCONSTANT = 4172, 9
DEC_OFFSET, DEC_LOCATION = 35, 30


def words_of(name, s):
    m = re.search(r'static const uint32_t %s\[\] = \{(.*?)\};' % re.escape(name), s, re.S)
    return [int(x, 16) for x in re.findall(r'0x[0-9a-fA-F]+', m.group(1))] if m else None


def insts(w):
    i = 5
    while i < len(w):
        n, op = w[i] >> 16, w[i] & 0xffff
        if n == 0:
            raise ValueError('zero-length instruction at %d' % i)
        yield i, op, w[i:i + n]
        i += n


def lit_string(s):
    b = s.encode() + b'\0'
    b += b'\0' * (-len(b) % 4)
    return list(struct.unpack('<%dI' % (len(b) // 4), b))


def rewrite(w, fetch_offset, color):
    """the module with its colour-attachment fetches as tile image reads, and how many it replaced"""
    bound = w[3]
    push_vars, push_struct_of, member_off, consts = set(), {}, {}, {}
    float32 = None
    ptr_pointee = {}
    for _, op, ins in insts(w):
        if op == OP_MEMBERDECORATE and ins[3] == DEC_OFFSET:
            member_off[(ins[1], ins[2])] = ins[4]
        elif op == OP_TYPEPOINTER:
            ptr_pointee[ins[1]] = (ins[2], ins[3])
        elif op == OP_VARIABLE and ins[3] == SC_PUSHCONSTANT:
            push_vars.add(ins[2])
            push_struct_of[ins[2]] = ptr_pointee[ins[1]][1]
        elif op == OP_CONSTANT and len(ins) == 4:
            consts[ins[2]] = ins[3]
        elif op == OP_TYPEFLOAT and ins[2] == 32:
            float32 = ins[1]
    if float32 is None:
        return None, 0
    # loads of the FetchedColor member, then everything an OpSelect makes of them
    chains, derived = set(), set()
    for _, op, ins in insts(w):
        if op in (OP_ACCESSCHAIN, OP_INBOUNDSACCESSCHAIN) and ins[3] in push_vars and len(ins) == 5:
            st = push_struct_of[ins[3]]
            if consts.get(ins[4]) is not None and member_off.get((st, consts[ins[4]])) == fetch_offset:
                chains.add(ins[2])
    for _, op, ins in insts(w):
        if op == OP_LOAD and ins[3] in chains:
            derived.add(ins[2])
    grew = True
    while grew:
        grew = False
        for _, op, ins in insts(w):
            if op == OP_SELECT and ins[2] not in derived and (ins[4] in derived or ins[5] in derived):
                derived.add(ins[2])
                grew = True
            elif op == OP_COPYOBJECT and ins[3] in derived and ins[2] not in derived:
                derived.add(ins[2])
                grew = True
    img_chains, imgs = set(), set()
    for _, op, ins in insts(w):
        if op in (OP_ACCESSCHAIN, OP_INBOUNDSACCESSCHAIN) and any(x in derived for x in ins[4:]):
            img_chains.add(ins[2])
    for _, op, ins in insts(w):
        if op == OP_LOAD and ins[3] in img_chains:
            imgs.add(ins[2])
    tid_img, tid_ptr, tid_var = bound, bound + 1, bound + 2
    nid = bound + 3
    out, replaced = w[:5], 0
    last_cap = last_ext = last_dec = first_fn = None
    body = []
    for _, op, ins in insts(w):
        if op == OP_IMAGEFETCH and ins[3] in imgs:
            ld = nid
            nid += 1
            body.append([(4 << 16) | OP_LOAD, tid_img, ld, tid_var])
            body.append([(4 << 16) | OP_COLORATTACHMENTREADEXT, ins[1], ins[2], ld])
            replaced += 1
            continue
        if op == OP_ENTRYPOINT:
            ins = list(ins) + [tid_var]
            ins[0] = (len(ins) << 16) | OP_ENTRYPOINT
        body.append(list(ins))
    if not replaced:
        return None, 0
    res = w[:5]
    res[3] = nid
    added_cap = added_ext = added_dec = added_types = False
    kinds = [b[0] & 0xffff for b in body]
    last_capi = max(i for i, k in enumerate(kinds) if k == OP_CAPABILITY)
    last_deci = max((i for i, k in enumerate(kinds) if k in (OP_DECORATE, OP_MEMBERDECORATE, 74, 332)), default=None)
    first_fni = min(i for i, k in enumerate(kinds) if k == OP_FUNCTION)
    for i, b in enumerate(body):
        if i == first_fni:
            res += [(9 << 16) | OP_TYPEIMAGE, tid_img, float32, DIM_TILEIMAGEDATA, 0, 0, 0, 2, 0]
            res += [(4 << 16) | OP_TYPEPOINTER, tid_ptr, SC_TILEIMAGE, tid_img]
            res += [(4 << 16) | OP_VARIABLE, tid_ptr, tid_var, SC_TILEIMAGE]
        res += b
        if i == last_capi:
            res += [(2 << 16) | OP_CAPABILITY, CAP_TILEIMAGECOLORREAD]
            ext = lit_string('SPV_EXT_shader_tile_image')
            res += [((1 + len(ext)) << 16) | OP_EXTENSION] + ext
        if i == last_deci:
            res += [(4 << 16) | OP_DECORATE, tid_var, DEC_LOCATION, color]
    return res, replaced


def validate(words):
    with tempfile.NamedTemporaryFile(suffix='.spv') as f:
        f.write(struct.pack('<%dI' % len(words), *words))
        f.flush()
        r = subprocess.run(['spirv-val', '--target-env', 'vulkan1.3', f.name], capture_output=True, text=True)
        return r.returncode == 0, (r.stdout + r.stderr).strip()


def main():
    src, dst = sys.argv[1], sys.argv[2]
    s = open(src).read()
    fields = {}
    for m in re.finditer(r'ca_var_fields(\d+)\[\] = \{(.*?)\};', s, re.S):
        fields[m.group(1)] = re.findall(r'\{ *(\d+), *(\d+), *(\d+), *(\d+), *(\d+), *(\d+), *(0x[0-9a-f]+|\d+)u? *\}',
                                        m.group(2))
    ents = re.findall(r'\{ "[a-z_0-9]+", 0x[0-9a-f]+ull, "([a-z_0-9]+)", 0x([0-9a-f]+)ull, ca_var_v\d+, '
                      r'sizeof\(ca_var_v\d+\), ca_var_f(\d+), sizeof\(ca_var_f\d+\), ca_var_fields(\d+),', s)
    todo = {}
    for fname, fh, fi, fl in ents:
        for x in fields.get(fl, []):
            if x[0] == '1' and x[1] == '1':		# fragment stage, FetchedColor
                todo[fi] = (fname, fh, int(x[4]), int(x[3]))
    lines = ['/* generated by tools/sweetmetal/gen-ca-tile.py from %s: tile image fetch variants */' % src.split('/')[-1],
             'struct ca_var_tile { const uint32_t *orig; const uint32_t *tw; unsigned tsz; };']
    table, bad = [], []
    for fi, (fname, fh, off, color) in sorted(todo.items(), key=lambda t: int(t[0])):
        w = words_of('ca_var_f%s' % fi, s)
        new, n = rewrite(w, off, color)
        if new is None:
            bad.append('%s %s f%s: no fetch found' % (fname, fh, fi))
            continue
        ok, msg = validate(new)
        if not ok:
            bad.append('%s %s f%s: spirv-val: %s' % (fname, fh, fi, msg.splitlines()[0] if msg else '?'))
            continue
        lines.append('static const uint32_t ca_var_tf%s[] = {' % fi)
        for k in range(0, len(new), 8):
            lines.append('\t' + ', '.join('0x%08x' % x for x in new[k:k + 8]) + ',')
        lines.append('};')
        table.append('\t{ ca_var_f%s, ca_var_tf%s, sizeof(ca_var_tf%s) },' % (fi, fi, fi))
    lines.append('static const struct ca_var_tile ca_var_tile[] = {')
    lines += table
    lines.append('};')
    open(dst, 'w').write('\n'.join(lines) + '\n')
    for b in bad:
        print('skipped:', b)
    print('RESULT: %s gen-ca-tile modules=%d tile=%d skipped=%d' % ('PASS' if table else 'FAIL', len(todo), len(table), len(bad)))
    return 0 if table else 1


if __name__ == '__main__':
    sys.exit(main())
