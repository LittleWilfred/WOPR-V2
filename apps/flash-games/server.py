#!/usr/bin/env python3
"""Pi Flash Games server: a small game library page with the Ruffle Flash emulator,
a built-in chess game (vs computer, two players on one device, or two devices on the LAN),
and a folder of .swf files that is listed automatically.

Python 3 standard library only. Written for this project; released as CC0-1.0.
"""
import json
import mimetypes
import os
import posixpath
import random
import re
import secrets
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

APP_DIR = os.environ.get("FLASH_GAMES_APP", os.path.dirname(os.path.abspath(__file__)))
GAMES_DIR = os.environ.get("FLASH_GAMES_DIR", "/srv/flash-games/games")
PORT = int(os.environ.get("FLASH_GAMES_PORT", "8097"))
BIND = os.environ.get("FLASH_GAMES_BIND", "0.0.0.0")
ALLOW_UPLOAD = os.environ.get("FLASH_GAMES_UPLOAD", "1") == "1"
MAX_UPLOAD = 64 * 1024 * 1024

mimetypes.add_type("application/wasm", ".wasm")
mimetypes.add_type("application/x-shockwave-flash", ".swf")
mimetypes.add_type("text/javascript", ".js")

# ------------------------------------------------------------------ chess rooms
ROOMS = {}
ROOMS_LOCK = threading.Lock()
CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
ROOM_TTL = 12 * 3600

START_FEN = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"


def new_code():
    while True:
        code = "".join(secrets.choice(CODE_ALPHABET) for _ in range(4))
        if code not in ROOMS:
            return code


def cleanup_rooms():
    now = time.time()
    for code in [c for c, r in ROOMS.items() if now - r["updated"] > ROOM_TTL]:
        del ROOMS[code]


def room_view(room, token):
    you = None
    if token and token == room["white"]:
        you = "w"
    elif token and token == room["black"]:
        you = "b"
    return {
        "ok": True,
        "code": room["code"],
        "fen": room["fen"],
        "moves": room["moves"],
        "version": room["version"],
        "you": you,
        "blackJoined": room["black"] is not None,
        "drawOffer": room["draw_offer"],
        "result": room["result"],
        "updated": room["updated"],
    }


# ------------------------------------------------------------------ helpers
SAFE_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9 ._()'&+,!-]{0,150}\.swf$", re.IGNORECASE)


def clean_filename(name):
    name = posixpath.basename(name.replace("\\", "/")).strip()
    name = re.sub(r"[^A-Za-z0-9 ._()'&+,!-]", "_", name)
    if not name.lower().endswith(".swf"):
        return None
    if not SAFE_NAME.match(name):
        name = "game" + name[-4:] if len(name) < 5 else name
    if name.startswith("."):
        name = "game_" + name.lstrip(".")
    return name


def list_swfs():
    out = []
    try:
        names = os.listdir(GAMES_DIR)
    except OSError:
        return out
    for n in names:
        if n.startswith(".") or not n.lower().endswith(".swf"):
            continue
        p = os.path.join(GAMES_DIR, n)
        if not os.path.isfile(p):
            continue
        try:
            st = os.stat(p)
        except OSError:
            continue
        out.append({"file": n, "size": st.st_size, "modified": int(st.st_mtime)})
    out.sort(key=lambda g: g["file"].lower())
    return out


class Handler(BaseHTTPRequestHandler):
    server_version = "PiFlashGames/1.0"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    # ---------------------------------------------------------- responses
    def send_bytes(self, data, ctype, status=200, cache="no-cache", extra=None):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", cache)
        self.send_header("X-Content-Type-Options", "nosniff")
        if extra:
            for k, v in extra.items():
                self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def send_json(self, obj, status=200):
        self.send_bytes(json.dumps(obj).encode("utf-8"), "application/json; charset=utf-8", status)

    def send_file(self, path, cache="no-cache"):
        try:
            with open(path, "rb") as f:
                data = f.read()
        except OSError:
            return self.send_bytes(b"Not found", "text/plain; charset=utf-8", 404)
        ctype = mimetypes.guess_type(path)[0] or "application/octet-stream"
        if ctype.startswith("text/") or ctype in ("application/javascript", "application/json"):
            ctype += "; charset=utf-8"
        return self.send_bytes(data, ctype, 200, cache)

    def read_json(self):
        try:
            n = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            n = 0
        if n <= 0 or n > 65536:
            return {}
        try:
            return json.loads(self.rfile.read(n).decode("utf-8"))
        except Exception:
            return {}

    # ---------------------------------------------------------- GET
    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        path = urllib.parse.unquote(url.path)
        query = urllib.parse.parse_qs(url.query)

        if path in ("/", "/index.html"):
            return self.send_file(os.path.join(APP_DIR, "index.html"))
        if path in ("/chess", "/chess/", "/chess/index.html"):
            return self.send_file(os.path.join(APP_DIR, "chess", "index.html"))
        if path in ("/play", "/play/", "/play.html"):
            return self.send_file(os.path.join(APP_DIR, "play.html"))
        if path == "/api/games":
            return self.send_json({"ok": True, "games": list_swfs(), "upload": ALLOW_UPLOAD,
                                   "folder": GAMES_DIR})
        if path == "/api/info":
            return self.send_json({"ok": True, "port": PORT, "folder": GAMES_DIR, "upload": ALLOW_UPLOAD})
        if path == "/api/chess/state":
            return self.chess_state(query)
        if path.startswith("/ruffle/") or path.startswith("/chess/"):
            rel = posixpath.normpath(path.lstrip("/"))
            if rel.startswith("..") or "/../" in rel:
                return self.send_bytes(b"Forbidden", "text/plain", 403)
            full = os.path.join(APP_DIR, rel)
            if os.path.isfile(full):
                return self.send_file(full, "public, max-age=3600")
            return self.send_bytes(b"Not found", "text/plain; charset=utf-8", 404)
        if path.startswith("/games/"):
            name = posixpath.basename(path)
            if not name.lower().endswith(".swf") or name.startswith("."):
                return self.send_bytes(b"Not found", "text/plain; charset=utf-8", 404)
            full = os.path.join(GAMES_DIR, name)
            if os.path.isfile(full):
                return self.send_file(full)
            return self.send_bytes(b"Not found", "text/plain; charset=utf-8", 404)
        if path == "/favicon.ico":
            return self.send_bytes(b"", "image/x-icon", 204)
        return self.send_bytes(b"Not found", "text/plain; charset=utf-8", 404)

    # ---------------------------------------------------------- POST
    def do_POST(self):
        url = urllib.parse.urlsplit(self.path)
        path = url.path
        query = urllib.parse.parse_qs(url.query)
        if path == "/api/upload":
            return self.upload(query)
        if path.startswith("/api/chess/"):
            return self.chess_post(path[len("/api/chess/"):], self.read_json())
        return self.send_json({"ok": False, "error": "Not found"}, 404)

    def upload(self, query):
        # discard body helper
        def drain(n):
            while n > 0:
                chunk = self.rfile.read(min(n, 65536))
                if not chunk:
                    break
                n -= len(chunk)
        try:
            n = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            n = 0
        if not ALLOW_UPLOAD:
            drain(n)
            return self.send_json({"ok": False, "error": "Uploads are turned off."}, 403)
        name = clean_filename((query.get("name") or [""])[0])
        if not name:
            drain(n)
            return self.send_json({"ok": False, "error": "Only .swf files can be added."}, 400)
        if n <= 0 or n > MAX_UPLOAD:
            drain(n)
            return self.send_json({"ok": False, "error": "File is empty or larger than 64 MB."}, 400)
        data = b""
        while len(data) < n:
            chunk = self.rfile.read(min(n - len(data), 1 << 20))
            if not chunk:
                break
            data += chunk
        if data[:3] not in (b"FWS", b"CWS", b"ZWS"):
            return self.send_json({"ok": False, "error": "That file is not a Flash .swf file."}, 400)
        base, ext = os.path.splitext(name)
        target = os.path.join(GAMES_DIR, name)
        i = 2
        while os.path.exists(target):
            target = os.path.join(GAMES_DIR, "%s (%d)%s" % (base, i, ext))
            i += 1
        tmp = target + ".part"
        try:
            with open(tmp, "wb") as f:
                f.write(data)
            os.replace(tmp, target)
            os.chmod(target, 0o664)
        except OSError as e:
            return self.send_json({"ok": False, "error": "Could not save the file: %s" % e}, 500)
        return self.send_json({"ok": True, "file": os.path.basename(target)})

    # ---------------------------------------------------------- chess
    def chess_state(self, query):
        code = (query.get("code") or [""])[0].strip().upper()
        token = (query.get("token") or [""])[0]
        with ROOMS_LOCK:
            room = ROOMS.get(code)
            if not room:
                return self.send_json({"ok": False, "error": "No game with that code."}, 404)
            return self.send_json(room_view(room, token))

    def chess_post(self, action, body):
        code = str(body.get("code", "")).strip().upper()
        token = str(body.get("token", ""))
        with ROOMS_LOCK:
            cleanup_rooms()
            if action == "create":
                code = new_code()
                tok = secrets.token_hex(12)
                ROOMS[code] = {"code": code, "white": tok, "black": None, "fen": START_FEN,
                               "moves": [], "version": 1, "draw_offer": None, "result": None,
                               "updated": time.time()}
                view = room_view(ROOMS[code], tok)
                view["token"] = tok
                return self.send_json(view)

            room = ROOMS.get(code)
            if not room:
                return self.send_json({"ok": False, "error": "No game with that code."}, 404)

            if action == "join":
                # Rejoining with a saved token keeps the same color.
                if token and token in (room["white"], room["black"]):
                    view = room_view(room, token)
                    view["token"] = token
                    return self.send_json(view)
                if room["black"] is None:
                    room["black"] = secrets.token_hex(12)
                    room["version"] += 1
                    room["updated"] = time.time()
                    view = room_view(room, room["black"])
                    view["token"] = room["black"]
                    return self.send_json(view)
                # A third visitor can watch.
                view = room_view(room, None)
                view["token"] = ""
                return self.send_json(view)

            color = "w" if token and token == room["white"] else "b" if token and token == room["black"] else None
            if color is None:
                return self.send_json({"ok": False, "error": "You are not a player in this game."}, 403)
            room["updated"] = time.time()

            if action == "move":
                try:
                    base = int(body.get("version", -1))
                except (TypeError, ValueError):
                    base = -1
                if base != room["version"]:
                    view = room_view(room, token)
                    view["ok"] = False
                    view["error"] = "The game changed. Board refreshed."
                    return self.send_json(view, 409)
                if room["result"]:
                    return self.send_json({"ok": False, "error": "The game is over."}, 400)
                turn = room["fen"].split()[1]
                if turn != color:
                    return self.send_json({"ok": False, "error": "It is not your turn."}, 400)
                fen = str(body.get("fen", ""))
                san = str(body.get("san", ""))[:12]
                if not re.match(r"^[prnbqkPRNBQK1-8/]+ [wb] (-|K?Q?k?q?) (-|[a-h][36]) \d+ \d+$", fen):
                    return self.send_json({"ok": False, "error": "Bad position."}, 400)
                room["fen"] = fen
                room["moves"].append(san)
                room["draw_offer"] = None
                result = body.get("result")
                if isinstance(result, str) and result:
                    room["result"] = result[:80]
                room["version"] += 1
                return self.send_json(room_view(room, token))

            if action == "resign":
                if not room["result"]:
                    room["result"] = "Black resigned. White wins." if color == "b" else "White resigned. Black wins."
                    room["version"] += 1
                return self.send_json(room_view(room, token))

            if action == "draw":
                what = str(body.get("offer", "offer"))
                if not room["result"]:
                    if what == "offer":
                        room["draw_offer"] = color
                    elif what == "accept" and room["draw_offer"] and room["draw_offer"] != color:
                        room["result"] = "Draw agreed."
                        room["draw_offer"] = None
                    elif what == "decline":
                        room["draw_offer"] = None
                    room["version"] += 1
                return self.send_json(room_view(room, token))

            if action == "rematch":
                room["fen"] = START_FEN
                room["moves"] = []
                room["result"] = None
                room["draw_offer"] = None
                # swap colors
                room["white"], room["black"] = room["black"] or room["white"], room["white"] if room["black"] else None
                if room["black"] is None:
                    room["black"], room["white"] = None, room["white"]
                room["version"] += 1
                return self.send_json(room_view(room, token))

        return self.send_json({"ok": False, "error": "Unknown action."}, 404)


def main():
    os.makedirs(GAMES_DIR, exist_ok=True)
    httpd = ThreadingHTTPServer((BIND, PORT), Handler)
    httpd.daemon_threads = True
    print("Pi Flash Games listening on http://%s:%d (games folder: %s)" % (BIND, PORT, GAMES_DIR), flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
