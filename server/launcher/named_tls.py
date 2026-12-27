"""DNS-01 certificates for the private listener. No router or OS changes."""
import base64, contextlib, io, ipaddress, json, os, re, secrets
import socket, ssl, subprocess, sys, time
from dataclasses import dataclass, asdict
from pathlib import Path
import private_pg as pg
from private_pg import need

ROOT = Path(__file__).resolve().parents[1]
ZONE = re.compile(r'(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}')
LE = 'https://acme-v02.api.letsencrypt.org/directory'
BIN = {'mac': '501c704ff3ac7943cb6dfd849abbdb642623ea95408554d32913abfee86044ed', 'ubuntu': '36a80202a16d3c075830e149d2427cf9c37399530c6529c5e8da2c02c7bd9138', 'windows': '73029398d87a666f6a3f1632d033a6ba720ff6a540e40e5950294ed24a9c9eb9'}
QR = 'segno-1.6.6-py3-none-any.whl'
QR_SHA = '28c7d081ed0cf935e0411293a465efd4d500704072cdb039778a2ab8736190c7'
DAY = 86400

@dataclass(frozen=True)
class Profile:
    name: str
    ip: str
    master: str
    port: int

    @property
    def url(self):
        return f'https://{self.name}:{self.port}/'

    def __post_init__(self):
        label,_,zone = self.name.partition('.')
        need(len(self.name)<=200 and re.fullmatch('p-[0-9a-f]{24}',label) and ZONE.fullmatch(zone),'invalid installation name')
        addr=ipaddress.IPv4Address(self.ip)
        need(any(addr in ipaddress.ip_network(b) for b in ('10.0.0.0/8','192.168.0.0/16','172.16.0.0/12')),'private IP required')
        ns=ipaddress.IPv4Address(self.master)
        need(str(ns)==self.master and not (ns.is_multicast or ns.is_unspecified or ns.is_reserved or ns.is_link_local),'bad DNS primary')
        need(type(self.port) is int and 1024<=self.port<=65535 and self.port not in (5432,47631),'bad HTTPS port')

def prepare(d,zone,ip,master,port):
    p=Profile('p-'+secrets.token_hex(12)+'.'+zone,ip,master,port)
    need(d.resolve()==d.absolute() and not d.is_relative_to(ROOT),'use a new private directory outside the package')
    pg.mkdir(d)
    pg.atomic(d/'profile.json',json.dumps(asdict(p)).encode())
    pg.atomic(d/'lan.hosts',f'{ip} {p.name}\n'.encode())
    pg.atomic(d/'grant.conf',f'grant {p.name}. name _acme-challenge.{p.name}. TXT;\n'.encode())
    # NOT a TLS key. Give only the DNS operator this per-name TSIG key.
    value=base64.b64encode(secrets.token_bytes(32)).decode()
    pg.atomic(d/'dns.key',('key "'+p.name+'." {\n    algorithm hmac-sha256;\n    secret "'+value+'";\n};\n').encode())
    return p

def load(d):
    pg.private(d)
    try:return Profile(**json.loads(pg.read(d/'profile.json',2048)))
    except (TypeError,AttributeError,ValueError):raise pg.Refused('invalid DNS profile') from None

def renew_at(start,end):
    return end-(end-start)/(2 if end-start<=10*DAY else 3)

def due(start,end,now):
    return now>=renew_at(start,end)

def order(d,p):
    key=d/'dns.key'
    data=pg.read(key,512)
    pattern=rb'key "'+re.escape(p.name.encode())+rb'\." \{\n    algorithm hmac-sha256;\n    secret "[a-zA-Z0-9+/]{43}=";\n\};\n'
    need(re.fullmatch(pattern,data) and (pg.WIN or key.stat().st_mode & 0o077==0),'invalid scoped DNS credential')
    env=dict(pg.clean(d),DNSUPDATE_TSIG_FILE=str(key),DNSUPDATE_NAMESERVER=p.master,
             DNSUPDATE_ZONES=p.name.split('.',1)[1],LEGO_DISABLE_CNAME_SUPPORT='true')
    cmd=['run','--dns','dnsupdate','--server',LE,'--accept-tos','--account-id',p.name.split('.')[0],
         '--domains',p.name,'--path',str(d/'acme'),'--key-type','EC256','--no-random-sleep']
    return cmd,env

def issue(d,p):
    cmd,env=order(d,p)
    exe=ROOT/'tools'/('lego.exe' if pg.WIN else 'lego')
    need(pg.sha(pg.read(exe))==BIN[pg.TARGET],'unverified ACME client')
    if not (d/'acme').exists():pg.mkdir(d/'acme')
    pg.private(d/'acme')
    # No inherited hooks, debug flags, CA overrides, DNS credentials or proxies.
    result=subprocess.run([str(exe),*cmd],cwd=d,env=env,stdin=subprocess.DEVNULL,
                          stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=300)
    need(result.returncode==0,'ACME DNS-01 failed: check delegation, time and connectivity')
    store=pg.plain(d/'acme'/'certificates')
    return pg.read(store/(p.name+'.crt'),65536),pg.read(store/(p.name+'.key'),16384)

def check_dns(p):
    ips={a[4][0] for a in socket.getaddrinfo(p.name+'.',p.port,type=socket.SOCK_STREAM)}
    need(ips=={p.ip},'split DNS must return only the configured LAN IP')

def notify(state,status,end):
    need(status in ('ok','expiring','renewal_failed','rollback'),'bad HTTPS status')
    date=time.strftime('%Y-%m-%d',time.gmtime(end))
    pg.atomic(state/'data'/'https-status.json',json.dumps(dict(status=status,expires=date)).encode())
    if status!='ok':print('HTTPS:',status,'certificate expires UTC',date,flush=True)

def trust():
    # Ignore ambient OpenSSL path overrides, particularly on first enrollment.
    paths=ssl.get_default_verify_paths()
    ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    if pg.WIN:ctx.load_default_certs()
    else:
        ca=paths.openssl_cafile
        capath=paths.openssl_capath
        ca=ca if ca and Path(ca).is_file() else None
        capath=capath if capath and Path(capath).is_dir() else None
        need(ca or capath,'system trust store required')
        ctx.load_verify_locations(cafile=ca,capath=capath)
    ctx.hostname_checks_common_name=False
    return ctx

@dataclass(frozen=True)
class Pair:
    path: Path
    start: int
    end: int
    digest: str

def validate(path,p,ctx=None):
    pg.private(path)
    key=path/'server.key';cert=path/'server.crt'
    pg.read(key,16384);pg.read(cert,65536)
    need(pg.WIN or key.stat().st_mode & 0o077==0,'private TLS key required')
    server=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    server.load_cert_chain(cert,key,password=lambda:b'')
    # Real verified handshake in memory before changing any listener.
    ci,co,si,so=[ssl.MemoryBIO() for _ in range(4)]
    client=(ctx or trust()).wrap_bio(ci,co,server_hostname=p.name)
    peer=server.wrap_bio(si,so,server_side=True)
    for _ in range(12):
        try:client.do_handshake();break
        except ssl.SSLWantReadError:si.write(co.read())
        try:peer.do_handshake()
        except ssl.SSLWantReadError:pass
        ci.write(so.read())
    else:raise pg.Refused('TLS handshake incomplete')
    info=client.getpeercert()
    need(info.get('subjectAltName')==(('DNS',p.name),),'single exact DNS name required')
    return Pair(path,ssl.cert_time_to_seconds(info['notBefore']),ssl.cert_time_to_seconds(info['notAfter']),pg.sha(client.getpeercert(True)))

def better(old,candidate,now):
    return (candidate.start<=now<candidate.end and candidate.digest!=old.digest
            and candidate.end>old.end)

@contextlib.contextmanager
def exclusive(d):
    pg.private(d)
    with pg.plain(d/'issuer.lock').open('a+b') as f:
        need(os.fstat(f.fileno()).st_nlink==1,'unsafe lock')
        if pg.WIN:
            import msvcrt
            f.seek(0);msvcrt.locking(f.fileno(),msvcrt.LK_NBLCK,1)
        else:
            import fcntl
            fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)
        yield

def match(meta,p):
    need(meta.get('dns')==(p.name if p else None),'HTTPS identity changed; no automatic downgrade')
    if p:need(meta['port']==p.port and meta['host']==p.ip,'HTTPS address changed')

def qr(p):
    wheel=ROOT/'tools'/QR
    need(pg.sha(pg.read(wheel,200000))==QR_SHA,'unverified QR encoder')
    sys.path.insert(0,str(wheel))
    try:import segno
    finally:sys.path.pop(0)
    buf=io.BytesIO()
    segno.make_qr(p.url,error='m').save(buf,kind='png',scale=8,border=4,light='white')
    return buf.getvalue()

class Plan:
    def __init__(self,d,p,state):
        self.d,self.p,self.state=d,p,state
        self.active=d/'active'

    def candidate(self):
        crt,key=issue(self.d,self.p)
        folder=self.d/('pair-'+secrets.token_hex(8))
        pg.mkdir(folder)
        pg.atomic(folder/'server.crt',crt);pg.atomic(folder/'server.key',key)
        return validate(folder,self.p)

    def commit(self,pair):
        need(pair.path.parent==self.d and re.fullmatch('pair-[0-9a-f]{16}',pair.path.name),'unexpected certificate path')
        pg.atomic(self.active,pair.path.name.encode())

    def initial(self):
        if pg.plain(self.active).exists():
            which=pg.read(self.active,32).decode()
            need(re.fullmatch('pair-[0-9a-f]{16}',which),'invalid active generation')
            try:return validate(self.d/which,self.p)
            except ssl.SSLCertVerificationError as e:
                if e.verify_code!=10:raise
        pair=self.candidate()
        self.commit(pair)
        return pair

    def refresh(self,old):
        if not due(old.start,old.end,time.time()):return None
        try:
            new=self.candidate()
            need(better(old,new,time.time()),'no newer certificate')
            return new
        except (OSError,ValueError,pg.Refused,subprocess.SubprocessError):
            notify(self.state,'renewal_failed',old.end)
            return None
