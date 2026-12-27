"""Private PostgreSQL lifecycle for a standalone evaluation installation."""
import ctypes as C
import hashlib, http.client, io, json, os, platform, re, secrets, shutil
import socket, stat, subprocess as sp, sys, tarfile, tempfile, time, zipfile
from pathlib import Path

WIN = os.name == 'nt'
MAC = sys.platform == 'darwin'
TARGET = 'windows' if WIN else 'mac' if MAC else 'ubuntu'
VENDOR = {'ubuntu': ('linux-amd64','10a1954a80519c634b59a9c452c3a4c5ea24c409fa0a65ba28b76f36157edecc'),
          'mac': ('darwin-arm64v8','42b3812af4fd991ba3b06378590069b082a5912c77ee35b54b25800fcfc52af1'),
          'windows': ('windows-amd64','789d0261833f6c1fc9ea9e0a882ba5ef5d49366144516a44ed6fd7461d08c3f8')}
SYSTEM=r'C:\Windows\System32'
FLAGS=sp.CREATE_NO_WINDOW if WIN else 0
class Refused(Exception): pass
class UnsafeLaunch(Refused): pass

def need(ok, reason):
    if not ok: raise Refused(reason)

def sha(raw): return hashlib.sha256(raw).hexdigest()

def resources(mem, disk):
    for what,v,req in [('RAM',mem,1024),('disk',disk,2048)]:
        need(type(v) is int and v>0,what+' unavailable')
        print(what,'MiB required',req,'available',v//1048576,flush=True)
        need(v>=req*1048576,what+' insufficient')

def memory():
    if WIN:
        buf=(C.c_ulonglong*8)();buf[0]=64
        need(C.windll.kernel32.GlobalMemoryStatusEx(C.byref(buf)),'RAM probe')
        return buf[2]
    if MAC:
        raw=sp.check_output(['/usr/bin/vm_stat'],env={'LC_ALL':'C'},timeout=8,text=True)
        return int(re.search(r'page size of (\d+)',raw)[1])*sum(int(re.search('Pages '+k+r':\s+(\d+)',raw)[1]) for k in ('inactive','free'))
    return int(re.search(r'MemAvailable:\s+(\d+)',Path('/proc/meminfo').read_text())[1])*1024

def clean(root):
    env={'HOME':str(root),'LANG':'C' if WIN else 'en_US.UTF-8' if MAC else 'C.UTF-8',
         'PATH':'/usr/bin:/bin','TMPDIR':str(root),'PGPASSFILE':os.devnull,'PGSERVICEFILE':os.devnull}
    if WIN:
        env.update(SystemRoot=r'C:\Windows',WINDIR=r'C:\Windows',COMSPEC=SYSTEM+r'\cmd.exe',
                   PATH=SYSTEM+r';C:\Windows;'+SYSTEM+r'\WindowsPowerShell\v1.0',
                   USERPROFILE=str(root),APPDATA=str(root),LOCALAPPDATA=str(root),TEMP=str(root),TMP=str(root),
                   PATHEXT='.COM;.EXE;.BAT;.CMD',USERNAME=os.environ.get('USERNAME',''))
    return env

def port(preferred=0, exclude=()):
    for n in range(24):
        candidate=preferred if n==0 else 0
        if candidate in (5432,47631): continue
        with socket.socket() as sock:
            if WIN: sock.setsockopt(socket.SOL_SOCKET,socket.SO_EXCLUSIVEADDRUSE,1)
            try:sock.bind(('127.0.0.1',candidate))
            except OSError: continue
            value=sock.getsockname()[1]
            if value not in (5432,47631) and value not in exclude and value>=1024: return value
    raise Refused('no port')

def relative(s):
    parts=s.split('/')
    for p in parts:
        need(p not in ('','.','..') and not p.endswith((' ','.')) and
             not re.search(r'[\\:\x00-\x1f]',p) and not re.fullmatch(r'(?i)(con|prn|aux|nul|com\d|lpt\d)(\..*)?',p),'unsafe path')
    return s

def plain(p):
    need(not p.is_symlink() and not getattr(p,'is_junction',lambda:False)(),'link')
    return p

def read(p,limit=128*1024*1024):
    need(plain(p).is_file() and p.stat().st_nlink==1 and p.stat().st_size<=limit,'unsafe or missing input: '+p.name)
    return p.read_bytes()

def private(p):
    need(plain(p).is_dir() and p.resolve()==p.absolute(),'directory')
    if not WIN:need(p.stat().st_uid==os.getuid() and stat.S_IMODE(p.stat().st_mode)==0o700,'mode')

    if WIN:
        script=r"""$ErrorActionPreference='Stop';$p=$env:QA_NEW_DIR
$id=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$acl=[IO.Directory]::GetAccessControl($p)
$raw=[Security.AccessControl.RawSecurityDescriptor]::new($acl.GetSecurityDescriptorBinaryForm(),0)
if($raw.Owner.Value -ne $id -or $null -eq $raw.DiscretionaryAcl -or !$acl.AreAccessRulesProtected){throw 'owner'}
$seen=$false
foreach($ace in $raw.DiscretionaryAcl){
 if($ace.AceType -ne 'AccessAllowed' -or $ace.SecurityIdentifier.Value -notin @($id,'S-1-5-18') -or [int]$ace.AceFlags -ne 3){throw 'ace'}
 if($ace.SecurityIdentifier.Value -eq $id -and ($ace.AccessMask -band 1)){$seen=$true}
}
if(!$seen){throw 'access'}"""
        sp.run([SYSTEM+r'\WindowsPowerShell\v1.0\powershell.exe','-NoProfile','-NonInteractive','-Command',script],env=dict(clean(Path(__file__).resolve().parent),QA_NEW_DIR=str(p)),stdin=sp.DEVNULL,check=True,timeout=18,creationflags=FLAGS)

def mkdir(p):
    p.mkdir(mode=0o700)
    protect(p)

def protect(p):
    if WIN:
        script=r"""$ErrorActionPreference='Stop'; $p=$env:QA_NEW_DIR
$id=[Security.Principal.WindowsIdentity]::GetCurrent().User
$acl=New-Object Security.AccessControl.DirectorySecurity
if([IO.Directory]::GetAccessControl($p).GetOwner([Security.Principal.SecurityIdentifier]) -ne $id){throw 'owner'}
$acl.SetAccessRuleProtection($true,$false)
foreach($sid in @($id,[Security.Principal.SecurityIdentifier]::new('S-1-5-18'))){$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow'))}
[IO.Directory]::SetAccessControl($p,$acl)"""
        sp.run([SYSTEM+r'\WindowsPowerShell\v1.0\powershell.exe','-NoProfile','-NonInteractive','-Command',script],env=dict(clean(Path(__file__).resolve().parent),QA_NEW_DIR=str(p)),check=True,timeout=18,creationflags=FLAGS)
    private(p)

def atomic(p,data):
    tmp=p.with_name('.'+secrets.token_hex(12))
    with tmp.open('xb') as f:
        f.write(data);f.flush();os.fsync(f.fileno())
    os.replace(tmp,p)

def unpack(raw,dest,pg=False):
    mkdir(dest)
    links=[];seen=set();size=0
    with tarfile.open(fileobj=io.BytesIO(raw),mode='r|*') as tar:
        for m in tar:
            name=relative(m.name);key=name.casefold()
            need(key not in seen and len(seen)<15000,'duplicate');seen.add(key)
            need(name.split('/')[0] in (('bin','lib','share') if pg else ('runtime',)),'unexpected root')
            size+=m.size;need(0<=m.size and size<=800*1024**2,'size')
            path=dest/name
            if m.isdir():path.mkdir(parents=True,exist_ok=True);continue
            path.parent.mkdir(parents=True,exist_ok=True)
            if pg and m.issym() and TARGET=='ubuntu':
                need('/' not in relative(m.linkname) and name.startswith('lib/'),'link target')
                links.append((path,m.linkname));continue
            need(m.isfile() and path.name not in ('COOKIE','setup.code'),'file type')
            with path.open('xb') as f:shutil.copyfileobj(tar.extractfile(m),f)
            if m.mode & 0o111 and not WIN:path.chmod(0o700)
    for path,name in links:
        need(path.with_name(name).is_file() and not path.with_name(name).is_symlink(),'broken link')
        path.symlink_to(name)

def pg_bin(pg,name):
    f=pg/'bin'/(name+('.exe' if WIN else ''))
    need(plain(f).is_file() and f.resolve()==f.absolute(),'private '+name+' required')
    return str(f)

def install_pg(raw,pg):
    need(sha(raw)==VENDOR[TARGET][1],'untrusted PostgreSQL')
    with zipfile.ZipFile(io.BytesIO(raw)) as z:
        member,=[x for x in z.namelist() if x.endswith('.txz')]
        unpack(z.read(member),pg,True)
    for name in ('initdb','pg_ctl','postgres'):pg_bin(pg,name)

def credentials(state):
    p=state/'credentials.json'
    data=json.loads(read(p,1024))
    need(all(re.fullmatch('[a-f0-9]{64}',data[k]) for k in ('admin','app','cookie')),'credentials')
    return data

class Conn:
    def __init__(self,state,number,password,db='postgres'):
        pg=state/'pg'
        name='bin/libpq.dll' if WIN else 'lib/libpq.5.dylib' if MAC else 'lib/libpq.so.5.18'
        need((pg/name).resolve()==(pg/name).absolute(),'libpq path')
        lib=C.CDLL(str(plain(pg/name)))
        self.lib=lib
        P,S,N=C.c_void_p,C.c_char_p,C.c_int
        for fn,ret,args in [('PQconnectdb',P,[S]),('PQstatus',N,[P]),('PQfinish',None,[P]),('PQexec',P,[P,S]),('PQresultStatus',N,[P]),('PQgetvalue',S,[P,N,N]),('PQclear',None,[P]),('PQntuples',N,[P])]:
            f=getattr(lib,fn);f.restype=ret;f.argtypes=args
        need(re.fullmatch('[a-f0-9]{64}',password) and type(number) is int and 1024<=number<=65535 and number!=5432,'connection')
        need(db in ('postgres','perimetr_base_qa'),'db name')
        spec=f'hostaddr=127.0.0.1 host=127.0.0.1 port={number} dbname={db} user=perimetr_owner password={password} sslmode=disable gssencmode=disable require_auth=scram-sha-256 connect_timeout=4'
        self.conn=lib.PQconnectdb(spec.encode())
        if not self.conn or lib.PQstatus(self.conn)!=0:
            self.close();raise Refused('private PostgreSQL unavailable')
    def close(self):
        if self.conn:self.lib.PQfinish(self.conn);self.conn=None
    def sql(self,sql):
        r=self.lib.PQexec(self.conn,sql.encode())
        need(r,'DB result')
        try:
            code=self.lib.PQresultStatus(r)
            need(code in (1,2),'private database SQL failed')
            if code==2:
                need(self.lib.PQntuples(r)==1,'unexpected row count')
                return self.lib.PQgetvalue(r,0,0).decode('utf8')
        finally:self.lib.PQclear(r)

def dbid(data):
    f=plain(data/'global'/'pg_control')
    with f.open('rb') as h:ident=int.from_bytes(h.read(8),'little')
    need(ident>0 and read(data/'PG_VERSION',12).strip()==b'18','cluster files')
    return str(ident)

def identify(state,number,expected,db='postgres'):
    data=state/'db';private(data)
    need(dbid(data)==expected,'wrong cluster on disk')
    fields=read(data/'postmaster.pid',8192).decode().splitlines()
    need(len(fields)>=8 and int(fields[0])>1 and Path(fields[1]).resolve()==data.resolve() and int(fields[3])==number and fields[5]=='127.0.0.1' and fields[7].strip()=='ready','foreign server')
    conn=Conn(state,number,credentials(state)['admin'],db)
    try:
        need(conn.sql('SELECT system_identifier::text FROM pg_catalog.pg_control_system()')==expected,'wrong server')
        need(Path(conn.sql('SHOW data_directory')).resolve()==data.resolve() and conn.sql('SHOW port')==str(number),'wrong data path')
        return conn
    except BaseException:
        conn.close();raise

def pg_call(state,command,args):
    prog=pg_bin(state/'pg',command)
    with (state/'pg-control.log').open('ab') as log:
        result=sp.run([prog,*args],cwd=state,env=clean(state),stdin=sp.DEVNULL,stdout=log,stderr=sp.STDOUT,creationflags=FLAGS,timeout=80)
    need(result.returncode==0,'private '+command+' failed')

def init(state):
    secret={k:secrets.token_hex(32) for k in ('admin','app','cookie')}
    atomic(state/'credentials.json',json.dumps(secret).encode())
    pw=state/'init-password';atomic(pw,(secret['admin']+'\n').encode())
    try:
        pg_call(state,'initdb',['-D','db','-U','perimetr_owner','--pwfile=init-password','-A','scram-sha-256','--encoding=UTF8','--locale=C','--no-instructions'])
    finally:pw.unlink()
    data=state/'db'
    if WIN:protect(data)
    cfg="\nlisten_addresses = '127.0.0.1'\nunix_socket_directories = ''\nshared_buffers = '64MB'\nmax_connections = 30\njit = off\nlog_parameter_max_length = 0\nlog_parameter_max_length_on_error = 0\nlog_statement = 'none'\nlog_min_error_statement = 'panic'\n"
    with (data/'postgresql.conf').open('ab') as f:f.write(cfg.encode())
    return dbid(data)

def foreign(data,pid):
    # A live PID that is certainly not this cluster's postmaster: after a power
    # cut its number may belong to anyone. Every database process works inside
    # the data directory, so one survivor there keeps the lock in force.
    if not sys.platform.startswith('linux'):return False
    for proc in Path('/proc').iterdir():
        if not proc.name.isdigit():continue
        try:
            if os.readlink(proc/'cwd')==str(data):return False
        except FileNotFoundError:pass
        except OSError:
            try:
                if int(proc.name)==pid and proc.stat().st_uid==os.getuid():return False
            except FileNotFoundError:pass
    return True

def check_start_lock(data):
    # Let PostgreSQL arbitrate a stale lock (including shared-memory interlocks)
    # during normal startup. Only a lock naming a foreign process is removed:
    # PostgreSQL would refuse it forever, and its shared-memory check still runs.
    lock=plain(data/'postmaster.pid')
    if not lock.exists():return
    need(os.name=='posix','database already running')
    try:
        fields=read(lock,8192).decode().splitlines()
        need(len(fields)>=8 and fields[1]==str(data) and fields[5]=='127.0.0.1' and
             fields[7].strip()=='ready' and re.fullmatch('[1-9][0-9]{0,9}',fields[0]) and
             1<int(fields[0])<2**31 and 1024<=int(fields[3])<=65535 and int(fields[2])>0,
             'unrecognized database lock')
        pid=int(fields[0])
    except (OSError,ValueError) as exc:raise Refused('invalid database lock') from exc
    try:os.kill(pid,0)
    except ProcessLookupError:return
    except OSError as exc:
        if not foreign(data,pid):raise Refused('cannot establish database status') from exc
    if foreign(data,pid):lock.unlink();return
    raise Refused('database already running')

def start_db(state,ident,preferred=0):
    data=state/'db';private(data)
    need(dbid(data)==ident,'cluster mismatch')
    for _ in range(5):
        number=port(preferred);preferred=0
        check_start_lock(data)
        try:pg_call(state,'pg_ctl',['-D','db','-w','-t','45','-l','postgres.log','-o',f'-p {number}','start'])
        except Refused:
            if (data/'postmaster.pid').exists() or port(number)==number:raise
            continue
        try:
            conn=identify(state,number,ident);conn.close();return number
        except Exception:
            # Never signal a PID when the server could not be authenticated.
            print('STOP BLOCKED: check private cluster identity before recovery',flush=True)
            raise
    raise Refused('no port available for private cluster')

def provision(state,number,ident):
    conn=identify(state,number,ident)
    try:
        password=credentials(state)['app']
        conn.sql("CREATE ROLE perimetr_base_qa LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '"+password+"'")
        conn.sql('CREATE DATABASE perimetr_base_qa OWNER perimetr_base_qa')
    finally:conn.close()
    conn=Conn(state,number,credentials(state)['admin'],'perimetr_base_qa')
    try:
        need(conn.sql('SELECT system_identifier::text FROM pg_catalog.pg_control_system()')==ident,'identity')
        conn.sql('GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system() TO perimetr_base_qa')
    finally:conn.close()

def stop_db(state,number,ident):
    identify(state,number,ident).close()
    pg_call(state,'pg_ctl',['-D','db','-m','fast','-t','45','-w','stop'])


def fresh(state,pg):
    need(not plain(state).exists(),'state already exists')
    need(sha(pg)==VENDOR[TARGET][1],'private PostgreSQL required')
    mkdir(state);install_pg(pg,state/'pg');mkdir(state/'data')
    atomic(state/'data/setup.code',(secrets.token_hex(32)+'\n').encode())
    ident=init(state)
    atomic(state/'cluster',ident.encode())
    number=start_db(state,ident)
    try:
        provision(state,number,ident)
        atomic(state/'provisioned',json.dumps(dict(ident=ident,pg=VENDOR[TARGET][1],root=str(state))).encode())
    except BaseException:
        stop_db(state,number,ident);raise
    return ident,number

def check_http(web,rev):
    for path,body in [('/qa/revision',rev.encode()),('/health',b'ok')]:
        conn=http.client.HTTPConnection('127.0.0.1',web,timeout=2)
        try:
            conn.request('GET',path);reply=conn.getresponse()
            if reply.status!=200 or reply.read(128).strip()!=body:return False
        except (OSError,http.client.HTTPException):return False
        finally:conn.close()
    return True

def stop_app(proc):
    if proc.poll() is None:
        if WIN:
            # Trusted launcher remains attached to its own Erlang child.
            sp.run([SYSTEM+r'\taskkill.exe','/T','/F','/PID',str(proc.pid)],check=True,timeout=20,creationflags=FLAGS,stdout=sp.DEVNULL)
        else:proc.terminate()
    proc.wait(timeout=25)
