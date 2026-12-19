#!/bin/sh
set -eu
stage=/home/song/.cache/libseat-rust-migration
bench=/var/lib/libseat-benchmark
install -d -o libseat -g libseat -m 0700 "$bench"
install -d -o root -g libseat -m 0755 /opt/libseat/bin
install -o root -g libseat -m 0755 "$stage/libseat-server" /opt/libseat/bin/libseat-server
rm -f -- "$bench/base.db" "$bench/base.db-wal" "$bench/base.db-shm" "$bench/go.db" "$bench/go.db-wal" "$bench/go.db-shm" "$bench/rust.db" "$bench/rust.db-wal" "$bench/rust.db-shm"
python3 "$stage/benchmark.py" --fixture "$bench/base.db" --migrations "$stage/migrations"
cp "$bench/base.db" "$bench/go.db"
cp "$bench/base.db" "$bench/rust.db"
chown libseat:libseat "$bench/"*.db
python3 - "$bench/test.env" <<'PY'
import base64,sys
values={'APP_ENV':'development','MASTER_KEY_ID':'v1','MASTER_KEY':base64.b64encode(bytes([1])*32).decode(),'IDEMPOTENCY_HMAC_KEY':base64.b64encode(bytes([2])*32).decode(),'OPS_TOKEN':'synthetic-benchmark-ops-token-1234567890','LNU_BASE_URL':'http://127.0.0.1:1','OCR_REQUIRED_FOR_READY':'false','WORKER_CONCURRENCY':'1','TASK_SCAN_INTERVAL':'1s','GOMAXPROCS':'1','GOMEMLIMIT':'192MiB','TZ':'Asia/Shanghai'}
open(sys.argv[1],'w').write('\n'.join(k+'='+v for k,v in values.items())+'\n')
PY
chmod 0600 "$bench/test.env"
systemd-run --unit=libseat-benchmark-go --property=User=libseat --property=WorkingDirectory=/opt/libseat --property="EnvironmentFile=$bench/test.env" --property=CPUAffinity=0 --setenv=HTTP_ADDR=127.0.0.1:17790 --setenv="DATABASE_PATH=$bench/go.db" /opt/libseat/bin/server
systemd-run --unit=libseat-benchmark-rust --property=User=libseat --property=WorkingDirectory=/opt/libseat --property="EnvironmentFile=$bench/test.env" --property=CPUAffinity=0 --setenv=HTTP_ADDR=127.0.0.1:17792 --setenv="DATABASE_PATH=$bench/rust.db" /opt/libseat/bin/libseat-server serve
python3 - <<'PY'
import time,urllib.request
for port in [17790,17792]:
    for i in range(50):
        try:
            assert urllib.request.urlopen(f'http://127.0.0.1:{port}/health/live',timeout=1).status==200
            break
        except Exception:time.sleep(.1)
    else:raise SystemExit(f'benchmark server {port} failed')
PY
for repeat in 1 2 3; do
    for workload in live me tasks; do
        case "$workload" in live) path=/health/live;; me) path=/api/v1/me;; tasks) path='/api/v1/tasks?limit=20';; esac
        for language in go rust; do
            if [ "$language" = go ]; then port=17790; else port=17792; fi
            systemctl restart "libseat-benchmark-$language"
            python3 - "$port" <<'PY'
import sys,time,urllib.request
for i in range(50):
    try:
        assert urllib.request.urlopen(f'http://127.0.0.1:{sys.argv[1]}/health/live',timeout=1).status==200
        break
    except Exception:time.sleep(.1)
else:raise SystemExit('benchmark restart failed')
PY
            pid=$(systemctl show "libseat-benchmark-$language" --property=MainPID --value)
            taskset -c 1 python3 "$stage/benchmark.py" --port "$port" --pid "$pid" --path "$path" --seconds .5 --connections 16 > /dev/null
            taskset -c 1 python3 "$stage/benchmark.py" --port "$port" --pid "$pid" --path "$path" --seconds 5 --connections 16 --output "$bench/$language-$workload-$repeat.json"
        done
    done
done
systemctl stop libseat-benchmark-go libseat-benchmark-rust
systemctl reset-failed libseat-benchmark-go libseat-benchmark-rust 2>/dev/null || true
install -d -m 0755 "$stage/results"
cp "$bench/"*.json "$stage/results/"
chown -R song:song "$stage/results"
