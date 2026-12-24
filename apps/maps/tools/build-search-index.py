#!/usr/bin/env python3
"""Build an offline search index (SQLite FTS5) for the WOPR offline map.

Sources:
  * the Protomaps basemap archive already downloaded for the map:
      places (towns, cities, neighbourhoods), pois (landmarks, peaks, parks...),
      named water (lakes, reservoirs, rivers), named roads and trails.
  * OpenAddresses PMTiles extracts (house number + street + city).

Usage: build-search-index.py OUTPUT.sqlite BASEMAP.pmtiles [ADDRESS.pmtiles ...]
"""
import math, os, re, sqlite3, sys, time, unicodedata
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pmr

def _bbox():
    raw = os.environ.get("MAP_BBOX", "-117.0,36.8,-107.0,43.8")
    parts = [float(x) for x in raw.split(",")]
    if len(parts) != 4:
        raise SystemExit("MAP_BBOX must be west,south,east,north")
    return parts

WEST, SOUTH, EAST, NORTH = _bbox()

def lonlat(z, tx, ty, px, py, extent):
    n = 1 << z
    lon = (tx + px / extent) / n * 360.0 - 180.0
    lat = math.degrees(math.atan(math.sinh(math.pi * (1 - 2 * (ty + py / extent) / n))))
    return lon, lat

def in_bbox(lon, lat):
    return WEST - 0.01 <= lon <= EAST + 0.01 and SOUTH - 0.01 <= lat <= NORTH + 0.01

def norm(s):
    s = unicodedata.normalize('NFKD', str(s))
    s = ''.join(c for c in s if not unicodedata.combining(c))
    s = s.lower().replace("'", '').replace('\u2019', '')
    s = re.sub(r'[^a-z0-9]+', ' ', s)
    return ' '.join(s.split())

def centroid(rings):
    pts = [p for r in rings for p in r]
    if not pts:
        return None
    return sum(p[0] for p in pts) / len(pts), sum(p[1] for p in pts) / len(pts)

PLACE_RANK = {'country': 0, 'region': 1, 'macrohood': 6, 'locality': 3, 'borough': 5,
              'macroregion': 1, 'county': 2, 'neighbourhood': 6, 'microhood': 7}

def place_rank(kind, pop):
    base = PLACE_RANK.get(kind, 4)
    if kind == 'locality':
        if pop >= 100000: base = 1
        elif pop >= 20000: base = 2
        elif pop >= 3000: base = 3
        else: base = 4
    return base

ROAD_RANK = {'highway': 5, 'major_road': 6, 'medium_road': 7, 'minor_road': 8,
             'path': 9, 'other': 10, 'rail': 11}

def main():
    out, basemap = sys.argv[1], sys.argv[2]
    addr_files = sys.argv[3:]
    tmp = out + '.tmp'
    if os.path.exists(tmp):
        os.remove(tmp)
    db = sqlite3.connect(tmp)
    db.executescript('''
      PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF;
      CREATE TABLE items(id INTEGER PRIMARY KEY, kind TEXT, name TEXT, detail TEXT, lon REAL, lat REAL, rank INTEGER);
      CREATE VIRTUAL TABLE search USING fts5(text, tokenize="unicode61 remove_diacritics 2");
    ''')
    t0 = time.time()
    rows = []

    def add(kind, name, detail, lon, lat, rank, text=None):
        rows.append((kind, name, detail, round(lon, 6), round(lat, 6), rank, text if text is not None else norm(name + ' ' + (detail or ''))))

    # ---------- basemap ----------
    p = pmr.PMTiles(basemap)
    zmax = p.max_zoom
    seen_pts = set()
    road_cells = {}
    ntiles = 0
    for tid, off, ln in p.entries():
        z, tx, ty = pmr.tileid_to_zxy(tid)
        if z != zmax:
            continue
        ntiles += 1
        layers = pmr.decode_tile(p.read_entry(off, ln), wanted={'places', 'pois', 'water', 'roads'})
        for lname, layer in layers.items():
            ext = layer['extent']
            for props, gtype, rings in layer['features']:
                name = props.get('name:en') or props.get('name')
                if lname == 'roads':
                    ref = props.get('ref')
                    if not name and not ref:
                        continue
                    c = centroid(rings)
                    if not c:
                        continue
                    lon, lat = lonlat(z, tx, ty, c[0], c[1], ext)
                    if not in_bbox(lon, lat):
                        continue
                    label = name or ref
                    kind = props.get('kind', '')
                    detail_kind = props.get('kind_detail', '')
                    key = (label, ref or '', round(lon / 0.04), round(lat / 0.04))
                    cell = road_cells.get(key)
                    if cell is None:
                        road_cells[key] = [lon, lat, 1, kind, detail_kind, name or '', ref or '']
                    else:
                        cell[0] += lon; cell[1] += lat; cell[2] += 1
                    continue
                if not name:
                    continue
                c = centroid(rings)
                if not c:
                    continue
                lon, lat = lonlat(z, tx, ty, c[0], c[1], ext)
                if not in_bbox(lon, lat):
                    continue
                kind = props.get('kind', '')
                if lname == 'places':
                    cat = 'place'
                    rank = place_rank(kind, props.get('population') or 0)
                    detail = kind.replace('_', ' ')
                elif lname == 'pois':
                    cat = 'landmark'
                    rank = 6
                    detail = kind.replace('_', ' ')
                    if props.get('elevation'):
                        try:
                            m = float(props['elevation'])
                            detail += ', %d ft' % round(m * 3.28084)
                        except Exception:
                            pass
                else:
                    if gtype == 2 and kind not in ('river', 'stream', 'canal'):
                        pass
                    cat = 'water'
                    rank = 7
                    detail = kind.replace('_', ' ')
                if cat == 'water':
                    key = (cat, name, round(lon / 0.1), round(lat / 0.1))
                else:
                    key = (cat, name, round(lon, 3), round(lat, 3))
                if key in seen_pts:
                    continue
                seen_pts.add(key)
                add(cat, name, detail, lon, lat, rank)
        if ntiles % 20000 == 0:
            print('  basemap tiles read: %d, items so far: %d' % (ntiles, len(rows) + len(road_cells)), flush=True)
    for key, (slon, slat, n, kind, dk, name, ref) in road_cells.items():
        label = name if name else ref
        if kind == 'path' or dk in ('track', 'path', 'footway', 'bridleway', 'cycleway'):
            cat = 'trail'
        else:
            cat = 'road'
        detail = (dk or kind).replace('_', ' ')
        if ref and name and ref != name:
            detail = ref + ', ' + detail
        text = norm(' '.join([name, ref]))
        add(cat, label, detail, slon / n, slat / n, ROAD_RANK.get(kind, 9), text=text)
    print('  basemap: %d tiles, %d places/landmarks/water, %d road/trail groups (%.0f s)' % (
        ntiles, len(rows), len(road_cells), time.time() - t0), flush=True)

    # ---------- addresses ----------
    naddr = 0
    seen_addr = set()
    for path in addr_files:
        try:
            a = pmr.PMTiles(path)
        except Exception as e:
            print('  skipping %s: %s' % (path, e))
            continue
        z = a.max_zoom
        before = naddr
        for tid, off, ln in a.entries():
            zz, tx, ty = pmr.tileid_to_zxy(tid)
            if zz != z:
                continue
            layers = pmr.decode_tile(a.read_entry(off, ln))
            for lname, layer in layers.items():
                ext = layer['extent']
                for props, gtype, rings in layer['features']:
                    num = str(props.get('number') or '').strip()
                    street = str(props.get('street') or '').strip()
                    if not num or not street:
                        continue
                    c = centroid(rings)
                    if not c:
                        continue
                    lon, lat = lonlat(zz, tx, ty, c[0], c[1], ext)
                    if not in_bbox(lon, lat):
                        continue
                    city = str(props.get('city') or '').strip()
                    key = (num.upper(), street.upper(), city.upper())
                    if key in seen_addr:
                        continue
                    seen_addr.add(key)
                    name = num + ' ' + street
                    pc = str(props.get('postcode') or '').strip()
                    region = str(props.get('region') or '').strip()
                    detail = ', '.join(x for x in [city.title() if city.isupper() else city, region] if x)
                    text = norm(' '.join([num, street, city, region, pc]))
                    add('address', name, detail, lon, lat, 8, text=text)
                    naddr += 1
        print('  %s: %d addresses (%.0f s)' % (os.path.basename(path), naddr - before, time.time() - t0), flush=True)

    db.executemany('INSERT INTO items(kind, name, detail, lon, lat, rank) VALUES (?,?,?,?,?,?)', [r[:6] for r in rows])
    db.executemany('INSERT INTO search(rowid, text) VALUES (?,?)', [(i + 1, r[6]) for i, r in enumerate(rows)])
    db.execute("INSERT INTO search(search) VALUES ('optimize')")
    db.execute('CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)')
    db.execute('INSERT INTO meta VALUES (?, ?)', ('built', time.strftime('%Y-%m-%d %H:%M:%S')))
    db.execute('INSERT INTO meta VALUES (?, ?)', ('addresses', str(naddr)))
    db.commit()
    db.execute('VACUUM')
    db.close()
    os.replace(tmp, out)
    counts = {}
    for r in rows:
        counts[r[0]] = counts.get(r[0], 0) + 1
    print('  index written: %s (%d items, %.1f MB): %s' % (out, len(rows), os.path.getsize(out) / 1e6, counts), flush=True)

if __name__ == '__main__':
    main()
