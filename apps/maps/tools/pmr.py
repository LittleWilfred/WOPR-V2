import struct, gzip, io, os

def _varint(b, i):
    r = 0; s = 0
    while True:
        c = b[i]; i += 1
        r |= (c & 0x7f) << s
        if c < 0x80:
            return r, i
        s += 7

def _decompress(data, comp):
    if comp == 2 or (len(data) > 2 and data[0] == 0x1f and data[1] == 0x8b):
        return gzip.decompress(data)
    if comp in (0, 1):
        return data
    raise ValueError('unsupported compression %d' % comp)

def _directory(data):
    n, i = _varint(data, 0)
    ids = [0]*n; runs=[0]*n; lens=[0]*n; offs=[0]*n
    last = 0
    for k in range(n):
        d, i = _varint(data, i); last += d; ids[k] = last
    for k in range(n):
        runs[k], i = _varint(data, i)
    for k in range(n):
        lens[k], i = _varint(data, i)
    for k in range(n):
        v, i = _varint(data, i)
        if v == 0 and k > 0:
            offs[k] = offs[k-1] + lens[k-1]
        else:
            offs[k] = v - 1
    return list(zip(ids, runs, lens, offs))

def _rotate(n, x, y, rx, ry):
    if ry == 0:
        if rx == 1:
            x = n - 1 - x; y = n - 1 - y
        x, y = y, x
    return x, y

def zxy_to_tileid(z, x, y):
    acc = ((1 << (z*2)) - 1) // 3
    n = 1 << z
    d = 0; s = n >> 1
    while s > 0:
        rx = 1 if (x & s) else 0
        ry = 1 if (y & s) else 0
        d += s * s * ((3 * rx) ^ ry)
        x, y = _rotate(s, x, y, rx, ry)
        s >>= 1
    return acc + d

def tileid_to_zxy(tid):
    z = 0; acc = 0
    while True:
        cnt = 1 << (2*z)
        if tid < acc + cnt:
            break
        acc += cnt; z += 1
    t = tid - acc
    n = 1 << z
    x = y = 0; s = 1
    while s < n:
        rx = 1 & (t // 2)
        ry = 1 & (t ^ rx)
        x, y = _rotate(s, x, y, rx, ry)
        x += s * rx; y += s * ry
        t //= 4
        s <<= 1
    return z, x, y

class PMTiles:
    def _read(self, off, n):
        # os.pread is positional and safe when several threads read at once
        out = b''
        while len(out) < n:
            chunk = os.pread(self._fd, n - len(out), off + len(out))
            if not chunk:
                break
            out += chunk
        return out

    def __init__(self, path):
        self.f = open(path, 'rb')
        self._fd = self.f.fileno()
        h = self._read(0, 127)
        if h[:7] != b'PMTiles' or h[7] != 3:
            raise ValueError('not a PMTiles v3 file: ' + path)
        (self.root_off, self.root_len, self.meta_off, self.meta_len, self.leaf_off, self.leaf_len,
         self.data_off, self.data_len) = struct.unpack_from('<8Q', h, 8)
        self.internal_comp = h[97]
        self.tile_comp = h[98]
        self.tile_type = h[99]
        self.min_zoom = h[100]
        self.max_zoom = h[101]
        self.root = _directory(_decompress(self._read(self.root_off, self.root_len), self.internal_comp))
        self._leaf_cache = {}

    def _find(self, entries, tid):
        lo, hi = 0, len(entries) - 1
        while lo <= hi:
            m = (lo + hi) // 2
            if entries[m][0] > tid:
                hi = m - 1
            else:
                lo = m + 1
        return entries[hi] if hi >= 0 else None

    def get_raw(self, z, x, y):
        tid = zxy_to_tileid(z, x, y)
        e = self._find(self.root, tid)
        depth = 0
        while e is not None and e[1] == 0 and depth < 4:
            key = e[3]
            if key not in self._leaf_cache:
                self._leaf_cache[key] = _directory(_decompress(self._read(self.leaf_off + e[3], e[2]), self.internal_comp))
            e = self._find(self._leaf_cache[key], tid)
            depth += 1
        if e is None or e[1] == 0:
            return None
        if not (e[0] <= tid < e[0] + e[1]):
            return None
        return self._read(self.data_off + e[3], e[2])

    def get(self, z, x, y):
        raw = self.get_raw(z, x, y)
        if raw is None:
            return None
        return _decompress(raw, self.tile_comp)

    def entries(self):
        """Yield (tile_id, offset, length) for every stored tile (deduplicated by offset)."""
        seen = set()
        stack = [(self.root, 0)]
        out = []
        while stack:
            entries, depth = stack.pop()
            for tid, run, ln, off in entries:
                if run == 0:
                    if depth < 4:
                        stack.append((_directory(_decompress(self._read(self.leaf_off + off, ln), self.internal_comp)), depth + 1))
                else:
                    if off in seen:
                        continue
                    seen.add(off)
                    out.append((tid, off, ln))
        out.sort()
        return out

    def read_entry(self, off, ln):
        return _decompress(self._read(self.data_off + off, ln), self.tile_comp)

# ---------- Minimal Mapbox Vector Tile decoder ----------
def _skip(b, i, wt):
    if wt == 0:
        _, i = _varint(b, i)
    elif wt == 1:
        i += 8
    elif wt == 2:
        n, i = _varint(b, i); i += n
    elif wt == 5:
        i += 4
    else:
        raise ValueError('bad wire type')
    return i

def _value(b, i, end):
    v = None
    while i < end:
        key, i = _varint(b, i)
        f, wt = key >> 3, key & 7
        if f == 1 and wt == 2:
            n, i = _varint(b, i); v = b[i:i+n].decode('utf-8', 'replace'); i += n
        elif f == 2 and wt == 5:
            v = struct.unpack_from('<f', b, i)[0]; i += 4
        elif f == 3 and wt == 1:
            v = struct.unpack_from('<d', b, i)[0]; i += 8
        elif f in (4, 5) and wt == 0:
            v, i = _varint(b, i)
        elif f == 6 and wt == 0:
            n, i = _varint(b, i); v = (n >> 1) ^ -(n & 1)
        elif f == 7 and wt == 0:
            n, i = _varint(b, i); v = bool(n)
        else:
            i = _skip(b, i, wt)
    return v

def _packed(b, i, end):
    out = []
    while i < end:
        v, i = _varint(b, i); out.append(v)
    return out

def _zigzag(n):
    return (n >> 1) ^ -(n & 1)

def decode_tile(buf, wanted=None, geometry=True):
    """Return {layer_name: {'extent': n, 'features': [(props, geomtype, rings)]}}.
    rings are lists of (x, y) in tile coordinates; for points each point is its own ring."""
    layers = {}
    i = 0; n = len(buf)
    while i < n:
        key, i = _varint(buf, i)
        f, wt = key >> 3, key & 7
        if f == 3 and wt == 2:
            ln, i = _varint(buf, i)
            end = i + ln
            lay = _decode_layer(buf, i, end, wanted, geometry)
            if lay is not None:
                layers[lay[0]] = lay[1]
            i = end
        else:
            i = _skip(buf, i, wt)
    return layers

def _decode_layer(b, i, end, wanted, geometry):
    name = None; extent = 4096
    keys = []; values = []; feats = []
    while i < end:
        key, i = _varint(b, i)
        f, wt = key >> 3, key & 7
        if f == 1 and wt == 2:
            ln, i = _varint(b, i); name = b[i:i+ln].decode('utf-8', 'replace'); i += ln
            if wanted is not None and name not in wanted:
                return None
        elif f == 2 and wt == 2:
            ln, i = _varint(b, i); feats.append((i, i + ln)); i += ln
        elif f == 3 and wt == 2:
            ln, i = _varint(b, i); keys.append(b[i:i+ln].decode('utf-8', 'replace')); i += ln
        elif f == 4 and wt == 2:
            ln, i = _varint(b, i); values.append(_value(b, i, i + ln)); i += ln
        elif f == 5 and wt == 0:
            extent, i = _varint(b, i)
        else:
            i = _skip(b, i, wt)
    out = []
    for s, e in feats:
        out.append(_decode_feature(b, s, e, keys, values, geometry))
    return name, {'extent': extent, 'features': out}

def _decode_feature(b, i, end, keys, values, geometry):
    tags = []; gtype = 0; geom = []
    while i < end:
        key, i = _varint(b, i)
        f, wt = key >> 3, key & 7
        if f == 2:
            if wt == 2:
                ln, i = _varint(b, i); tags = _packed(b, i, i + ln); i += ln
            else:
                v, i = _varint(b, i); tags.append(v)
        elif f == 3 and wt == 0:
            gtype, i = _varint(b, i)
        elif f == 4:
            if wt == 2:
                ln, i = _varint(b, i); geom = _packed(b, i, i + ln); i += ln
            else:
                v, i = _varint(b, i); geom.append(v)
        else:
            i = _skip(b, i, wt)
    props = {}
    for k in range(0, len(tags) - 1, 2):
        props[keys[tags[k]]] = values[tags[k+1]]
    rings = []
    if geometry:
        x = y = 0; ring = None; j = 0
        while j < len(geom):
            cmd = geom[j] & 7; cnt = geom[j] >> 3; j += 1
            if cmd == 1:
                for _ in range(cnt):
                    x += _zigzag(geom[j]); y += _zigzag(geom[j+1]); j += 2
                    ring = [(x, y)]; rings.append(ring)
            elif cmd == 2:
                for _ in range(cnt):
                    x += _zigzag(geom[j]); y += _zigzag(geom[j+1]); j += 2
                    if ring is not None:
                        ring.append((x, y))
            elif cmd == 7:
                if ring is not None:
                    ring.append(ring[0])
            else:
                break
    return props, gtype, rings
