"""DocsAPI gateway for the standalone LAN QA release. No Docker ports or mounts."""
import base64,contextlib,hashlib,html,http.cookies,http.server,ipaddress,json,os,re,secrets,socket,ssl,struct,threading,time,urllib.parse as url
from pathlib import Path
import office
from docs_node import enc,dec,require,ENGINE_MAX,BLOCK,IDLE,OUTPUT_MAX
import io, errno, shutil, hmac

ESCROW_LIMIT=2*1024**3
RESERVE=256*1024**2

# Autosave: a pause of 3 s without changes publishes a version. During slow typing
# the editor hands changes over every 2.0 to 2.1 s, so a shorter pause would publish
# all the time. During typing without a pause the first unsaved change waits no
# longer than the limit.
AUTOSAVE_QUIET=3.0
AUTOSAVE_LIMIT=30.0
# Without a pause the editor sends nothing. The page then asks it to, so that the
# limit is kept.
AUTOSAVE_HANDOVER=AUTOSAVE_LIMIT-AUTOSAVE_QUIET-3
# An accepted command without its callback counts as failed after this time.
AUTOSAVE_WAIT=60.0
# A change and the command take different pipes. Newer changes are saved again.
AUTOSAVE_GRACE=.5
AUTOSAVE_RETRY=(5,15,30,60)
# An answer about rights is used only this long after it arrived.
CHECK_FRESH=1.0
CHECK_TRIES=3
# A room with any of these keeps its document until the engine has ended it.
UNSETTLED=('uncertain','escrow','receipt_upload','pending_digest','detached','recovering','copy','leaving',
           'unfinished','held_paths','retained_unpublished','restart_blocked','storage_full')

WS='''import socket,threading,os
s=socket.create_connection(('127.0.0.1',80),timeout=10);s.settimeout(None)
def copy():
 try:
  while (b:=os.read(0,65536)):s.sendall(b)
 finally:s.shutdown(socket.SHUT_WR)
threading.Thread(target=copy,daemon=True).start()
while (b:=s.recv(65536)):
 while b:b=b[os.write(1,b):]
'''

def allowed(path,key):
    p=url.unquote(path.partition('?')[0]);p=re.sub(r'^/\d+\.\d+\.\d+[-.][\w]+/','/',p)
    if any(x in p for x in ('..','%','\\','//','\x00','\n','\r')):return False
    return p.startswith(('/web-apps/','/sdkjs/','/sdkjs-plugins/','/fonts/','/dictionaries/','/doc/'+key+'/','/cache/files/data/'+key+'/')) or p=='/meta/formats'

def validate_package(ext,data):
    import io,zipfile,xml.etree.ElementTree as ET
    part={'docx':'word/document.xml','xlsx':'xl/workbook.xml','pptx':'ppt/presentation.xml'}[ext]
    try:
        with zipfile.ZipFile(io.BytesIO(data) if isinstance(data,bytes) else data) as z:
            entries=z.infolist();names=z.namelist();require(0<len(names)<=3000 and len(set(names))==len(names))
            require(sum(e.file_size for e in entries)<=max(33554432,ENGINE_MAX*3))
            require(all(not e.flag_bits&1 and not e.filename.startswith('/') and '..' not in e.filename.split('/') and not e.filename.lower().endswith('vbaproject.bin') for e in entries))
            # Force-save and close can differ only in ZIP timestamps. Compare
            # validated OOXML parts, including media, metadata and relationships.
            # Read each entry to EOF (checks CRC), never extract to disk.
            parts = []
            for entry in entries:
                require(entry.orig_filename == entry.filename)
                with z.open(entry) as src:
                    part_hash = hashlib.sha256()
                    while block := src.read(65536):
                        part_hash.update(block)
                    digest = part_hash.digest()
                    require(src.tell() == entry.file_size)
                parts.append((entry.filename, digest))
            for f in ('[Content_Types].xml','_rels/.rels',part):
                b=z.read(f);require(b'<!DOCTYPE' not in b and b'<!ENTITY' not in b);ET.fromstring(b)
            return tuple(sorted(parts))
    except Exception:raise ValueError() from None

def trace_cls(path):
    p=path.partition('?')[0];q='?q' if '?' in path else ''
    m=re.match(r'^/([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}-[0-9a-f]{32})/(.*)$',p)
    if m:p=m.group(2)
    if p.startswith('/doc/'):
        a=p.split('/');p='/doc/*/'+'/'.join(a[3:])
    elif p.startswith('/cache/files/data/'):
        a=p.split('/');p='/cache/files/data/*/'+'/'.join(a[5:])
    elif p.startswith('/web-apps/') and '/template/' in p: p='/web-apps/.../template/...'
    return p+q

def fresh(d,position):return not d['closed'] and position>d.get('position',-1)

class Changes:
    """Finds change messages in the client half of a proxied WebSocket.

    Bytes pass on untouched; only the first bytes of each message are kept.
    """
    HEAD=160
    MARK=b'"type":"saveChanges"'
    def __init__(self):
        self.buffer=bytearray();self.left=self.at=0;self.mask=b'';self.text=False;self.head=b'';self.found=self.last=False
    def feed(self,data):
        """True if a change message became known or ended in these bytes."""
        buf=self.buffer;view=memoryview(data);seen=False
        while True:
            if self.left:
                take=min(self.left,len(view))
                if not take:return seen
                if self.text and len(self.head)<self.HEAD:
                    part=view[:min(take,self.HEAD-len(self.head))]
                    self.head+=bytes(b^self.mask[(self.at+i)&3] for i,b in enumerate(part))
                self.at+=take;self.left-=take;view=view[take:]
                seen|=self.check()
                continue
            while len(buf)<(need:=self.needed(buf)):
                if not view:return seen
                step=need-len(buf);buf+=view[:step];view=view[step:]
            first,second=buf[0],buf[1];size=second&127;start=2
            if size>125:start=4 if size==126 else 10;size=int.from_bytes(buf[2:start],'big')
            self.mask=bytes(buf[start:start+4]) if second&128 else b'\0'*4;buf.clear()
            op=first&15;self.text=op<8
            if op in (1,2):
                # A compressed message cannot be read. Treat it as a change.
                self.head=b'';self.found=bool(first&64)
            if self.text:self.last=bool(first&128)
            self.left=size;self.at=0
            if not size:seen|=self.check()
    @staticmethod
    def needed(buf):
        if len(buf)<2:return 2
        size=buf[1]&127;return 2+(2 if size==126 else 8 if size==127 else 0)+(4 if buf[1]&128 else 0)
    def check(self):
        if not self.text:return False
        known=self.found;self.found=known or self.MARK in self.head
        ended=self.found and self.last and not self.left
        if ended:self.found=False;self.head=b'';self.last=False
        return ended or self.found and not known

def background(fn,*args):
    t=threading.Thread(target=fn,args=args,daemon=True);t.start();return t

class HeadConflict(PermissionError):
    pass
class Stopped(Exception):
    """An authorized launch found the in-container adapter gone."""

class Occupied(ValueError):
    """An authorized editor cannot join now. The text is shown to that person."""

class FinishConflict(HeadConflict):
    """Only a direct rejection, never the result of a fallback read."""

def coediting(env,isolated=False):
    return isolated is True and env.get('PERIMETR_QA_COEDIT','1')=='1'

def contributors(d,cap):
    users=list(d.get('users',{}).values())
    if not users:return {}
    require(cap in users and len(set(users))==len(users)<=2)
    return {'peer':next(x for x in users if x!=cap)} if len(users)==2 else {}

class Bridge:
    def __init__(self,run,cid,state,origin):
        package=Path(__file__).resolve().parents[1]/'package.json'
        isolated=package.is_file() and json.loads(package.read_bytes()).get('qa_profile')=='docs28-disposable'
        self.coedit = coediting(os.environ,isolated)
        self.quarantine={}
        self.restart_files=self.inventory(state)
        self.key=secrets.token_hex(32);self.state=state;self.origin=origin;self.authority=origin[8:]
        self.transfer=None;self.pending={};self.docs={};self.cookies={};self.lock=threading.Lock();self.mutex=threading.RLock();self.ready=threading.Event()
        self.exec=lambda src,*a:run.stream('exec','-i','-u','ds',cid,'/usr/bin/python3','-I','-B','-u','-c',src,*a)
        self.proc=self.exec(Path(__file__).with_name('docs_node.py').read_text(),origin)
        background(self.reader)
    def emit(self,obj):
        data=json.dumps(obj,separators=(',',':')).encode()+b'\n'
        with self.lock:self.proc.stdin.write(data);self.proc.stdin.flush()
    def reader(self):
        try:
            self.receive()
        except (ValueError, KeyError, TypeError, OSError):
            print('Docs: incomplete or invalid transport frame',flush=True)
        finally:
            self.pipe_closed=True
            for event,_ in list(self.pending.values()):event.set()

    def receive(self):
        for line in self.proc.stdout:
            require(line.endswith(b'\n'))
            msg=json.loads(line)
            require(isinstance(msg,dict))
            if 'note' in msg:
                if msg['note']=='ready':
                    value=msg.get('prefix','')
                    self.prefix=value if re.fullmatch(r'/[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}-[0-9a-f]{32}',value) else ''
                    self.ready.set()
                else:print('Docs:',msg['note'],msg.get('status',''),msg.get('stage',''),flush=True)
            elif 'event' in msg:background(self.event,msg)
            else:
                obj=self.pending.get(msg['i'])
                if obj:obj[1].update(msg);obj[0].set()
    def call(self,op,**kw):
        i=secrets.token_hex(12);e=threading.Event();v={};self.pending[i]=(e,v)
        try:
            require(not getattr(self,'pipe_closed',False))
            return self._call_wait(i,op,kw,e,v)
        finally:self.pending.pop(i,None)
    def _call_wait(self,i,op,kw,e,v):
            started=time.monotonic()
            self.emit(dict(i=i,op=op,**kw))
            try:require(e.wait(42) and v.get('ok') is True);return v
            finally:
                ab.add('call_'+op+'_us',int((time.monotonic()-started)*1e6));ab.add('call_'+op+'_n',1)
    def base(self,op,cap,**kw):
        started=time.monotonic()
        try:return self._base(op,cap,**kw)
        finally:
            ab.add('base_'+op+'_us',int((time.monotonic()-started)*1e6));ab.add('base_'+op+'_n',1)
    def _base(self,op,cap,**kw):
        port=int((self.state/'data/docs.port').read_text().strip());require(1024<=port<=65535)
        with socket.create_connection(('127.0.0.1',port),timeout=10) as s:
            s.sendall(office.frame(json.dumps(dict(key=self.key,op=op,cap=cap,**kw),separators=(',',':')).encode()))
            with s.makefile('rb') as f:
                n=struct.unpack('>I',f.read(4))[0];require(n<=2000000);obj=json.loads(f.read(n))
        if obj.get('error')=='conflict':raise HeadConflict()
        if obj.get('error') in ('forbidden','not_found','unauthorized'):raise PermissionError()
        require(obj.get('ok') is True);return obj
    def publish(self,cap,v,data):
        try:reply=self.base('save',cap,data=data,expected=v)
        except (OSError,EOFError,struct.error,json.JSONDecodeError):
            reply=self.base('open',cap);require(reply['data']==data)
        require(reply['version']==v+1);return reply['version']
    def digest(self,cap,total):
        require(0<total<=OUTPUT_MAX);h=hashlib.sha256()
        for offset in range(0,total,BLOCK):
            data=dec(self.base('read',cap,offset=offset)['data'])
            require(len(data)==min(total-offset,BLOCK));h.update(data)
        return h.digest()
    def publish_stream(self,cap,v,stream,total,digest):
        require(0<total<=OUTPUT_MAX);stream.seek(0)
        u=self.base('begin',cap,expected=v,total=total)['upload']
        for offset in range(0,total,BLOCK):
            count=min(total-offset,BLOCK);block=stream.read(count);require(len(block)==count)
            reply=self.base('chunk',cap,upload=u,offset=offset,data=enc(block))
            require(reply['offset']==offset+count)
        return self.finish(cap,v,u,total,digest)
    def finish(self,cap,v,u,total,digest,**contributors):
        try:reply=self.base('finish',cap,upload=u,expected=v,total=total,**contributors)
        except HeadConflict as exc:raise FinishConflict() from exc
        except PermissionError:raise
        except (OSError,EOFError,struct.error,json.JSONDecodeError):
            if hasattr(self,'state'):raise
            try:
                reply=self.base('info',cap)
                require(reply['version']==v+1 and reply['size']==total and self.digest(cap,total)==digest)
            except PermissionError as exc:
                # A failed readback cannot establish that the write was rejected.
                raise TimeoutError() from exc
        require(reply['version']==v+1);return reply['version']
    @staticmethod
    def inventory(state):
        import private_pg as pg
        directory=state/'pending-docs'
        if not directory.exists():return []
        pg.private(directory)
        # Only the managed installation owner calls inventory during startup.
        probe=object.__new__(Bridge);probe.state=state
        for path in directory.glob('*.partial'):
            if not re.fullmatch('[a-f0-9]{32}',path.stem):continue
            try:
                meta,raw=probe.restart_record(path)
                validate_package(meta['ext'],raw)
                dest=path.with_suffix('.pending')
                if not dest.exists():os.replace(path,dest);probe.sync_dir(directory)
            except (ValueError,KeyError,pg.Refused):
                # Preserve even torn writes privately for investigation; never publish them.
                if path.is_file() and not path.is_symlink() and not path.with_suffix('.incomplete').exists():
                    os.replace(path,path.with_suffix('.incomplete'));probe.sync_dir(directory)
        files=list(directory.glob('*.pending'))
        if files:print('Docs: unresolved private exports; operator review required:',len(files),flush=True)
        return files
    def isolate(self,key,doc):
        # Remember only callback binding, not revoked credentials. No RPC from this state.
        if not hasattr(self,'state') or not doc.get('writer'):return
        q=self.__dict__.setdefault('quarantine',{})
        if key in q:return
        now=time.monotonic()
        for old in list(q):
            if q[old]['until']<=now:q.pop(old)
        require(len(q)<128)
        q[key]=dict(original_name=doc.get('original_name'),file=doc['file'],ext=doc['ext'],v=doc['v'],users=tuple(doc['users']),until=now+IDLE+120)
    def retain_only(self,doc,msg):
        require(doc['until']>time.monotonic() and len(msg['users'])==1 and str(msg['users'][0]) in doc['users'])
        total,offset=msg['total'],msg['offset']
        require(msg['status'] in (2,6) and doc['ext']!='pdf' and 0<=offset<total<=OUTPUT_MAX)
        tag=(msg['doc'],msg['tx'],msg['position'],msg['users'][0],total,msg['status'])
        if not offset:self.retained=(tag,io.BytesIO(),doc,doc['v'],tuple(doc['users']))
        elif not getattr(self,'retained',None) and getattr(self,'transfer',None):
            previous,prefix,_,_=self.transfer
            key,cap,version,pos,tx,length,status=previous
            require(self.transfer_ident==msg['users'][0] and version==doc['v'])
            require((key,tx,pos,self.transfer_ident,length,status)==tag and prefix.tell()==offset)
            self.retained=(tag,prefix,doc,version,tuple(doc['users']));self.transfer=None
        require(getattr(self,'retained',None) is not None)
        prior,stream,bound,version,owners=self.retained;require(bound is doc);require(prior==tag and stream.tell()==offset)
        data=dec(msg['data']);require(len(data)==min(BLOCK,total-offset))
        require(set(doc['users'])==set(owners))
        frozen=dict(doc,v=version,users=owners)
        try:self.journal_block(frozen,msg,data)
        finally:
            if frozen.get('storage_full'):doc['storage_full']=True
            if frozen.get('unfinished'):doc['unfinished']=frozen['unfinished']
        stream.write(data)
        if stream.tell()!=total:return
        self.retained=None;stream.seek(0);parts=validate_package(doc['ext'],stream)
        if doc.get('uncertain') and doc.get('escrow') and parts==doc['uncertain'][4]:
            # The first export already owns the durable receipt for these same edits.
            raise PermissionError()
        held=dict(frozen,submitter=str(msg['users'][0]).rsplit('-',1)[0])
        try:self.preserve(held,stream,None)
        except OSError:
            if held.get('storage_full'):doc['storage_full']=True
            raise
        if held.get('escrow'):doc.setdefault('held_paths',set()).add(held['escrow'])
        doc['retained_unpublished']=True
        print('Docs: export retained privately, NOT published',flush=True)
        raise PermissionError()
    def record_key(self):
        import private_pg as pg
        path=self.state/'docs-recovery.key'
        if not path.exists():
            if any((self.state/'pending-docs').glob('*.prefix')) or any(len(p.stem)==64 for p in (self.state/'pending-docs').glob('*.pending')):raise ValueError('recovery key missing')
            tmp=path.with_name('.recovery-'+secrets.token_hex(16))
            try:
                with tmp.open('xb') as f:
                    if os.name=='posix':os.fchmod(f.fileno(),0o600)
                    f.write(secrets.token_bytes(32));f.flush();os.fsync(f.fileno())
                os.replace(tmp,path)
            finally:
                with contextlib.suppress(OSError):tmp.unlink()
        self.sync_dir(self.state)
        key=pg.read(path,32);require(len(key)==32);return key
    @staticmethod
    def sync_dir(directory):
        if os.name=='posix':
            fd=os.open(directory,os.O_RDONLY)
            try:os.fsync(fd)
            finally:os.close(fd)
    @staticmethod
    def request_id(parts):
        fingerprint=hashlib.sha256()
        for name,part in parts:fingerprint.update(name.encode('utf-8')+b'\x00'+part)
        return fingerprint.hexdigest()
    # Prefixes are evidence of an incomplete export, NEVER a Drive upload.
    # Only a complete, freshly authorized replay can retire matching blocks.
    def prefix_scope(self,file,actor):
        return hmac.digest(self.record_key(),json.dumps(['inflight',file,actor]).encode(),'sha256').hex()
    def mark_prefixes(self,doc,actor):
        import private_pg as pg
        directory=self.state/'pending-docs'
        if not directory.exists():return
        pg.private(directory)
        if not any(directory.glob('*.prefix')):return
        scope=self.prefix_scope(doc['file'],actor)
        if any(directory.glob(scope+'-*.prefix')):doc.setdefault('unfinished',set()).add(actor)
    def journal_block(self,doc,msg,chunk):
        if not hasattr(self,'state') or len(chunk)==msg['total']:return
        import private_pg as pg
        actor=str(msg['users'][0]).rsplit('-',1)[0]
        authors=sorted(x.rsplit('-',1)[0] for x in doc['users'])
        require(actor in authors and len(set(authors))==len(authors)<=2)
        if msg['offset']+len(chunk)==msg['total']:
            tag=(msg['doc'],msg['tx'],msg['position'],actor,msg['total'],msg['status'])
            journal=getattr(self,'journal',None)
            require(journal and journal[:2]==(tag,msg['offset']) and journal[4]==authors and journal[5]==doc['v'])
            return
        doc.setdefault('unfinished',set()).add(actor)
        try:
            directory=self.state/'pending-docs'
            if not directory.exists():pg.mkdir(directory)
            pg.private(directory);key=self.record_key()
            offset=msg['offset'];require(offset%BLOCK==0 and len(chunk)==BLOCK)
            tag=(msg['doc'],msg['tx'],msg['position'],actor,msg['total'],msg['status'])
            if offset==0:
                scope=self.prefix_scope(doc['file'],actor)
                self.journal=(tag,0,scope,[],authors,doc['v'])
            bound,next_offset,scope,paths,owners,version=self.journal
            require(bound==tag and offset==next_offset and owners==authors and version==doc['v'])
            meta=['prefix-v1',doc['file'],version,doc['ext'],authors,actor,msg['total'],offset,
                  paths[-1].stem if paths else '',hashlib.sha256(chunk).hexdigest()]
            body=json.dumps(meta,separators=(',',':')).encode();require(len(body)<4096)
            name=scope+'-'+hmac.digest(key,body,'sha256').hex()
            path=directory/(name+'.prefix');record=body+b'\n'+chunk
            if path.exists():require(pg.read(path,len(record))==record)
            else:
                if sum(p.lstat().st_size for p in directory.iterdir())+len(record)>ESCROW_LIMIT or shutil.disk_usage(directory).free<len(record)+RESERVE:
                    raise OSError(errno.ENOSPC,'prefix capacity')
                tmp=directory/(secrets.token_hex(16)+'.prefix-tmp')
                try:
                    with tmp.open('xb') as f:
                        if os.name=='posix':os.fchmod(f.fileno(),0o600)
                        f.write(record);f.flush();os.fsync(f.fileno())
                    os.replace(tmp,path)
                finally:
                    with contextlib.suppress(OSError):tmp.unlink()
            self.sync_dir(directory);paths.append(path)
            self.journal=(tag,offset+len(chunk),scope,paths,authors,version)
        except OSError as exc:
            if exc.errno in (errno.ENOSPC,getattr(errno,'EDQUOT',-1)):doc['storage_full']=True
            raise
    def prune_chain(self,doc,scope,actor,paths):
        # A different incomplete result can share any number of ancestors.
        # Preserve its chain; corrupt records prevent cleanup, not publication.
        import private_pg as pg
        directory=self.state/'pending-docs';pg.private(directory)
        candidates=set(paths);parents=set();key=self.record_key()
        for p in directory.glob(scope+'-*.prefix'):
            if p in candidates:continue
            pg.plain(p);require(p.is_file() and p.stat().st_nlink==1)
            with p.open('rb') as f:header=f.readline(4096)
            require(header.endswith(b'\n'))
            expected=scope+'-'+hmac.digest(key,header[:-1],'sha256').hex()
            require(hmac.compare_digest(p.stem,expected))
            info=json.loads(header);require(isinstance(info,list) and len(info)==10 and info[0]=='prefix-v1')
            parents.add(info[8])
        for path in reversed(paths):
            if path.stem in parents:break
            path.unlink(missing_ok=True)
        self.sync_dir(directory)
        if not any(directory.glob(scope+'-*.prefix')):doc.get('unfinished',set()).discard(actor)
    def prune_export(self,doc,meta,payload,strict=False):
        # Once the complete signed record is durable it supersedes its own
        # blocks. Recompute names from authenticated bytes, never from filenames.
        if len(payload)<=BLOCK:return
        try:
            import private_pg as pg
            directory=self.state/'pending-docs';pg.private(directory)
            actor=meta['submitter'];scope=self.prefix_scope(meta['file'],actor)
            if not any(directory.glob(scope+'-*.prefix')):return
            key=self.record_key();paths=[]
            for offset in range(0,len(payload)-BLOCK,BLOCK):
                chunk=payload[offset:offset+BLOCK]
                info=['prefix-v1',meta['file'],meta['version'],meta['ext'],meta['authors'],actor,len(payload),offset,
                      paths[-1].stem if paths else '',hashlib.sha256(chunk).hexdigest()]
                body=json.dumps(info,separators=(',',':')).encode()
                path=directory/(scope+'-'+hmac.digest(key,body,'sha256').hex()+'.prefix')
                if path.exists():require(pg.read(path,BLOCK+4096)==body+b'\n'+chunk)
                paths.append(path)
            self.prune_chain(doc,scope,actor,paths)
        except Exception:
            if strict:raise
            print('Docs: incomplete record needs review',flush=True)
    def retire_prefixes(self,doc,msg):
        if not hasattr(self,'state') or not msg['offset']:return
        actor=str(msg['users'][0]).rsplit('-',1)[0]
        tag=(msg['doc'],msg['tx'],msg['position'],actor,msg['total'],msg['status'])
        journal=getattr(self,'journal',None)
        if not journal or journal[:2]!=(tag,msg['offset']):return
        _,_,scope,paths,_,_=journal
        try:self.prune_chain(doc,scope,actor,paths)
        except Exception:print('Docs: prefix cleanup pending',flush=True)
        self.journal=None
    def preserve(self,d,stream,upload):
        if not hasattr(self,'state'):return
        try:self.write_pending(d,stream,upload)
        except OSError as exc:
            if exc.errno in (errno.ENOSPC,getattr(errno,'EDQUOT',-1)):
                d['storage_full']=True
                print('Docs: private recovery storage full; save NOT acknowledged',flush=True)
            raise
        d.pop('storage_full',None)
    def write_pending(self,d,stream,upload):
        import private_pg as pg
        directory=self.state/'pending-docs'
        if not directory.exists():pg.mkdir(directory);self.sync_dir(self.state)
        pg.private(directory)
        authors=sorted(ident.rsplit('-',1)[0] for ident in d['users'])
        actor=d.get('submitter',authors[0]);require(actor in authors and len(set(authors))==len(authors)<=2)
        payload=stream.getvalue()
        meta=dict(format=1,authors=authors,submitter=actor,file=d['file'],version=d['v'],ext=d['ext'],upload=upload,
                  original_name=d.get('original_name'),digest=hashlib.sha256(payload).hexdigest())
        body=json.dumps(meta,separators=(',',':'),sort_keys=True,ensure_ascii=False).encode()
        signature=hmac.digest(self.record_key(),body,'sha256').hex()
        header=signature.encode()+b' '+body+b'\n';require(len(header)<=4096)
        # Same logical save: upgrade the same private record before any finish.
        # Never replace the only receipt with an unidentified callback.
        logical=[meta[k] for k in ('file','version','ext','authors','submitter')]
        logical.append(self.request_id(validate_package(d['ext'],payload)))
        name=hmac.digest(self.record_key(),json.dumps(logical).encode(),'sha256').hex()
        path=directory/(name+'.pending')
        if path.exists():
            old,prior=self.restart_record(path)
            if old['upload'] and old['upload']!=upload:
                if not upload:raise PermissionError()
                require(d.get('not_sent')==(path,old['upload']))
            if old==meta and payload==prior:
                self.sync_dir(directory);d['escrow']=path;self.prune_export(d,meta,payload);return
        required=len(header)+len(payload)
        if sum(p.lstat().st_size for p in directory.iterdir() if p!=path)+required>ESCROW_LIMIT or shutil.disk_usage(directory).free<required+RESERVE:
            raise OSError(errno.ENOSPC,'recovery capacity')
        tmp=directory/(secrets.token_hex(16)+'.partial')
        try:
            with tmp.open('xb') as f:
                if os.name=='posix':os.fchmod(f.fileno(),0o600)
                f.write(header);f.write(payload);f.flush();os.fsync(f.fileno())
            os.replace(tmp,path)
            if upload:d['not_sent']=(path,upload)
            self.sync_dir(directory);d['escrow']=path
            self.prune_export(d,meta,payload)
        finally:
            with contextlib.suppress(OSError):tmp.unlink()
    def restart_record(self,path):
        import private_pg as pg
        pg.private(path.parent);require(path.parent==self.state/'pending-docs')
        line,sep,raw=pg.read(path,OUTPUT_MAX+4096).partition(b'\n')
        signature,_,body=line.partition(b' ');require(sep and len(line)<4096 and 0<len(raw)<=OUTPUT_MAX)
        require(hmac.compare_digest(signature,hmac.digest(self.record_key(),body,'sha256').hex().encode()))
        meta=json.loads(body);require(meta['format']==1 and meta['digest']==hashlib.sha256(raw).hexdigest())
        return meta,raw
    def restore_pending(self,doc):
        if not doc.get('writer') or doc.get('uncertain') or doc.get('recovering'):return
        grants={ident.rsplit('-',1)[0]:cap for ident,cap in doc['users'].items()}
        for path in list(self.restart_files):
            if path not in doc.get('recoverable',self.restart_files):continue
            if any(not room.get('closed') and (room.get('escrow')==path or path in room.get('held_paths',())) for room in self.docs.values()):continue
            matched=False
            try:
                meta,raw=self.restart_record(path)
                if meta['file']!=doc['file'] or meta['ext']!=doc['ext']:continue
                who=meta['submitter'];authors=meta['authors']
                require(who in authors and len(set(authors))==len(authors) in (1,2))
                if who not in grants:continue
                matched=True
                if not all(x in grants for x in authors):doc['notice']='await_peer';continue
                for actor in authors:
                    v=self.base('check',grants[actor]);require(v['edit'] and v['id']==meta['file'] and str(v['user'])==actor)
                cap=grants[who];others=[grants[x] for x in authors if x!=who];peer={'peer':others[0]} if others else {}
                parts=validate_package(meta['ext'],raw);args=dict(expected=meta['version'],total=len(raw),**peer)
                extra={'original_upload':meta['upload']} if meta['upload'] else {}
                result=self.base('restart_begin',cap,request_id=self.request_id(parts),original_name=meta['original_name'],**extra,**args)
                if result.get('state')=='committed':
                    require(meta['upload'] and result['version']==meta['version']+1)
                    print('Docs: recovered committed receipt',flush=True)
                else:
                    if 'upload' in result:
                        upload=result['upload']
                        for pos in range(0,len(raw),BLOCK):
                            chunk=raw[pos:pos+BLOCK]
                            r=self.base('recovery_chunk',cap,upload=upload,offset=pos,data=enc(chunk),**peer)
                            require(r['offset']==pos+len(chunk))
                        result=self.base('recovery_finish',cap,upload=upload,**args)
                    require(result['version']==1 and result['id']!=doc['file'] and result['name'])
                    doc['notice']='copy';print('Docs: restart copy confirmed',flush=True)
                self.prune_export(doc,meta,raw,strict=True)
                path.unlink();self.restart_files.remove(path);self.sync_dir(path.parent)
            except Exception as exc:
                print('Docs: private export retained',type(exc).__name__,flush=True)
                if matched:doc['restart_blocked']=True
    def clear_pending(self,d):
        d.pop('uncertain',None);d.pop('receipt_upload',None)
        d.pop('pending_digest',None);d.pop('retry_at',None);d.pop('backoff',None)
        path=d.pop('escrow',None)
        if path:
            with contextlib.suppress(OSError):
                path.unlink();self.sync_dir(path.parent)
                if path in d.get('held_paths',()):
                    d['held_paths'].remove(path)
                    if not d['held_paths']:d.pop('retained_unpublished',None)
    def resolve(self,d):
        cap,previous,size,digest,parts,pos,closing=d['uncertain']
        upload=d['receipt_upload']
        proof=self.base('outcome',cap,upload=upload,expected=previous)
        if proof['state']=='staged':
            import private_pg as pg
            raw=pg.read(d['escrow'],OUTPUT_MAX+4096).partition(b'\n')[2]
            require(len(raw)==size and hashlib.sha256(raw).digest()==digest)
            stream=io.BytesIO(raw)
            msg=dict(status=2 if closing else 6,total=size,position=pos)
            try:head=self.base('check',cap)
            except HeadConflict:head=None
            if head is None or head['version']!=previous or d.get('detached') or d.get('recovering'):
                self.save_copy(d,cap,msg,stream,parts,digest)
                self.clear_pending(d);return
            require(head['edit'] and head['id']==d['file'])
            self.check_room(d)
            # Reuse the same single-use upload, never append via a new grant.
            self.finish(cap,previous,upload,size,digest,**contributors(d,cap))
        else:require(proof['state']=='committed' and proof['version']==previous+1)
        d.update(v=previous+1,hash=digest,parts=parts,position=pos,closed=closing)
        self.landed(d,pos)
        self.clear_pending(d)
        if closing:self.release_unused(d['users'].values())
    def reconcile(self,d):
        pending=d.get('uncertain')
        if not pending:return
        cap,previous,size,digest,parts,pos,closing=pending
        if d.get('escrow'):
            self.resolve(d);return
        head=self.base('info',cap)
        if not head['edit']:raise PermissionError()
        require(head['id']==d['file'] and previous==d['v'])
        if head['version']==previous:
            self.clear_pending(d);return
        require(head['version']==previous+1 and head['size']==size)
        require(self.digest(cap,size)==digest)
        d.update(v=previous+1,hash=digest,parts=parts,position=pos,closed=closing)
        self.landed(d,pos)
        if closing:self.release_unused(d['users'].values())
        self.clear_pending(d)

    # Save state of a room. 'first' and 'changed' are the times of its first and last
    # change without a receipt, 'auto' is the single autosave in flight, 'exported'
    # is when the newest accepted export arrived. Only a receipt clears 'first'.
    def changed(self,sid):
        """False if the session ended after its rights were checked: nothing may pass then."""
        with self.mutex:
            row=self.cookies.get(sid);d=self.docs.get(row[0]) if row else None
            if not d or d['closed']:return False
            if not row[3]:return True
            d.pop('farewell',None)
            now=time.monotonic();d['changed']=now;d.setdefault('first',now)
            if 'auto' in d:d.setdefault('later',now)
            return True
    def save_now(self,sid):
        with self.mutex:
            row=self.cookies.get(sid);d=self.docs.get(row[0]) if row and row[3] else None
            # Whoever saves is still here.
            if d and d.get('farewell',('',))[0]==sid:del d['farewell']
            if d and not d['closed'] and 'first' in d:d['urgent']=True
        return self.notice(sid)

    # Reopening after a confirmed close. The engine waits 5 s (savetimeoutdelay) after
    # the last editor left before it exports the document once more, and only then ends
    # it. The page says goodbye when the Drive has confirmed everything. That ends
    # nothing yet: any change or save takes it back. The next start of the document
    # then gets a room of its own, and the late export of the old one is never
    # published: it must hold nothing new, or it is kept privately.
    def farewell(self,sid):
        with self.mutex:
            row=self.cookies.get(sid);d=self.docs.get(row[0]) if row and row[2]>time.monotonic() else None
            if not d or d['closed']:raise PermissionError()
            k=row[0]
            if not row[3] or not self.finished(k,d,sid):return
            asked=d['farewell']=(sid,False)
        # A change and a save take different pipes, so the engine has the last word:
        # it must hold nothing newer. Otherwise it now exports that in the usual way.
        try:state=self.call('forcesave',doc=k,nonce='auto-'+secrets.token_hex(16))['state']
        except Exception:state='unknown'
        with self.mutex:
            # A change or a save in between has already removed the mark.
            if d.get('farewell') is asked:
                if state=='none' and self.finished(k,d,sid):d['farewell']=(sid,True)
                else:del d['farewell']
        print('Docs: goodbye',state,flush=True)
    def vacated(self,k,d):
        sid,confirmed=d.get('farewell',(None,False));return confirmed and self.finished(k,d,sid)
    def finished(self,k,d,sid):
        """True if this session is the only editor and nothing of the room is unsettled."""
        row=self.cookies.get(sid)
        if d['closed'] or not d.get('configured') or not row or row[0]!=k:return False
        if d.get('writer')!=row[1] or list(d['users'].values())!=[row[1]]:return False
        if self.save_state(d) not in ('saved','live') or 'auto' in d or d.get('export_ok') is False:return False
        if d.get('notice','live')!='live' or any(d.get(x) for x in UNSETTLED):return False
        transfer,retained=getattr(self,'transfer',None),getattr(self,'retained',None)
        return not (transfer and transfer[0][0]==k or retained and retained[0][0]==k)
    def settle(self,k,d):
        rooms=self.__dict__.setdefault('settled',{});now=time.monotonic()
        for old in [x for x,room in rooms.items() if room['until']<=now]:del rooms[old]
        if len(rooms)>=128:return False
        rooms[k]=dict(original_name=d.get('original_name'),file=d['file'],ext=d['ext'],v=d['v'],hash=d['hash'],parts=d.get('parts'),
                      users=tuple(d['users']),passed=d.get('passed',{}),until=now+IDLE+120)
        d['closed']=True
        self.cookies={sid:row for sid,row in self.cookies.items() if row[0]!=k}
        self.release_unused(d['users'].values())
        print('Docs: closed room let go',flush=True)
        return True
    def late(self,k,msg):
        """The last words of the engine about a settled room. They never reach the Drive."""
        room=self.settled[k];require(room['until']>time.monotonic())
        if msg['op'] in ('done','unsaved'):
            # No changes, or no result. Everything was confirmed before.
            del self.settled[k];print('Docs: late',msg['op'],flush=True);return
        require(msg['op']=='save' and msg['status'] in (2,6) and len(msg['users'])==1 and msg['users'][0] in room['users'])
        total,offset=msg['total'],msg['offset'];require(0<=offset<total<=OUTPUT_MAX)
        tag=(k,msg['tx'],msg['position'],msg['users'][0],total,msg['status'])
        if not offset:self.last_words=(tag,io.BytesIO())
        bound,stream=getattr(self,'last_words',None) or (None,None);require(bound==tag and stream.tell()==offset)
        data=dec(msg['data']);require(len(data)==min(BLOCK,total-offset));stream.write(data)
        if stream.tell()!=total:return
        self.last_words=None;stream.seek(0);parts=validate_package(room['ext'],stream)
        same=parts==room['parts'] or hashlib.sha256(stream.getvalue()).digest()==room['hash']
        # Exports of the same presentation differ: the engine numbers its shapes at random.
        # Its signed word counts then: nothing changed since the force save accepted here.
        if not same and not (msg['status']==2 and msg.get('unchanged') is True):
            # Not expected. Keep it for a separate copy, like any unconfirmed export.
            self.preserve(dict(room,submitter=msg['users'][0].rsplit('-',1)[0]),stream,None)
            print('Docs: late export differs, retained privately, NOT published',flush=True)
            raise PermissionError()
        if msg['status']==2:del self.settled[k]
        print('Docs: late export holds nothing new',flush=True)
    def autosave(self,now):
        with self.mutex:
            for k,d in self.docs.items():
                auto=d.get('auto')
                if auto and now>=auto['until']:self.unsaved(d,now,2)
                if d['closed'] or not d.get('writer') or 'first' not in d or 'auto' in d or now<d.get('auto_next',0):continue
                # A departure sends its own force save, an unknown commit is resolved first.
                if d.get('uncertain') or 'leaving' in d and d.get('notice')=='handoff':continue
                if not (d.pop('urgent',False) or now-d['changed']>=AUTOSAVE_QUIET or now-d['first']>=AUTOSAVE_LIMIT):continue
                d['auto']=dict(nonce='auto-'+secrets.token_hex(16),through=now-AUTOSAVE_GRACE,until=now+AUTOSAVE_WAIT)
                background(self.request_save,k,d,d['auto'])
    def request_save(self,k,d,auto):
        # The callback may arrive before this reply, so the mutex is free here.
        try:state=self.call('forcesave',doc=k,nonce=auto['nonce'])['state']
        except Exception:state='unknown'
        print('Docs: autosave',state,flush=True)
        if state in ('sent','unknown'):return
        with self.mutex:
            if d.get('auto') is not auto:return
            now=time.monotonic()
            if state=='busy':d.pop('auto');d['auto_next']=now+1;return
            if state=='none' and self.proven(d):self.stored(d,d['changed']);return
            self.unsaved(d,now)
    def proven(self,d):
        # The engine has nothing newer than its last export. That export is in the
        # Drive only if it was accepted, and it covers only the changes before it.
        return d.get('export_ok',True) and ('changed' not in d or d.get('exported',-1)>d['changed'])
    def unsaved(self,d,now,count=1):
        d.pop('auto',None);d.pop('later',None)
        fails=d['auto_fails']=d.get('auto_fails',0)+count
        d['auto_next']=now+AUTOSAVE_RETRY[min(fails,len(AUTOSAVE_RETRY))-1]
    def stored(self,d,through):
        d.pop('auto',None);d.pop('auto_fails',None);d.pop('auto_next',None)
        later=d.pop('later',None);d['stored']=max(d.get('stored',0),through)
        if d.get('changed',0)<=through:d.pop('first',None);d.pop('urgent',None)
        else:d['first']=later or d['changed']
    def landed(self,d,position):
        d['export_ok']=True;d['exported']=position/1e9
    def lost(self,d,msg):
        # An export did not reach the Drive. The engine will not repeat it by itself.
        d['export_ok']=False;auto=d.get('auto')
        if auto and msg.get('auto')==auto['nonce']:self.unsaved(d,time.monotonic())
    def save_state(self,d):
        if 'first' not in d:return 'saved' if 'stored' in d else 'live'
        # One attempt without a receipt can still be a button save on its way.
        return 'pending' if d.get('export_ok') is False or d.get('auto_fails',0)>1 else 'saving'
    def watch_changes(self,stop):
        while not stop.wait(.25):
            try:self.autosave(time.monotonic())
            except Exception as exc:print('Docs: autosave watcher',type(exc).__name__,flush=True)

    def stage(self,d,cap,msg):
        total=msg['total'];offset=msg['offset'];pos=msg['position'];require(fresh(d,pos))
        require(d['ext']!='pdf' and 0<=offset<total<=OUTPUT_MAX)
        chunk=dec(msg['data']);require(len(chunk)==min(BLOCK,total-offset))
        tag=(msg['doc'],cap,d['v'],pos,msg['tx'],total,msg['status'])
        if offset==0:
            try:u=self.base('begin',cap,expected=d['v'],total=total)['upload']
            except (OSError,ValueError,EOFError,struct.error):
                if not hasattr(self,'state'):raise
                return self.retain_only(d,msg)
            self.transfer_ident=msg.get('users',[None])[0];self.retained=None
            self.transfer=(tag,io.BytesIO(),hashlib.sha256(),u)
        require(getattr(self,'transfer',None) is not None)
        prev,stream,h,u=self.transfer;require(prev==tag and stream.tell()==offset)
        try:
            reply=self.base('chunk',cap,upload=u,offset=offset,data=msg['data'])
            require(reply['offset']==offset+len(chunk))
        except (OSError,ValueError,EOFError,struct.error):
            if not hasattr(self,'state'):raise
            return self.retain_only(d,msg)
        self.journal_block(d,msg,chunk)
        stream.write(chunk);h.update(chunk)
        if stream.tell()!=total:return
        self.transfer=None;digest=h.digest();stream.seek(0)
        def abandon():
            self.base('abandon', cap, expected=d['v'], upload=u, total=total)

        try:
            parts = validate_package(d['ext'],stream)
        except ValueError:
            # Never discard on an uncertain finish. Validation precedes finish.
            with contextlib.suppress(Exception):
                abandon()
            raise
        if digest != d['hash'] and parts != d.get('parts'):
            try:self.preserve(d,stream,u)
            except Exception:
                with contextlib.suppress(Exception):abandon()
                raise
            d.pop('not_sent',None)
            d['receipt_upload']=u
            d['uncertain']=(cap,d['v'],total,digest,parts,pos,msg['status']==2)
            try:
                version=self.finish(cap,d['v'],u,total,digest,**contributors(d,cap))
            except FinishConflict:
                self.save_copy(d,cap,msg,stream,parts,digest)
                self.clear_pending(d);return
            except PermissionError:
                d.pop('uncertain',None)
                self.check_room(d)
                raise
            except (OSError,ValueError,EOFError,struct.error):
                if not d.get('escrow'):raise
                self.resolve(d);return
            self.clear_pending(d)
            d.update(v=version,hash=digest);print('Docs: Drive published',d['ext'],version,flush=True)
        else:
            # The current head already contains this export. A cleanup outage
            # must not leave the document open or acknowledge a different edit.
            with contextlib.suppress(Exception):
                abandon()
        # Keep the byte hash of the actual Drive head for reconciliation.
        d['parts'] = parts
        d['position']=pos
        if msg['status']==2:d['closed']=True
    def recover(self,d,cap,msg):
        # Never route a mixed or uncertain export through a surviving grant.
        require(d.get('writer') and cap in d['users'].values() and not d.get('uncertain'))
        total,offset,pos=msg['total'],msg['offset'],msg['position']
        require(d['ext']!='pdf' and fresh(d,pos) and 0<=offset<total<=OUTPUT_MAX)
        chunk=dec(msg['data']);require(len(chunk)==min(BLOCK,total-offset))
        tag=(msg['doc'],cap,d['v'],pos,msg['tx'],total,msg['status'])
        if offset==0:
            self.transfer_ident=msg.get('users',[None])[0];self.retained=None
            self.transfer=(tag,io.BytesIO(),hashlib.sha256(),None)
        require(getattr(self,'transfer',None) is not None)
        prev,stream,h,_=self.transfer;require(prev==tag and stream.tell()==offset)
        self.journal_block(d,msg,chunk)
        stream.write(chunk);h.update(chunk)
        if stream.tell()!=total:return
        self.transfer=None;stream.seek(0);parts=validate_package(d['ext'],stream)
        changed=parts!=d.get('parts') and h.digest()!=d['hash']
        if changed and d.get('pending_digest')!=h.digest():
            self.preserve(d,stream,None)
            d['pending_digest']=h.digest()
        self.save_copy(d,cap,msg,stream,parts,h.digest())
        if changed:self.clear_pending(d)

    def save_copy(self,d,cap,msg,stream,parts,digest):
        total,pos=msg['total'],msg['position']
        if digest!=d['hash'] and parts!=d.get('parts'):
            peer=contributors(d,cap)
            args=dict(expected=d['v'],total=total,**peer)
            # Stable across a re-export that only changed ZIP timestamps.
            request_id=self.request_id(parts)
            d['recovering']=True
            original={'original_upload':d['receipt_upload']} if d.get('receipt_upload') and d.get('uncertain') and parts==d['uncertain'][4] else {}
            result=self.base('recovery_begin',cap,request_id=request_id,**original,**args)
            if 'upload' in result:
                upload=result['upload']
                stream.seek(0)
                for i in range(0,total,BLOCK):
                    block=stream.read(BLOCK)
                    r=self.base('recovery_chunk',cap,upload=upload,offset=i,data=enc(block),**peer)
                    require(r['offset']==i+len(block))
                result=self.base('recovery_finish',cap,upload=upload,**args)
            require(result['version']==1 and result['id']!=d['file'])
            d['copy']=result['id']
            print('Docs: conflict copy saved separately',flush=True)
        d.update(parts=parts,position=pos,closed=msg['status']==2)

    def event(self,msg):
        try:
            with self.mutex:
                k=msg['doc'];op=msg['op'];out={}
                if op=='save':
                    msg=self.succeed(k,msg)
                    # A final export without news needs no version, whether or not someone reopens.
                    if msg['status']==2 and msg.get('unchanged') is True and k in self.docs and self.vacated(k,self.docs[k]):self.settle(k,self.docs[k])
                if k in getattr(self,'settled',{}):
                    self.late(k,msg)
                    self.emit(dict(reply=msg['event'],ok=True));return
                # Once the first block is routed to private storage, the entire
                # verified transaction stays there even if the room is retired.
                if op=='save' and msg['offset'] and getattr(self,'retained',None) and self.retained[0][:2]==(k,msg['tx']):
                    self.retain_only(self.retained[2],msg)
                    self.emit(dict(reply=msg['event'],ok=True));return
                if op=='save' and k in getattr(self,'quarantine',{}):
                    self.retain_only(self.quarantine[k],msg)
                    self.emit(dict(reply=msg['event'],ok=True));return
                d=self.docs[k];require(not d['closed'])
                if op=='save' and d.get('uncertain') and d.get('escrow'):
                    # Consume the entire newer export privately; never replace the earlier receipt.
                    if not msg['offset']:
                        try:self.reconcile(d)
                        except Exception:pass
                    if d.get('uncertain') or d['closed']:
                        self.retain_only(d,msg)
                        self.emit(dict(reply=msg['event'],ok=True));return
                else:self.reconcile(d)
                if op in ('source','read'):
                    self.check_room(d)
                    for cap in list(d['users'].values()):
                        try:v=self.base('info',cap);break
                        except Exception:continue
                    else:raise ValueError()
                    require(v['version']==d['v'] and 0<v['size']<=ENGINE_MAX)
                    if op=='source':ab.once('source');out.update(total=v['size'],version=d['v'])
                    else:
                        require(d['v']==msg['version'] and 0<=msg['offset']<v['size'])
                        out['data']=self.base('read',cap,offset=msg['offset'])['data']
                elif op=='save':
                    cap=d['users'][str(msg['users'][0])]
                    require(d.get('writer') and len(msg['users'])==1)
                    d['submitter']=str(msg['users'][0]).rsplit('-',1)[0]
                    d.pop('launch_deadline', None)
                    try:
                        self.check_room(d)
                        v=self.base('check',cap)
                        if not v['edit']:raise PermissionError()
                        if d.get('recovering') or d.get('detached') or v['version']!=d['v']:raise HeadConflict()
                    except HeadConflict:
                        self.recover(d,cap,msg)
                    except PermissionError:
                        self.isolate(k,d)
                        if k not in getattr(self,'quarantine',{}):raise
                        self.retain_only(self.quarantine[k],msg)
                    except (OSError,ValueError,EOFError,struct.error,KeyError):
                        # No authority to publish on an incomplete or failed check.
                        if not hasattr(self,'state'):raise
                        self.retain_only(d,msg)
                    else:
                        self.stage(d,cap,msg)
                    if d.get('position')==msg['position']:
                        self.landed(d,msg['position'])
                        auto=d.get('auto')
                        if auto and msg.get('auto')==auto['nonce']:self.stored(d,auto['through'])
                        self.retire_prefixes(d,msg)
                elif op=='unsaved':self.lost(d,msg)
                elif op=='handoff_pending':
                    gone,stay=msg['departed'],msg['remaining']
                    require(d.get('leaving',())[:2]==(gone,stay))
                    d['notice']='retry'
                    # Everything was already saved with the rights of both authors.
                    if msg.get('unchanged') is True and self.proven(d) and getattr(self,'transfer',None) is None and not d.get('recovering') and not d.get('detached'):
                        self.check_room(d)
                        if 'first' in d:self.stored(d,d['changed'])
                        self.hand_over(d,gone,stay)
                elif op in ('left','checkpoint'):
                    gone,stay=msg['departed'],msg['remaining']
                    require(gone!=stay and set(d['users'])=={gone,stay})
                    self.check_room(d)
                    old=d['users'][gone]
                    if op=='left':
                        d['leaving']=(gone,stay,d.get('position',-1))
                        d['notice']='handoff'
                        self.cookies={sid:row for sid,row in self.cookies.items() if row[:2]!=(k,old)}
                    else:
                        a,b,before=d['leaving']
                        require((a,b)==(gone,stay) and msg['at']==d['position']>before)
                        require(not d.get('recovering') and not d.get('detached'))
                        self.hand_over(d,gone,stay)
                elif op=='done':d['closed']=True;ab.once('done');ab.log('close')
                else:raise ValueError()
                if d['closed']:
                    self.release_unused(d['users'].values())
            self.emit(dict(reply=msg['event'],ok=True,**out))
        except Exception as exc:
            import traceback
            with self.mutex:
                failed=self.docs.get(msg.get('doc'))
                if failed and msg.get('op')=='save' and not failed['closed']:self.lost(failed,msg)
            print('Docs: refused',msg.get('op'),type(exc).__name__,traceback.extract_tb(exc.__traceback__)[-1].lineno,flush=True);self.emit(dict(reply=msg['event'],ok=False))
    def succeed(self,k,msg):
        # The engine still names a departed author as the last editor. All of their
        # work is in the Drive, so a later export goes with the rights of the one who
        # stayed. Without this the last callback is refused and the room never closes.
        passed=(self.docs.get(k) or getattr(self,'quarantine',{}).get(k) or getattr(self,'settled',{}).get(k) or {}).get('passed',{})
        users=[str(x) for x in msg['users']]
        for _ in passed:users=[passed.get(x,x) for x in users]
        return dict(msg,users=users) if passed else msg
    def hand_over(self,d,gone,stay):
        old=d['users'].pop(gone);del d['leaving']
        d.setdefault('passed',{})[gone]=stay
        d['writer']=d['users'][stay]
        d['notice']='live'
        print('Docs: handoff confirmed',flush=True)
        self.release_unused([old])
    def retire_writer(self,k,d,now):
        writer=d.get('writer')
        if not writer:return False
        active=any(key==k and cap==writer and end>now and writable for key,cap,end,writable in self.cookies.values())
        try:
            if active and self.base('check',writer).get('edit'):return False
        except HeadConflict:
            # Keep the old room for its delayed export; never join it.
            d['detached']=True
            return True
        except PermissionError:pass
        self.isolate(k,d)
        d['closed']=True
        return True
    def socket_change(self, key, delta):
        with self.mutex:
            doc = self.docs.get(key)
            if not doc or doc['closed']:
                return
            if delta > 0:
                doc.pop('launch_deadline', None)
            if doc.get('writer'):
                return
            doc['sockets'] = max(0, doc.get('sockets', 0) + delta)
            if doc['sockets']:
                doc.pop('disconnect', None)
            else:
                doc['disconnect'] = time.monotonic()

    def sweep_views(self, now):
        # ONLYOFFICE does not always send status 4 for a viewer. Allow a
        # reconnect before retiring it. A writer may still be saving on close.
        with self.mutex:
            for doc in self.docs.values():
                if doc['closed']:
                    continue
                if doc.get('uncertain') and doc.get('escrow') and now>=doc.get('retry_at',0):
                    try:self.resolve(doc)
                    except Exception:
                        doc['backoff']=min(120,doc.get('backoff',2)*2)
                        doc['retry_at']=now+doc['backoff']
                        print('Docs: publication unresolved; retained privately',flush=True)
                    continue
                abandoned = 'launch_deadline' in doc and now >= doc['launch_deadline']
                disconnected = (not doc.get('writer') and not doc.get('sockets')
                                and doc.get('disconnect', now) + 60 <= now)
                if abandoned or disconnected:
                    doc['closed'] = True
                    self.release_unused(doc['users'].values())

    def watch_views(self, stop):
        while not stop.wait(5):
            self.sweep_views(time.monotonic())

    def release_unused(self, caps):
        # Called under the registry lock. A replay must not evict an active
        # writer or reader. Base also expires abandoned grants independently.
        live = {c for doc in self.docs.values() if not doc['closed']
                for c in doc['users'].values()}
        for cap in set(caps) - live:
            with contextlib.suppress(Exception):
                self.base('release', cap)

    def check_room(self,d,ask=None):
        # Never publish a mixed export through the rights of a different user.
        ask=ask or (lambda grant:self.base('check',grant))
        if d.get('writer') and len(d['users']) > 1:
            try:
                for grant in d['users'].values():
                    v=ask(grant)
                    if not v['edit']:raise PermissionError()
                    require(v['version']==d['v'] and v['id']==d['file'])
            except HeadConflict:
                raise
            except PermissionError:
                # Retain delayed callbacks without allowing either author to publish.
                for key,room in self.docs.items():
                    if room is d:self.isolate(key,d)
                d['closed']=True
                self.release_unused(d['users'].values())
                raise

    def start(self, cap):
        with self.mutex:
            k, sid = secrets.token_hex(20), secrets.token_hex(24)
            try:
                cfg = self.reserve(cap, k, sid)
                room = cfg['document']['key']
            except Exception:
                self.docs.pop(k, None)
                self.cookies.pop(sid, None)
                self.release_unused([cap])
                raise
        try:
            config = self.call('config', cfg=cfg)['cfg']
            with self.mutex:
                doc = self.docs[room]
                require(not doc['closed'])
                # No browser can have received the config before this point.
                if doc.get('writer') and hasattr(self,'state'):
                    # No live room may race recovery of its own unresolved save.
                    if room==k:
                        self.restart_files=self.inventory(self.state)
                        doc['recoverable']=set(self.restart_files)
                    if getattr(self,'restart_files',None):self.restore_pending(doc)
                    self.mark_prefixes(doc,cfg['editorConfig']['user']['id'].rsplit('-',1)[0])
                # The version this person returns to with a rollback. Autosaves do
                # not move it, and there is no editor without it.
                if self.cookies[sid][3]:self.base('opened',cap)
                if room==k:
                    doc['configured']=True
                    doc['launch_deadline'] = time.monotonic() + 180
            return sid, config
        except Exception:
            with self.mutex:
                if room!=k and room in self.docs:
                    self.docs[room]['users'].pop(cfg['editorConfig']['user']['id'],None)
                self.docs.pop(k, None)
                self.cookies.pop(sid, None)
                self.release_unused([cap])
            # reserve() already checked the capability, so this names no one else.
            if getattr(self,'pipe_closed',False):raise Stopped() from None
            raise

    def reserve(self, cap, k, sid):
        v=self.base('info',cap);require(0<v['size']<=ENGINE_MAX);ext=v['name'].rsplit('.',1)[-1].lower();kind={'docx':'word','xlsx':'cell','pptx':'slide','pdf':'pdf'}[ext]
        now = time.monotonic()
        for prior in self.docs.values():
            if prior['file']==v['id'] and not prior['closed'] and prior['until']>now:
                try:self.reconcile(prior)
                except PermissionError:
                    if prior.get('uncertain'):raise
                    prior['closed']=True
                except ValueError:
                    if v['version']<=prior['v']:raise
                    prior['closed']=True
        previous = self.docs
        self.docs = {key: doc for key, doc in self.docs.items()
                     if not doc['closed'] and (doc['until'] > now or doc.get('uncertain'))
                     and not (not doc.get('writer') and doc['file'] == v['id'] and doc['v'] < v['version'])}
        self.cookies = {sid: row for sid, row in self.cookies.items()
                        if row[2] > now and row[0] in self.docs}
        stale = [c for key, doc in previous.items() if key not in self.docs
                 and not doc['closed'] for c in doc['users'].values() if c != cap]
        if stale:
            self.release_unused(stale)
        require(len(self.cookies) < 64 and len(self.docs) < 64)
        # A viewer reads a committed Drive version, never a writer's
        # in-flight export. Closing a writer must not close a viewer.
        editable = v['edit'] and ext != 'pdf'
        if editable:
            for key, current in self.docs.items():
                if (not current['closed'] and current.get('writer') and
                        current['file'] == v['id'] and current['v'] == v['version']):
                    if current.get('detached'):continue
                    if self.vacated(key,current) and self.settle(key,current):continue
                    if getattr(self,'coedit',False):
                        try:self.check_room(current)
                        except HeadConflict:
                            current['detached']=True
                            continue
                        except PermissionError:
                            require(current['closed'])
                            continue
                        require(current.get('configured') and 'launch_deadline' not in current and current['ext']==ext)
                        own=any(u.rsplit('-',1)[0]==str(v['user']) for u in current['users'])
                        if len(current['users'])>=2 and not own:
                            raise Occupied('Документ уже правят двое. Откройте его снова, когда один из них закончит.')
                        mine='Документ уже открыт у вас для правки. Вернитесь в то окно или закройте его и откройте документ снова.'
                        if len(current['users'])>=2:raise Occupied(mine)
                        grant=next(iter(current['users'].values()))
                        try:peer=self.base('check',grant)
                        except HeadConflict:
                            current['detached']=True
                            continue
                        except PermissionError:
                            self.isolate(key,current)
                            current['closed']=True
                            self.release_unused([grant])
                            continue
                        require(not current.get('recovering'))
                        require(peer['edit'] and peer['version']==v['version'] and peer['id']==v['id'])
                        if own or peer['user']==v['user']:raise Occupied(mine)
                        k=key
                        break
                    require(self.retire_writer(key, current, now))
        if k not in self.docs:self.docs[k] = dict(original_name=v['name'],file=v['id'], v=v['version'], ext=ext, closed=False,
                            users={}, until=now+IDLE, renewed=now,
                            hash=self.digest(cap,v['size']) if editable else None)
        ident=str(v['user'])+'-'+secrets.token_hex(6);self.docs[k]['users'][ident]=cap
        if editable:self.docs[k].setdefault('writer',cap)
        self.cookies[sid]=(k,cap,now+IDLE,editable)
        cfg=dict(documentType=kind,type='desktop',width='100%',height='100%',document=dict(key=k,title=v['name'],fileType=ext,permissions=dict(edit=editable,review=editable,comment=editable,download=False,print=False)),editorConfig=dict(mode='edit' if editable else 'view',lang=v.get('lang') or 'ru',user=dict(id=ident,name=v['label']),customization=dict(forcesave=True,autosave=True,plugins=False)))
        if editable and getattr(self,'coedit',False):cfg['editorConfig']['coEditing']=dict(mode='fast',change=False)
        return cfg
    def notice(self,sid):
        status=self.standing(sid)
        # Checked last: the pipe can close while rights are being checked, and
        # without it nothing typed now reaches the Drive. 'denied' still wins.
        if status=='denied' or not getattr(self,'pipe_closed',False):return status
        with self.mutex:
            # standing() rechecks editors only; confirm any viewer before naming the cause.
            try:self.base('check',self.cookies[sid][1])
            except HeadConflict:pass
            except PermissionError:return 'denied'
            except Exception:return 'pending'
        return 'stopped'
    def standing(self,sid):
        # Never renew a grant just because the wrapper is polling.
        with self.mutex:
            row=self.cookies.get(sid)
            if not row or row[2]<=time.monotonic():return 'denied'
            k,cap,_,edit=row
            doc=self.docs.get(k)
            if not doc or doc['closed']:return 'denied'
            try:
                if edit and not self.base('check',cap)['edit']:return 'denied'
            except HeadConflict:
                if doc.get('storage_full'):return 'full'
                if doc.get('retained_unpublished') or doc.get('escrow'):return 'pending'
                return 'copy' if doc.get('copy') else 'conflict'
            except PermissionError:return 'denied'
            except Exception:return 'pending'
            if doc.get('storage_full'):return 'full'
            if doc.get('restart_blocked'):return 'pending'
            if doc.get('retained_unpublished') or doc.get('uncertain') or doc.get('escrow'):return 'pending'
            if edit and any(c==cap and u.rsplit('-',1)[0] in doc.get('unfinished',()) for u,c in doc['users'].items()):return 'incomplete'
            if doc.get('copy'):return 'copy'
            state=doc.get('notice','live')
            return self.save_state(doc) if edit and state=='live' else state

    def auth(self,sid):
        # The Base is asked without the registry lock: one slow answer must not
        # hold up other documents and their saves. The answers count only while
        # fresh and only for the same room state. The last try keeps the lock.
        for _ in range(CHECK_TRIES):
            with self.mutex:
                k,cap,editable,d=self.admitted(sid);seen=self.room_state(sid,k)
                grants=list(dict.fromkeys([cap,*(d['users'].values() if d.get('writer') and len(d['users'])>1 else ())]))
            answers={};arrived=None
            for grant in grants:
                try:answers[grant]=self.base('check',grant)
                except Exception as exc:answers[grant]=exc
                # The oldest answer decides how fresh the set is.
                if arrived is None:arrived=time.monotonic()
            with self.mutex:
                if time.monotonic()-arrived>CHECK_FRESH or self.docs.get(k) is not d or self.room_state(sid,k)!=seen:continue
                def answer(grant):
                    if isinstance(answers[grant],Exception):raise answers[grant]
                    return answers[grant]
                return self.admit(sid,k,cap,editable,d,answer)
        with self.mutex:return self.admit(sid,*self.admitted(sid),lambda grant:self.base('check',grant))
    def admitted(self,sid):
        k,cap,until,editable=self.cookies[sid];d=self.docs[k]
        require(until>time.monotonic() and not d['closed'])
        self.reconcile(d)
        require(not d['closed'])
        require(not d.get('detached'))
        return k,cap,editable,d
    def room_state(self,sid,k):
        row=self.cookies.get(sid);d=self.docs.get(k)
        if not row or not d:return None
        return (row[0],row[1],row[3],d['v'],dict(d.get('users',{})),d.get('writer'),d['closed'],d.get('detached'),bool(d.get('uncertain')))
    def admit(self,sid,k,cap,editable,d,ask):
        self.check_room(d,ask)
        v=ask(cap);now=time.monotonic()
        require((not editable or v['edit']) and d['file']==v['id'] and v['version']==d['v'])
        if now-d['renewed']>120:
            self.call('renew',doc=k);d['renewed']=now
        self.cookies[sid]=(k,cap,now+IDLE,editable);d['until']=now+IDLE
        return k


# No cookies, client-supplied headers, queries, arbitrary files or editor data
# may enter the public warm-up path. Only these three package scripts qualify.
API_SCRIPT='/web-apps/apps/api/documents/api.js'
WARM_SCRIPTS=frozenset((API_SCRIPT,
                        '/sdkjs/word/sdk-all-min.js','/sdkjs/word/sdk-all.js'))
_STATIC=re.compile(r'/(?:[0-9]+\.[0-9]+\.[0-9]+[-.][A-Za-z0-9_]+/)?(?:web-apps/apps|web-apps/vendor|sdkjs|fonts|dictionaries)/(?:[A-Za-z0-9_.@-]+/)*[A-Za-z0-9_.@-]+\.(?:js|css|woff2?|ttf|svg|png|gif|jpg|webp|wasm)')
_TYPES={'js':('application/javascript','text/javascript','application/x-javascript'),
        'css':('text/css',),'svg':('image/svg+xml',),'png':('image/png',),
        'gif':('image/gif',),'webp':('image/webp',),'jpg':('image/jpeg',),
        'wasm':('application/wasm',),'woff':('font/woff','application/font-woff'),
        'woff2':('font/woff2',),'ttf':('font/ttf','application/x-font-ttf')}

def static_path(path):
    return len(path)<=512 and '..' not in path and '/./' not in path and bool(_STATIC.fullmatch(path))

WARM_FILES=(
    '/sdkjs/word/sdk-all-min.js',
    '/sdkjs/word/sdk-all.js',
    '/sdkjs/common/AllFonts.js',
    '/web-apps/apps/documenteditor/main/app.js',
    '/web-apps/apps/documenteditor/main/code.js',
    '/web-apps/apps/documenteditor/main/resources/css/app.css',
    '/web-apps/vendor/requirejs/require.js',
    '/web-apps/vendor/socketio/socket.io.min.js',
    '/web-apps/vendor/xregexp/xregexp-all-min.js',
    '/sdkjs/common/libfont/engine/fonts.wasm',
    '/sdkjs/common/spell/spell/spell.wasm',
    '/sdkjs/common/Charts/ChartStyles.js',
)

# Static UI resources pinned to the shipped Community image, including fonts
# generated by it at first start. Only these exact versioned paths can be
# served without a document session; every byte is checked against the pin.
BOOT_UI=json.loads(Path(__file__).with_name('ui-static.json').read_bytes())
UI_MAX=16*BLOCK
CACHE_ITEMS=2048
CACHE_BYTES=64*BLOCK
UI_TYPES={'js':{'application/javascript','text/javascript','application/x-javascript'},'css':{'text/css'},
          'json':{'application/json'},'html':{'text/html'},'htm':{'text/html'},'svg':{'image/svg+xml'},
          'png':{'image/png'},'gif':{'image/gif'},'webp':{'image/webp'},'jpg':{'image/jpeg'},'jpeg':{'image/jpeg'},
          'wasm':{'application/wasm'},'template':{'application/octet-stream','text/plain'},
          'txt':{'text/plain'},'ico':{'image/x-icon','image/vnd.microsoft.icon'}}
def ui_mime_ok(path,mime):
    return mime in UI_TYPES.get(path.rsplit('.',1)[-1].lower(),{'application/octet-stream'})

def check_ui(body,encoding,digest,prefix=''):
    if encoding:
        import zlib
        stream=zlib.decompressobj(31)
        try:body=stream.decompress(body,UI_MAX+1)
        except zlib.error:raise ValueError() from None
        require(stream.eof and not stream.unused_data and not stream.unconsumed_tail)
    require(len(body)<=UI_MAX)
    # api.js names the random build prefix of this engine start. Pin the rest.
    if prefix:body=body.replace(b"const ver = '"+prefix.encode()+b"'",b"const ver = '/VERSION'")
    require(hashlib.sha256(body).hexdigest()==digest)

# WebKit can start a new process for a SharedWorker whose page has just closed
# and never end it; that process keeps the login's data store in use. The editor
# falls back to a page-owned Worker when the shared one cannot be loaded.
SPELL_WORKER='/sdkjs/common/spell/spell/spell.js'
def spell_worker(path):return path.partition('?')[0].endswith(SPELL_WORKER)

class Assets:
    # Per running engine, not shared between installations. Store only fixed,
    # unpersonalized responses, after media-type and status checks.
    def __init__(self):
        self.prefix=''
        self.items={};self.lock=threading.Lock();self.used=0;self.hits=0;self.misses=0
    def warm_paths(self):
        return tuple(self.prefix+x for x in WARM_FILES) if self.prefix else ()
    def ui_digest(self,path):
        if path in WARM_SCRIPTS:return BOOT_UI.get(path)
        if self.prefix and path.startswith(self.prefix+'/'):
            return BOOT_UI.get(path[len(self.prefix):])
    def numbered_font(self,path):
        # Only the current engine build, no queries, aliases or ranges.
        return bool(self.prefix and path.startswith(self.prefix+'/fonts/') and
                    re.fullmatch(r'/fonts/[0-9]{3}',path[len(self.prefix):]))
    def versioned(self,path):
        return bool(self.prefix and path.startswith(self.prefix+'/') and
                    path[len(self.prefix):].startswith(('/web-apps/apps/','/web-apps/vendor/','/sdkjs/')) and static_path(path))
    def read(self,bridge,path,gzip):
        font=self.numbered_font(path)
        digest=self.ui_digest(path)
        require(font or digest or static_path(path))
        key=(path,gzip)
        with self.lock:
            if key in self.items:
                self.hits+=1
                self.items[key]=self.items.pop(key)  # Most recently used last.
                return self.items[key]
            self.misses+=1
        hdr={'Accept-Encoding':'gzip'} if gzip else {}
        r=bridge.call('http',path=path,method='GET',data='',headers=hdr)
        h={k.lower():v for k,v in r['headers'].items()}
        mime=h.get('content-type','').split(';')[0].strip().lower()
        require(r['code']==200)
        if not digest:
            allowed_mime=('application/octet-stream',) if font else _TYPES[path.rsplit('.',1)[1]]
            require(mime in allowed_mime)
        require(not any(k in h for k in ('set-cookie','location','content-range')))
        encoding=h.get('content-encoding','')
        require(not encoding or (gzip and encoding=='gzip'))
        content=dec(r['data']);require(0<len(content)<=16*BLOCK)
        extra={'Vary':'Accept-Encoding'}
        if encoding:extra['Content-Encoding']=encoding
        policy={v.strip().lower() for v in h.get('cache-control','').split(',')}
        public=(policy=={'public','max-age=31536000','immutable'} and
                h.get('vary','').strip().lower() in ('','accept-encoding') and 'pragma' not in h)
        if digest:
            # The engine forbids caching api.js only. Serve its pinned bytes
            # uncached; any other private response still needs a session.
            require((public or path==API_SCRIPT) and ui_mime_ok(path,mime))
            check_ui(content,encoding,digest,self.prefix)
        result=(content,mime,extra,public)
        if not public:return result
        with self.lock:
            if key not in self.items:
                self.items[key]=result;self.used+=len(content)
                while len(self.items)>CACHE_ITEMS or self.used>CACHE_BYTES:
                    self.used-=len(self.items.pop(next(iter(self.items)))[0])
        return result

class ABMetrics:
    # Single synthetic user. No path, session or file identifiers.
    def __init__(self):
        self.lock=threading.Lock();self.seq=0;self.begin()
    def begin(self):
        with self.lock:
            self.seq+=1;self.t=time.monotonic();self.row={'seq':self.seq}
    def add(self,key,value):
        with self.lock:self.row[key]=self.row.get(key,0)+value
    def once(self,key):
        with self.lock:self.row.setdefault(key,round(1000*(time.monotonic()-self.t)))
    def since(self):
        return round(1000*(time.monotonic()-getattr(self,'t',time.monotonic())),1)
    def snapshot(self):
        with self.lock:return self.row.copy()
    def log(self,action):print('AB45',action,json.dumps(self.snapshot(),separators=(',',':')),flush=True)

ab=ABMetrics()

class ConcurrentChecks:
    # Batch only requests already waiting for a single session. Never reuse a
    # completed outcome or add requests after the authority check starts.
    def __init__(self):
        self.lock=threading.Lock();self.pending={}
    def check(self,sid,auth):
        with self.lock:
            item=self.pending.get(sid)
            leader=item is None
            if leader:
                item=self.pending[sid]=[threading.Event(),None]
        if leader:
            try:
                time.sleep(.003)
                with self.lock:del self.pending[sid]
                ab.add('groups',1)
                item[1]=auth(sid)
            finally:item[0].set()
        elif not item[0].wait(15):raise PermissionError()
        if item[1] is None:raise PermissionError()
        return item[1]

class Gateway(http.server.BaseHTTPRequestHandler):
    protocol_version='HTTP/1.1'
    disable_nagle_algorithm=True
    def static(self):
        b=self.server.bridge
        require(self.command=='GET' and self.headers.get('Origin',b.origin)==b.origin)
        require(not any(k in self.headers for k in ('Range','Upgrade','Authorization')))
        gzip='gzip' in {x.strip().lower() for x in self.headers.get('Accept-Encoding','').split(',')}
        data,mime,extra,public=self.server.assets.read(b,self.path,gzip)
        assets=self.server.assets
        if self.path in assets.warm_paths():require(public)
        self.reply(200,data,mime,extra,asset=True,cache=public and not spell_worker(self.path) and
                   (self.path in WARM_SCRIPTS or assets.versioned(self.path) or assets.numbered_font(self.path) or assets.ui_digest(self.path) is not None))

    # Buffer HTTP headers; after upgrade the first frame can already be in rfile.
    rbufsize=16384
    def log_message(self,*a):pass
    def reply(self,status,data,mime='text/plain; charset=utf-8',headers=None,*,asset=False,cache=False):
        if getattr(self,'_t0',None) is not None:
            print('T49',json.dumps(dict(k=self.command,p=trace_cls(self.path),s=status,b=len(data),auth=getattr(self,'_auth_ms',None),tot=round(1000*(time.monotonic()-self._t0),1),t=ab.since()),separators=(',',':')),flush=True)
        self.send_response(status);self.send_header('Content-Type',mime);self.send_header('Content-Length',str(len(data)))
        if not asset or self.close_connection:self.send_header('Connection','close')
        self.send_header('Cache-Control','private, max-age=3600' if cache else 'private, no-store');self.send_header('Referrer-Policy','same-origin');self.send_header('X-Content-Type-Options','nosniff')
        for k,v in (headers or {}).items():self.send_header(k,v)
        if asset:
            if self.server.assets.ui_digest(self.path):
                ab.add('ui',1);ab.add('ui_bytes',len(data))
            if self.server.assets.numbered_font(self.path):
                ab.add('font_static',1);ab.add('font_static_bytes',len(data))
            ab.add('asset',1);ab.add('bytes',len(data));ab.add('eligible',int(cache))
            if self.path in self.server.assets.warm_paths():ab.add('heavy',1)
        else:ab.add('dynamic',1);ab.add('other_bytes',len(data))
        self.end_headers();self.wfile.write(data)
    def start(self,data):
        b=self.server.bridge;home='https://'+self.server.host+':'+str(self.server.meta['port'])
        require(self.command=='POST' and self.headers.get('Origin')==home)
        p=url.parse_qs(data.decode(),strict_parsing=True,max_num_fields=1);cap=p['cap'][0];require(re.fullmatch('[a-zA-Z0-9_-]{20,128}',cap))
        ab.log("before");ab.begin()
        sid,cfg=b.start(cap);ab.once("start")
        assets=getattr(self.server,'assets',None)
        if assets:print('PERF32 cache hits',assets.hits,'misses',assets.misses,'bytes',assets.used,flush=True)
        payload=json.dumps(cfg).replace('<','\\u003c');nonce=secrets.token_hex(20)
        page='''<!doctype html><html lang="ru"><meta charset="utf-8"><title>Периметр Облако · ONLYOFFICE</title><style nonce="%s">body{margin:0;display:grid;grid-template-rows:40px 1fr;height:100dvh;font:14px system-ui;background:#f4f6f7}header{background:#123d3b;color:white;display:flex;align-items:center;padding:0 18px;gap:24px}a{color:white}#state{margin-left:auto}main{min-height:0}iframe{border:none;display:block}#closing{position:fixed;inset:40px 0 0;background:#f4f6f7d9;display:grid;place-items:center;font-size:18px}#closing[hidden]{display:none}</style><header><b>◩ Периметр Облако</b><a id="back" href="%s/drive">← Диск</a><span>ONLYOFFICE Docs Community</span><span id="state">Открываем…</span></header><main><div id="live"></div></main><div id="closing" tabindex="-1" hidden>Сохраняем документ…</div><script src="/web-apps/apps/api/documents/api.js"></script><script nonce="%s">const config=%s,handover=%d;const statusEl=document.querySelector('#state');
// 'modified': the editor holds changes that the engine has not confirmed. It clears
// this only after the engine's answer, so the gateway has seen the change by then.
let modified=false,since=0,edited=false,server='live',saveError=false;
function api(){const w=document.querySelector('iframe').contentWindow;return w.editor||w.Asc.editor}
function handOver(){try{api().asc_Save(true)}catch(_){}}
// Text in a table cell that is still being edited raises no event, but this knows it.
function open(){try{return !!api().isDocumentModified?.()}catch(_){return false}}
let cell=false;
function show(){if(statusEl.dataset.notice||saveError)return;
if(modified||cell)statusEl.textContent='Идёт редактирование…';
else if(server==='saved')statusEl.textContent='Сохранено на Диске';
else if(server==='saving'||edited)statusEl.textContent='Сохраняем…';
else statusEl.textContent='Документ открыт'}
config.events={onAppReady:()=>{document.body.dataset.app=Math.round(performance.now())},onDocumentReady:()=>{document.body.dataset.doc=Math.round(performance.now());show();document.body.dataset.ready='yes'},onError:e=>{saveError=true;if(!statusEl.dataset.notice)statusEl.textContent='Ошибка редактора: '+e.data.errorCode;document.body.dataset.error=e.data.errorCode},onDocumentStateChange:e=>{const now=!!e.data;if(now&&!modified)since=performance.now();modified=now;if(now)edited=true;else soon();server=server==='saved'?'saving':server;show()}};const editor=new DocsAPI.DocEditor('live',config);
setInterval(()=>{const now=open();if(now!==cell){cell=now;show()}if(modified&&performance.now()-since>=handover){since=performance.now();handOver()}},500);
const warnings={stopped:'Редактор остановился. Последние правки могли не сохраниться. Скопируйте их до закрытия страницы и проверьте Диск.',incomplete:'Передача не завершена. Не закрывайте документ. Повторите сохранение и проверьте версию на Диске.',full:'Нет места для сохранения. Не закрывайте документ. Освободите место и повторите сохранение.',await_peer:'Для восстановления нужен второй автор. Откройте документ вместе.',denied:'Сеанс закрыт. Последние правки могли не сохраниться. Проверьте Диск.',pending:'Диск не подтвердил сохранение. Не закрывайте документ.',conflict:'Файл изменён вне редактора. Проверьте копию на Диске.',copy:'Правки сохранены в отдельной копии на Диске.',handoff:'Соавтор вышел. Проверяем сохранение…',retry:'Сохранение при выходе соавтора не подтверждено. Проверьте версию на Диске.'};
let timer=0,denied=false,changes=0;
async function ask(save){let code='pending';const before=modified||open(),mark=changes;try{const r=await fetch(save?'/session-save':'/session-state',{method:save?'POST':'GET',cache:'no-store',signal:AbortSignal.timeout(8000)});if(r.ok)code=await r.text()}catch(_){}
if(warnings[code]){statusEl.style.color='#ffdf95';statusEl.textContent=warnings[code];statusEl.dataset.notice=code}
else if(statusEl.dataset.notice){delete statusEl.dataset.notice;statusEl.style.color=''}
// An answer to a question asked before the last change says nothing about it.
const current=!before&&!modified&&!open()&&mark===changes;if(current)server=code;denied=code==='denied';show();return current?code:'saving'}
async function checkState(){clearTimeout(timer);const code=await ask(false);clearTimeout(timer);if(!denied)timer=setTimeout(checkState,code==='saving'?1000:5000)}
function soon(){changes++;clearTimeout(timer);timer=setTimeout(checkState,1000)}
timer=setTimeout(checkState,5000);
// True only when the Drive has confirmed everything typed here.
async function saveAll(limit){const end=performance.now()+limit;
while(performance.now()<end&&!denied){if(modified||open()){edited=true;try{api().asc_closeCellEditor?.()}catch(_){}handOver()}else{const code=await ask(true);if(code==='saved'||code==='live'&&!edited)return true}
await new Promise(done=>setTimeout(done,150))}return false}
// For the windows of the desktop clients. They read the result from the data attribute.
let closing=0,bye=null;
window.perimetrClose=async limit=>{const turn=++closing,cover=document.querySelector('#closing');cover.hidden=false;cover.focus();document.body.dataset.close='wait';
const ok=document.body.dataset.ready!=='yes'||await saveAll(limit);
// Lets the document be opened again at once. Without an answer it only takes longer.
if(ok&&turn===closing)await(bye=fetch('/session-close',{method:'POST',signal:AbortSignal.timeout(2000)}).catch(()=>{}));
if(turn===closing)document.body.dataset.close=ok?'saved':'unsaved'};
// A window that stays takes the goodbye back.
window.perimetrStay=()=>{closing++;document.querySelector('#closing').hidden=true;delete document.body.dataset.close;if(bye)bye.then(()=>ask(true));bye=null};
document.querySelector('#back').addEventListener('click',async e=>{if(!edited)return;e.preventDefault();const link=e.currentTarget.href;await perimetrClose(15000);if(document.body.dataset.close==='saved'||confirm('Диск не подтвердил последние правки. Закрыть документ и потерять их?'))location.assign(link);else perimetrStay()});</script></html>'''%(nonce,home,nonce,payload,int(AUTOSAVE_HANDOVER*1000))
        self.reply(200,page.encode(),'text/html; charset=utf-8',{'Set-Cookie':'__Host-PerimetrDocs='+sid+'; Secure; HttpOnly; SameSite=Strict; Path=/','Content-Security-Policy':"default-src 'none'; connect-src 'self'; script-src 'self' 'nonce-"+nonce+"'; style-src 'nonce-"+nonce+"'; frame-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'"})
    def ws(self,b,sid,key):
        require(self.headers.get('Origin')==b.origin and self.command=='GET' and ('/doc/'+key+'/') in self.path)
        lines=['GET '+self.path+' HTTP/1.1','Host: '+b.authority,'Origin: '+b.origin,'X-Forwarded-Proto: https','X-Forwarded-Host: '+b.authority,'Connection: Upgrade','Upgrade: websocket']
        for h in ('Sec-WebSocket-Key','Sec-WebSocket-Version','Sec-WebSocket-Protocol','Sec-WebSocket-Extensions'):
            if h in self.headers:lines.append(h+': '+self.headers[h])
        self.close_connection=True
        ab.once("ws");print('T49',json.dumps(dict(k='WS',p=trace_cls(self.path),auth=getattr(self,'_auth_ms',None),t=ab.since()),separators=(',',':')),flush=True);proc=b.exec(WS);self.connection.settimeout(150)
        done=threading.Event()
        def watch():
            while not done.wait(15):
                try:require(b.auth(sid)==key)
                except Exception:
                    with contextlib.suppress(Exception):self.connection.shutdown(socket.SHUT_RDWR)
                    break
        background(watch)
        def upload():
            try:
                changes=Changes()
                while (data:=self.rfile.read1(65536)):
                    require(b.auth(sid)==key)
                    # Before the engine can answer: a clean editor then proves that the change is known here.
                    if changes.feed(data):require(b.changed(sid))
                    proc.stdin.write(data);proc.stdin.flush()
            except Exception:pass
            finally:
                with contextlib.suppress(Exception):proc.stdin.close()
        b.socket_change(key, 1)
        try:
            proc.stdin.write(('\r\n'.join(lines)+'\r\n\r\n').encode());proc.stdin.flush();background(upload)
            while (data:=proc.stdout.read1(65536)):
                require(b.auth(sid)==key);ab.once("frame");self.connection.sendall(data)
        finally:
            done.set()
            b.socket_change(key, -1)
            with contextlib.suppress(Exception):self.connection.shutdown(socket.SHUT_RDWR)
            proc.terminate();proc.wait(4)
    def do_GET(self):
        self._t0=time.monotonic();self._auth_ms=None
        try:
            b=self.server.bridge;require(self.headers.get_all('Host')==[b.authority] and 'Transfer-Encoding' not in self.headers)
            if hasattr(self,'requestline'):
                require(self.requestline.split()[1]==self.path and self.path.startswith('/') and not self.path.startswith('//'))
                require(len(self.headers.get_all('Origin') or [])<=1)
            require(not getattr(self.headers,'defects',None))
            lengths=self.headers.get_all('Content-Length') or ['0']
            require(len(lengths)==1 and re.fullmatch('[0-9]{1,8}',lengths[0]))
            n=int(lengths[0]);require(n<=2097152 and len(self.path)<8192);data=bytearray()
            while len(data)<n:
                chunk=self.rfile.read(n-len(data));require(chunk);data.extend(chunk)
            if self.path=='/start':return self.start(data)
            assets=getattr(self.server,'assets',None)
            if self.command=='GET' and not n and 'Range' not in self.headers:
                if self.path=='/office-assets' and assets:
                    require(self.headers.get('Origin',b.origin)==b.origin and
                            'Upgrade' not in self.headers and 'Authorization' not in self.headers)
                    return self.reply(200,json.dumps(assets.warm_paths()).encode(),'application/json')
                if spell_worker(self.path):
                    require(self.headers.get('Sec-Fetch-Dest')!='sharedworker')
                # The editor always tries to register its worker. It is never
                # permitted here, so refuse it before static files and sessions.
                require(not self.path.partition('?')[0].endswith('/document_editor_service_worker.js'))
                if assets and assets.ui_digest(self.path):
                    try:return self.static()
                    except ValueError:pass  # Require regular authorization for uncached fallback.

            c=http.cookies.SimpleCookie(self.headers.get('Cookie',''));sid=c['__Host-PerimetrDocs'].value
            if self.path=='/session-state' and self.command=='GET':
                require(self.headers.get('Sec-Fetch-Site')=='same-origin')
                return self.reply(200,b.notice(sid).encode())
            if self.path=='/session-save' and self.command=='POST':
                require(not n and self.headers.get('Sec-Fetch-Site')=='same-origin' and self.headers.get('Origin')==b.origin)
                return self.reply(200,b.save_now(sid).encode())
            if self.path=='/session-close' and self.command=='POST':
                require(not n and self.headers.get('Sec-Fetch-Site')=='same-origin' and self.headers.get('Origin')==b.origin)
                b.farewell(sid);return self.reply(200,b'ok')
            began=time.monotonic()
            groups=getattr(self.server,'groups',None)
            if (groups and self.command=='GET' and not n and 'Range' not in self.headers and
                'Upgrade' not in self.headers and 'Authorization' not in self.headers and
                self.server.assets.versioned(self.path) and self.headers.get('Origin',b.origin)==b.origin):
                k=groups.check(sid,b.auth);ab.add('grouped_requests',1)
            else:k=b.auth(sid)
            self._auth_ms=round(1000*(time.monotonic()-began),1)
            ab.add("auth_us",int((time.monotonic()-began)*1e6));ab.add("checks",1)
            require(allowed(self.path,k) and self.headers.get('Origin',b.origin)==b.origin)
            if self.headers.get('Upgrade','').lower()=='websocket':return self.ws(b,sid,k)
            if self.command=='POST':require('/doc/'+k+'/' in self.path)
            if (self.command=='GET' and not n and 'Range' not in self.headers and
                    'Upgrade' not in self.headers and 'Authorization' not in self.headers and
                    (static_path(self.path) or (assets and assets.numbered_font(self.path)))):
                # Nonstandard content types must still work via the uncached route.
                try:return self.static()
                except ValueError:pass
            # A client may be using the HTTP transport rather than WebSocket.
            if '/doc/'+k+'/' in self.path.partition('?')[0]:
                with b.mutex:
                    doc = b.docs[k]
                    require(not doc['closed'])
                    doc.pop('launch_deadline', None)
                    if not doc.get('writer') and not doc.get('sockets'):
                        doc['disconnect'] = time.monotonic()
                if self.command=='POST' and Changes.MARK in data:require(b.changed(sid))
            hdr={h:self.headers[h] for h in ('Range','Content-Type','Accept','User-Agent','Origin','Accept-Language') if h in self.headers};r=b.call('http',path=self.path,method=self.command,data=enc(data),headers=hdr)
            headers={s.lower():v for s,v in r['headers'].items()};extra={s:v for s,v in headers.items() if s in ('content-range','accept-ranges','content-encoding')}
            if 'location' in headers:
                loc=headers['location'];require(loc.startswith(b.origin+'/') or loc.startswith('/') and not loc.startswith('//'));extra['Location']=loc
            if 'Editor.bin' in self.path:ab.once('bin')
            bucket=next((x for x in ('fonts','web-apps','sdkjs','dictionaries','doc','cache','sdkjs-plugins') if '/'+x+'/' in self.path.partition('?')[0]),'uncategorized')
            size=len(dec(r['data']));ab.add(bucket+'_bytes',size);ab.add(bucket+'_count',1)
            if '?' in self.path:ab.add('query_bytes',size)
            if 'immutable' in headers.get('cache-control',''):ab.add('immutable_bytes',size)
            self.reply(r['code'],dec(r['data']),headers.get('content-type','application/octet-stream'),extra)
        except Exception as e:
            self.close_connection=True
            import traceback
            if self.path=='/start':print('Docs: launch failure',type(e).__name__,[f.lineno for f in traceback.extract_tb(e.__traceback__)],flush=True)
            with contextlib.suppress(Exception):
                stopped=isinstance(e,Stopped)
                self.reply(403,(str(e) if isinstance(e,Occupied) else 'Редактор остановлен. Перезапустите «Периметр Облако» на сервере.' if stopped else 'Сеанс редактора недоступен. Откройте документ заново из Диска.').encode())
    do_POST=do_GET

class Server(http.server.ThreadingHTTPServer):
    request_queue_size=48
    def handle_error(self,*a):pass
    def verify_request(self,request,address):return any(ipaddress.ip_address(address[0]) in c for c in self.clients)
    def finish_request(self,request,address):
        request.settimeout(18)
        with self.tls.wrap_socket(request,server_side=True) as conn:self.RequestHandlerClass(conn,address,self)

@contextlib.contextmanager
def service(run,image,host,clients,state,meta,port=0):
    with office.service(run,image,live=True) as cid,Server((host,port),Gateway) as srv:
        srv.tls=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER);srv.tls.minimum_version=ssl.TLSVersion.TLSv1_2;srv.tls.load_cert_chain(state/'server.crt',state/'server.key')
        srv.groups=ConcurrentChecks();srv.assets=Assets();meta['officePort']=srv.server_port
        srv.clients=[ipaddress.ip_network(c) for c in clients.split(',')];srv.meta=meta;srv.host=host
        b=srv.bridge=Bridge(run,cid,state,'https://'+host+':'+str(srv.server_port))
        try:
            require(b.ready.wait(10));srv.assets.prefix=getattr(b,'prefix','')
            t=background(srv.serve_forever)
            def prepare():
                for path in srv.assets.warm_paths() or sorted(WARM_SCRIPTS):
                    with contextlib.suppress(Exception):srv.assets.read(b,path,True)
            background(prepare)
            stop = threading.Event()
            monitor = background(b.watch_views, stop)
            background(b.watch_changes, stop)
            try:yield dict(CLOUD_DOCS_KEY=b.key,CLOUD_DOCS_ORIGIN=b.origin)
            finally:
                stop.set()
                srv.shutdown()
                t.join(3)
                monitor.join(3)
        finally:
            b.proc.stdin.close()
            if b.proc.poll() is None:b.proc.terminate()
            b.proc.wait(6)