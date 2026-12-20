"""Structural check of an MP4: boxes, tracks, sample tables, and that every
sample lies inside mdat. For H.264 it also walks each sample's NAL lengths.
  python mp4check.py out.mp4 [video.ts]
With the TS it came from, also checks that the MP4 holds the TS's H.264 NAL
units byte for byte (parameter sets and filler excepted)."""
import struct, sys

def ts_nals(path):
    t = open(path, 'rb').read(); pid = None; pmt = None; pes = []; cur = None
    for i in range(0, len(t) - 187, 188):
        p = t[i:i+188]
        if p[0] != 0x47: continue
        pp = ((p[1] & 0x1f) << 8) | p[2]; start = p[1] & 0x40; s = 4
        if p[3] & 0x20: s += 1 + p[4]
        if not p[3] & 0x10 or s >= 188: continue
        if pp == 0 and start and pmt is None:
            s += 1 + p[s]; pmt = ((p[s+10] & 0x1f) << 8) | p[s+11]
        elif pp == pmt and start and pid is None:
            s += 1 + p[s]; end = s + 3 + (((p[s+1] & 0xf) << 8) | p[s+2]) - 4
            j = s + 12 + (((p[s+10] & 0xf) << 8) | p[s+11])
            while j < end:
                if p[j] == 0x1b: pid = ((p[j+1] & 0x1f) << 8) | p[j+2]
                j += 5 + (((p[j+3] & 0xf) << 8) | p[j+4])
        elif pp == pid:
            if start:
                if cur: pes.append(bytes(cur))
                cur = bytearray()
            if cur is not None: cur += p[s:]
    if cur: pes.append(bytes(cur))
    es = b''.join(x[9 + x[8]:] for x in pes)
    out = []; starts = []; j = es.find(b'\0\0\1')
    while j >= 0: starts.append(j); j = es.find(b'\0\0\1', j + 3)
    for a, b in zip(starts, starts[1:] + [len(es)]):
        n = es[a+3:b].rstrip(b'\0')
        if n and (n[0] & 0x1f) not in (7, 8, 12): out.append(n)
    return out

def compare(mp4_nals, path):
    want = ts_nals(path)
    big = next(k for k, n in enumerate(mp4_nals) if n[0] & 0x1f == 5)  # the first key picture
    at = want.index(mp4_nals[big]) - big
    for k, n in enumerate(mp4_nals):
        if at + k >= len(want) or want[at + k] != n:
            print(f'NAL {k} differs from the TS ({len(n)} bytes in MP4)'); return False
    print(f'NAL units: all {len(mp4_nals)} match the TS byte for byte'); return True

def boxes(d, start, end):
    i = start
    while i + 8 <= end:
        size, typ = struct.unpack('>I4s', d[i:i+8]); hdr = 8
        if size == 1: size = struct.unpack('>Q', d[i+8:i+16])[0]; hdr = 16
        elif size == 0: size = end - i
        yield typ.decode('latin1'), i, i + hdr, i + size
        i += size

def find(d, s, e, path):
    for t, b, c, f in boxes(d, s, e):
        if t == path[0]:
            if len(path) == 1: yield (b, c, f)
            else: yield from find(d, c, f, path[1:])

d = open(sys.argv[1], 'rb').read()
top = [(t, b, f - b) for t, b, c, f in boxes(d, 0, len(d))]
print('top:', top)
mdat = next((b, c, f) for t, b, c, f in boxes(d, 0, len(d)) if t == 'mdat')
moov = next((c, f) for t, b, c, f in boxes(d, 0, len(d)) if t == 'moov')
mvhd = next(find(d, *moov, ['mvhd']))
v = d[mvhd[1]]
ts, dur = (struct.unpack('>IQ', d[mvhd[1]+20:mvhd[1]+32]) if v == 1 else struct.unpack('>II', d[mvhd[1]+12:mvhd[1]+20]))
print(f'movie: {dur/ts:.3f} s')
for t, b, c, f in boxes(d, *moov):
    if t != 'trak': continue
    hdlr = next(find(d, c, f, ['mdia', 'hdlr']))
    kind = d[hdlr[1]+8:hdlr[1]+12].decode()
    mdhd = next(find(d, c, f, ['mdia', 'mdhd']))
    scale, mdur = struct.unpack('>IQ', d[mdhd[1]+20:mdhd[1]+32])
    stbl = next(find(d, c, f, ['mdia', 'minf', 'stbl']))
    def table(name):
        r = list(find(d, stbl[1], stbl[2], [name]))
        return r[0] if r else None
    stsz = table('stsz'); n = struct.unpack('>I', d[stsz[1]+8:stsz[1]+12])[0]
    sizes = struct.unpack(f'>{n}I', d[stsz[1]+12:stsz[1]+12+4*n])
    stco = table('stco') or table('co64'); wide = table('co64') is not None
    cn = struct.unpack('>I', d[stco[1]+4:stco[1]+8])[0]
    offs = struct.unpack(f'>{cn}{"Q" if wide else "I"}', d[stco[1]+8:stco[1]+8+cn*(8 if wide else 4)])
    stsc = table('stsc'); en = struct.unpack('>I', d[stsc[1]+4:stsc[1]+8])[0]
    ents = [struct.unpack('>III', d[stsc[1]+8+12*k:stsc[1]+20+12*k]) for k in range(en)]
    per = []
    for ci in range(cn):
        cur = [e for e in ents if e[0] <= ci + 1][-1][1]; per.append(cur)
    assert sum(per) == n, (sum(per), n)
    stts = table('stts'); sn = struct.unpack('>I', d[stts[1]+4:stts[1]+8])[0]
    runs = [struct.unpack('>II', d[stts[1]+8+8*k:stts[1]+16+8*k]) for k in range(sn)]
    assert sum(r[0] for r in runs) == n
    total = sum(r[0]*r[1] for r in runs)
    stss = table('stss'); keys = struct.unpack('>I', d[stss[1]+4:stss[1]+8])[0] if stss else n
    ctts = table('ctts')
    stsd = table('stsd'); entry = d[stsd[1]+12:stsd[1]+16].decode()
    # every sample inside mdat, and NAL lengths add up for video
    k = 0; bad = 0; nals = []
    for ci, off in enumerate(offs):
        for _ in range(per[ci]):
            s = sizes[k]; assert mdat[1] <= off and off + s <= mdat[2], (k, off, s)
            if entry == 'avc1':
                j = off
                while j < off + s:
                    ln = struct.unpack('>I', d[j:j+4])[0]; nals.append(d[j+4:j+4+ln]); j += 4 + ln
                if j != off + s: bad += 1
            off += s; k += 1
    elst = list(find(d, c, f, ['edts', 'elst']))
    edits = []
    if elst:
        e = elst[0]; cnt = struct.unpack('>I', d[e[1]+4:e[1]+8])[0]
        for q in range(cnt):
            sd, mt = struct.unpack('>Qq', d[e[1]+8+20*q:e[1]+24+20*q]); edits.append((sd, mt))
    w, h = (struct.unpack('>HH', d[stsd[1]+8+8+24:stsd[1]+8+8+28]) if entry == 'avc1' else (0, 0))
    print(f'{kind} {entry} {w}x{h} samples={n} keys={keys} ctts={ctts is not None} chunks={cn} '
          f'media={mdur/scale:.3f}s (tables {total/scale:.3f}s) scale={scale} edits={edits} bad_nal_samples={bad}')
    if entry == 'avc1' and len(sys.argv) > 2 and not compare(nals, sys.argv[2]): sys.exit(1)
print('OK')
