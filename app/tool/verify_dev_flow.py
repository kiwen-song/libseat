#!/usr/bin/env python3
"""End-to-end check of the Go API against the mock LNU school (app/tool/mock_school.py).

Prerequisite: app/tool/run_dev_backend.sh start --hours 00:00-24:00 --school-jpeg
(the "now" booking needs the library to be open right now; shorter legal end times are explicitly authorized).

Usage: backend-go/.venv/bin/python -I app/tool/verify_dev_flow.py [--findings] [--keep]
  --findings  also check the whole-hour end and image/jpg protocol regressions
  --keep      do not wipe the mock's reservations first (the script assumes a clean slate)
"""
import argparse
import base64
import hashlib
import json
import sys
import time
import urllib.error
import urllib.request
import uuid
from datetime import datetime, timedelta, timezone

API = "http://127.0.0.1:7790/api/v1"
MOCK = "http://127.0.0.1:7792"
TZ = timezone(timedelta(hours=8))
USER, PASSWORD = "20241405305", "000000"
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))   # never use the shell proxy
RESULTS = []


def call(method, url, body=None, token=None, idem=False, timeout=30):
    key = "verify-" + uuid.uuid4().hex if idem else None
    for _ in range(5):
        req = urllib.request.Request(url, method=method, data=None if body is None else json.dumps(body).encode())
        if body is not None:
            req.add_header("Content-Type", "application/json")
        if token:
            req.add_header("Authorization", "Bearer " + token)
        if key:
            req.add_header("Idempotency-Key", key)
        try:
            with OPENER.open(req, timeout=timeout) as r:
                return r.status, json.loads(r.read() or b"null")
        except urllib.error.HTTPError as e:
            if e.code == 429:                                   # API rate limit: back off and retry
                time.sleep(int(e.headers.get("Retry-After") or 5))
                continue
            return e.code, json.loads(e.read() or b"null")
    raise RuntimeError("rate limited too long")


def check(name, cond, detail=""):
    RESULTS.append((name, bool(cond), detail))
    print(f"[{'PASS' if cond else 'FAIL'}] {name}  {detail}", flush=True)
    return bool(cond)


def err(p):
    return (p or {}).get("error", {}).get("code", "") if isinstance(p, dict) else ""


def sha_of(data_url):
    return hashlib.sha256(base64.b64decode(data_url.split(",", 1)[1])).hexdigest()


def mock_state():
    return call("GET", MOCK + "/__mock/state")[1]


def poll(path, token, done, timeout=90):
    """GET path until data.status is in `done` (or a terminal failure); returns the data object."""
    deadline, data = time.time() + timeout, {}
    while time.time() < deadline:
        _, p = call("GET", API + path, token=token)
        data = (p or {}).get("data") or {}
        if data.get("status") in done or data.get("status") in ("failed", "expired", "cancelled"):
            return data
        time.sleep(1)
    return data


def login_auto(username):
    s, p = call("POST", API + "/auth/login", {
        "provider_id": "lnu", "school_username": username, "password": PASSWORD, "remember_credential": True,
        "device": {"installation_id": "ins_verify_auto", "platform": "android", "name": "verify"},
        "verification": {"mode": "auto"}})
    check("login (verification.mode=auto)", s == 200, f"HTTP {s} {err(p)}")
    return p["data"] if s == 200 else None


def login_manual(username):
    s, p = call("POST", API + "/auth/challenges", {"provider_id": "lnu", "school_username": username})
    if not check("POST /auth/challenges", s == 201, f"HTTP {s} {err(p)}"):
        return None
    ch = p["data"]
    sha = sha_of(ch["image"])
    answer = next((c["answer"] for c in mock_state()["login_captchas"] if c["image_sha256"] == sha), None)
    check("login challenge image is a mock captcha", answer, f"{ch['image_width']}x{ch['image_height']} answer={answer}")
    s, p = call("POST", API + "/auth/login", {
        "provider_id": "lnu", "school_username": username, "password": PASSWORD, "remember_credential": True,
        "device": {"installation_id": "ins_verify_manual", "platform": "ios"},
        "verification": {"mode": "manual", "challenge_id": ch["id"], "challenge_version": ch["version"],
                         "challenge_ticket": ch["challenge_ticket"], "answer": answer or "zzzz"}})
    check("login (verification.mode=manual, answer read from image hash)", s == 200, f"HTTP {s} {err(p)}")
    return p["data"] if s == 200 else None


def plan(tok, acc, date, mode, start, minutes, targets, allow_shorter=False):
    body = {"provider_account_id": acc, "booking_date": date, "timezone": "Asia/Shanghai", "start_mode": mode,
            "duration_minutes": minutes, "targets": targets,
            "fallback": {"allow_shorter": allow_shorter, "min_duration_minutes": 60, "allow_later_start": False}}
    if mode == "fixed":
        body["start_time"] = start
    return call("POST", API + "/booking-plans", body, tok, timeout=180)   # planning can probe many seats


def manual_attempt(tok, pl):
    s, p = call("POST", API + "/booking-attempts", {"plan_id": pl["id"], "plan_revision": pl["revision"],
                                                    "verification_mode": "manual", "client_reference": "verify-manual"},
                tok, idem=True)
    if not check("POST /booking-attempts (manual)", s == 202, f"HTTP {s} {err(p)}"):
        return None
    att = poll(f"/booking-attempts/{p['data']['id']}", tok, ("awaiting_challenge",), 30)
    if not check("attempt reaches awaiting_challenge", att.get("status") == "awaiting_challenge",
                 f"status={att.get('status')} {att.get('last_error')}"):
        return att
    s, p = call("GET", API + f"/booking-attempts/{att['id']}/challenge", token=tok)
    ch = p["data"]
    sha = sha_of(ch["image"])
    cap = next((c for c in mock_state()["booking_captchas"] if c["image_sha256"] == sha), None)
    check("GET .../challenge returns the mock click captcha", s == 200 and cap,
          f"{ch['image_width']}x{ch['image_height']} required_count={ch['required_count']} "
          f"targets={cap and [t['char'] for t in cap['targets']]}")
    clicks = [{"x": t["x"], "y": t["y"]} for t in cap["targets"]]
    s, p = call("POST", API + f"/booking-attempts/{att['id']}/challenge/answer",
                {"challenge_id": ch["id"], "challenge_version": ch["version"], "clicks": clicks}, tok, idem=True)
    check("POST .../challenge/answer", s == 202, f"HTTP {s} {err(p)} clicks={clicks}")
    return poll(f"/booking-attempts/{att['id']}", tok, ("succeeded",))


def auto_attempt(tok, pl):
    s, p = call("POST", API + "/booking-attempts", {"plan_id": pl["id"], "plan_revision": pl["revision"],
                                                    "verification_mode": "auto"}, tok, idem=True)
    if not check("POST /booking-attempts (auto)", s == 202, f"HTTP {s} {err(p)}"):
        return {}
    return poll(f"/booking-attempts/{p['data']['id']}", tok, ("succeeded",))


def action(tok, rid, name, expect):
    s, p = call("POST", API + f"/reservations/{rid}/actions/{name}", None, tok, idem=True)
    if not check(f"POST /reservations/{{id}}/actions/{name}", s == 202, f"HTTP {s} {err(p)}"):
        return
    op = poll(f"/reservation-operations/{p['data']['id']}", tok, ("succeeded",), 60)
    _, r = call("GET", API + f"/reservations/{rid}", token=tok)
    rv = r["data"]
    check(f"operation {name} succeeded -> reservation {expect}", op.get("status") == "succeeded" and rv["status"] == expect,
          f"op={op.get('status')} {op.get('last_error') or ''} reservation={rv['status']}/{rv['upstream_status']} "
          f"allowed={rv['allowed_actions']} return_deadline={rv['return_deadline']}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--findings", action="store_true")
    ap.add_argument("--keep", action="store_true")
    args = ap.parse_args()
    if not args.keep:
        call("POST", MOCK + "/__mock/reset", {"scope": "reservations"})
    now = datetime.now(TZ)
    today, tomorrow = now.strftime("%Y-%m-%d"), (now + timedelta(days=1)).strftime("%Y-%m-%d")

    s, p = call("GET", API + "/capabilities")
    check("GET /capabilities lists auto", s == 200 and "auto" in p["data"]["verification_modes"],
          str(p["data"]["verification_modes"]))
    auth = login_auto(USER)
    auth = login_manual(USER) or auth
    if not auth:
        return
    tok, acc = auth["access_token"], auth["provider_account"]["id"]
    base = f"/provider-accounts/{acc}"

    s, p = call("GET", API + f"{base}/overview?date={today}", token=tok)
    check("GET overview", s == 200, f"HTTP {s} {err(p)} dates={p.get('data', {}).get('available_dates')}")
    s, p = call("GET", API + f"{base}/library/filters", token=tok)
    check("GET library/filters", s == 200 and len(p["data"]["rooms"]) == 19,
          f"buildings={[b['name'] for b in p['data']['buildings']]} rooms={len(p['data']['rooms'])} dates={p['data']['dates']}")
    s, p = call("GET", API + f"{base}/library/rooms?building_id=2&date={today}", token=tok)
    check("GET library/rooms?building_id=2", s == 200 and p["data"]["items"],
          ", ".join(f"{r['id']}:{r['statistics'].get('free')}/{r['statistics'].get('totalSeats')}" for r in p["data"]["items"]))
    s, p = call("GET", API + f"{base}/library/rooms/29/layout?date={today}", token=tok)
    lay = p["data"]["layout"] if s == 200 else {}
    seats = [c for c in lay.get("layout", {}).values() if c.get("type") == "seat"]
    check("GET library/rooms/29/layout", s == 200 and lay["rows"] == 10 and lay["cols"] == 20 and len(seats) == 140,
          f"{lay.get('rows')}x{lay.get('cols')} seats={len(seats)} non-free={sum(c['status'] != 'FREE' for c in seats)}")
    s, p = call("GET", API + f"{base}/library/availability?date={tomorrow}&start_time=08:00&duration_minutes=120&building_id=2", token=tok)
    check("GET library/availability (tomorrow 08:00, 120 min)", s == 200,
          ", ".join(f"{i['room_id']}:{i['available_seats']}" for i in p["data"]["items"]) if s == 200 else f"HTTP {s} {err(p)}")
    s, p = call("GET", API + f"{base}/library/seats/17205/time-slots?date={today}&start_time=now", token=tok)
    check("GET library/seats/17205/time-slots?start_time=now", s == 200,
          f"starts={len(p['data']['start_options'])} ends={[e['value'] for e in p['data']['end_options']][:8]}" if s == 200 else f"HTTP {s} {err(p)}")

    # --- instant booking: today, start now, 120 min, rooms 29 + 30, manual click captcha
    targets = [{"building_id": "2", "room_id": "29", "seat_names": []}, {"building_id": "2", "room_id": "30", "seat_names": []}]
    s, p = plan(tok, acc, today, "now", None, 120, targets, allow_shorter=True)
    if check("POST /booking-plans (today, now, 120 min, rooms 29+30)", s == 201, f"HTTP {s} {err(p)} "
             + (json.dumps({k: p['data']['actual'][k] for k in ('room_id', 'seat_name', 'start_time', 'end_time')}) if s == 201 else "")):
        att = manual_attempt(tok, p["data"])
        if check("manual attempt succeeded", att and att.get("status") == "succeeded",
                 f"status={att and att.get('status')} error={att and att.get('last_error')}"):
            rid = att["reservation_id"]
            _, r = call("GET", API + f"/reservations/{rid}", token=tok)
            rv = r["data"]
            check("reservation synced", rv["status"] == "reserved",
                  f"{rv['booking_date']} {rv['start_time']}-{rv['end_time']} {rv['room_name']} #{rv['seat_name']} "
                  f"check_in_deadline={rv['check_in_deadline']} allowed={rv['allowed_actions']}")
            for name, expect in (("check-in", "in_use"), ("leave", "away"), ("return", "in_use"), ("stop", "completed")):
                action(tok, rid, name, expect)

    # --- tomorrow 08:00, auto verification (mock OCR solves the click captcha)
    s, p = plan(tok, acc, tomorrow, "fixed", "08:00", 120, [{"building_id": "2", "room_id": "29", "seat_names": ["64", "65"]}])
    if check("POST /booking-plans (tomorrow 08:00, seats 64/65)", s == 201, f"HTTP {s} {err(p)}"):
        att = auto_attempt(tok, p["data"])
        check("auto attempt succeeded", att.get("status") == "succeeded",
              f"status={att.get('status')} refreshes={att.get('captcha_refreshes')} error={att.get('last_error')}")

    # --- unattended task: runs in 5 s, books tomorrow 14:00 in room 30
    run_at = datetime.now(TZ) + timedelta(seconds=5)
    s, p = call("POST", API + "/tasks", {
        "kind": "reservation", "provider_account_id": acc, "run_at": run_at.isoformat(timespec="seconds"),
        "deadline_at": (run_at + timedelta(minutes=5)).isoformat(timespec="seconds"), "timezone": "Asia/Shanghai",
        "arrangement": {"booking_date": tomorrow, "start_mode": "fixed", "start_time": "14:00", "duration_minutes": 120,
                        "targets": [{"building_id": "2", "room_id": "30", "seat_names": []}],
                        "fallback": {"allow_shorter": False, "min_duration_minutes": 60, "allow_later_start": False}},
        "retry_policy": {}, "client_reference": "verify-task"}, tok, idem=True)
    if check("POST /tasks (run_at now+5s, deadline +5min)", s == 201, f"HTTP {s} {err(p)}"):
        t = poll(f"/tasks/{p['data']['id']}", tok, ("succeeded",), 120)
        check("task succeeded", t.get("status") == "succeeded",
              f"status={t.get('status')} attempts={t.get('attempt_count')} error={t.get('last_error')}")

    s, p = call("GET", API + "/reservations?limit=20", token=tok)
    check("GET /reservations", s == 200, "; ".join(f"{r['booking_date']} {r['start_time']}-{r['end_time']} "
                                                  f"{r['room_name']}#{r['seat_name']} {r['status']}" for r in p["data"]["items"]))

    if args.findings:
        original_config = mock_state()["config"]
        # 1) Real-school whole-hour ends: use the longest authorized shorter end.
        call("POST", MOCK + "/__mock/config", {"lenient_now_ends": False})
        started = time.time()
        s, p = plan(tok, acc, today, "now", None, 120, [{"building_id": "2", "room_id": "29", "seat_names": ["64", "65"]}], allow_shorter=True)
        check("[regression] whole-hour ends only: authorized now-plan", s == 201 and p["data"]["actual"]["end_time"].endswith(":00"), f"HTTP {s} {err(p) or 'plan created'} in "
              f"{time.time() - started:.1f}s (now={datetime.now(TZ):%H:%M}; now+120 is "
              f"{'not ' if datetime.now(TZ).minute else ''}a whole hour)")
        call("POST", MOCK + "/__mock/config", {"lenient_now_ends": original_config["lenient_now_ends"]})
        # 2) the real school sends the booking captcha as "data:image/jpg;base64,..."
        call("POST", MOCK + "/__mock/config", {"school_jpeg": True})
        s, p = plan(tok, acc, tomorrow, "fixed", "18:00", 120, [{"building_id": "2", "room_id": "29", "seat_names": []}])
        if s == 201:
            s2, p2 = call("POST", API + "/booking-attempts", {"plan_id": p["data"]["id"], "plan_revision": 1,
                                                              "verification_mode": "manual"}, tok, idem=True)
            att = poll(f"/booking-attempts/{p2['data']['id']}", tok, ("awaiting_challenge", "succeeded"), 30) if s2 == 202 else {}
            check("[regression] data:image/jpg captcha reaches manual verification", att.get("status") == "awaiting_challenge",
                  f"status={att.get('status')} error={(att.get('last_error') or {}).get('code')}")
            if att.get("status") == "awaiting_challenge":
                call("POST", API + f"/booking-attempts/{att['id']}/cancel", {}, tok, idem=True)
        else:
            check("[regression] data:image/jpg plan", False, f"HTTP {s} {err(p)}")
        call("POST", MOCK + "/__mock/config", {"school_jpeg": original_config["school_jpeg"]})

    failed = [n for n, good, _ in RESULTS if not good]
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} checks passed" + (f"; failed: {failed}" if failed else ""))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
