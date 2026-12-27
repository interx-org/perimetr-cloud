"""Perimetr Cloud private LAN evaluation. No global installation or trust changes."""
import argparse, contextlib, hashlib, http.client, ipaddress, json, os, platform, re, shutil, signal, socket, ssl, subprocess as sp, sys, tempfile, time
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'launcher'))
import private_pg as pg
import office
import named_tls

LEAF_DAYS = 800  # Apple refuses server certificates over 825 days; renewed at a start in the second half
PRIVATE = tuple(ipaddress.ip_network(c) for c in ('10.0.0.0/8','172.16.0.0/12','192.168.0.0/16'))

def network(address, clients):
    addr = ipaddress.IPv4Address(address)
    pg.need(any(addr in block for block in PRIVATE),'private LAN IPv4 required')
    if clients is None:
        clients = str(ipaddress.ip_network(str(addr)+'/24',strict=False))
    blocks = [ipaddress.IPv4Network(c) for c in clients.split(',')]
    pg.need(0 < len(blocks) <= 16 and all(any(b.subnet_of(p) for p in PRIVATE) for b in blocks),'private client networks required')
    return str(addr), ','.join(map(str,blocks))

def suggest():
    try:
        with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as sock:
            sock.connect(('192.0.2.1',9))  # route lookup only, no packets
            return network(sock.getsockname()[0],None)[0]
    except (OSError,ValueError,pg.Refused): return ''

@contextlib.contextmanager
def openssl(d,host,ca):
    network(host,None)
    exe = (Path(r'C:\Program Files\Git\usr\bin\openssl.exe') if pg.WIN else Path('/usr/bin/openssl'))
    pg.need(exe.is_file(),'OpenSSL required (on Windows install Git for Windows)')
    cfg = '[req]\nprompt = no\ndistinguished_name = dn\n[dn]\nCN = '+ca+'\n[root]\nbasicConstraints = critical,CA:TRUE,pathlen:0\nkeyUsage = critical,keyCertSign,cRLSign\nsubjectKeyIdentifier = hash\nauthorityKeyIdentifier = keyid:always\n[server]\nbasicConstraints = critical,CA:FALSE\nsubjectAltName = IP:'+host+'\nkeyUsage = critical,digitalSignature,keyEncipherment\nextendedKeyUsage = serverAuth\nsubjectKeyIdentifier = hash\nauthorityKeyIdentifier = keyid:always\n'
    with tempfile.TemporaryDirectory(dir=d) as tmp:
        tmp=Path(tmp);(tmp/'tls.cnf').write_text(cfg,encoding='ascii')
        def run(*args,check=True):
            env=dict(pg.clean(d),OPENSSL_CONF=str(tmp/'tls.cnf'))
            r=sp.run([str(exe),*args],cwd=tmp,env=env,stdin=sp.DEVNULL,stdout=sp.DEVNULL,stderr=sp.PIPE,timeout=40)
            pg.need(r.returncode==0 or not check,'certificate generation: '+args[0])
            return r.returncode==0
        yield tmp,run

def sign(run,host,days):
    run('req','-new','-newkey','rsa:2048','-nodes','-sha256','-config','tls.cnf','-subj','/CN='+host,'-keyout','server.key','-out','server.csr')
    run('x509','-req','-in','server.csr','-CA','ca.crt','-CAkey','ca.key','-CAcreateserial','-days',str(days),'-sha256','-extfile','tls.cnf','-extensions','server','-out','server.crt')

def make_cert(d,host,permanent=False,days=None):
    with openssl(d,host,'Perimetr Cloud CA '+host if permanent else 'Perimetr Test CA') as (tmp,run):
        run('req','-x509','-newkey','rsa:3072','-nodes','-sha256','-days','3650' if permanent else '365','-extensions','root','-config','tls.cnf','-keyout','ca.key','-out','ca.crt')
        sign(run,host,days or (LEAF_DAYS if permanent else 180))
        # An evaluation never keeps the signing key; a permanent installation
        # needs it, or every computer would have to trust a new CA at renewal.
        for f in (('ca.key',) if permanent else ())+('ca.crt','server.crt','server.key'):
            pg.atomic(d/f,(tmp/f).read_bytes());os.chmod(d/f,0o600)

def renew_cert(d,host,force=False):
    if not (d/'ca.key').exists():return False
    with openssl(d,host,'Perimetr Cloud CA '+host) as (tmp,run):
        for f in ('ca.crt','ca.key','server.crt'):(tmp/f).write_bytes(pg.read(d/f))
        try:ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(d/'server.crt',d/'server.key');paired=True
        except ssl.SSLError:paired=False  # an earlier renewal stopped between the two files
        if not force and paired and run('x509','-in','server.crt','-noout','-checkend',str(LEAF_DAYS//2*86400),check=False):return False
        sign(run,host,LEAF_DAYS)
        for f in ('server.key','server.crt'):pg.atomic(d/f,(tmp/f).read_bytes());os.chmod(d/f,0o600)
    return True

def context(state):
    return ssl.create_default_context(cafile=str(state/'ca.crt'))

def existing(state,revision):
    pg.private(state)
    meta=json.loads(pg.read(state/'installation.json',4096))
    pg.need(meta['revision']==revision and meta['root']==str(state) and meta['target']==pg.TARGET,'different installation or build; never upgrade in place')
    ident=pg.read(state/'cluster',40).decode()
    pg.need(ident==meta['cluster']==pg.dbid(state/'db'),'database mismatch')
    pg.private(state/'data')
    if (state/'data/RESTORE').exists():
        # Only backup.py restore, which checked every file, leaves this receipt.
        receipt=json.loads(pg.read(state/'restored.json',4096)) if (state/'restored.json').exists() else {}
        pg.need(receipt.get('root')==str(state) and receipt.get('cluster')==ident and
                re.fullmatch('[0-9a-f]{64}',str(receipt.get('manifest'))),'restore requires separate validation')
    return meta

def grant(state,n,ident,schema):
    c=pg.identify(state,n,ident,'perimetr_base_qa')
    try:
        pg.need(c.sql('SHOW server_encoding')=='UTF8','encoding')
        sql=(ROOT/'provision-drive.sql').read_text(encoding='utf8')
        pg.need(sql.startswith('\\set ON_ERROR_STOP on\n') and sql.count('\\ir drive/priv/schema.sql')==1,'schema bootstrap')
        before,after=sql.split('\n',1)[1].split('\\ir drive/priv/schema.sql')
        c.sql(before);c.sql(schema.decode());c.sql(after)
        pg.need(c.sql("SELECT has_table_privilege('perimetr_base_qa','perimetr_drive.versions','UPDATE,DELETE') OR has_schema_privilege('perimetr_base_qa','perimetr_drive','CREATE')")=='f','Drive privileges')
    finally: c.close()

def web_port(host,preferred,fixed=False):
    for value in ((preferred,) if fixed else (preferred,0,0)):
        with socket.socket() as sock:
            if fixed and not pg.WIN: sock.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
            if pg.WIN: sock.setsockopt(socket.SOL_SOCKET,socket.SO_EXCLUSIVEADDRUSE,1)
            try:sock.bind((host,value))
            except OSError:continue
            p=sock.getsockname()[1]
            if 1024<=p<=65535 and p not in (5432,47631):return p
    raise pg.Refused('LAN address unavailable')

def check_port(value):
    # The document editor takes the next port.
    pg.need(1024<=value<=65534 and not {value,value+1}&{5432,47631},'choose a port from 1024 to 65534, except 5431, 5432, 47630 and 47631')
    return value

def office_port(meta):return meta['port']+1 if meta.get('fixed') else 0

def choose_port(meta,host,attempt):
    # Employees keep one address: a permanent port is used or refused, never replaced.
    fixed=bool(meta.get('dns') or meta.get('fixed'))
    return web_port(host,meta['port'] if fixed or not attempt else 0,fixed=fixed)

def local_probe(host):
    # Exercise a fresh address from this exact executable before creating state.
    # No credentials or application traffic; accept only our own connection.
    with socket.socket() as listener:
        listener.bind((host,0));listener.listen(1);listener.settimeout(1)
        with socket.create_connection(listener.getsockname(),timeout=1) as peer:
            incoming,addr=listener.accept()
            with incoming:
                if addr != peer.getsockname() or addr[0]!=host:return False
                incoming.settimeout(1)
                marker=os.urandom(16);peer.sendall(marker)
                with incoming.makefile('rb') as f:return f.read(16)==marker

def lan_preflight(host,seconds=32):
    network(host,None)
    until=time.monotonic()+seconds
    informed=False
    while True:
        try:
            if local_probe(host):return
        except OSError:pass
        if time.monotonic()>=until:
            raise pg.Refused('Local Network unavailable: check the private IPv4 address and local network permission. No TLS bypass.')
        if not informed:
            print('Waiting for Local Network access. On macOS check Privacy & Security > Local Network.',flush=True)
            informed=True
        time.sleep(.25)

def ready(host,p,state,revision,name=None,pair=None):
    con=http.client.HTTPSConnection(name or host,p,timeout=3,context=named_tls.trust() if name else context(state))
    if name:
        # Never route a readiness check to the result of a DNS lookup.
        con._create_connection=lambda addr,*args,**kw:socket.create_connection((host,p),timeout=3)
    try:
        for url,want in [('/qa/revision',revision),('/health','ok')]:
            if name:
                if con.sock is None:con.connect()
                pg.need(pg.sha(con.sock.getpeercert(True))==pair.digest,'wrong HTTPS generation')
            con.request('GET',url);res=con.getresponse()
            if res.status!=200 or res.read(100).strip()!=want.encode():return False
        return True
    except ssl.SSLCertVerificationError:raise pg.Refused('Server identity check failed; verify the installation certificate') from None
    except (OSError,http.client.HTTPException):return False
    finally:con.close()

def rotate(plan,current,run):
    # The disk pointer remains on the last known good pair until two verified
    # HTTPS responses from the replacement. Restart only the owned web process.
    previous=None
    retries=0
    while True:
        def healthy():
            nonlocal previous,retries
            retries=0
            if previous:
                plan.commit(current)
                previous=None
                named_tls.notify(plan.state,'ok',current.end)
        try:next_pair=run(current,healthy)
        except (pg.Refused,OSError,sp.SubprocessError):
            if not previous:
                if retries and current.end>time.time()+5:
                    retries-=1
                    time.sleep(3)
                    continue
                raise
            if previous.end<=time.time():raise
            retries=2
            current,previous=previous,None
            named_tls.notify(plan.state,'rollback',current.end)
            plan.retry=time.time()+1800
            continue
        previous,current=current,next_pair

def monitor(child,plan,pair):
    while child.poll() is None:
        now=time.time()
        pg.need(now<pair.end,'HTTPS certificate expired; restore connectivity for renewal')
        if now>=getattr(plan,'retry',0) and named_tls.due(pair.start,pair.end,now):
            candidate=plan.refresh(pair)
            if candidate:return candidate
            plan.retry=time.time()+1800
        try:child.wait(timeout=max(1,min(60,pair.end-time.time())))
        except sp.TimeoutExpired:pass
    raise pg.Refused('Application exited; inspect the private app.log')

def serve_once(state,runtime,meta,n,renderer,plan=None,pair=None,healthy=None):
    name=meta.get('dns')
    tls=pair.path if pair else state
    host,clients=network(meta['host'],meta['clients']);cred=pg.credentials(state)
    fixed=bool(name or meta.get('fixed'))
    for attempt in range(1 if fixed else 3):
        p=choose_port(meta,host,attempt)
        env=dict(pg.clean(state),**renderer,BASE_PG_HOST='127.0.0.1',BASE_PG_PORT=str(n),BASE_PG_DATABASE='perimetr_base_qa',BASE_PG_USER='perimetr_base_qa',BASE_PG_PASSWORD=cred['app'],BASE_MANAGED_QA='1',BASE_DRIVE_QA='1',BASE_PG_SYSTEM_ID=meta['cluster'],BASE_BUILD_SHA=meta['revision'],BASE_HTTP_PORT=str(p),BASE_DATA=str(state/'data'),CLOUD_LAN=host,CLOUD_CLIENTS=clients,CLOUD_CERT=str(tls/'server.crt'),CLOUD_KEY=str(tls/'server.key'),RELEASE_DISTRIBUTION='none',RELEASE_COOKIE=cred['cookie'],ERL_FLAGS='+S 2:2',ERL_CRASH_DUMP=os.devnull)
        if name:env['CLOUD_DNS_NAME']=name
        cmd=[pg.SYSTEM+r'\cmd.exe','/d','/c',r'bin\perimetr_base.bat','start'] if pg.WIN else [str(runtime/'bin/perimetr_base'),'start']
        with (state/'app.log').open('ab') as log:
            child=sp.Popen(cmd,cwd=runtime,env=env,stdin=sp.DEVNULL,stdout=log,stderr=sp.STDOUT,creationflags=pg.FLAGS,start_new_session=not pg.WIN)
        try:
            until=time.monotonic()+70
            while child.poll() is None and time.monotonic()<until:
                if ready(host,p,state,meta['revision'],name,pair):
                    time.sleep(.4)
                    if child.poll() is not None:break
                    if not ready(host,p,state,meta['revision'],name,pair):continue
                    meta['port']=p;pg.atomic(state/'installation.json',json.dumps(meta).encode())
                    if name:
                        healthy()
                        pg.atomic(plan.d/'connect.png',named_tls.qr(plan.p))
                        print('Perimetr Cloud:',plan.p.url,'QR:',plan.d/'connect.png',flush=True)
                    else:
                        print('Perimetr Cloud: https://%s:%d/'%(host,p),flush=True)
                        print('Trust only the verified public certificate:',state/'ca.crt')
                        print('CA SHA-256:',pg.sha(ssl.PEM_cert_to_DER_cert((state/'ca.crt').read_text())).upper())
                    print('Allowed clients:',clients,'and the server itself')
                    if (state/'data/setup.code').exists():print('Open this private file on the server for the one-time setup code:',state/'data/setup.code')
                    print('Keep this terminal open. Stop with Ctrl+C.',flush=True)
                    if name:return monitor(child,plan,pair)
                    child.wait();raise pg.Refused('Application exited; inspect the private app.log')
                time.sleep(.25)
        finally:pg.stop_app(child)
        if fixed or web_port(host,p)==p:break
    raise pg.Refused('HTTPS startup failed; check the private app.log')

def main():
    os.umask(0o077)
    arg=argparse.ArgumentParser(description='Perimetr Cloud • LAN evaluation')
    arg.add_argument('--ip');arg.add_argument('--clients');arg.add_argument('--state',type=Path,default=Path.home()/'.perimetr-cloud-preview')
    arg.add_argument('--port',type=int,help='permanent HTTPS port, chosen at the first start')
    arg.add_argument('--dns-profile',type=Path)
    arg.add_argument('--prepare-zone',help='create a DNS profile only; no DNS writes')
    arg.add_argument('--dns-primary',help='RFC 2136 primary IPv4')
    arg.add_argument('--https-port',type=int)
    arg.add_argument('--accept-le-tos',action='store_true',help='accept Let’s Encrypt terms and public certificate logging')
    args=arg.parse_args();state=args.state.expanduser().absolute()
    pg.need(state.parent.is_dir() and state.resolve()==state and not state.is_relative_to(ROOT),'choose a dedicated data directory outside the package')
    pg.need(not (pg.WIN and pg.C.windll.shell32.IsUserAnAdmin()) and (pg.WIN or os.getuid()!=0),'run as a normal user')
    pg.need(platform.machine().lower() in (('arm64',) if pg.MAC else ('amd64','x86_64')),'unsupported CPU')
    for key in list(os.environ):
        if key.upper().startswith(('PG','BASE_PG_')):os.environ.pop(key)
    office.resources(pg.memory(),shutil.disk_usage(state.parent).free)
    runtime=ROOT/'runtime';schema=pg.read(ROOT/'drive/priv/schema.sql');revision=verify_package()
    d=args.dns_profile.expanduser().absolute() if args.dns_profile else None
    if d:pg.need(d.resolve()==d and not d.is_relative_to(ROOT) and not d.is_relative_to(state) and not state.is_relative_to(d),'separate profile directory required')
    if args.prepare_zone:
        pg.need(d and args.ip and args.dns_primary and not args.accept_le_tos,'supply --dns-profile --ip --dns-primary for offline preparation')
        prof=named_tls.prepare(d,args.prepare_zone,args.ip,args.dns_primary,8443 if args.https_port is None else args.https_port)
        print('Reserved locally:',prof.url,'Configure internal DNS from lan.hosts; authorize only the TXT grant on the primary. No DNS changes made.')
        return
    pg.need(args.https_port is None and not args.dns_primary and (d or not args.accept_le_tos),'invalid HTTPS options')
    prof=named_tls.load(d) if d else None
    pg.need(args.port is None or not prof,'the DNS profile already sets the port')
    if args.port is not None:check_port(args.port)
    if state.exists():
        meta=existing(state,revision);host=meta['host'];clients=args.clients or meta['clients']
        named_tls.match(meta,prof)
        pg.need(args.ip in (None,host),'server IP changed; certificate replacement required')
        pg.need(args.port in (None,meta['port']),'the port was chosen at the first start')
        network(host,clients);meta['clients']=clients
    else:
        host=args.ip or (prof.ip if prof else None)
        if not host:
            hint=suggest();host=input('Private IPv4 of this server ['+hint+']: ').strip() or hint
        host,clients=network(host,args.clients)
        if not args.clients:clients=network(host,input('Allowed LAN or VPN networks ['+clients+']: ').strip() or clients)[1]
    if prof:
        pg.need(prof.ip==host and (args.accept_le_tos or state.exists()),'confirm IP and --accept-le-tos on first named installation')
        pg.need(any(ipaddress.ip_address(host) in ipaddress.ip_network(b) for b in clients.split(',')),'include server /32 for self-check')
        named_tls.check_dns(prof)
    web_port(host,prof.port if prof else args.port or 0,fixed=bool(prof or args.port))
    if args.port:web_port(host,args.port+1,fixed=True)
    lan_preflight(host)
    with named_tls.exclusive(d) if d else contextlib.nullcontext():
        plan=named_tls.Plan(d,prof,state) if prof else None
        if plan:named_tls.qr(prof)
        run=office.docker()
        image=office.provision(run)
        pair=plan.initial() if plan else None
        with office.service(run,image) as renderer:
            start(state,runtime,revision,host,clients,schema,renderer,run,image,plan,pair,args.port)

def start(state,runtime,revision,host,clients,schema,renderer,run,image,plan=None,pair=None,port=None):
    # Atomic first creation. An incomplete installation is never silently reinitialized.
    if not state.exists():
        raw=pg.read(ROOT/'postgres.jar');ident,n=pg.fresh(state,raw)
        try:
            grant(state,n,ident,schema)
            if not plan:make_cert(state,host,permanent=bool(port))
            meta=dict(root=str(state),cluster=ident,target=pg.TARGET,host=host,clients=clients,port=0,revision=revision)
            if plan:meta.update(dns=plan.p.name,port=plan.p.port)
            elif port:meta.update(port=port,fixed=True)
            pg.atomic(state/'installation.json',json.dumps(meta).encode())
        finally:pg.stop_db(state,n,ident)
    meta=existing(state,revision);meta['clients']=clients
    if not plan and renew_cert(state,host):print('HTTPS certificate renewed under the same CA',flush=True)
    ident=meta['cluster'];n=pg.start_db(state,ident)
    try:
        import editor
        with editor.service(run,image,host,clients,state) as edit:
            params=state,runtime,meta,n,dict(renderer,**edit)
            if plan:
                named_tls.match(meta,plan.p)
                named_tls.notify(state,'expiring' if named_tls.due(pair.start,pair.end,time.time()) else 'ok',pair.end)
                rotate(plan,pair,lambda active,ready:serve_once(*params,plan,active,ready))
            else:
                import docs
                with docs.service(run,image,host,clients,state,meta,office_port(meta)) as live:
                    serve_once(state,runtime,meta,n,dict(renderer,**edit,**live))
    finally:pg.stop_db(state,n,ident)

def verify_package():
    manifest=pg.read(ROOT/'package.json',2**20)
    records=json.loads(manifest)
    pg.need(records['target']==pg.TARGET,'wrong platform')
    for path,digest in records['files'].items():
        pg.need(pg.sha(pg.read(ROOT/pg.relative(path)))==digest,'package changed: '+path)
    return pg.sha(manifest)[:40]

if __name__=='__main__':
    def stop(*_):raise KeyboardInterrupt
    signal.signal(signal.SIGTERM,stop)
    if hasattr(signal,'SIGHUP'):signal.signal(signal.SIGHUP,stop)
    try:main()
    except KeyboardInterrupt:print('Stopped. Data retained.')
    except (pg.Refused,ValueError,OSError,KeyError,sp.SubprocessError) as e:
        print('Cannot start:',str(e) if isinstance(e,pg.Refused) else type(e).__name__,file=sys.stderr);sys.exit(1)