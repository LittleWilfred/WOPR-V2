#!/usr/bin/env python3
"""Static file server with HTTP Range support (required by PMTiles), plus:
  /api/search?q=...&lon=..&lat=..   offline search over search-index.sqlite
  /terrain/{z}/{x}/{y}.webp         elevation tiles read from terrain.pmtiles
"""
import json
import math
import os
import re
import sqlite3
import sys
import threading
import unicodedata
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler
from urllib.parse import urlparse, parse_qs

_here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, _here)
sys.path.insert(0, os.path.join(_here, 'tools'))

SYNONYMS = {
    'street': 'st', 'st.': 'st', 'avenue': 'ave', 'av': 'ave', 'road': 'rd', 'drive': 'dr',
    'boulevard': 'blvd', 'lane': 'ln', 'court': 'ct', 'circle': 'cir', 'place': 'pl',
    'parkway': 'pkwy', 'highway': 'hwy', 'terrace': 'ter', 'trail': 'trl', 'way': 'way',
    'north': 'n', 'south': 's', 'east': 'e', 'west': 'w',
    'northeast': 'ne', 'northwest': 'nw', 'southeast': 'se', 'southwest': 'sw',
    'mount': 'mt', 'mountain': 'mtn', 'fort': 'ft', 'saint': 'st',
}
LONG = {}
for k, v in SYNONYMS.items():
    LONG.setdefault(v, set()).add(k)

_local = threading.local()
INDEX = None
TERRAIN = None

def db():
    if not hasattr(_local, 'db'):
        _local.db = sqlite3.connect('file:%s?mode=ro' % INDEX, uri=True, check_same_thread=False)
    return _local.db

def norm_tokens(q):
    q = unicodedata.normalize('NFKD', q)
    q = ''.join(c for c in q if not unicodedata.combining(c)).lower()
    q = q.replace("'", '').replace('\u2019', '')
    q = re.sub(r'[^a-z0-9]+', ' ', q)
    return q.split()

def fts_quote(t):
    return '"' + t.replace('"', '') + '"'

def token_expr(tok, prefix):
    alts = [tok]
    if tok in SYNONYMS and not tok.isdigit():
        alts.append(SYNONYMS[tok])
    parts = []
    for a in alts:
        # numbers: match exactly unless the user is still typing the last word
        if prefix and not (a.isdigit() and len(a) >= 1 and not prefix_numbers):
            parts.append(fts_quote(a) + '*')
        else:
            parts.append(fts_quote(a))
    return '(' + ' OR '.join(parts) + ')' if len(parts) > 1 else parts[0]

prefix_numbers = False

def run_query(match, lon, lat, limit):
    sql = ('SELECT i.kind, i.name, i.detail, i.lon, i.lat, i.rank, bm25(search) AS s '
           'FROM search JOIN items i ON i.id = search.rowid WHERE search MATCH ? '
           'ORDER BY s LIMIT 400')
    rows = db().execute(sql, (match,)).fetchall()
    out = []
    for kind, name, detail, x, y, rank, s in rows:
        score = s + rank * 0.9
        if lon is not None and lat is not None:
            d = math.hypot((x - lon) * math.cos(math.radians(lat)), y - lat)
            score += min(d, 5.0) * 0.25
        out.append((score, kind, name, detail, x, y))
    out.sort(key=lambda r: r[0])
    res, seen = [], set()
    for score, kind, name, detail, x, y in out:
        if kind in ('road', 'trail', 'water'):
            key = (kind, name.lower(), round(x / 0.25), round(y / 0.25))
        else:
            key = (kind, name, detail, round(x, 2), round(y, 2))
        if key in seen:
            continue
        seen.add(key)
        res.append({'kind': kind, 'name': name, 'detail': detail or '', 'lon': x, 'lat': y})
        if len(res) >= limit:
            break
    return res

def search(q, lon, lat, limit=12):
    global prefix_numbers
    toks = norm_tokens(q)
    if not toks:
        return []
    # coordinate search: "40.76, -111.89" or "40.76 -111.89"
    m = re.match(r'^\s*(-?\d{1,2}(?:\.\d+)?)\s*[, ]\s*(-?\d{2,3}(?:\.\d+)?)\s*$', q)
    if m:
        a, b = float(m.group(1)), float(m.group(2))
        if -90 <= a <= 90 and -180 <= b <= 180:
            return [{'kind': 'coordinates', 'name': '%.5f, %.5f' % (a, b), 'detail': 'latitude, longitude', 'lon': b, 'lat': a}]
    # 1) every word as typed; last word as prefix; numbers exact
    prefix_numbers = False
    expr = ' AND '.join(token_expr(t, i == len(toks) - 1) for i, t in enumerate(toks))
    res = run_query(expr, lon, lat, limit)
    if res:
        return res
    # 2) allow the last number to be a prefix too (still typing)
    prefix_numbers = True
    expr = ' AND '.join(token_expr(t, i == len(toks) - 1) for i, t in enumerate(toks))
    res = run_query(expr, lon, lat, limit)
    if res:
        return res
    # 3) drop words one at a time from the end (forgiving search)
    for n in range(len(toks) - 1, 0, -1):
        expr = ' AND '.join(token_expr(t, False) for t in toks[:n])
        res = run_query(expr, lon, lat, limit)
        if res:
            return res
    return []

class RangeHandler(SimpleHTTPRequestHandler):
    def do_GET(self):
        u = urlparse(self.path)
        if u.path == '/api/search':
            return self.handle_search(parse_qs(u.query))
        if u.path.startswith('/terrain/'):
            return self.handle_terrain(u.path)
        if u.path == '/api/status':
            return self.send_json({'search': bool(INDEX and os.path.exists(INDEX)),
                                   'terrain': bool(TERRAIN is not None)})
        return super().do_GET()

    def send_json(self, obj, status=200):
        body = json.dumps(obj).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(body)

    def handle_search(self, qs):
        if not INDEX or not os.path.exists(INDEX):
            return self.send_json({'error': 'search index not built', 'results': []}, 503)
        q = (qs.get('q') or [''])[0][:200]
        try:
            lon = float(qs['lon'][0]); lat = float(qs['lat'][0])
        except Exception:
            lon = lat = None
        try:
            res = search(q, lon, lat)
            self.send_json({'results': res})
        except Exception as e:
            self.send_json({'error': str(e), 'results': []}, 500)

    def handle_terrain(self, path):
        m = re.match(r'^/terrain/(\d+)/(\d+)/(\d+)\.(webp|png)$', path)
        if not m or TERRAIN is None:
            self.send_error(404, 'Not found')
            return
        z, x, y = int(m.group(1)), int(m.group(2)), int(m.group(3))
        data = TERRAIN.get_raw(z, x, y)
        if data is None:
            self.send_error(404, 'No terrain tile')
            return
        self.send_response(200)
        self.send_header('Content-Type', 'image/webp')
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Cache-Control', 'max-age=86400')
        self.end_headers()
        self.wfile.write(data)

    def send_head(self):
        path = self.translate_path(self.path)
        if os.path.isdir(path):
            return super().send_head()
        if not os.path.isfile(path):
            self.send_error(404, "File not found")
            return None
        ctype = self.guess_type(path)
        size = os.path.getsize(path)
        range_header = self.headers.get("Range")
        start, end = 0, size - 1
        status = 200
        if range_header and range_header.startswith("bytes="):
            spec = range_header.split("=", 1)[1].split(",")[0].strip()
            left, _, right = spec.partition("-")
            try:
                if left:
                    start = int(left)
                    end = int(right) if right else size - 1
                elif right:
                    start = max(size - int(right), 0)
                    end = size - 1
            except ValueError:
                self.send_error(400, "Invalid range")
                return None
            if start >= size or start > end:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.end_headers()
                return None
            end = min(end, size - 1)
            status = 206
        length = end - start + 1
        f = open(path, "rb")
        f.seek(start)
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(length))
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        self._range = (start, length)
        return f

    def copyfile(self, source, outputfile):
        if not hasattr(self, "_range"):
            return super().copyfile(source, outputfile)
        _, remaining = self._range
        while remaining > 0:
            chunk = source.read(min(64 * 1024, remaining))
            if not chunk:
                break
            outputfile.write(chunk)
            remaining -= len(chunk)

    def log_message(self, fmt, *args):
        if os.environ.get('MAP_SERVER_LOG'):
            super().log_message(fmt, *args)

if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8081
    directory = sys.argv[2] if len(sys.argv) > 2 else "."
    os.chdir(directory)
    if os.path.exists('search-index.sqlite'):
        INDEX = os.path.abspath('search-index.sqlite')
    if os.path.exists('terrain.pmtiles'):
        try:
            import pmr
            TERRAIN = pmr.PMTiles('terrain.pmtiles')
        except Exception as e:
            sys.stderr.write('terrain disabled: %s\n' % e)
    ThreadingHTTPServer(("0.0.0.0", port), RangeHandler).serve_forever()
