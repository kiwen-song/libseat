"""Same-machine, persistent-connection HTTP comparison using synthetic data only."""
import argparse, asyncio, hashlib, http.client, json, os, sqlite3, statistics, time
from pathlib import Path

def fixture(path: str, migrations: str):
    c=sqlite3.connect(path)
    c.execute('PRAGMA journal_mode=WAL')
    c.execute('CREATE TABLE schema_migrations(version TEXT PRIMARY KEY,checksum TEXT NOT NULL,applied_at INTEGER NOT NULL)')
    for p in sorted(Path(migrations).glob('*.sql')):
        if p.name > '004_schedule_skips.sql': continue
        sql=p.read_bytes()
        c.executescript(sql.decode())
        c.execute('INSERT INTO schema_migrations VALUES(?,?,?)',(p.name,hashlib.sha256(sql).hexdigest(),1))
    at=1700000000000
    for i in range(2048):
        uid=f'bench-user-{i}'; aid=f'bench-account-{i}'; token=f'bench-access-token-{i:04d}-abcdefghijklmnopqrstuvwxyz'
        c.execute('INSERT INTO users VALUES(?,?,?,?,?)',(uid,'Synthetic benchmark','Asia/Shanghai',1,at))
        c.execute("INSERT INTO provider_accounts(id,user_id,provider_id,school_username,school_user_id,session_status,credentials_stored,created_at) VALUES(?,?,'lnu',?,?,'active',0,?)",(aid,uid,f'bench-{i}',f'school-{i}',at))
        c.execute('INSERT INTO app_sessions(id,user_id,device_id,family_id,access_hash,access_expires_at,created_at,last_seen_at,expires_at) VALUES(?,?,?,?,?,?,?,?,?)',(f'bench-session-{i}',uid,f'device-{i}',f'family-{i}',hashlib.sha256(token.encode()).hexdigest(),4102444800000,at,at,4102444800000))
        for j in range(20):
            tid=f'task-{i:04d}-{j:02d}'; data={'id':tid,'revision':1,'kind':'reservation','provider_account_id':aid,'status':'paused','created_at':'2023-11-14T22:13:20Z','updated_at':'2023-11-14T22:13:20Z','run_at':'2030-01-01T00:00:00Z','deadline_at':'2030-01-01T00:05:00Z','timezone':'Asia/Shanghai','arrangement_snapshot':{'provider_account_id':aid,'booking_date':'2030-01-01','timezone':'Asia/Shanghai','start_mode':'fixed','start_time':'08:00','duration_minutes':180,'targets':[{'building_id':'2','room_id':'29','seat_names':[]}],'fallback':{'allow_shorter':False,'min_duration_minutes':60,'allow_later_start':False}},'retry_policy':{'max_booking_attempts':3,'max_captcha_refreshes_per_attempt':3,'max_login_attempts':1,'min_interval_ms':1000},'cancel_requested':False,'pause_requested':True,'attempt_count':0,'login_attempts':0,'last_error':None,'next_attempt_at':None,'booking_attempt_id':None,'reservation_id':None,'schedule_id':None,'client_reference':'','result_message':''}
            c.execute("INSERT INTO tasks(id,user_id,account_id,status,revision,generation,created_at,updated_at,run_at,deadline_at,data) VALUES(?,?,?,'paused',1,1,?,?,1893456000000,1893456300000,?)",(tid,uid,aid,at,at,json.dumps(data,separators=(',',':'))))
    c.commit(); c.execute('PRAGMA wal_checkpoint(TRUNCATE)'); c.close()

def proc(pid):
    stat=Path(f'/proc/{pid}/stat').read_text().split(); ticks=os.sysconf('SC_CLK_TCK')
    rss=int(stat[23])*os.sysconf('SC_PAGE_SIZE')
    return ((int(stat[13])+int(stat[14]))/ticks,rss)

async def run(port,path,connections,seconds,pid):
    count=0; errors={}; latencies=[]; startcpu,rss=proc(pid); client_started=time.process_time(); started=time.perf_counter(); deadline=started+seconds
    async def client(index):
        nonlocal count
        reader,writer=await asyncio.open_connection('127.0.0.1',port)
        serial=index
        while time.perf_counter()<deadline:
            user=serial%2048; serial+=connections
            token=f'bench-access-token-{user:04d}-abcdefghijklmnopqrstuvwxyz'
            request=f'GET {path} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nConnection: keep-alive\r\n\r\n'.encode()
            t=time.perf_counter(); writer.write(request); await writer.drain()
            raw=await reader.readuntil(b'\r\n\r\n'); lines=raw.decode().split('\r\n'); status=int(lines[0].split()[1]); headers=dict(line.lower().split(': ',1) for line in lines[1:] if ': ' in line)
            if 'content-length' in headers: await reader.readexactly(int(headers['content-length']))
            elif headers.get('transfer-encoding')=='chunked':
                while True:
                    length=int((await reader.readline()).split(b';')[0],16)
                    if length==0:
                        await reader.readuntil(b'\r\n'); break
                    await reader.readexactly(length+2)
            else: raise RuntimeError('response framing unavailable')
            elapsed=(time.perf_counter()-t)*1000
            if status==200: count+=1; latencies.append(elapsed)
            else: errors[str(status)]=errors.get(str(status),0)+1
        writer.close(); await writer.wait_closed()
    await asyncio.gather(*(client(i) for i in range(connections)))
    elapsed=time.perf_counter()-started; endcpu,rss2=proc(pid); latencies.sort()
    percentile=lambda p: latencies[min(len(latencies)-1,int(len(latencies)*p))] if latencies else None
    return {'path':path,'connections':connections,'seconds':round(elapsed,3),'successes':count,'errors':errors,'rps':round(count/elapsed,2),'p50_ms':percentile(.5),'p95_ms':percentile(.95),'p99_ms':percentile(.99),'cpu_seconds':round(endcpu-startcpu,4),'cpu_us_per_request':round((endcpu-startcpu)*1e6/count,3) if count else None,'rss_mib':round(max(rss,rss2)/1048576,3),'client_cpu_seconds':round(time.process_time()-client_started,4)}

def main():
    p=argparse.ArgumentParser(); p.add_argument('--fixture'); p.add_argument('--migrations'); p.add_argument('--port',type=int); p.add_argument('--pid',type=int); p.add_argument('--seconds',type=float,default=5);p.add_argument('--connections',type=int,default=16);p.add_argument('--path',default='/health/live');p.add_argument('--output');a=p.parse_args()
    if a.fixture: fixture(a.fixture,a.migrations);return
    result=asyncio.run(run(a.port,a.path,a.connections,a.seconds,a.pid));text=json.dumps(result,indent=2);print(text)
    if a.output:Path(a.output).write_text(text+'\n')
if __name__=='__main__':main()
