#!/bin/sh
set -eu
stage=/home/song/.cache/libseat-rust-migration
systemd-run --wait --pipe --unit=libseat-rust-audit --property=User=libseat --property=EnvironmentFile=/etc/libseat/libseat.env /opt/libseat/bin/libseat-server audit
systemd-run --wait --pipe --unit=libseat-rust-preswitch-backup --property=User=libseat --property=EnvironmentFile=/etc/libseat/libseat.env /opt/libseat/bin/libseat-server backup --output "/var/backups/libseat/libseat-pre-rust-$(date +%Y%m%d-%H%M%S).db"
systemctl stop libseat-api
install -o root -g root -m 0644 "$stage/libseat-api.service" /etc/systemd/system/libseat-api.service
install -o root -g root -m 0644 "$stage/libseat-backup.service" /etc/systemd/system/libseat-backup.service
python3 - <<'PY'
from pathlib import Path
p=Path('/etc/libseat/libseat.env')
lines=p.read_text().splitlines()
p.write_text('\n'.join(x for x in lines if not x.lstrip().startswith(('GOMAXPROCS=','GOMEMLIMIT=','WORKER_CONCURRENCY=')))+'\nWORKER_CONCURRENCY=2\n')
PY
systemctl daemon-reload
systemctl start libseat-api
python3 - <<'PY'
import time,json,urllib.request
from pathlib import Path
values={k:v.strip('"\'') for k,v in (line.split('=',1) for line in Path('/etc/libseat/libseat.env').read_text().splitlines() if line and not line.startswith('#') and '=' in line)}
for i in range(50):
    try:
        req=urllib.request.Request('http://127.0.0.1:7790/health/ready',headers={'Authorization':'Bearer '+values['OPS_TOKEN']})
        v=json.load(urllib.request.urlopen(req,timeout=5))
        if v['data']['ready']:print('Rust API ready:',v['data']['components']);break
    except Exception:time.sleep(.2)
else:raise SystemExit('Rust readiness verification failed; original binaries have not yet been deleted')
PY
for name in server migrate backup keygen; do
    path="/opt/libseat/bin/$name"
    [ "$(readlink -m "$path")" = "$path" ] || exit 1
    rm -f -- "$path"
done
systemctl start libseat-backup.service
systemctl is-active libseat-api libseat-ocr
sha256sum /opt/libseat/bin/libseat-server > /opt/libseat/deployment-manifest.sha256
