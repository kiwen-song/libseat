#!/usr/bin/env bash
# Dev launcher: mock LNU school + mock OCR (app/tool/mock_school.py, :7792) and the real Go API (:7790).
#
#   app/tool/run_dev_backend.sh [start] [mock_school.py flags...]   start (restarts if already running)
#   app/tool/run_dev_backend.sh stop                                 stop both processes
#   app/tool/run_dev_backend.sh status                               show pids / health
#
# Examples of mock flags: --hours 00:00-24:00 (library "always open"), --lenient-now-ends,
# --word-count 2, --ocr-abstain, --today-only.  Runtime toggles: POST :7792/__mock/config.
# Everything (keys, SQLite DB, mock state, logs, pids) lives in /tmp/zuoyue-dev.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BACKEND="$ROOT/backend-go"
PY="$BACKEND/.venv/bin/python"
MOCK="$ROOT/app/tool/mock_school.py"
DEV=/tmp/zuoyue-dev
KEYS="$DEV/keys.env"
MOCK_PORT="${MOCK_PORT:-7792}"
API_ADDR="${API_ADDR:-0.0.0.0:7790}"
API_PORT="${API_ADDR##*:}"

# Talk to 127.0.0.1 directly: the shell's proxy settings must not leak into either process.
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY

alive() {  # alive <pidfile> <expected command fragment>
  local pid
  [[ -f "$1" ]] || return 1
  pid="$(cat "$1")"
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && grep -q -- "$2" "/proc/$pid/cmdline" 2>/dev/null
}

stop_one() {  # stop_one <name> <expected command fragment>
  local pidfile="$DEV/$1.pid" pid
  if alive "$pidfile" "$2"; then
    pid="$(cat "$pidfile")"
    kill "$pid"
    for _ in $(seq 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.2; done
    kill -0 "$pid" 2>/dev/null && kill -9 "$pid"
    echo "stopped $1 (pid $pid)"
  fi
  rm -f "$pidfile"
}

wait_http() {  # wait_http <url> <name>
  for _ in $(seq 50); do
    curl -fsS --noproxy '*' -o /dev/null "$1" 2>/dev/null && return 0
    sleep 0.2
  done
  echo "$2 did not become ready; see $DEV/$2.log" >&2
  tail -n 20 "$DEV/$2.log" >&2 || true
  exit 1
}

start() {
  mkdir -p "$DEV"
  chmod 700 "$DEV"
  if [[ ! -s "$KEYS" ]]; then
    (umask 077 && "$BACKEND/bin/keygen" > "$KEYS")
    echo "generated $KEYS"
  fi
  chmod 600 "$KEYS"
  set -a
  # shellcheck disable=SC1090
  source "$KEYS"   # MASTER_KEY_ID, MASTER_KEY, IDEMPOTENCY_HMAC_KEY, OPS_TOKEN, OCR_INTERNAL_TOKEN
  set +a
  stop_one server "bin/server"
  stop_one mock_school "mock_school.py"

  nohup "$PY" -I "$MOCK" --host 127.0.0.1 --port "$MOCK_PORT" --state "$DEV/mock_state.json" "$@" \
    >> "$DEV/mock_school.log" 2>&1 &
  echo $! > "$DEV/mock_school.pid"
  wait_http "http://127.0.0.1:$MOCK_PORT/" mock_school

  env APP_ENV=development HTTP_ADDR="$API_ADDR" DATABASE_PATH="$DEV/libseat.db" TZ=Asia/Shanghai \
    LNU_BASE_URL="http://127.0.0.1:$MOCK_PORT" LNU_HMAC_SECRET=leos3cr3t \
    OCR_URL="http://127.0.0.1:$MOCK_PORT" OCR_INTERNAL_TOKEN="$OCR_INTERNAL_TOKEN" OCR_REQUIRED_FOR_READY=false \
    APP_ACCESS_TTL=15m \
    nohup "$BACKEND/bin/server" >> "$DEV/server.log" 2>&1 &
  echo $! > "$DEV/server.pid"
  wait_http "http://127.0.0.1:$API_PORT/health/live" server

  echo "mock school + OCR : http://127.0.0.1:$MOCK_PORT   (pid $(cat "$DEV/mock_school.pid"), log $DEV/mock_school.log)"
  echo "Go API            : http://$API_ADDR/api/v1   (pid $(cat "$DEV/server.pid"), log $DEV/server.log)"
  echo "dev login         : any username, password 000000 (or pw); captcha answer 'abcd' always accepted"
}

status() {
  local name frag
  for pair in "mock_school:mock_school.py" "server:bin/server"; do
    name="${pair%%:*}" frag="${pair#*:}"
    if alive "$DEV/$name.pid" "$frag"; then echo "$name running (pid $(cat "$DEV/$name.pid"))"; else echo "$name stopped"; fi
  done
  curl -fsS --noproxy '*' "http://127.0.0.1:$API_PORT/health/live" 2>/dev/null && echo || true
}

cmd="${1:-start}"
case "$cmd" in
  start) shift || true; start "$@" ;;
  stop) stop_one server "bin/server"; stop_one mock_school "mock_school.py" ;;
  status) status ;;
  -*) start "$@" ;;
  *) echo "usage: $0 [start|stop|status] [mock_school.py flags...]" >&2; exit 2 ;;
esac
