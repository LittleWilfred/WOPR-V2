#!/usr/bin/env python3
"""WOPR dashboard server.

Serves a customizable home-screen dashboard for the local network.
Standard library only. This server never runs shell commands: it has no
endpoint that executes anything. Uploaded wallpapers are stored as plain
files in the wallpaper folder and served with a fixed image content type.
"""
import json
import os
import re
import socket
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, unquote

APP_DIR = os.path.dirname(os.path.abspath(__file__))
DATA_DIR = os.environ.get("PI_DASHBOARD_DATA", "/var/lib/pi-dashboard")
PORT = int(os.environ.get("PI_DASHBOARD_PORT", "8088"))
BIND = os.environ.get("PI_DASHBOARD_BIND", "0.0.0.0")
WALL_DIR = os.path.join(DATA_DIR, "wallpapers")
CONFIG_FILE = os.path.join(DATA_DIR, "config.json")
DEFAULTS_FILE = os.path.join(APP_DIR, "defaults.json")
INDEX_FILE = os.path.join(APP_DIR, "index.html")

MAX_JSON = 256 * 1024
MAX_UPLOAD = 8 * 1024 * 1024
MAX_WALLPAPERS = 30
WALL_NAME_RE = re.compile(r"^wp-[0-9a-f]{16}\.(jpg|png|gif|webp)$")
ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,40}$")
COLOR_RE = re.compile(r"^#[0-9a-fA-F]{6}$")
BUILTIN_WALLPAPERS = {"aurora", "sunset", "ocean", "forest", "midnight", "slate", "light", "solid"}
THEMES = {"dark", "light", "glass"}
TILE_SIZES = {"normal", "large"}

LOCK = threading.Lock()


def log(*a):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), *a, flush=True)


def load_defaults():
    with open(DEFAULTS_FILE, "r", encoding="utf-8") as f:
        return json.load(f)


def atomic_write(path, data: bytes):
    d = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=d)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def ensure_data():
    os.makedirs(WALL_DIR, exist_ok=True)
    if not os.path.exists(CONFIG_FILE):
        atomic_write(CONFIG_FILE, json.dumps(load_defaults(), indent=2).encode("utf-8"))


def read_config():
    try:
        with open(CONFIG_FILE, "r", encoding="utf-8") as f:
            cfg = json.load(f)
        if isinstance(cfg, dict):
            return cfg
    except Exception as e:
        log("config read failed, using defaults:", e)
    return load_defaults()


def list_wallpapers():
    out = []
    try:
        for n in sorted(os.listdir(WALL_DIR)):
            if WALL_NAME_RE.match(n) and os.path.isfile(os.path.join(WALL_DIR, n)):
                out.append(n)
    except OSError:
        pass
    return out


class Invalid(Exception):
    pass


def s_str(v, name, maxlen, allow_empty=True):
    if not isinstance(v, str):
        raise Invalid(f"{name} must be text")
    v = v.replace("\r\n", "\n").replace("\r", "\n")
    v = "".join(ch for ch in v if ch == "\n" or ch == "\t" or ord(ch) >= 32)
    if len(v) > maxlen:
        raise Invalid(f"{name} is too long (max {maxlen} characters)")
    if not allow_empty and not v.strip():
        raise Invalid(f"{name} cannot be empty")
    return v


def s_color(v, name):
    if not isinstance(v, str) or not COLOR_RE.match(v):
        raise Invalid(f"{name} must be a color like #3b82f6")
    return v.lower()


def s_bool(v, name):
    if not isinstance(v, bool):
        raise Invalid(f"{name} must be true or false")
    return v


def s_int(v, name, lo, hi):
    if isinstance(v, bool) or not isinstance(v, int):
        raise Invalid(f"{name} must be a whole number")
    if v < lo or v > hi:
        raise Invalid(f"{name} must be between {lo} and {hi}")
    return v


def clean_url(v, name):
    v = s_str(v, name, 500, allow_empty=False).strip()
    low = v.lower()
    if not (low.startswith("http://") or low.startswith("https://")):
        raise Invalid(f"{name} must start with http:// or https://")
    if any(c in v for c in " \t\n\"'<>\\"):
        raise Invalid(f"{name} contains characters that are not allowed")
    return v


def sanitize(cfg):
    """Validate and normalize a config sent by the browser. Raises Invalid."""
    if not isinstance(cfg, dict):
        raise Invalid("settings must be an object")
    d = load_defaults()
    out = {}
    out["title"] = s_str(cfg.get("title", d["title"]), "Title", 80, allow_empty=False).strip()
    out["subtitle"] = s_str(cfg.get("subtitle", ""), "Subtitle", 160).strip()
    out["showClock"] = s_bool(cfg.get("showClock", True), "Show clock")
    out["showStatus"] = s_bool(cfg.get("showStatus", True), "Show status")
    out["newTab"] = s_bool(cfg.get("newTab", False), "Open in new tab")
    out["showTroubleshooting"] = s_bool(cfg.get("showTroubleshooting", True), "Show troubleshooting")

    t = cfg.get("theme", {}) if isinstance(cfg.get("theme", {}), dict) else {}
    dt = d["theme"]
    name = t.get("name", dt["name"])
    if name not in THEMES:
        raise Invalid("unknown theme")
    size = t.get("tileSize", dt["tileSize"])
    if size not in TILE_SIZES:
        raise Invalid("unknown tile size")
    out["theme"] = {
        "name": name,
        "accent": s_color(t.get("accent", dt["accent"]), "Accent color"),
        "tileSize": size,
        "columns": s_int(t.get("columns", dt["columns"]), "Columns", 0, 6),
    }

    b = cfg.get("background", {}) if isinstance(cfg.get("background", {}), dict) else {}
    db = d["background"]
    btype = b.get("type", "builtin")
    if btype == "builtin":
        bid = b.get("id", db["id"])
        if bid not in BUILTIN_WALLPAPERS:
            raise Invalid("unknown built-in wallpaper")
        bg = {"type": "builtin", "id": bid, "file": ""}
    elif btype == "upload":
        f = b.get("file", "")
        if not isinstance(f, str) or not WALL_NAME_RE.match(f) or f not in list_wallpapers():
            raise Invalid("that uploaded wallpaper does not exist")
        bg = {"type": "upload", "id": "", "file": f}
    else:
        raise Invalid("unknown background type")
    bg["color"] = s_color(b.get("color", db.get("color", "#0f172a")), "Background color")
    bg["dim"] = s_int(b.get("dim", db.get("dim", 35)), "Background dimming", 0, 90)
    bg["blur"] = s_int(b.get("blur", db.get("blur", 0)), "Background blur", 0, 20)
    out["background"] = bg

    links = cfg.get("links", [])
    if not isinstance(links, list):
        raise Invalid("links must be a list")
    if len(links) > 60:
        raise Invalid("too many links (max 60)")
    seen = set()
    out_links = []
    for i, l in enumerate(links):
        if not isinstance(l, dict):
            raise Invalid("each link must be an object")
        lid = l.get("id", "")
        if not isinstance(lid, str) or not ID_RE.match(lid) or lid in seen:
            lid = "l%d-%d" % (int(time.time() * 1000) % 10**10, i)
        seen.add(lid)
        mode = l.get("mode", "port")
        if mode not in ("port", "url"):
            raise Invalid("link mode must be 'port' or 'url'")
        item = {
            "id": lid,
            "name": s_str(l.get("name", ""), "Link name", 60, allow_empty=False).strip(),
            "description": s_str(l.get("description", ""), "Link description", 120).strip(),
            "icon": s_str(l.get("icon", "🔗"), "Link icon", 16).strip() or "🔗",
            "color": s_color(l.get("color", "#3b82f6"), "Link color"),
            "mode": mode,
            "port": s_int(l.get("port", 80) if l.get("port") is not None else 80, "Link port", 1, 65535),
            "path": s_str(l.get("path", "/"), "Link path", 200).strip() or "/",
            "url": "",
            "statusPort": None,
        }
        if not item["path"].startswith("/"):
            item["path"] = "/" + item["path"]
        if mode == "url":
            item["url"] = clean_url(l.get("url", ""), "Link address")
        sp = l.get("statusPort")
        if sp not in (None, "", 0):
            item["statusPort"] = s_int(sp, "Status port", 1, 65535)
        elif mode == "port":
            item["statusPort"] = item["port"]
        out_links.append(item)
    out["links"] = out_links

    guides = cfg.get("guides", [])
    if not isinstance(guides, list):
        raise Invalid("guides must be a list")
    if len(guides) > 30:
        raise Invalid("too many troubleshooting guides (max 30)")
    out_guides = []
    gseen = set()
    for i, g in enumerate(guides):
        if not isinstance(g, dict):
            raise Invalid("each guide must be an object")
        gid = g.get("id", "")
        if not isinstance(gid, str) or not ID_RE.match(gid) or gid in gseen:
            gid = "g%d-%d" % (int(time.time() * 1000) % 10**10, i)
        gseen.add(gid)
        out_guides.append({
            "id": gid,
            "title": s_str(g.get("title", ""), "Guide title", 80, allow_empty=False).strip(),
            "text": s_str(g.get("text", ""), "Guide text", 6000),
        })
    out["guides"] = out_guides
    out["version"] = 1
    return out


def sniff_image(data: bytes):
    if data.startswith(b"\xff\xd8\xff"):
        return "jpg", "image/jpeg"
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "png", "image/png"
    if data.startswith(b"GIF87a") or data.startswith(b"GIF89a"):
        return "gif", "image/gif"
    if len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "webp", "image/webp"
    return None, None


MIME = {"jpg": "image/jpeg", "png": "image/png", "gif": "image/gif", "webp": "image/webp"}


def check_port(port):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.6):
            return True
    except OSError:
        pass
    try:
        with socket.create_connection(("::1", port), timeout=0.6):
            return True
    except OSError:
        return False


class Handler(BaseHTTPRequestHandler):
    server_version = "WOPRDashboard/2.0"
    sys_version = ""

    def log_message(self, fmt, *args):
        log(self.client_address[0], fmt % args)

    # ---------- helpers ----------
    def send_bytes(self, code, body: bytes, ctype, extra=None, cache="no-store"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", cache)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy",
                         "default-src 'self'; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; "
                         "script-src 'self' 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; "
                         "base-uri 'none'; form-action 'self'")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def send_json(self, code, obj):
        self.send_bytes(code, json.dumps(obj).encode("utf-8"), "application/json; charset=utf-8")

    def read_body(self, limit):
        try:
            n = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            raise Invalid("bad Content-Length")
        if n <= 0:
            raise Invalid("empty request")
        if n > limit:
            # drain a little so the client gets the error cleanly
            raise OverflowError("too large")
        data = b""
        while len(data) < n:
            chunk = self.rfile.read(min(65536, n - len(data)))
            if not chunk:
                break
            data += chunk
        return data

    def same_origin_ok(self):
        """Block cross-site form posts from other web pages."""
        origin = self.headers.get("Origin")
        if origin:
            host = self.headers.get("Host", "")
            try:
                o = urlsplit(origin)
            except ValueError:
                return False
            if o.netloc.lower() != host.lower():
                return False
        if self.headers.get("X-Dashboard") != "1":
            return False
        return True

    # ---------- GET ----------
    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        path = urlsplit(self.path).path
        if path in ("/", "/index.html"):
            try:
                with open(INDEX_FILE, "rb") as f:
                    body = f.read()
            except OSError:
                self.send_bytes(500, b"Dashboard files missing", "text/plain; charset=utf-8")
                return
            self.send_bytes(200, body, "text/html; charset=utf-8")
            return
        if path == "/favicon.ico":
            svg = ("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 64 64'>"
                   "<rect width='64' height='64' rx='14' fill='#1e293b'/>"
                   "<rect x='12' y='12' width='17' height='17' rx='4' fill='#38bdf8'/>"
                   "<rect x='35' y='12' width='17' height='17' rx='4' fill='#a78bfa'/>"
                   "<rect x='12' y='35' width='17' height='17' rx='4' fill='#34d399'/>"
                   "<rect x='35' y='35' width='17' height='17' rx='4' fill='#fb923c'/></svg>")
            self.send_bytes(200, svg.encode(), "image/svg+xml", cache="max-age=86400")
            return
        if path == "/api/config":
            with LOCK:
                cfg = read_config()
                walls = list_wallpapers()
            self.send_json(200, {"config": cfg, "wallpapers": walls,
                                 "builtinWallpapers": sorted(BUILTIN_WALLPAPERS),
                                 "limits": {"maxUploadBytes": MAX_UPLOAD}})
            return
        if path == "/api/defaults":
            self.send_json(200, {"config": load_defaults()})
            return
        if path == "/api/status":
            with LOCK:
                cfg = read_config()
            ports = set()
            for l in cfg.get("links", []):
                sp = l.get("statusPort") if isinstance(l, dict) else None
                if isinstance(sp, int) and 1 <= sp <= 65535:
                    ports.add(sp)
            ports = sorted(ports)[:60]
            result = {}
            threads = []

            def work(p):
                result[str(p)] = check_port(p)

            for p in ports:
                th = threading.Thread(target=work, args=(p,), daemon=True)
                th.start()
                threads.append(th)
            for th in threads:
                th.join(3)
            self.send_json(200, {"status": result})
            return
        if path.startswith("/wallpapers/"):
            name = unquote(path[len("/wallpapers/"):])
            if not WALL_NAME_RE.match(name):
                self.send_json(404, {"error": "not found"})
                return
            full = os.path.join(WALL_DIR, name)
            if os.path.realpath(os.path.dirname(full)) != os.path.realpath(WALL_DIR) or not os.path.isfile(full):
                self.send_json(404, {"error": "not found"})
                return
            with open(full, "rb") as f:
                data = f.read()
            ext = name.rsplit(".", 1)[1]
            self.send_bytes(200, data, MIME[ext], {"Content-Disposition": "inline"}, cache="max-age=3600")
            return
        self.send_json(404, {"error": "not found"})

    # ---------- POST / PUT / DELETE ----------
    def do_PUT(self):
        self.do_POST()

    def do_POST(self):
        path = urlsplit(self.path).path
        if path not in ("/api/config", "/api/reset", "/api/wallpaper", "/api/wallpaper/delete"):
            self.send_json(404, {"error": "not found"})
            return
        if not self.same_origin_ok():
            self.send_json(403, {"error": "request not allowed"})
            return
        try:
            if path == "/api/config":
                raw = self.read_body(MAX_JSON)
                try:
                    cfg = json.loads(raw.decode("utf-8"))
                except Exception:
                    raise Invalid("settings were not valid JSON")
                clean = sanitize(cfg)
                with LOCK:
                    atomic_write(CONFIG_FILE, json.dumps(clean, indent=2, ensure_ascii=False).encode("utf-8"))
                self.send_json(200, {"ok": True, "config": clean})
                return
            if path == "/api/reset":
                d = load_defaults()
                with LOCK:
                    atomic_write(CONFIG_FILE, json.dumps(d, indent=2, ensure_ascii=False).encode("utf-8"))
                self.send_json(200, {"ok": True, "config": d})
                return
            if path == "/api/wallpaper":
                data = self.read_body(MAX_UPLOAD)
                ext, mime = sniff_image(data)
                if not ext:
                    raise Invalid("Only JPG, PNG, GIF, or WebP images can be used as a wallpaper.")
                with LOCK:
                    existing = list_wallpapers()
                    if len(existing) >= MAX_WALLPAPERS:
                        raise Invalid(f"Wallpaper folder is full ({MAX_WALLPAPERS} images). Delete one first.")
                    name = "wp-" + os.urandom(8).hex() + "." + ext
                    atomic_write(os.path.join(WALL_DIR, name), data)
                    walls = list_wallpapers()
                self.send_json(200, {"ok": True, "file": name, "wallpapers": walls})
                return
            if path == "/api/wallpaper/delete":
                raw = self.read_body(4096)
                try:
                    req = json.loads(raw.decode("utf-8"))
                except Exception:
                    raise Invalid("bad request")
                name = req.get("file", "") if isinstance(req, dict) else ""
                if not isinstance(name, str) or not WALL_NAME_RE.match(name):
                    raise Invalid("unknown wallpaper")
                with LOCK:
                    full = os.path.join(WALL_DIR, name)
                    if os.path.isfile(full):
                        os.unlink(full)
                    cfg = read_config()
                    bg = cfg.get("background", {})
                    if isinstance(bg, dict) and bg.get("type") == "upload" and bg.get("file") == name:
                        d = load_defaults()["background"]
                        bg["type"] = "builtin"
                        bg["id"] = d.get("id", "aurora")
                        bg["file"] = ""
                        atomic_write(CONFIG_FILE, json.dumps(cfg, indent=2, ensure_ascii=False).encode("utf-8"))
                    walls = list_wallpapers()
                    cfg = read_config()
                self.send_json(200, {"ok": True, "wallpapers": walls, "config": cfg})
                return
        except OverflowError:
            self.send_json(413, {"error": "File or settings too large (wallpaper limit is 8 MB)."})
            return
        except Invalid as e:
            self.send_json(400, {"error": str(e)})
            return
        except Exception as e:
            log("error:", repr(e))
            self.send_json(500, {"error": "server error"})
            return

    def do_DELETE(self):
        self.send_json(405, {"error": "method not allowed"})


def main():
    ensure_data()
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer.allow_reuse_address = True
    httpd = ThreadingHTTPServer((BIND, PORT), Handler)
    log(f"WOPR dashboard listening on http://{BIND}:{PORT}  data: {DATA_DIR}")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
