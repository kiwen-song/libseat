#!/usr/bin/env python3
"""Direct protocol checks against mock_school.py (no Go server): signatures, auth codes, captchas,
booking conflicts, action transitions and the /__mock control endpoints.

Usage: backend-go/.venv/bin/python -I app/tool/check_mock_protocol.py   (mock on 127.0.0.1:7792)
It resets the mock's reservations and sessions first.
"""
import base64
from datetime import datetime
import hashlib
import hmac
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

MOCK = (sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:7792").rstrip("/")
assert urllib.parse.urlsplit(MOCK).hostname in ("127.0.0.1", "localhost"), "Local mock only"
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))
OCR_TOKEN = os.environ.get("OCR_INTERNAL_TOKEN", "")
RESULTS = []


def enc(text):   # AES-128-CBC/PKCS7 via openssl, as the Go client does (key server_date_time, iv client_date_time)
    out = subprocess.run(["openssl", "enc", "-aes-128-cbc", "-K", b"server_date_time".hex(), "-iv",
                          b"client_date_time".hex(), "-base64", "-A"], input=text.encode(), capture_output=True)
    return out.stdout.decode().strip() + "_encrypt"


def call(method, path, query=None, form=None, token="", signed=True, secret="leos3cr3t", headers=None, body=None):
    q = dict(query or {})
    if token and "token" not in q:
        q["token"] = token
    url = MOCK + path + ("?" + urllib.parse.urlencode(q) if q else "")
    data = urllib.parse.urlencode(form).encode() if form is not None else body
    req = urllib.request.Request(url, data=data, method=method)
    if form is not None:
        req.add_header("Content-Type", "application/x-www-form-urlencoded;charset=UTF-8;application/json")
    if body is not None:
        req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", token)
    if signed:
        rid, date = str(uuid.uuid4()), str(int(time.time() * 1000))
        req.add_header("X-request-id", rid)
        req.add_header("X-request-date", date)
        req.add_header("X-hmac-request-key", hmac.new(secret.encode(), f"seat::{rid}::{date}::{method}".encode(),
                                                      hashlib.sha256).hexdigest())
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    try:
        with OPENER.open(req, timeout=10) as r:
            return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"null")


def check(name, cond, detail=""):
    RESULTS.append((name, bool(cond)))
    print(f"[{'PASS' if cond else 'FAIL'}] {name}  {detail}", flush=True)


def ctl(path, body=None):
    return call("POST" if body is not None else "GET", "/__mock/" + path, signed=False,
                body=json.dumps(body).encode() if body is not None else None)[1]


def login(user, password="000000", answer="abcd", captcha_id=""):
    u, p = enc(user), enc(password)
    return call("GET", "/rest/auth", {"username": u, "password": p, "captchaId": captcha_id, "answer": answer},
                headers={"username": u, "password": p})[1]


def main():
    assert call("GET", "/", signed=False)[1].get("mock") == "LNU school + OCR (dev only)", "Not a mock school"
    ctl("reset", {"scope": "all"})
    ctl("config", {"hours": "00:00-24:00", "lenient_now_ends": True, "word_count": 0,
                   "school_jpeg": False, "allow_early_checkin": False, "end_step_minutes": 60,
                   "search_building_id": False})
    st = ctl("state")
    today, tomorrow = st["open_dates"][0], st["open_dates"][-1]

    # login: captcha answer from the image, the abcd bypass, wrong captcha, wrong password, bad signature
    s, cap = call("GET", "/auth/createCaptcha", signed=False)
    answer = next(c["answer"] for c in ctl("state")["login_captchas"] if c["captchaId"] == cap["captchaId"])
    r = login("20240000001", answer=answer.upper(), captcha_id=cap["captchaId"])
    check("login with the drawn answer (case-insensitive)", r["status"] == "success" and r["data"]["token"])
    tok = r["data"]["token"]
    r = login("20240000001", answer=answer, captcha_id=cap["captchaId"])
    check("login captcha is single-use", r["code"] == "1" and "验证码" in r["message"], r["message"])
    check("dev bypass answer abcd", login("20240000002", "pw")["status"] == "success")
    r = login("20240000002", "wrong")
    check("wrong password -> code 12", r["code"] == "12", r["message"])
    r = login("20240000002", answer="zzzz")
    check("wrong captcha -> code 1 + 验证码", r["code"] == "1" and "验证码" in r["message"], r["message"])
    s, r = call("GET", "/rest/v2/user", token=tok, secret="not-the-secret")
    check("bad HMAC signature -> code 20", r["code"] == "20", r["message"])
    s, r = call("GET", "/rest/v2/user", token="nope")
    check("unknown session token -> code 12", r["code"] == "12", r["message"])
    s, r = call("GET", "/rest/v2/user", token=tok, query={"token": "other"})
    check("?token= must equal Authorization -> code 12", r["code"] == "12")
    s, r = call("GET", "/rest/v2/user", token=tok)
    user = r["data"]
    check("user", user["username"] == "20240000001" and isinstance(user["id"], int), json.dumps(user, ensure_ascii=False))
    s, r = call("GET", "/rest/v2/settings", signed=False)
    check("settings (unsigned, no token)", r["data"]["isCaptchaOpen"] is True and r["data"]["maxHour"] == 6,
          json.dumps(r["data"]["buildingOpenClose"]))
    s, r = call("POST", "/rest/v2/room/floors/1", form={}, token=tok)
    check("floors building 1", r["status"] == "success" and len(r["data"]) == 7)

    # times / search consistency for seat 64 (17205) today
    s, r = call("GET", f"/rest/v2/startTimesForSeat/17205/{today}", token=tok)
    starts = [o["id"] for o in r["data"]["startTimes"]]
    check("start times: now first, then whole hours", starts[0] == "now" and all(int(x) % 60 == 0 for x in starts[1:]),
          str(starts[:5]))
    s, r = call("GET", f"/rest/v2/endTimesForSeat/17205/{tomorrow}/480", token=tok)
    ends = [int(o["id"]) for o in r["data"]["endTimes"]]
    check("end times for 08:00: 09:00..14:00", ends == list(range(540, 841, 60)), str(ends))
    s, r = call("GET", f"/rest/v2/endTimesForSeat/17205/{tomorrow}/now", token=tok)
    check("now only for today -> code 2", r["code"] == "2")

    # booking captcha + check + freeBook
    def captcha_token(count=None):
        if count:
            ctl("config", {"word_count": count})
        s, c = call("POST", f"/cap/captcha/{tok}", {"username": user["username"]}, form={}, token=tok)
        caps = ctl("state")["booking_captchas"]
        return c, next(x for x in caps if x["token"] == c["token"])

    def check_clicks(c, pts):
        a = base64.b64encode(json.dumps(pts).encode()).decode()
        return call("GET", "/cap/checkCaptcha", {"a": a, "token": c["token"], "userId": str(user["id"]),
                                                 "username": user["username"]}, token=tok)[1]

    c, info = captcha_token(2)
    check("booking captcha shape", c["status"] == "OK" and c["wordCheckCount"] == 2 and c["image"].startswith(
        "data:image/png;base64,") and len(info["targets"]) == 2, f"targets={[t['char'] for t in info['targets']]}")
    rev = [{"x": t["x"], "y": t["y"]} for t in reversed(info["targets"])]
    check("clicks in the wrong order are rejected", check_clicks(c, rev)["status"] == "FAIL")
    check("a checked captcha cannot be re-checked", check_clicks(c, rev[::-1])["status"] == "FAIL")
    c, info = captcha_token()
    near = [{"x": t["x"] + 15, "y": t["y"] - 12} for t in info["targets"]]
    check("clicks within ~22px pass", check_clicks(c, near)["status"] == "OK")
    form = {"startTime": "480", "endTime": "600", "seat": "17205", "date": tomorrow, "userId": str(user["id"]),
            "username": user["username"], "authid": c["token"]}
    s, r = call("POST", "/rest/v2/freeBook", form=form, token=tok)
    check("freeBook tomorrow 08:00-10:00 seat 64", r["status"] == "success", r.get("message", ""))
    rid = r["data"]["id"] if r["status"] == "success" else 0
    s, r = call("POST", "/rest/v2/freeBook", form=form, token=tok)
    check("authid is single-use", r["code"] == "1" and "验证码" in r["message"], r["message"])
    c, info = captcha_token(1)
    check_clicks(c, [{"x": t["x"], "y": t["y"]} for t in info["targets"]])
    s, r = call("POST", "/rest/v2/freeBook", form=dict(form, authid=c["token"], seat="17206"), token=tok)
    check("overlapping booking for the same reader rejected", r["code"] == "1" and "有效预约" in r["message"], r["message"])
    tok2 = login("20240000003")["data"]["token"]
    s, u2 = call("GET", "/rest/v2/user", token=tok2)
    s, c2 = call("POST", f"/cap/captcha/{tok2}", {"username": "20240000003"}, form={}, token=tok2)
    t2 = next(x for x in ctl("state")["booking_captchas"] if x["token"] == c2["token"])
    a = base64.b64encode(json.dumps([{"x": t["x"], "y": t["y"]} for t in t2["targets"]]).encode()).decode()
    call("GET", "/cap/checkCaptcha", {"a": a, "token": c2["token"], "userId": str(u2["data"]["id"]),
                                      "username": "20240000003"}, token=tok2)
    s, r = call("POST", "/rest/v2/freeBook", form=dict(form, startTime="540", endTime="660", userId=str(u2["data"]["id"]),
                                                     username="20240000003", authid=c2["token"]), token=tok2)
    check("seat taken by someone else -> code 1", r["code"] == "1" and "被预约" in r["message"], r["message"])
    s, r = call("GET", f"/rest/v2/endTimesForSeat/17205/{tomorrow}/420", token=tok)
    check("end times stop at the next booking", [o["id"] for o in r["data"]["endTimes"]] == ["480"],
          str([o["value"] for o in r["data"]["endTimes"]]))
    s, r = call("GET", f"/rest/v2/searchSeats/{tomorrow}/540/660", {"batch": 300, "page": 1, "roomId": "29"}, token=tok)
    names = {s_["name"] for s_ in r["data"]["seats"].values()}
    check("searchSeats excludes the booked seat", "64" not in names and "65" in names, f"{len(names)} free seats")
    check("search results identify rooms without requiring buildingId",
          all(str(seat.get("roomId")) == "29" and "buildingId" not in seat for seat in r["data"]["seats"].values()))
    s, r = call("GET", f"/rest/v2/room/layoutByDate/29/{tomorrow}", token=tok)
    seat64 = next(v for v in r["data"]["layout"].values() if v.get("name") == "64" and v["type"] == "seat")
    check("layout shows the booking", seat64["status"] == "BOOKED", seat64["status"])

    # actions: check-in too early, invalid transitions, cancel
    s, r = call("GET", f"/rest/v2/checkIn/{rid}", token=tok)
    check("check-in before begin-30min rejected", r["code"] == "1" and "签到" in r["message"], r["message"])
    s, r = call("GET", f"/rest/v2/leave/{rid}", token=tok)
    check("leave from RESERVE rejected (code 1)", r["code"] == "1", r["message"])
    s, r = call("GET", f"/rest/v2/stop/{rid}", token=tok2)
    check("someone else's reservation -> code 1", r["code"] == "1", r["message"])
    s, r = call("GET", f"/rest/v2/cancel/{rid}", token=tok)
    check("cancel RESERVE -> CANCEL", r["status"] == "success" and r["data"]["status"] == "CANCEL", r["message"])
    s, r = call("GET", "/rest/v2/history/1/10", token=tok)
    h = r["data"]["reservations"][0]
    day = datetime.strptime(tomorrow, "%Y-%m-%d")
    check("history keeps cancelled ones using compact locations and real aliases stat/loc/date", h["stat"] == "CANCEL"
          and h["loc"] == "崇山校区图书馆3层三楼理科书库64号"
          and h["date"] == f"{day.year}-{day.month}-{day.day}" and "status" not in h, h["loc"])

    # seed + expiry
    r = ctl("seed", {"status": "CHECK_IN", "room": 29, "seat": "64", "begin": "00:00", "end": "23:59", "date": today,
                     "username": "20240000001"})
    check("seed CHECK_IN", r.get("ok") and r["reservation"]["status"] == "CHECK_IN")
    r = ctl("seed", {"status": "RESERVE", "room": 29, "seat": "65", "begin": "00:00", "end": "01:00", "date": today,
                     "username": "20240000001"})
    check("seeded RESERVE in the past expires to MISS", r["reservation"]["status"] in ("MISS",), r["reservation"]["status"])
    s, r = call("GET", "/rest/v2/user/reservations", token=tok)
    check("user/reservations lists only active ones", [x["status"] for x in r["data"]] == ["CHECK_IN"])
    s, r = call("GET", f"/rest/v2/leave/{r['data'][0]['id']}", token=tok)
    check("leave sets returnDeadline", r["data"]["status"] == "AWAY" and r["data"]["returnDeadline"], r["data"].get("returnDeadline"))

    # OCR endpoints
    hdr = {"Authorization": "Bearer " + OCR_TOKEN}
    s, r = call("GET", "/internal/healthz", signed=False, headers={"Authorization": "Bearer wrong"})
    check("OCR rejects a wrong bearer token", s == 401)
    s, r = call("GET", "/internal/healthz", signed=False, headers=hdr)
    check("OCR healthz", s == 200 and r["ready"] is True, json.dumps(r))
    s, cap = call("GET", "/auth/createCaptcha", signed=False)
    img = cap["captchaImage"].split(",", 1)[1]
    s, r = call("POST", "/internal/v1/solve/login", signed=False, headers=hdr,
                body=json.dumps({"image_base64": img, "request_id": "x", "deadline": "2030-01-01T00:00:00Z"}).encode())
    want = next(c["answer"] for c in ctl("state")["login_captchas"] if c["captchaId"] == cap["captchaId"])
    check("OCR solves its own login captcha", r.get("status") == "solved" and r["answer"] == want, json.dumps(r))
    ctl("config", {"ocr_abstain": True})
    s, r = call("POST", "/internal/v1/solve/login", signed=False, headers=hdr, body=json.dumps({"image_base64": img}).encode())
    check("ocr_abstain", r.get("status") == "abstained", json.dumps(r))
    ctl("config", {"ocr_abstain": False, "word_count": 0})

    ctl("reset", {"scope": "all"})
    failed = [n for n, good in RESULTS if not good]
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} checks passed" + (f"; failed: {failed}" if failed else ""))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
