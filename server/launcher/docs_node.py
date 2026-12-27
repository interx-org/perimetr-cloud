"""Private DocsAPI adapter inside the editor network namespace, running as ds."""
import base64, contextlib, hashlib, hmac, http.client, http.server, json, os, re, secrets, socket, sys, threading, time, urllib.parse as url
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor

BLOCK=1024**2
# Match the pinned engine's native maxDownloadBytes. Never relax its own safeguards.
ENGINE_MAX=100*BLOCK
OUTPUT_MAX=2*ENGINE_MAX
IDLE=1200
READ_TIMEOUT=40
# Extra GETs per callback, and seconds from the first interruption to finish them.
RESULT_RETRIES=2
RETRY_WINDOW=120
# Seconds an autosave keeps the only force save slot of its document without a callback.
AUTO_WAIT=60
enc=lambda b:base64.b64encode(b).decode()
def dec(s):return base64.b64decode(s,validate=True)
def b64(b):return base64.urlsafe_b64encode(b).rstrip(b'=').decode()
def unb(s):return base64.urlsafe_b64decode(s+'='*(-len(s)%4))
def require(ok):
    if not ok:raise ValueError()
def sign(secret,claims):
    raw=b64(b'{"alg":"HS256","typ":"JWT"}')+'.'+b64(json.dumps(claims,separators=(',',':')).encode())
    return raw+'.'+b64(hmac.digest(secret,raw.encode(),'sha256'))
def verify(secret,t):
    a,b,c=t.split('.')
    require(hmac.compare_digest(b64(hmac.digest(secret,(a+'.'+b).encode(),'sha256')),c))
    require(json.loads(unb(a))['alg']=='HS256')
    obj=json.loads(unb(b));require(time.time()<obj['exp'])
    return obj['payload']
def result_path(uri,origin,key):
    u=url.urlsplit(uri);p=url.unquote(u.path)
    require(u.scheme+'://'+u.netloc in (origin,'http://127.0.0.1','http://localhost'))
    require(re.match(r'^/cache/files/data/'+re.escape(key)+r'(?:_[a-zA-Z0-9_-]+)?/',p) and not any(s in p for s in ('..','\\','%','\x00')) and not u.fragment)
    return u.path+'?'+u.query

def fetch(path,method='GET',data=None,headers=None,limit=ENGINE_MAX):
    c=http.client.HTTPConnection('127.0.0.1',80,timeout=35)
    try:
        c.request(method,path,data,headers or {});r=c.getresponse()
        require(not r.headers.defects)
        buf=r.read(limit+1);require(len(buf)<=limit and int(r.getheader('Content-Length',str(len(buf))))==len(buf))
        fields=r.getheaders()
        headers=dict(fields)
        # Never let dict conversion silently turn a repeated directive into
        # a cacheable response, including fields with different letter case.
        for name in ('cache-control','vary'):
            vals=[v for k,v in fields if k.lower()==name]
            if len(vals)>1:
                headers={k:v for k,v in headers.items() if k.lower()!=name}
                headers[name]=', '.join(vals)
        return r.status,headers,buf
    finally:c.close()

saving=threading.Lock();slots=threading.Lock();lock=threading.Lock();waiting={};docs={}
def emit(obj):
    line=json.dumps(obj,separators=(',',':'))+'\n'
    with lock:sys.stdout.write(line);sys.stdout.flush()
def call(**kwargs):
    n=secrets.token_hex(16);e=threading.Event();v={};waiting[n]=(e,v)
    try:
        emit(dict(event=n,**kwargs));require(e.wait(100) and v.get('ok') is True);return v
    finally:waiting.pop(n,None)

class Interrupted(Exception):
    """Only a failed local result read; never a refusal or a publication error."""

def transport(fn,*args):
    try:return fn(*args)
    except (OSError,http.client.IncompleteRead):raise Interrupted() from None

@contextlib.contextmanager
def cut_after(sock,seconds):
    """Cut the socket when one read step outlasts an absolute limit.

    The socket timeout bounds only silence, so a trickling peer never hits it.
    """
    late=threading.Event()
    def cut():
        late.set()
        with contextlib.suppress(OSError):sock.shutdown(socket.SHUT_RDWR)
    watch=threading.Timer(seconds,cut);watch.daemon=True;end=time.monotonic()+seconds;watch.start()
    try:yield
    except Exception:
        if late.is_set():raise Interrupted() from None
        raise
    finally:watch.cancel();watch.join()
    # A cut can look like a clean end, and a busy timer thread can fire late.
    if late.is_set() or time.monotonic()>=end:raise Interrupted()

def time_left(until):
    """Seconds to the retry deadline, or None on the first attempt."""
    if until is None:return None
    left=until-time.monotonic()
    if left<=0:raise Interrupted()
    return left

def content_length(headers):
    # Defects mean the parser stopped early and may have hidden a framing header.
    require(not headers.defects and 'Transfer-Encoding' not in headers)
    sizes=headers.get_all('Content-Length',[])
    require(len(sizes)==1 and re.fullmatch('[1-9][0-9]*',sizes[0]))
    return int(sizes[0])

def read_block(res,sock,want,until):
    buf=bytearray()
    while len(buf)<want:
        left=time_left(until)
        if left is not None:transport(sock.settimeout,min(READ_TIMEOUT,left))
        part=transport(res.read1,want-len(buf))
        if not part:raise Interrupted()
        buf+=part
    return bytes(buf)

def result_blocks(path):
    """Yield (offset,total,block) once each. Resuming acknowledges the block.

    The caller publishes outside this frame, so its errors cannot cause a retry.
    """
    total=until=None;acknowledged=[]
    for attempt in range(RESULT_RETRIES+1):
        timeout=READ_TIMEOUT
        if attempt:
            timeout=min(READ_TIMEOUT,until-time.monotonic());require(timeout>0)
            emit(dict(note='result-read-retry',status=attempt))
        conn=http.client.HTTPConnection('127.0.0.1',80,timeout=timeout);res=None
        try:
            transport(conn.request,'GET',path)
            sock=conn.sock  # getresponse() may detach it from the connection.
            with cut_after(sock,timeout):res=transport(conn.getresponse)
            time_left(until);require(res.status==200)
            size=content_length(res.headers);require(0<size<=OUTPUT_MAX and total in (None,size));total=size
            for index,pos in enumerate(range(0,total,BLOCK)):
                with cut_after(sock,READ_TIMEOUT):buf=read_block(res,sock,min(BLOCK,total-pos),until)
                digest=hashlib.sha256(buf).digest()
                time_left(until)  # The last read may have finished late.
                if index<len(acknowledged):
                    require(digest==acknowledged[index]);continue
                yield pos,total,buf
                acknowledged.append(digest)
            return
        except Interrupted:
            if until is None:until=time.monotonic()+RETRY_WINDOW
        finally:
            if res:res.close()
            conn.close()
    raise ValueError()

def departure(msg):
    actions=msg.get('actions');users=msg.get('users')
    if not (isinstance(actions,list) and len(actions)==1 and isinstance(actions[0],dict)
            and actions[0].get('type')==0 and isinstance(users,list) and len(users)==1):return
    gone,stay=actions[0].get('userid'),users[0]
    if isinstance(gone,str) and isinstance(stay,str) and gone!=stay:return gone,stay

def matches_checkpoint(d,msg):
    c=d.get('checkpoint')
    return bool(c and msg.get('status')==6 and msg.get('forcesavetype')==0 and msg.get('userdata')==c[2])

# The prefix keeps an autosave apart from the plain hexadecimal checkpoint nonce.
def matches_autosave(d,msg):
    a=d.get('auto')
    return bool(a and a[0].startswith('auto-') and msg.get('status')==6 and msg.get('forcesavetype')==0 and msg.get('userdata')==a[0])

def force_save(key,nonce):
    command=dict(c='forcesave',key=key,userdata=nonce)
    headers={'Content-Type':'application/json','Authorization':'Bearer '+sign(inbox,dict(payload=command,exp=int(time.time())+60))}
    code,_,body=fetch('/command','POST',json.dumps(command).encode(),headers,65536)
    require(code==200);return json.loads(body)['error']

def autosave(key,d,nonce):
    """At most one force save per document. A departure checkpoint goes first."""
    require(isinstance(nonce,str) and nonce.startswith('auto-'))
    with slots:
        if d.get('departing') or autosaving(d):return dict(state='busy')
        mine=d['auto']=(nonce,time.monotonic()+AUTO_WAIT)
    try:result=force_save(key,nonce)
    # The engine may have accepted it. Only the callback or the deadline frees the slot.
    except (OSError,ValueError,KeyError,http.client.HTTPException):return dict(state='unknown')
    if result==0:return dict(state='sent')
    release_slot(d,mine)
    return dict(state='none' if result==4 else 'refused')

def autosaving(d):return 'auto' in d and d['auto'][1]>time.monotonic()
def release_slot(d,mine):
    with slots:
        if d.get('auto')==mine:del d['auto']

def checkpoint(key,d,pair):
    with slots:d['departing']=d.get('departing',0)+1
    try:confirm_departure(key,d,pair)
    finally:
        with slots:
            d['departing']-=1
            if not d['departing']:del d['departing']

def confirm_departure(key,d,pair):
    try:
        gone,stay=pair;result=None
        call(op='left',doc=key,departed=gone,remaining=stay)
        nonce=secrets.token_hex(16)
        d['checkpoint']=(gone,stay,nonce)
        while autosaving(d):time.sleep(.2)
        for delay in (0,2,5):
            if delay:time.sleep(delay)
            if d.get('checkpoint')!=(gone,stay,nonce):return
            try:result=force_save(key,nonce)
            except (OSError,ValueError,KeyError):continue
            emit(dict(note='handoff request',status=result))
            if result==0:
                # Never infer success from command acceptance alone.
                time.sleep(25)
                if d.get('checkpoint')!=(gone,stay,nonce):return
                break
            if result==4:break
        # No changes is not a receipt. Keep both contributors bound, unless the
        # gateway itself holds a receipt that covers every change it has seen.
        call(op='handoff_pending',doc=key,departed=gone,remaining=stay,**({'unchanged':True} if result==4 else {}))
    except Exception:emit(dict(note='handoff not confirmed'))

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self,*a):pass
    def reply(self,status,data):
        self.send_response(status);self.send_header('Content-Length',str(len(data)));self.send_header('Content-Type','application/json' if self.command=='POST' else 'application/octet-stream');self.end_headers();self.wfile.write(data)
    def route(self,action):
        parts=url.urlsplit(self.path).path.split('/');require(len(parts)==4 and parts[1]==action)
        key=parts[2];tag=parts[3].split('.')[0];d=docs[key];require(hmac.compare_digest(d['tag'],tag) and d['until']>time.monotonic());return key,d
    def do_GET(self):
        sent=False
        try:
            k,d=self.route('in');meta=call(op='source',doc=k);total=meta['total']
            require(0<total<=ENGINE_MAX)
            self.send_response(200);self.send_header('Content-Length',str(total));self.send_header('Content-Type','application/octet-stream');self.end_headers();sent=True
            for pos in range(0,total,BLOCK):
                chunk=dec(call(op='read',doc=k,version=meta['version'],offset=pos)['data'])
                require(len(chunk)==min(total-pos,BLOCK));self.wfile.write(chunk)
        except Exception:
            if not sent:self.reply(403,b'')
            self.close_connection=True
    def do_POST(self):
        stage='path';key=auto=None
        try:
            key,d=self.route('out');stage='size';n=int(self.headers['Content-Length']);require(0<n<=1048576);self.rfile.read(n)
            stage='authorization';token=self.headers.get('Authorization','');require(token.startswith('Bearer '));msg=verify(outbox,token[7:]);stage='binding';require(msg['key']==key)
            status=msg['status'];emit(dict(note='callback',status=status))
            if msg.get('status') in (6,7) and matches_autosave(d,dict(msg,status=6)):auto=d['auto']
            named={'auto':auto[0]} if auto and status==6 else {}
            # The engine's own word: the last force save was accepted and no change came after it.
            if status==2 and msg.get('notmodified') is True:named['unchanged']=True
            if status in (2,6):
                position=time.monotonic_ns();stage='output-path';p=result_path(msg['url'],origin,key);stage='output-read'
                # Backpressure: one output stream at a time; signed local path only.
                with saving:
                    tx=secrets.token_hex(16)
                    with contextlib.closing(result_blocks(p)) as blocks:
                        for pos,total,buf in blocks:
                            stage='publish'
                            call(op='save',doc=key,position=position,users=msg['users'],status=status,data=enc(buf),offset=pos,total=total,tx=tx,**named)
                            stage='output-read'
                    stage='publish'
                    if matches_checkpoint(d,msg):
                        pending=d['checkpoint'];gone,stay,_=pending
                        call(op='checkpoint',doc=key,departed=gone,remaining=stay,at=position)
                        # A newer departure may have replaced it during the call.
                        if d.get('checkpoint')==pending:del d['checkpoint']
            elif status in (1,4):
                pair=departure(msg)
                if status==1 and pair:
                    threading.Thread(target=checkpoint,args=(key,d,pair),daemon=True).start()
                if status==4:call(op='done',doc=key)
            else:
                if status in (3,7):stage='engine'
                raise ValueError()
            self.reply(200,b'{"error":0}')
        except Exception:
            # The gateway knows about its own refusals, but not about these.
            if stage in ('engine','output-path','output-read'):
                with contextlib.suppress(Exception):call(op='unsaved',doc=key)
            emit(dict(note='callback-failure',stage=stage));self.reply(200,b'{"error":1}')
        finally:
            if auto:release_slot(d,auto)

class Server(http.server.ThreadingHTTPServer):
    def handle_error(self,*a):pass

def process(req):
    i=req['i']
    try:
        if req['op']=='renew':
            item=docs[req['doc']];now=time.monotonic();require(item['until']>now)
            item['until']=now+IDLE+120;emit(dict(i=i,ok=True));return
        if req['op']=='config':
            cfg=req['cfg'];doc=cfg['document'];k=doc['key'];now=time.monotonic()
            for old in list(docs):
                if docs[old]['until']<now:docs.pop(old,None)
            d=docs.setdefault(k,dict(tag=secrets.token_hex(32),until=now+IDLE+120));tail=k+'/'+d['tag']
            doc['url']=local+'/in/'+tail+'.'+doc['fileType'];cfg['editorConfig']['callbackUrl']=local+'/out/'+tail
            cfg['token']=sign(inbox,dict(cfg,exp=int(time.time())+600))
            emit(dict(i=i,ok=True,cfg=cfg));return
        if req['op']=='forcesave':
            emit(dict(i=i,ok=True,**autosave(req['doc'],docs[req['doc']],req['nonce'])));return
        require(req['op']=='http')
        hdr=dict(req['headers']);hdr.update({'Host':authority,'X-Forwarded-Host':authority,'X-Forwarded-Proto':'https','Connection':'close'})
        code,h,b=fetch(req['path'],req['method'],dec(req['data']) or None,hdr)
        emit(dict(i=i,ok=True,code=code,headers=h,data=enc(b)))
    except Exception:emit(dict(i=i,ok=False))

if __name__=='__main__':
    cfg=json.loads(Path('/etc/onlyoffice/documentserver/local.json').read_bytes())['services']['CoAuthoring'];require(all(cfg['token']['enable']['request'][x] is True for x in ('inbox','outbox')) and cfg['token']['enable']['browser'] is True)
    inbox,outbox=(cfg['secret'][s]['string'].encode() for s in ('inbox','outbox'));require(min(len(inbox),len(outbox))>=32)
    origin=sys.argv[1];authority=url.urlsplit(origin).netloc
    srv=Server(('127.0.0.1',0),Handler);local='http://127.0.0.1:'+str(srv.server_port)
    threading.Thread(target=srv.serve_forever,daemon=True).start()
    prefix=''
    with contextlib.suppress(OSError,ValueError):
        api=Path('/var/www/onlyoffice/documentserver/web-apps/apps/api/documents/api.js').read_bytes()
        found=re.findall(rb"const ver = '(/[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}-[0-9a-f]{32})'",api)
        if len(found)==1:prefix=found[0].decode('ascii')
    emit(dict(note='ready',prefix=prefix))
    with ThreadPoolExecutor(12) as pool:
        for line in sys.stdin.buffer:
            req=json.loads(line)
            if 'reply' in req:
                item=waiting.get(req['reply'])
                if item:item[1].update(req);item[0].set()
            else:pool.submit(process,req)
