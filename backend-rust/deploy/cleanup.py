from pathlib import Path

stage=Path('/home/song/.cache/libseat-rust-migration')
bench=Path('/var/lib/libseat-benchmark')
for p in [stage,bench]:
    assert not p.is_symlink() and p.resolve()==p
if stage.exists():
    allowed={'libseat-server','benchmark.py','benchmark.sh','switch.sh','libseat-api.service','libseat-backup.service','cleanup.py','results','migrations'}
    assert {p.name for p in stage.iterdir()}<=allowed
    for name in ['results','migrations']:
        child=stage/name
        if child.exists():
            assert child.is_dir() and not child.is_symlink()
            for p in child.iterdir():
                assert p.is_file() and not p.is_symlink() and p.suffix in {'.json','.sql'}
                p.unlink()
            child.rmdir()
    for p in stage.iterdir():
        assert p.is_file() and not p.is_symlink()
        p.unlink()
    stage.rmdir()
if bench.exists():
    allowed={'base.db','base.db-shm','base.db-wal','go.db','go.db-shm','go.db-wal','rust.db','rust.db-shm','rust.db-wal','test.env'}
    for p in bench.iterdir():
        assert p.is_file() and not p.is_symlink()
        assert p.name in allowed or p.suffix=='.json'
        p.unlink()
    bench.rmdir()
helper=Path('/opt/libseat/bin/check-health')
assert not helper.is_symlink()
if helper.exists():helper.unlink()
print('Temporary benchmark data, staging files, and legacy health helper removed')
