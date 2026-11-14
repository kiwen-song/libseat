#!/usr/bin/env python3
"""Local mock of the Liaoning University library seat-booking site ("LNU school").

One port serves three things:
  * the school protocol spoken by backend-go/internal/provider/lnu (client.go, reservations.go);
  * the OCR-internal protocol spoken by backend-go/internal/captcha/client.go;
  * dev control endpoints under /__mock/ (state dump, reset, seed, runtime config).

Shapes follow backend-go/internal/testutil/fixture.go and the captured responses in archive/legacy/_recon/.
DEV-ONLY behaviour (never true for the real school):
  * any username logs in with password "000000" or "pw";
  * the login captcha answer "abcd" is always accepted;
  * /__mock/state exposes captcha answers and click targets so scripts can solve challenges.

Run:  backend-go/.venv/bin/python -I app/tool/mock_school.py --host 127.0.0.1 --port 7792
"""
from __future__ import annotations

import argparse
import base64
import functools
import hashlib
import hmac
import io
import json
import math
import os
import random
import re
import secrets
import socket
import subprocess
import sys
import threading
import time
import traceback
import zlib
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

from PIL import Image, ImageDraw, ImageFilter, ImageFont

TZ = timezone(timedelta(hours=8), "Asia/Shanghai")  # China has no DST
ACTIVE = ("RESERVE", "CHECK_IN", "AWAY")
ALL_STATUSES = ACTIVE + ("COMPLETE", "CANCEL", "MISS", "STOP", "INCOMPLETE")
CAPTCHA_TTL = 60          # seconds a login/booking captcha (and its verified authid) stays valid
CLICK_TOLERANCE = 22      # px between a click and the target glyph centre
AES_KEY, AES_IV = b"server_date_time", b"client_date_time"

# ----------------------------------------------------------------------------- static data
BUILDINGS = {1: "蒲河校区图书馆", 2: "崇山校区图书馆"}
# /rest/v2/free/filters "rooms" rows as captured in _recon/filters.json: [id, name, building, floor, flag]
ROOMS_RAW = [
    [34, "智慧空间", 1, 3, "0"], [11, "二楼书库南", 2, 2, None], [12, "二楼书库北", 2, 2, None],
    [24, "四楼南自习室", 2, 4, None], [25, "四楼北自习室", 2, 4, None], [29, "三楼理科书库", 2, 3, None],
    [30, "三楼智慧研修空间", 2, 3, None], [32, "二楼背诵长廊", 2, 2, None], [26, "4楼阅览室", 1, 4, None],
    [27, "5楼阅览室", 1, 5, None], [28, "6楼阅览室", 1, 6, None], [3, "704", 1, 7, None],
    [4, "706", 1, 7, None], [2, "708", 1, 7, None], [17, "三楼走廊", 1, 3, None],
    [18, "四楼走廊", 1, 4, None], [19, "五楼走廊", 1, 5, None], [20, "六楼走廊", 1, 6, None],
    [21, "七楼走廊", 1, 7, None],
]
# floorId values captured for building 2 (archive/legacy/_recon/floors_b2.json); building 1 ids are invented.
FLOORS = {2: {1: 9, 2: 2, 3: 3, 4: 10, 5: 11, 6: 12}, 1: {n: 100 + n for n in range(1, 8)}}
# Room 29 grid from archive/legacy/_recon/layout_r29.json (10 x 20). "." empty, W window, D door, CJK = compass
# label (an empty cell with a name), digits = seat name. Seat ids follow the captured numbering.
ROOM29 = """
.  .  .  .  .  .  W  W  W  北 W  W  W  .  .  .  .  .  .  .
.  14 16 30 32 46 48 62 64 78 80 94 96 110 112 126 128 . . .
.  13 15 29 31 45 47 61 63 77 79 93 95 109 111 125 127 . . .
.  10 12 26 28 42 44 58 60 74 76 90 92 106 108 122 124 138 140 .
西 9  11 25 27 41 43 57 59 73 75 89 91 105 107 121 123 137 139 东
.  6  8  22 24 38 40 54 56 70 72 86 88 102 104 118 120 134 136 .
.  5  7  21 23 37 39 53 55 69 71 85 87 101 103 117 119 133 135 .
.  2  4  18 20 34 36 50 52 66 68 82 84 98 100 114 116 130 132 .
.  1  3  17 19 33 35 49 51 65 67 81 83 97 99 113 115 129 131 .
.  .  .  .  .  .  .  .  D  南 D  .  .  .  .  .  .  .  .  .
"""
# Seats 64/65 of room 29 (used throughout the docs and fixtures) are never "occupied by others".
ALWAYS_FREE = {"17205", "17206"}
CJK_POOL = "".join(dict.fromkeys("天地人和山水日月风云花草木林春秋东西南北上下左右大小多少高低长短明前后里外开关出入来去学习"
                                 "读书文字图馆座位安静时间知识海洋光阳星河江湖田石金土火电门车马鸟鱼青白红黄绿蓝心手口目耳"))
LOGIN_ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789"  # no 0/o/1/l/i, like the real images


class Config:
    """Runtime knobs; CLI flags set them, POST /__mock/config changes them on the fly."""
    hmac_secret = "leos3cr3t"
    ocr_token = ""
    ocr_abstain = False
    word_count = 0              # 0 = random 1 or 2 targets per booking captcha
    today_only = False
    open_min, close_min = 6 * 60, 22 * 60
    lenient_now_ends = False    # extra now-relative end times (see --help)
    booking_captcha = True
    school_jpeg = False         # emulate the real school's "data:image/jpg" booking captcha
    history_aliases_only = True # avoid hiding protocol bugs behind duplicate status/location fields
    history_unavailable = False
    drop_next_action_response = False
    allow_early_checkin = False # local integration flows can run outside library hours
    end_step_minutes = 60       # default whole-hour end items; 30 tests fractional durations
    search_building_id = False # school seats can identify the room without repeating its building

    def as_dict(self):
        return {"ocr_abstain": self.ocr_abstain, "word_count": self.word_count, "today_only": self.today_only,
                "hours": f"{hm(self.open_min)}-{hm(self.close_min)}", "lenient_now_ends": self.lenient_now_ends,
                "booking_captcha": self.booking_captcha, "school_jpeg": self.school_jpeg,
                "history_aliases_only": self.history_aliases_only,
                "history_unavailable": self.history_unavailable,
                "drop_next_action_response": self.drop_next_action_response,
                "allow_early_checkin": self.allow_early_checkin,
                "end_step_minutes": self.end_step_minutes,
                "search_building_id": self.search_building_id,
                "ocr_token_configured": bool(self.ocr_token)}


CFG = Config()


# ----------------------------------------------------------------------------- small helpers
def hm(m: int) -> str:
    return f"{m // 60:02d}:{m % 60:02d}"


def parse_hm(text: str, allow24: bool = False) -> int:
    m = re.fullmatch(r"([01]\d|2[0-3]):([0-5]\d)", text or "")
    if m:
        return int(m[1]) * 60 + int(m[2])
    if allow24 and text == "24:00":
        return 1440
    raise ValueError(f"bad HH:MM {text!r}")


def parse_hours(text: str) -> tuple[int, int]:
    a, _, b = text.partition("-")
    lo, hi = parse_hm(a.strip()), parse_hm(b.strip(), allow24=True)
    if lo >= hi:
        raise ValueError("opening time must be before closing time")
    return lo, hi


def now() -> datetime:
    return datetime.now(TZ).replace(microsecond=0)


def today() -> str:
    return now().strftime("%Y-%m-%d")


def now_min() -> int:
    n = now()
    return n.hour * 60 + n.minute


def at(date: str, minutes: int) -> datetime:
    return datetime.strptime(date, "%Y-%m-%d").replace(tzinfo=TZ) + timedelta(minutes=minutes)


def valid_date(date: str) -> bool:
    try:
        return datetime.strptime(date, "%Y-%m-%d").strftime("%Y-%m-%d") == date
    except ValueError:
        return False


def open_dates() -> list[str]:
    n = now()
    dates = [n.strftime("%Y-%m-%d")]
    if not CFG.today_only:
        dates.append((n + timedelta(days=1)).strftime("%Y-%m-%d"))
    return dates


def school_user_id(username: str) -> int:
    return 20000 + zlib.crc32(username.encode()) % 70000   # stable across logins and restarts


def ok(data=None, message=""):
    return {"status": "success", "code": "0", "message": message, "data": data}


def fail(code: str, message: str):
    return {"status": "fail", "code": code, "message": message, "data": None}


def cap_fail(message: str):
    return {"status": "FAIL", "message": message}     # shape of _recon/cap_live.json


# ----------------------------------------------------------------------------- AES-128-CBC
# The venv has no crypto library, so this is a compact FIPS-197 decryptor (decryption only).
def _rotl8(x, s):
    return ((x << s) | (x >> (8 - s))) & 0xFF


def _xtime(a):
    return ((a << 1) ^ 0x1B) & 0xFF if a & 0x80 else a << 1


def _gmul(a, b):
    r = 0
    while b:
        if b & 1:
            r ^= a
        a, b = _xtime(a), b >> 1
    return r


def _build_sbox():
    sbox, p, q = [0] * 256, 1, 1
    while True:   # p walks the multiplicative group, q tracks its inverse
        p = (p ^ (p << 1) ^ (0x1B if p & 0x80 else 0)) & 0xFF
        q ^= (q << 1) & 0xFF
        q ^= (q << 2) & 0xFF
        q ^= (q << 4) & 0xFF
        if q & 0x80:
            q ^= 0x09
        sbox[p] = q ^ _rotl8(q, 1) ^ _rotl8(q, 2) ^ _rotl8(q, 3) ^ _rotl8(q, 4) ^ 0x63
        if p == 1:
            break
    sbox[0] = 0x63
    return sbox


SBOX = _build_sbox()
INV_SBOX = [0] * 256
for _i, _v in enumerate(SBOX):
    INV_SBOX[_v] = _i
M9, M11, M13, M14 = ([_gmul(x, k) for x in range(256)] for k in (9, 11, 13, 14))


def _round_keys(key: bytes) -> list[list[int]]:
    words, rcon = [list(key[i:i + 4]) for i in range(0, 16, 4)], 1
    for i in range(4, 44):
        t = list(words[i - 1])
        if i % 4 == 0:
            t = [SBOX[b] for b in t[1:] + t[:1]]
            t[0] ^= rcon
            rcon = _xtime(rcon)
        words.append([a ^ b for a, b in zip(words[i - 4], t)])
    return [sum(words[4 * r:4 * r + 4], []) for r in range(11)]


def _decrypt_block(block: bytes, rks) -> bytes:
    s = [b ^ k for b, k in zip(block, rks[10])]          # state byte r + 4c = row r, column c
    for rnd in range(9, -1, -1):
        s = [s[r + 4 * ((c - r) % 4)] for c in range(4) for r in range(4)]   # InvShiftRows
        s = [INV_SBOX[b] ^ k for b, k in zip(s, rks[rnd])]                    # InvSubBytes+AddRoundKey
        if rnd:
            out = []
            for c in range(4):                                                # InvMixColumns
                a0, a1, a2, a3 = s[4 * c:4 * c + 4]
                out += [M14[a0] ^ M11[a1] ^ M13[a2] ^ M9[a3], M9[a0] ^ M14[a1] ^ M11[a2] ^ M13[a3],
                        M13[a0] ^ M9[a1] ^ M14[a2] ^ M11[a3], M11[a0] ^ M13[a1] ^ M9[a2] ^ M14[a3]]
            s = out
    return bytes(s)


def aes128_cbc_decrypt(data: bytes, key: bytes, iv: bytes) -> bytes:
    if not data or len(data) % 16:
        raise ValueError("ciphertext length")
    rks, out, prev = _round_keys(key), bytearray(), iv
    for i in range(0, len(data), 16):
        block = data[i:i + 16]
        out += bytes(a ^ b for a, b in zip(_decrypt_block(block, rks), prev))
        prev = block
    n = out[-1]
    if not 1 <= n <= 16 or out[-n:] != bytes([n]) * n:
        raise ValueError("PKCS7 padding")
    return bytes(out[:-n])


def decrypt_field(value: str) -> str:
    """'<base64>_encrypt' (AES-128-CBC, key server_date_time, iv client_date_time) -> plain text."""
    try:
        raw = base64.b64decode(value.removesuffix("_encrypt").replace(" ", "+"), validate=True)
        return aes128_cbc_decrypt(raw, AES_KEY, AES_IV).decode("utf-8")
    except (ValueError, UnicodeDecodeError):
        return ""


# ----------------------------------------------------------------------------- rooms & seats
def _seat_cell(sid: int, name: str, window=False, power=False, computer=False) -> dict:
    return {"id": sid, "name": name, "type": "seat", "status": "FREE", "window": window, "power": power,
            "computer": computer, "local": False, "enabled": True, "direction": 0}


def _token_cell(tok: str) -> dict:
    if tok == ".":
        return {"type": "empty"}
    if tok in ("W", "D"):
        return {"name": "", "type": "window" if tok == "W" else "door"}
    return {"name": tok, "type": "empty"}


def _room29_grid():
    lines = ROOM29.strip().splitlines()
    cells = {}
    for r, line in enumerate(lines):
        for c, tok in enumerate(line.split()):
            if tok.isdigit():
                n = int(tok)
                cells[r * 1000 + c] = _seat_cell(17141 + n + (n >= 83) + (n >= 87), tok)
            else:
                cells[r * 1000 + c] = _token_cell(tok)
    return len(lines), 20, cells


def _generated_grid(rid: int):
    """Deterministic plausible layout: windows on top, doors at the bottom, desk blocks + aisles."""
    rnd = random.Random(rid)
    rows, cols, period = rnd.randint(8, 10), rnd.randint(12, 20), rnd.choice((3, 4))
    mid_r, mid_c, cells, n = rows // 2, cols // 2, {}, 0
    for r in range(rows):
        for c in range(cols):
            if r == 0:
                tok = "北" if c == mid_c else ("W" if abs(c - mid_c) <= 3 else ".")
            elif r == rows - 1:
                tok = "南" if c == mid_c else ("D" if abs(c - mid_c) == 1 else ".")
            elif c in (0, cols - 1):
                tok = ("西" if c == 0 else "东") if r == mid_r else "."
            elif (c - 1) % period == period - 1 or rnd.random() < 0.05:
                tok = "."            # aisle or a random gap
            else:
                n += 1
                cells[r * 1000 + c] = _seat_cell(rid * 10000 + n, str(n), window=r == 1, power=rnd.random() < 0.35,
                                                 computer=rid in (30, 34) and rnd.random() < 0.5)
                continue
            cells[r * 1000 + c] = _token_cell(tok)
    return rows, cols, cells


def _build_rooms():
    rooms, seats = {}, {}
    for rid, name, bid, floor, _flag in ROOMS_RAW:
        rows, cols, cells = _room29_grid() if rid == 29 else _generated_grid(rid)
        room = {"id": rid, "name": name, "building": bid, "floor": floor, "rows": rows, "cols": cols, "cells": cells}
        rooms[rid] = room
        for key, cell in cells.items():
            if cell["type"] == "seat":
                seats[str(cell["id"])] = (room, key, cell)
    return rooms, seats


ROOMS, SEATS = _build_rooms()


def baseline(date: str, sid: str):
    """Deterministic ~40% of seats are taken by other readers for the whole day."""
    if sid in ALWAYS_FREE:
        return None
    h = int.from_bytes(hashlib.sha256(f"{date}|{sid}".encode()).digest()[:4], "big") % 100
    if h >= 40:
        return None
    if date != today():
        return "BOOKED"
    return "IN_USE" if h < 30 else ("BOOKED" if h < 36 else "AWAY")


# ----------------------------------------------------------------------------- captcha images
@functools.lru_cache(maxsize=None)
def font_path() -> str:
    candidates = []
    try:
        out = subprocess.run(["fc-list", ":lang=zh", "file"], capture_output=True, text=True, timeout=5).stdout
        candidates = [line.split(":")[0].strip() for line in out.splitlines() if line.strip()]
    except (OSError, subprocess.SubprocessError):
        pass
    candidates += ["/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc",
                   "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc"]
    candidates.sort(key=lambda f: ("Sans" not in f, "Bold" not in f))
    for f in candidates:
        if os.path.exists(f):
            return f
    sys.exit("mock_school: no CJK font found (install fonts-noto-cjk)")


@functools.lru_cache(maxsize=None)
def font(size: int):
    for index in (2, 0):   # Noto Sans CJK .ttc: face 2 is the Simplified Chinese one
        try:
            f = ImageFont.truetype(font_path(), size, index=index)
            if index == 0 or "SC" in f.getname()[0]:
                return f
        except OSError:
            continue
    raise RuntimeError("cannot load font")


def encode_image(img: Image.Image, jpeg=False) -> tuple[str, str]:
    """-> (data URL, sha256 of the image bytes). The sha lets the mock OCR recognise its own images."""
    buf = io.BytesIO()
    if jpeg:
        img.convert("RGB").save(buf, "JPEG", quality=85)
        prefix = "data:image/jpg;base64,"      # what the real school sends (archive/legacy/_recon/cap_reserve.json)
    else:
        img.save(buf, "PNG", optimize=True)
        prefix = "data:image/png;base64,"
    raw = buf.getvalue()
    return prefix + base64.b64encode(raw).decode(), hashlib.sha256(raw).hexdigest()


def stamp(img: Image.Image, ch: str, center, size: int, angle: float, color) -> tuple[float, float]:
    """Draw one rotated glyph centred near `center`; return the centre of its actual ink."""
    tile = Image.new("RGBA", (76, 76), (0, 0, 0, 0))
    ImageDraw.Draw(tile).text((38, 38), ch, font=font(size), fill=tuple(color) + (255,), anchor="mm")
    tile = tile.rotate(angle, resample=Image.Resampling.BICUBIC)
    box = tile.getchannel("A").getbbox() or (0, 0, 76, 76)
    ox, oy = int(center[0]) - 38, int(center[1]) - 38
    img.paste(tile, (ox, oy), tile)
    return ox + (box[0] + box[2]) / 2, oy + (box[1] + box[3]) / 2


def textured_background(w: int, h: int, rnd) -> Image.Image:
    img = Image.new("RGB", (w, h))
    d = ImageDraw.Draw(img)
    top = (rnd.randint(175, 205), rnd.randint(205, 230), rnd.randint(235, 255))
    bottom = (rnd.randint(225, 245), rnd.randint(235, 250), rnd.randint(235, 255))
    for y in range(h):                                   # light sky gradient
        t = y / (h - 1)
        d.line([(0, y), (w, y)], fill=tuple(int(a + (b - a) * t) for a, b in zip(top, bottom)))
    for _ in range(rnd.randint(2, 4)):                   # soft hills
        base, x, pts = rnd.randint(h // 2, h - 10), 0, [(0, h)]
        while x <= w + 60:
            pts.append((x, base - rnd.randint(0, 45)))
            x += rnd.randint(25, 60)
        g = rnd.randint(165, 215)
        d.polygon(pts + [(w, h)], fill=(g - 25, g, g - 35 + rnd.randint(0, 30)))
    for _ in range(w * h // 35):                         # speckle texture
        c = rnd.randint(150, 250)
        d.point((rnd.randrange(w), rnd.randrange(h)), fill=(c, c, c - rnd.randint(0, 20)))
    for _ in range(3):
        d.line([(rnd.randrange(w), rnd.randrange(h)) for _ in range(3)], fill=(rnd.randint(150, 210),) * 3)
    return img.filter(ImageFilter.SMOOTH)


def booking_captcha_images(count: int, rnd):
    """330x160 click captcha with 4-6 glyphs, plus the hint image listing the targets in order."""
    w, h = 330, 160
    img = textured_background(w, h, rnd)
    chars = rnd.sample(CJK_POOL, rnd.randint(max(4, count), 6))
    points: list[tuple[int, int]] = []
    for _ in range(3000):
        if len(points) == len(chars):
            break
        p = (rnd.randint(28, w - 28), rnd.randint(28, h - 28))
        if all(math.dist(p, q) >= 54 for q in points):
            points.append(p)
    chars = chars[:len(points)]          # the first 3 points always fit, so count <= len(points)
    centres = []
    for ch, p in zip(chars, points):
        color = rnd.choice([(128, 0, 160), (30, 60, 200), (200, 30, 60), (20, 120, 40), (150, 70, 0)])
        centres.append(stamp(img, ch, p, rnd.randint(28, 36), rnd.uniform(-35, 35), color))
    targets = chars[:count]
    hint = Image.new("RGB", (36 + 32 * count, 36), (250, 250, 248))
    hd = ImageDraw.Draw(hint)
    for i, ch in enumerate(targets):
        hd.text((34 + 32 * i, 18), ch, font=font(24), fill=(20, 160, 60), anchor="mm")
    return img, hint, chars, [(round(x), round(y)) for x, y in centres[:count]]


def login_captcha_image(answer: str, rnd) -> Image.Image:
    """160x70 like the real one (archive/legacy/_recon/captcha.png): italic-ish letters with a strike line."""
    w, h = 160, 70
    img = Image.new("RGB", (w, h), (rnd.randint(238, 252),) * 3)
    d = ImageDraw.Draw(img)
    for _ in range(120):
        c = rnd.randint(170, 230)
        d.point((rnd.randrange(w), rnd.randrange(h)), fill=(c, c, c))
    color = (rnd.randint(20, 50), rnd.randint(40, 90), rnd.randint(130, 180))
    x = 26
    for ch in answer:
        stamp(img, ch, (x, 34 + rnd.randint(-5, 5)), rnd.randint(34, 40), rnd.uniform(-18, 12), color)
        x += 36
    y0 = rnd.randint(30, 44)
    d.line([(6, y0), (60, y0 + rnd.randint(-6, 6)), (110, y0 + rnd.randint(-8, 8)), (154, y0)], fill=color, width=2)
    return img


# ----------------------------------------------------------------------------- state
class Store:
    """All mutable mock state; every access happens under `lock`. Bookings/sessions persist to disk."""

    def __init__(self, path: str):
        self.path, self.lock = path, threading.RLock()
        self.reservations: list[dict] = []
        self.action_calls: list[dict] = []
        self.tokens: dict[str, dict] = {}
        self.login_caps: dict[str, dict] = {}
        self.book_caps: dict[str, dict] = {}
        self.by_sha: dict[str, dict] = {}       # image sha256 -> answer/centres, for the mock OCR
        # Ids keep growing across resets/fresh state files so the Go DB never sees a reused upstream id.
        self.next_id = int(time.time()) - 1_790_000_000
        self.load()

    def load(self):
        if not self.path or not os.path.exists(self.path):
            return
        try:
            with open(self.path, encoding="utf-8") as f:
                data = json.load(f)
        except (OSError, ValueError) as e:              # keep the bad file for inspection, start empty
            os.replace(self.path, self.path + ".corrupt")
            print(f"mock_school: unreadable state {self.path} ({e}); moved to .corrupt", file=sys.stderr)
            return
        self.reservations = data.get("reservations", [])
        self.action_calls = data.get("action_calls", [])
        self.tokens = data.get("tokens", {})
        self.next_id = max(self.next_id, int(data.get("next_id", 0)))

    def save(self):
        if not self.path:
            return
        os.makedirs(os.path.dirname(self.path) or ".", exist_ok=True)
        tmp = self.path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"version": 1, "next_id": self.next_id, "reservations": self.reservations,
                       "action_calls": self.action_calls,
                       "tokens": self.tokens}, f, ensure_ascii=False, indent=1)
        os.replace(tmp, self.path)

    def reset(self, scope: str):
        if scope in ("all", "reservations"):
            self.reservations = []
            self.action_calls = []
        if scope in ("all", "sessions"):
            self.tokens = {}
        if scope == "all":
            self.login_caps, self.book_caps, self.by_sha = {}, {}, {}
        self.save()

    def prune_captchas(self):
        cutoff = time.time() - 600
        for table in (self.login_caps, self.book_caps, self.by_sha):
            for k in [k for k, v in table.items() if v["at"] < cutoff]:
                del table[k]

    def sweep(self):
        """Time-driven transitions: missed check-in -> MISS, finished slot -> COMPLETE."""
        day, minute, changed = today(), now_min(), False
        for r in self.reservations:
            if r["status"] not in ACTIVE:
                continue
            over = r["date"] < day or (r["date"] == day and minute >= r["end"])
            late = r["status"] == "RESERVE" and (r["date"] < day or (r["date"] == day and minute >= r["begin"] + 30))
            if over or late:
                r["status"], r["updated"] = ("MISS" if r["status"] == "RESERVE" else "COMPLETE"), now().isoformat()
                changed = True
        if changed:
            self.save()


STORE: Store  # created in main()


# ----------------------------------------------------------------------------- availability
def active_on(date: str):
    return [r for r in STORE.reservations if r["date"] == date and r["status"] in ACTIVE]


def seat_states(date: str) -> dict[str, str]:
    """seat id -> layout status caused by mock bookings (IN_USE > AWAY > BOOKED)."""
    rank, out = {"BOOKED": 1, "AWAY": 2, "IN_USE": 3}, {}
    for r in active_on(date):
        s = {"RESERVE": "BOOKED", "CHECK_IN": "IN_USE", "AWAY": "AWAY"}[r["status"]]
        if rank[s] > rank.get(out.get(r["seat"], ""), 0):
            out[r["seat"]] = s
    return out


def seat_status(date: str, sid: str, booked: dict) -> str:
    return booked.get(sid) or baseline(date, sid) or "FREE"


def busy(date: str, sid: str) -> list[tuple[int, int]]:
    return sorted((r["begin"], r["end"]) for r in active_on(date) if r["seat"] == sid)


def seat_free(date: str, sid: str, b: int, e: int) -> bool:
    return baseline(date, sid) is None and all(e <= rb or b >= re_ for rb, re_ in busy(date, sid))


def end_options(date: str, sid: str, start: int, is_now: bool) -> list[int]:
    """Legal end items until min(close, start+6h, next booking on the seat)."""
    if not CFG.open_min <= start < CFG.close_min or baseline(date, sid):
        return []
    limit = min(CFG.close_min, start + 360)
    for b, e in busy(date, sid):
        if b <= start < e:
            return []
        if b > start:
            limit = min(limit, b)
    step = CFG.end_step_minutes
    ends = set(range((start // step + 1) * step, limit + 1, step))
    if is_now and CFG.lenient_now_ends:
        # The Go planner needs end == now + duration exactly; offer now+60k for the last 5 minutes
        # of "now" so a plan made a few minutes earlier still validates at submit time.
        ends |= {start - j + 60 * k for j in range(5) for k in range(1, 7) if start < start - j + 60 * k <= limit}
    return sorted(ends)


def start_options(date: str, sid: str) -> list[tuple[str, str]]:
    out, is_today, minute = [], date == today(), now_min()
    if is_today and end_options(date, sid, minute, True):
        out.append(("now", "现在"))
    first = -(-CFG.open_min // 60) * 60
    if is_today:
        first = max(first, (minute // 60 + 1) * 60)
    for h in range(first, CFG.close_min - 60 + 1, 60):
        if end_options(date, sid, h, False):
            out.append((str(h), hm(h)))
    return out


def user_overlap(user: str, date: str, b: int, e: int) -> bool:
    return any(r["username"] == user and r["begin"] < e and b < r["end"] for r in active_on(date))


def seat_json(room: dict, key: int, cell: dict, status: str) -> dict:
    return dict(cell, status=status, roomId=room["id"], roomName=room["name"], buildingId=room["building"],
                buildingName=BUILDINGS[room["building"]], floor=room["floor"], x=key % 1000, y=key // 1000)


# ----------------------------------------------------------------------------- reservations view
def checkin_window_message(date: str, begin: int) -> str:
    a, b = at(date, begin - 30), at(date, begin + 30)
    return f"请在 {a.month}月{a.day}日{a.hour}点{a.minute:02d}分 至 {b.hour}点{b.minute:02d}分 之间前往场馆签到"


def school_view(r: dict, history=False) -> dict:
    """A reservation the way reservations.go reads it (plus the real history aliases date/loc/stat)."""
    room, _key, cell = SEATS[r["seat"]]
    building = BUILDINGS[room["building"]]
    loc = f"{building}{room['floor']}层{room['name']}，座位号{cell['name']}"
    v = {"id": r["id"], "receipt": f"{r['username'][-4:]}-{r['id'] % 1000:03d}-{r['id'] % 7}",
         "onDate": r["date"], "begin": hm(r["begin"]), "end": hm(r["end"]), "seatId": cell["id"],
         "seatName": cell["name"], "roomId": room["id"], "roomName": room["name"], "buildingId": room["building"],
         "buildingName": building, "floor": room["floor"], "location": loc, "status": r["status"],
         "checkedIn": r["status"] in ("CHECK_IN", "AWAY"), "message": ""}
    if r["status"] == "RESERVE":
        v["checkInDeadline"] = at(r["date"], r["begin"] + 30).isoformat()
        v["message"] = checkin_window_message(r["date"], r["begin"])
    if r["status"] == "AWAY" and r.get("return_deadline"):
        v["returnDeadline"] = r["return_deadline"]
        v["awayBegin"] = r.get("away_begin", "")
        v["message"] = f"暂离中，请在 {r['return_deadline'][11:16]} 前返回"
    if history:
        day = at(r["date"], 0)
        history_loc = f"{building}{room['floor']}层{room['name']}{cell['name']}号"
        v.update(date=f"{day.year}-{day.month}-{day.day}", loc=history_loc, stat=r["status"])
        if CFG.history_aliases_only:
            v = {key: v[key] for key in ("id", "date", "begin", "end", "stat", "loc")}
    return v


def new_reservation(user: str, date: str, begin: int, end: int, sid: str, status="RESERVE") -> dict:
    r = {"id": STORE.next_id, "username": user, "date": date, "begin": begin, "end": end, "seat": sid,
         "status": status, "created": now().isoformat(), "updated": now().isoformat()}
    if status == "AWAY":
        r["away_begin"], r["return_deadline"] = hm(now_min()), (now() + timedelta(minutes=30)).isoformat()
    STORE.next_id += 1
    STORE.reservations.append(r)
    STORE.save()
    return r


# ----------------------------------------------------------------------------- school handlers
class Req:
    def __init__(self, method, path, query, headers, body: bytes):
        self.method, self.path, self.query, self.headers, self.body = method, path, query, headers, body
        self.user = self.token = None

    @property
    def form(self) -> dict:
        return {k: v[0] for k, v in parse_qs(self.body.decode("utf-8", "replace"), keep_blank_values=True).items()}

    @property
    def json(self) -> dict:
        value = json.loads(self.body or b"{}")
        if not isinstance(value, dict):
            raise ValueError("JSON object expected")
        return value


def signature_ok(req: Req) -> bool:
    rid, date, key = (req.headers.get(h, "") for h in ("X-request-id", "X-request-date", "X-hmac-request-key"))
    if not (rid and date.isdigit() and key) or abs(time.time() * 1000 - int(date)) > 10 * 60 * 1000:
        return False
    msg = f"seat::{rid}::{int(date)}::{req.method.upper()}".encode()
    return hmac.compare_digest(hmac.new(CFG.hmac_secret.encode(), msg, hashlib.sha256).hexdigest(), key)


def h_login_captcha(req):
    rnd = random.SystemRandom()
    answer = "".join(rnd.choice(LOGIN_ALPHABET) for _ in range(4))
    cid = "".join(rnd.choice("0123456789abcdefghijklmnopqrstuvwxyz") for _ in range(13))
    url, sha = encode_image(login_captcha_image(answer, rnd))
    STORE.prune_captchas()
    STORE.login_caps[cid] = {"answer": answer, "sha": sha, "at": time.time()}
    STORE.by_sha[sha] = {"kind": "login", "answer": answer, "at": time.time()}
    return {"captchaId": cid, "captchaImage": url}


def h_login(req):
    q, hd = req.query, req.headers
    if hd.get("username") and q.get("username") and hd.get("username") != q.get("username"):
        return fail("2", "参数非法")
    username = decrypt_field(hd.get("username") or q.get("username", ""))
    password = decrypt_field(hd.get("password") or q.get("password", ""))
    cap = STORE.login_caps.pop(q.get("captchaId", ""), None)          # one attempt per captcha
    answer = q.get("answer", "").strip().lower()
    if not (answer == "abcd" or (cap and time.time() - cap["at"] <= CAPTCHA_TTL and answer == cap["answer"])):
        return fail("1", "验证码错误")
    if not username or password not in ("000000", "pw"):
        return fail("12", "登录失败: 用户名或密码不正确")
    token = secrets.token_hex(16)
    STORE.tokens[token] = {"username": username, "at": now().isoformat()}
    STORE.save()
    return ok({"token": token})


def h_settings(req):
    o, c = hm(CFG.open_min), hm(CFG.close_min)
    return ok({"isCaptchaOpen": CFG.booking_captcha, "maxHour": 6, "minHour": 1,
               "buildingOpenClose": [[1, o, c], [2, o, c]], "checkInBefore": 30, "checkInAfter": 30, "awayTime": 30})


def h_user(req):
    u = req.user
    checked_in = any(r["username"] == u and r["status"] == "CHECK_IN" for r in STORE.reservations)
    return ok({"id": school_user_id(u), "username": u, "name": f"读者{u[-4:]}", "status": "NORMAL",
               "checkedIn": checked_in, "violationCount": 0, "lastLogin": STORE.tokens[req.token]["at"]})


def h_filters(req):
    return ok({"buildings": [[b, n, 0, ""] for b, n in BUILDINGS.items()], "rooms": ROOMS_RAW,
               "hours": 20, "dates": open_dates()})


def h_floors(req, building):
    b = int(building)
    if b not in BUILDINGS:
        return fail("2", "场馆不存在")
    return ok([{"buildingId": b, "building": BUILDINGS[b], "floorId": fid, "floorName": f"{num}楼层", "floorNum": num}
               for num, fid in FLOORS[b].items()])


def h_stats(req, building, date):
    if not valid_date(date):
        return fail("2", "参数非法")
    booked, out = seat_states(date), []
    for room in sorted((r for r in ROOMS.values() if r["building"] == int(building)), key=lambda r: (r["floor"], r["id"])):
        counts = {"FREE": 0, "IN_USE": 0, "BOOKED": 0, "AWAY": 0}
        for cell in room["cells"].values():
            if cell["type"] == "seat":
                counts[seat_status(date, str(cell["id"]), booked)] += 1
        out.append({"roomId": room["id"], "room": room["name"], "floor": room["floor"], "maxHour": 6,
                    "reserved": counts["BOOKED"], "inUse": counts["IN_USE"], "away": counts["AWAY"],
                    "totalSeats": sum(counts.values()), "free": counts["FREE"], "disableSeat": 0,
                    "offsetTop": "", "offsetLeft": "", "angle": "", "window": False, "power": False, "computer": False})
    return ok(out)


def h_layout(req, room_id, date):
    room = ROOMS.get(int(room_id))
    if not room or not valid_date(date):
        return fail("2", "房间不存在或日期非法")
    booked, cells = seat_states(date), {}
    for key, cell in room["cells"].items():
        cells[str(key)] = dict(cell, status=seat_status(date, str(cell["id"]), booked)) if cell["type"] == "seat" else cell
    return ok({"id": room["id"], "name": room["name"], "cols": room["cols"], "rows": room["rows"], "layout": cells})


def h_search(req, date, begin, end):
    b, e, q = int(begin), int(end), req.query
    batch, page = min(max(int(q.get("batch") or 300), 1), 1000), max(int(q.get("page") or 1), 1)
    room_id, building_id = q.get("roomId", ""), q.get("buildingId", "")
    found = []
    if date in open_dates() and CFG.open_min <= b < e <= CFG.close_min:
        for room in sorted(ROOMS.values(), key=lambda r: r["id"]):
            if (room_id and str(room["id"]) != room_id) or (building_id and str(room["building"]) != building_id):
                continue
            for key, cell in sorted(room["cells"].items()):
                if cell["type"] == "seat" and seat_free(date, str(cell["id"]), b, e):
                    found.append((key, seat_json(room, key, cell, "FREE")))
    chunk = found[(page - 1) * batch:page * batch]
    if not CFG.search_building_id:
        for _key, seat in chunk:
            seat.pop("buildingId", None)
    # The real site keys a single-room result by layout key (col = key % 1000, row = key // 1000).
    seats = {str(k): s for k, s in chunk} if room_id else [s for _, s in chunk]
    return ok({"seats": seats})


def h_starts(req, sid, date):
    if sid not in SEATS or not valid_date(date):
        return fail("2", "座位不存在或日期非法")
    if date not in open_dates():
        return fail("2", "该日期未开放预约")
    opts = start_options(date, sid)
    if not opts:
        return fail("1", "该座位已被预约，暂无可选时间")
    return ok({"startTimes": [{"id": i, "value": v} for i, v in opts]})


def h_ends(req, sid, date, start):
    if sid not in SEATS or not valid_date(date):
        return fail("2", "座位不存在或日期非法")
    if date not in open_dates():
        return fail("2", "该日期未开放预约")
    if start == "now":
        if date != today():
            return fail("2", "参数非法：仅当天可选择现在")
        ends = end_options(date, sid, now_min(), True)
    else:
        if start not in {i for i, _ in start_options(date, sid)}:
            return fail("1", "该座位所选开始时间已被预约")
        ends = end_options(date, sid, int(start), False)
    if not ends:
        return fail("1", "该座位已被预约")
    return ok({"endTimes": [{"id": str(m), "value": hm(m)} for m in ends]})


def h_book_captcha(req, path_token):
    if path_token != req.token:
        return fail("12", "登录已失效，请重新登录")
    if req.query.get("username", req.user) != req.user:
        return cap_fail("参数非法")
    rnd = random.SystemRandom()
    count = CFG.word_count or rnd.choice((1, 2))
    img, hint, chars, centres = booking_captcha_images(count, rnd)
    image_url, sha = encode_image(img, CFG.school_jpeg)
    hint_url, _ = encode_image(hint, CFG.school_jpeg)
    token = secrets.token_hex(16)
    STORE.prune_captchas()
    STORE.book_caps[token] = {"username": req.user, "count": count, "chars": chars, "centres": centres,
                              "sha": sha, "at": time.time(), "state": "new"}
    STORE.by_sha[sha] = {"kind": "booking", "centres": centres, "at": time.time()}
    return {"status": "OK", "token": token, "wordCheckCount": count, "image": image_url, "wordImage": hint_url}


def h_check_captcha(req):
    q = req.query
    if q.get("username") != req.user or q.get("userId") != str(school_user_id(req.user)):
        return cap_fail("参数非法")
    cap = STORE.book_caps.get(q.get("token", ""))
    if not cap or cap["username"] != req.user or cap["state"] != "new" or time.time() - cap["at"] > CAPTCHA_TTL:
        return cap_fail("验证码已失效，请刷新后重试")
    try:
        clicks = json.loads(base64.b64decode(q.get("a", "").replace(" ", "+")))
        good = isinstance(clicks, list) and len(clicks) == cap["count"] and all(
            math.dist((float(c["x"]), float(c["y"])), t) <= CLICK_TOLERANCE for c, t in zip(clicks, cap["centres"]))
    except (ValueError, TypeError, KeyError):
        good = False
    cap["state"] = "verified" if good else "failed"     # one check per captcha, like the real site
    return {"status": "OK", "code": "0", "message": "验证成功"} if good else cap_fail("验证码错误，请重新点选")


def h_free_book(req):
    f, user = req.form, req.user
    if f.get("username") != user or f.get("userId") != str(school_user_id(user)):
        return fail("2", "参数非法")
    sid, date = f.get("seat", ""), f.get("date", "")
    if sid not in SEATS:
        return fail("2", "座位不存在")
    if date not in open_dates():
        return fail("2", "该日期未开放预约")
    if CFG.booking_captcha:
        cap = STORE.book_caps.get(f.get("authid", ""))
        if not cap or cap["username"] != user or cap["state"] != "verified" or time.time() - cap["at"] > CAPTCHA_TTL:
            return fail("1", "验证码校验未通过，请重新验证")
        cap["state"] = "used"                            # authid is single-use
    start, end = int(f.get("startTime", "")), int(f.get("endTime", ""))
    if start == -1:
        if date != today():
            return fail("2", "参数非法：仅当天可选择现在")
        begin, ends = now_min(), end_options(date, sid, now_min(), True)
    else:
        begin = start
        ends = end_options(date, sid, start, False) if str(start) in {i for i, _ in start_options(date, sid)} else []
    if user_overlap(user, date, begin, max(end, begin + 1)):
        return fail("1", "已有1个有效预约，请在使用结束后再次进行选择")
    if not seat_free(date, sid, begin, max(end, begin + 1)):
        return fail("1", "该座位已被预约")
    if end not in ends:
        return fail("1", "所选时间不可预约，请重新选择")
    return ok(school_view(new_reservation(user, date, begin, end, sid)), "预约成功")


def h_reservations(req):
    mine = [r for r in STORE.reservations if r["username"] == req.user and r["status"] in ACTIVE]
    return ok([school_view(r) for r in sorted(mine, key=lambda r: (r["date"], r["begin"]))])


def h_history(req, page, size):
    if CFG.history_unavailable:
        return 503, fail("503", "模拟历史接口暂不可用")
    page, size = max(int(page), 1), min(max(int(size), 1), 100)
    mine = sorted((r for r in STORE.reservations if r["username"] == req.user),
                  key=lambda r: (r["date"], r["begin"], r["id"]), reverse=True)
    return ok({"reservations": [school_view(r, history=True) for r in mine[(page - 1) * size:page * size]],
               "count": len(mine)})


TRANSITIONS = {"checkIn": {"RESERVE": "CHECK_IN", "AWAY": "CHECK_IN"}, "leave": {"CHECK_IN": "AWAY"},
               "stop": {"CHECK_IN": "COMPLETE", "AWAY": "COMPLETE"}, "cancel": {"RESERVE": "CANCEL"}}
ACTION_LABEL = {"checkIn": "签到", "leave": "暂离", "stop": "结束使用", "cancel": "取消预约"}


def h_action(req, action, rid):
    STORE.action_calls.append({"action": action, "reservation_id": str(rid)})
    r = next((r for r in STORE.reservations if str(r["id"]) == rid and r["username"] == req.user), None)
    if r is None:
        return fail("1", "预约不存在")
    target = TRANSITIONS[action].get(r["status"])
    if target is None:
        return fail("1", f"当前预约状态（{r['status']}）不能{ACTION_LABEL[action]}")
    if (action == "checkIn" and r["status"] == "RESERVE" and not CFG.allow_early_checkin
            and now() < at(r["date"], r["begin"] - 30)):
        return fail("1", f"未到签到时间，请在 {hm(max(r['begin'] - 30, 0))} 后签到")
    message = {"checkIn": "签到成功", "leave": "暂离成功", "stop": "结束使用成功", "cancel": "退座成功"}[action]
    if action == "leave":
        r["away_begin"], r["return_deadline"] = hm(now_min()), (now() + timedelta(minutes=30)).isoformat()
        message = f"暂离成功，请在 {r['return_deadline'][11:16]} 前返回"
    elif r["status"] == "AWAY":
        r.pop("return_deadline", None)
    r["status"], r["updated"] = target, now().isoformat()
    STORE.save()
    return ok(school_view(r), message)


# ----------------------------------------------------------------------------- OCR + control
def h_ocr_health(req):
    return {"ready": True, "model_version": "mock"}


def h_ocr_solve(req, kind):
    body = req.json
    if CFG.ocr_abstain:
        return {"status": "abstained", "reason": "mock", "elapsed_ms": 1, "model_version": "mock"}
    try:
        raw = base64.b64decode(body.get("image_base64", ""), validate=True)
    except ValueError:
        return 400, {"error": "image_base64 is not base64"}
    ref = STORE.by_sha.get(hashlib.sha256(raw).hexdigest())
    if not ref or ref["kind"] != kind:
        return {"status": "abstained", "reason": "unknown image", "elapsed_ms": 1, "model_version": "mock"}
    if kind == "login":
        return {"status": "solved", "answer": ref["answer"], "elapsed_ms": 3, "model_version": "mock"}
    if body.get("required_count") != len(ref["centres"]):
        return {"status": "abstained", "reason": "required_count mismatch", "elapsed_ms": 1, "model_version": "mock"}
    return {"status": "solved", "clicks": [{"x": x, "y": y} for x, y in ref["centres"]], "elapsed_ms": 5,
            "model_version": "mock"}


def h_state(req):
    t = time.time()
    return {"now": now().isoformat(), "today": today(), "open_dates": open_dates(), "config": CFG.as_dict(),
            "next_reservation_id": STORE.next_id,
            "action_calls": STORE.action_calls,
            "sessions": [{"token": k, "username": v["username"], "user_id": school_user_id(v["username"]),
                          "since": v["at"]} for k, v in STORE.tokens.items()],
            "reservations": [dict(school_view(r), username=r["username"]) for r in STORE.reservations],
            "login_captchas": [{"captchaId": k, "answer": v["answer"], "image_sha256": v["sha"],
                                "age_s": round(t - v["at"], 1)} for k, v in STORE.login_caps.items()],
            "booking_captchas": [{"token": k, "username": v["username"], "wordCheckCount": v["count"],
                                  "chars": "".join(v["chars"]), "state": v["state"], "image_sha256": v["sha"],
                                  "age_s": round(t - v["at"], 1),
                                  "targets": [{"char": ch, "x": x, "y": y} for ch, (x, y) in zip(v["chars"], v["centres"])]}
                                 for k, v in STORE.book_caps.items()]}


def h_reset(req):
    scope = req.json.get("scope", "all")
    if scope not in ("all", "reservations", "sessions"):
        return 400, {"ok": False, "error": "scope must be all, reservations or sessions"}
    STORE.reset(scope)
    return {"ok": True, "scope": scope}


def h_seed(req):
    b = req.json
    username = str(b.get("username") or (list(STORE.tokens.values())[-1]["username"] if STORE.tokens else ""))
    room = ROOMS.get(int(b.get("room", 29)))
    seat = next((str(c["id"]) for c in (room or {}).get("cells", {}).values()
                 if c["type"] == "seat" and c["name"] == str(b.get("seat", ""))), None)
    date, status = b.get("date") or today(), b.get("status", "RESERVE")
    if not username or not seat or not valid_date(date) or status not in ALL_STATUSES:
        return 400, {"ok": False, "error": "need username (or a logged-in session), room, seat name, date, status"}
    begin, end = parse_hm(b.get("begin", "")), parse_hm(b.get("end", ""), allow24=True)
    if end <= begin:
        return 400, {"ok": False, "error": "end must be after begin"}
    if status in ACTIVE and any(r["seat"] == seat and r["begin"] < end and begin < r["end"] for r in active_on(date)):
        return 409, {"ok": False, "error": "seat already has an active mock booking in that window"}
    r = new_reservation(username, date, begin, end, seat, status)
    STORE.sweep()   # a RESERVE seeded in the past becomes MISS right away, like the real site
    return 201, {"ok": True, "reservation": dict(school_view(r), username=username)}


def h_config(req):
    b = req.json
    if "end_step_minutes" in b:
        if b["end_step_minutes"] not in (30, 60):
            return 400, {"ok": False, "error": "end_step_minutes must be 30 or 60"}
        CFG.end_step_minutes = b["end_step_minutes"]
    for key in ("ocr_abstain", "lenient_now_ends", "booking_captcha", "school_jpeg", "today_only",
                "history_aliases_only", "history_unavailable", "drop_next_action_response", "allow_early_checkin",
                "search_building_id"):
        if key in b:
            setattr(CFG, key, bool(b[key]))
    if "word_count" in b:
        if b["word_count"] not in (0, 1, 2, 3):
            return 400, {"ok": False, "error": "word_count must be 0 (random), 1, 2 or 3"}
        CFG.word_count = b["word_count"]
    if "hours" in b:
        CFG.open_min, CFG.close_min = parse_hours(b["hours"])
    return {"ok": True, "config": CFG.as_dict()}


def h_index(req):
    return {"mock": "LNU school + OCR (dev only)", "config": CFG.as_dict(), "open_dates": open_dates(),
            "control": ["GET /__mock/state", "POST /__mock/reset {scope}", "POST /__mock/seed {...}",
                        "POST /__mock/config {...}"]}


# flags: s = HMAC-signed by the Go client, a = needs a school session token, o = OCR bearer token
ROUTES = [(m, re.compile(p), fn, flags) for m, p, fn, flags in [
    ("GET", r"/auth/createCaptcha", h_login_captcha, ""),
    ("GET", r"/rest/auth", h_login, "s"),
    ("GET", r"/rest/v2/settings", h_settings, ""),
    ("GET", r"/rest/v2/user", h_user, "sa"),
    ("GET", r"/rest/v2/free/filters", h_filters, "sa"),
    ("POST", r"/rest/v2/room/floors/(\d+)", h_floors, "sa"),
    ("GET", r"/rest/v2/room/stats2/(\d+)/([\d-]+)", h_stats, "sa"),
    ("GET", r"/rest/v2/room/layoutByDate/(\d+)/([\d-]+)", h_layout, "sa"),
    ("GET", r"/rest/v2/searchSeats/([\d-]+)/(\d+)/(\d+)", h_search, "sa"),
    ("GET", r"/rest/v2/startTimesForSeat/(\d+)/([\d-]+)", h_starts, "sa"),
    ("GET", r"/rest/v2/endTimesForSeat/(\d+)/([\d-]+)/(now|\d+)", h_ends, "sa"),
    ("POST", r"/cap/captcha/([^/]+)", h_book_captcha, "sa"),
    ("GET", r"/cap/checkCaptcha", h_check_captcha, "sa"),
    ("POST", r"/rest/v2/freeBook", h_free_book, "sa"),
    ("GET", r"/rest/v2/user/reservations", h_reservations, "sa"),
    ("GET", r"/rest/v2/history/(\d+)/(\d+)", h_history, "sa"),
    ("GET", r"/rest/v2/(checkIn|leave|stop|cancel)/(\d+)", h_action, "sa"),
    ("GET", r"/internal/healthz", h_ocr_health, "o"),
    ("POST", r"/internal/v1/solve/(login|booking)", h_ocr_solve, "o"),
    ("GET", r"/__mock/state", h_state, ""),
    ("POST", r"/__mock/reset", h_reset, ""),
    ("POST", r"/__mock/seed", h_seed, ""),
    ("POST", r"/__mock/config", h_config, ""),
    ("GET", r"/", h_index, ""),
]]


def dispatch(req: Req):
    for method, rx, fn, flags in ROUTES:
        m = rx.fullmatch(req.path)
        if not m:
            continue
        if req.method != method:
            return 405, fail("405", "请求方法不支持")
        if "o" in flags and not (CFG.ocr_token and hmac.compare_digest(req.headers.get("Authorization", ""),
                                                                      "Bearer " + CFG.ocr_token)):
            return 401, {"error": "unauthorized"}
        if "s" in flags and not signature_ok(req):
            return 200, fail("20", "请求签名校验失败")
        if "a" in flags:
            token = req.headers.get("Authorization", "")
            session = STORE.tokens.get(token)
            # Every business request carries ?token= too; checkCaptcha's `token` is the captcha token.
            if not session or (req.path != "/cap/checkCaptcha" and req.query.get("token") != token):
                return 200, fail("12", "登录已失效，请重新登录")
            req.user, req.token = session["username"], token
        STORE.sweep()
        try:
            result = fn(req, *m.groups())
        except (ValueError, KeyError, TypeError) as e:
            if req.path.startswith(("/__mock/", "/internal/")):
                return 400, {"ok": False, "error": str(e)}
            return 200, fail("2", "参数非法")
        return result if isinstance(result, tuple) else (200, result)
    return 404, fail("404", "接口不存在")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version, sys_version = "LNUMock/1.0", ""

    def do_GET(self):
        self._serve("GET")

    def do_POST(self):
        self._serve("POST")

    def _serve(self, method):
        parts = urlsplit(self.path)
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length > 0 else b""
        query = {k: v[0] for k, v in parse_qs(parts.query, keep_blank_values=True).items()}
        req = Req(method, parts.path, query, self.headers, body)
        drop_response = False
        try:
            with STORE.lock:
                status, payload = dispatch(req)
                if (CFG.drop_next_action_response
                    and re.fullmatch(r"/rest/v2/(checkIn|leave|stop|cancel)/[^/]+", req.path)
                    and status == 200 and isinstance(payload, dict) and payload.get("status") == "success"):
                    CFG.drop_next_action_response = False
                    drop_response = True
        except Exception:                                    # keep serving; show the bug in the log
            traceback.print_exc()
            status, payload = 500, fail("500", "mock internal error")
        if drop_response:
            self.close_connection = True
            self.connection.shutdown(socket.SHUT_RDWR)
            self.connection.close()
            sys.stderr.write(f"{now():%H:%M:%S} {method} {parts.path} -> committed, response dropped\n")
            return
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json;charset=UTF-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        outcome = payload.get("status", payload.get("ok", "")) if isinstance(payload, dict) else ""
        code = payload.get("code", "") if isinstance(payload, dict) else ""
        detail = f" {payload.get('message')}" if code not in ("", "0") else ""
        # Never log query strings (tokens, encrypted credentials) nor the session token in /cap/captcha/<token>.
        path = "/cap/captcha/<token>" if parts.path.startswith("/cap/captcha/") else parts.path
        sys.stderr.write(f"{now():%H:%M:%S} {method} {path} -> {status} {outcome}{'/' + code if code else ''}{detail}\n")

    def log_message(self, *_args):
        pass


# ----------------------------------------------------------------------------- main
def main():
    p = argparse.ArgumentParser(description="Mock LNU seat-booking school + OCR for local development.")
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=7792)
    p.add_argument("--state", default="/tmp/zuoyue-dev/mock_state.json",
                   help="persist bookings/sessions here ('' disables persistence)")
    p.add_argument("--hmac-secret", default=os.environ.get("LNU_HMAC_SECRET", "leos3cr3t"))
    p.add_argument("--ocr-token", default=os.environ.get("OCR_INTERNAL_TOKEN", ""),
                   help="Bearer token for /internal/* (default: $OCR_INTERNAL_TOKEN)")
    p.add_argument("--ocr-abstain", action="store_true", help="OCR always answers {status: abstained}")
    p.add_argument("--word-count", type=int, choices=(1, 2, 3), default=int(os.environ.get("MOCK_WORD_COUNT") or 0),
                   help="force wordCheckCount of booking captchas (default random 1/2; $MOCK_WORD_COUNT)")
    p.add_argument("--today-only", action="store_true", help="only offer today's date in free/filters")
    p.add_argument("--hours", default="06:00-22:00", help="building opening hours, e.g. 00:00-24:00")
    p.add_argument("--lenient-now-ends", action="store_true",
                   help="for start=now also offer end times now+1h..now+6h (the real school only offers whole "
                        "hours; the Go planner needs end == now+duration, so 'now' plans need this flag)")
    p.add_argument("--no-booking-captcha", action="store_true", help="settings.isCaptchaOpen=false")
    p.add_argument("--school-jpeg", action="store_true",
                   help="booking captcha as JPEG with the real school's 'data:image/jpg;base64,' prefix")
    a = p.parse_args()
    CFG.hmac_secret, CFG.ocr_token, CFG.ocr_abstain, CFG.word_count = a.hmac_secret, a.ocr_token, a.ocr_abstain, a.word_count
    CFG.today_only, CFG.lenient_now_ends, CFG.school_jpeg = a.today_only, a.lenient_now_ends, a.school_jpeg
    CFG.booking_captcha = not a.no_booking_captcha
    CFG.open_min, CFG.close_min = parse_hours(a.hours)
    # FIPS-197 C.1 known-answer check of the hand-written AES before trusting it with logins.
    assert _decrypt_block(bytes.fromhex("69c4e0d86a7b0430d8cdb78070b4c55a"),
                          _round_keys(bytes(range(16)))).hex() == "00112233445566778899aabbccddeeff"
    global STORE
    STORE = Store(a.state)
    server = ThreadingHTTPServer((a.host, a.port), Handler)
    server.daemon_threads = True
    print(f"mock LNU school + OCR on http://{a.host}:{a.port}  hours={a.hours}  dates={open_dates()}  "
          f"state={a.state or '(memory)'}  font={font_path()}  ocr_token={'set' if CFG.ocr_token else 'MISSING'}",
          file=sys.stderr, flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
