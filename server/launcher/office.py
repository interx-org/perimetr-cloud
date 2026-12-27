"""Local-only, read-only ONLYOFFICE Docs Community preview service."""
import contextlib, hmac, io, json, os, re, secrets, shutil, socketserver, struct
import subprocess as sp
import threading, time, zipfile
from pathlib import Path
import private_pg as pg

ROOT = Path(__file__).resolve().parents[1]
MIB = 1024**2
MAX = 24*MIB
IMAGES = {
    'aarch64':'22fc0082188a4785f0b66a47d7d8bbc84af1031837e45f8e951c777aaf957c6b',
    'x86_64':'bff1a9fd46f2b79ada776fd0447c3fccf66cbf44c1996ec9316efa8ac4ee3fd5',
}

def resources(mem,space):
    pg.need(type(mem) is int and mem>=5*1024*MIB,'Cloud + ONLYOFFICE: need 5 GiB available memory')
    pg.need(type(space) is int and space>=42*1024*MIB,'Cloud + ONLYOFFICE: need 42 GiB available disk')

def validate(kind,data):
    if not 0<len(data)<=12*MIB:raise ValueError()
    if kind==b'P' and data.startswith(b'%PDF-'):return
    expected={b'W':'word/document.xml',b'X':'xl/workbook.xml'}.get(kind)
    if not expected or not data.startswith(b'PK\x03\x04'):raise ValueError()
    try:
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            entries=z.infolist()
            if not (1<=len(entries)<=4096 and expected in z.namelist() and '[Content_Types].xml' in z.namelist()):raise ValueError()
            if sum(e.file_size for e in entries)>96*MIB:raise ValueError()
            for e in entries:
                if (e.flag_bits & 1 or e.filename.startswith('/') or '\\' in e.filename or
                    '..' in e.filename.split('/') or e.filename.lower().endswith('vbaproject.bin')):raise ValueError()
    except zipfile.BadZipFile:raise ValueError() from None

def frame(data):return struct.pack('>I',len(data))+data

def images(data):
    if not 0<len(data)<=MAX:raise ValueError()
    try:
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            entries=z.infolist()
            if not 1<=len(entries)<=24 or sum(e.file_size+4 for e in entries)>=MAX:raise ValueError()
            names=['image%d.png'%i for i in range(1,len(entries)+1)]
            if set(names)!=set(z.namelist()):raise ValueError()
            result=[b'O']
            for name in names:
                e=z.getinfo(name)
                if e.compress_type not in (0,8) or e.file_size>8*MIB:raise ValueError()
                page=z.read(e)
                if not page.startswith(b'\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR') or len(page)<33:raise ValueError()
                if not all(0<n<=2400 for n in struct.unpack('>II',page[16:24])):raise ValueError()
                result.append(frame(page))
            return b''.join(result)
    except zipfile.BadZipFile:raise ValueError() from None

class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        sock=self.request
        deadline=time.monotonic()+6
        def take(n):
            buf=bytearray(n);view=memoryview(buf)
            while view:
                left=deadline-time.monotonic()
                if left<=0:raise ValueError()
                sock.settimeout(left)
                size=sock.recv_into(view)
                if not size:raise ValueError()
                view=view[size:]
            return bytes(buf)
        try:
            n=struct.unpack('>I',take(4))[0]
            if not 65<n<=12*MIB+65 or not hmac.compare_digest(take(64),self.server.key):raise ValueError()
            kind=take(1);data=take(n-65)
            validate(kind,data)
            if not self.server.worker.acquire(timeout=4):raise ValueError()
            try:response=self.server.convert(kind,data)
            finally:self.server.worker.release()
        except Exception:
            response=b'E'
        sock.settimeout(4)
        with contextlib.suppress(OSError):sock.sendall(frame(response))

class LocalServer(socketserver.ThreadingMixIn,socketserver.TCPServer):
    request_queue_size=4
    def handle_error(self,*_):pass
    def process_request(self,sock,address):
        if not self.connections.acquire(blocking=False):
            self.shutdown_request(sock);return
        try:super().process_request(sock,address)
        except BaseException:
            self.connections.release();raise
    def process_request_thread(self,sock,address):
        try:super().process_request_thread(sock,address)
        finally:self.connections.release()

@contextlib.contextmanager
def bridge(convert):
    with LocalServer(('127.0.0.1',0),Handler) as server:
        server.key=secrets.token_hex(32).encode('ascii')
        server.convert=convert
        server.connections=threading.BoundedSemaphore(4)
        server.worker=threading.Lock()
        thread=threading.Thread(target=server.serve_forever,args=(.15,),daemon=True)
        thread.start()
        try:yield server
        finally:server.shutdown();thread.join()

def docker():
    paths=([r'C:\Program Files\Docker\Docker\resources\bin\docker.exe'] if pg.WIN else
           ['/opt/homebrew/bin/docker','/usr/local/bin/docker','/usr/bin/docker'])
    exe=next((x for x in paths if Path(x).is_file() and os.access(x,os.X_OK)),None)
    pg.need(exe,'Local Docker Engine required for ONLYOFFICE Docs Community')
    env={k:os.environ[k] for k in ('HOME','USERPROFILE','SystemRoot','LOCALAPPDATA','APPDATA','TMPDIR') if k in os.environ}
    env['PATH']=os.pathsep.join([str(Path(exe).parent),os.defpath])
    def call(*args,body=None,timeout=12,optional=False):
        r=sp.run([exe,*args],input=body if body is not None else b'',stdout=sp.PIPE,stderr=sp.DEVNULL,
                 timeout=timeout,env=env,creationflags=pg.FLAGS)
        if r.returncode and optional:return None
        pg.need(not r.returncode,'ONLYOFFICE: local Docker command failed: '+args[0])
        return r.stdout
    name=call('context','show').decode().strip()
    pg.need(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]*',name),'local Docker context required')
    host=call('context','inspect',name,'--format','{{.Endpoints.docker.Host}}').decode().strip()
    pg.need(host.startswith('unix:///') if not pg.WIN else host.startswith('npipe:////./pipe/'),'remote Docker not allowed')
    if pg.TARGET=='ubuntu' and name=='default':
        # Honor only the current user's explicitly selected rootless local socket.
        local=Path('/run/user')/str(os.getuid())/'docker.sock'
        if os.environ.get('DOCKER_HOST')=='unix://'+str(local):
            pg.private(local.parent)
            pg.need(pg.plain(local).is_socket() and local.stat().st_uid==os.getuid(),'local Docker socket required')
            host='unix://'+str(local)
    env['DOCKER_HOST']=host
    def stream(*args):
        return sp.Popen([exe,*args],stdin=sp.PIPE,stdout=sp.PIPE,stderr=sp.DEVNULL,env=env,creationflags=pg.FLAGS)
    call.stream=stream
    return call

# This is PID 1 inside the private container, not a host timer. If the launcher
# disappears even SIGKILL cannot leave an unbounded conversion cache behind.
LEASE = """import os, signal, subprocess, time
from pathlib import Path
stamp = Path('/run/perimetr-lease')
stamp.touch(exist_ok=False)
last = time.monotonic()
if os.environ.pop('PERIMETR_THEMES', ''):
    # Presentation thumbnails arrive ready-made; drawing them takes minutes.
    # Fonts, script caches and ownership still come from the stock script.
    while not Path('/run/perimetr-themes').exists():
        time.sleep(.1)
        if time.monotonic()-last > 90: raise SystemExit(1)
    tool = Path('/var/www/onlyoffice/documentserver/server/tools/allthemesgen')
    tool.unlink()
    tool.symlink_to('/bin/true')
    last = time.monotonic()
seen = stamp.stat().st_mtime_ns
# Generate the stock image's assets before starting supervisor. The default
# late font job restarts docservice and drops live editor sockets.
app = subprocess.Popen(['/usr/bin/documentserver-generate-allfonts.sh', 'true'])
def stop(*_):
    if app.poll() is None: app.terminate()
    try: app.wait(timeout=5)
    except subprocess.TimeoutExpired: app.kill()
    raise SystemExit(0)
signal.signal(signal.SIGTERM,stop)
def supervise():
    global seen, last
    while app.poll() is None:
        time.sleep(1)
        now = stamp.stat().st_mtime_ns
        if now != seen:
            seen, last = now, time.monotonic()
        if time.monotonic()-last > 35: stop()
supervise()
root = Path('/var/www/onlyoffice/documentserver')
if app.returncode or not all((root / p).stat().st_size for p in (
        'sdkjs/common/AllFonts.js', 'server/FileConverter/bin/font_selection.bin',
        'server/FileConverter/bin/AllFonts.js')):
    raise SystemExit(1)
os.environ['GENERATE_FONTS'] = 'false'
app = subprocess.Popen(['/app/ds/run-document-server.sh'])
supervise()
raise SystemExit(1)
"""

def lease_args():return ['--entrypoint=/usr/bin/python3']

def heartbeat(run,cid,done):
    while not done.wait(6):
        try:
            run('exec',cid,'/usr/bin/touch','-c','/run/perimetr-lease',timeout=5)
        except Exception:
            if not done.is_set():print('Document engine lease renewal failed.',flush=True)

def provision(run):
    info=run('info','--format','{{.OSType}} {{.Architecture}} {{.MemTotal}} {{.NCPU}}').decode().split()
    pg.need(len(info)==4 and info[0]=='linux' and info[1] in IMAGES,'Linux container runtime required')
    pg.need(int(info[2])>=4096*MIB and int(info[3])>=2,'ONLYOFFICE requires a 4 GiB, 2 CPU engine')
    digest='sha256:'+IMAGES[info[1]]
    image='onlyoffice/documentserver@'+digest
    def present():return run('image','inspect',image,'--format','{{.Id}}',optional=True) is not None
    if not present():
        print('Downloading pinned ONLYOFFICE Docs Community image...',flush=True)
        run('pull',image,timeout=900)
        pg.need(present(),'Cannot verify local document image')
    return image

def themes(image):
    # Made by office_themes.sh from this exact image; package.json holds the hash.
    path=ROOT/('office-themes-'+image.rsplit(':',1)[1][:16]+'.tar')
    return pg.read(path) if path.exists() else None

@contextlib.contextmanager
def service(run=None,image=None,live=False):
    run=run or docker()
    image=image or provision(run)
    pg.need(image in ['onlyoffice/documentserver@sha256:'+d for d in IMAGES.values()],'unrecognized document image')
    worker=pg.read(Path(__file__).with_name('office_worker.py'),32768).decode('utf-8')
    tag=secrets.token_hex(16)
    args=['run','--rm','--pull=never','-d','--network=none','--security-opt=no-new-privileges',
          '--label','perimetr.office='+tag,'--memory=4096m','--memory-swap=4096m','--cpus=2',
          '--pids-limit=512','--log-driver=none',*lease_args(),image,'-I','-B','-c',LEASE]
    if live:
        args[1:1]=['-e','ALLOW_PRIVATE_IP_ADDRESS=true']
    pictures=themes(image)
    if pictures:args[1:1]=['-e','PERIMETR_THEMES=1']
    cid=''
    done=threading.Event();pulse=None
    try:
        cid=run(*args,timeout=45).decode().strip()
        pg.need(re.fullmatch('[0-9a-f]{64}',cid),'unknown document server identity')
        spec=json.loads(run('inspect',cid))[0]
        cfg=spec['HostConfig']
        pg.need(spec['Id']==cid and spec['Config']['Image']==image and spec['Config']['Labels'].get('perimetr.office')==tag and
                cfg['NetworkMode']=='none' and not cfg['Privileged'] and not cfg['PortBindings'] and
                not cfg.get('Binds') and all(x['Type']=='volume' for x in spec['Mounts']),'document service isolation')
        pulse=threading.Thread(target=heartbeat,args=(run,cid,done),daemon=True)
        pulse.start()
        if pictures:
            run('exec','-i',cid,'/usr/bin/tar','-C','/var/www/onlyoffice/documentserver','--no-same-owner','-xf','-',body=pictures,timeout=60)
            run('exec',cid,'/usr/bin/touch','/run/perimetr-themes')
            pictures=None
        until=time.monotonic()+600
        while time.monotonic()<until:
            ok=run('exec','-u','ds',cid,'/usr/bin/curl','--noproxy','*','-fsS','-m','2','http://127.0.0.1/healthcheck',optional=True)
            if ok and ok.strip()==b'true':break
            pg.need((run('inspect','--format','{{.State.Running}}',cid,optional=True) or b'').strip()==b'true','ONLYOFFICE Docs startup ended')
            time.sleep(2)
        else:raise pg.Refused('ONLYOFFICE Docs did not become ready')
        if live:
            yield cid
            return
        def convert(kind,raw):
            packed=run('exec','-i','-u','ds',cid,'/usr/bin/python3','-I','-B','-c',worker,body=kind+raw,timeout=43)
            return images(packed)
        with bridge(convert) as srv:
            print('ONLYOFFICE Docs Community: local service ready (no network)',flush=True)
            yield dict(CLOUD_RENDER_PORT=str(srv.server_address[1]),CLOUD_RENDER_KEY=srv.key.decode('ascii'))
    finally:
        done.set()
        if pulse is not None and pulse.ident is not None:pulse.join(6)
        # A detached run can succeed even when the CLI timed out before returning
        # the id. Restrict recovery to the unpredictable label of this attempt.
        ids = [cid] if re.fullmatch('[0-9a-f]{64}',cid) else run(
            'ps','-aq','--no-trunc','--filter','label=perimetr.office='+tag
        ).decode().splitlines()
        for candidate in ids:
            if not re.fullmatch('[0-9a-f]{64}',candidate):
                continue
            owner=run('inspect','--format','{{index .Config.Labels "perimetr.office"}}',candidate,optional=True)
            if owner and owner.strip()==tag.encode():
                run('stop','-t','8',candidate,timeout=30)