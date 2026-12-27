"""Run as ds inside the isolated, pinned DocumentServer. No file URLs."""
import base64, hashlib, hmac, http.client, json, secrets, sys, time
from pathlib import Path

def b64(raw):return base64.urlsafe_b64encode(raw).rstrip(b'=')

def convert(kind,raw):
    cfg=json.loads(Path('/etc/onlyoffice/documentserver/local.json').read_bytes())['services']['CoAuthoring']
    if cfg['token']['enable']['request']['inbox'] is not True:raise ValueError()
    key=cfg['secret']['inbox']['string'].encode()
    if len(key)<32:raise ValueError()
    params={'operation':'converter','filetype':kind,'outputtype':'png','title':'view.'+kind,
            'key':secrets.token_hex(24),'exp':int(time.time())+50,
            'thumbnail':{'first':False,'aspect':1,'width':1550,'height':2000}}
    if kind=='xlsx':params['spreadsheetLayout']={'fitToWidth':1,'fitToHeight':0,'gridLines':True}
    msg=b64(b'{"alg":"HS256","typ":"JWT"}')+b'.'+b64(json.dumps(params).encode())
    jwt=msg+b'.'+b64(hmac.digest(key,msg,'sha256'))
    boundary=secrets.token_hex(24).encode()
    part=b'--'+boundary+b'\r\nContent-Disposition: form-data; name="'
    data=(part+b'token"\r\n\r\n'+jwt+b'\r\n'+part+b'file"; filename="view.'+kind.encode()+
          b'"\r\nContent-Type: application/octet-stream\r\n\r\n'+raw+b'\r\n--'+boundary+b'--\r\n')
    c=http.client.HTTPConnection('127.0.0.1',80,timeout=37)
    try:
        c.request('POST','/converter/from-file',data,{'Content-Type':'multipart/form-data; boundary='+boundary.decode()})
        res=c.getresponse();out=res.read(24*1024**2+1)
        if res.status!=200 or not out.startswith((b'PK\x03\x04',b'\x89PNG\r\n\x1a\n')) or len(out)>24*1024**2:
            raise ValueError()
        return out
    finally:c.close()


CACHE = Path('/var/lib/onlyoffice/documentserver/App_Data/cache/files')

def isolated(kind, body, cache=CACHE, operation=convert):
    # Dedicated networkless container, one job at a time. Never use a shared cache.
    import os, re, stat
    directory = cache / 'data'
    flags = os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY
    directory.mkdir(exist_ok=True)
    fd = os.open(directory, flags)
    try:
        if os.listdir(fd):
            raise ValueError('unexpected cache state')
        try:
            return operation(kind, body)
        finally:
            for job in os.listdir(fd):
                if not re.fullmatch(r'conv_[A-Za-z0-9_-]{20,100}', job):
                    raise ValueError('unexpected job')
                jobfd = os.open(job, flags, dir_fd=fd)
                try:
                    for entry in os.listdir(jobfd):
                        if not stat.S_ISREG(os.stat(entry, dir_fd=jobfd, follow_symlinks=False).st_mode):
                            raise ValueError('unexpected entry')
                        os.unlink(entry, dir_fd=jobfd)
                finally:
                    os.close(jobfd)
                os.rmdir(job, dir_fd=fd)
            if os.listdir(fd):
                raise ValueError('cache not empty')
    finally:
        os.close(fd)

if __name__=='__main__':
    try:
        t={b'W':'docx',b'X':'xlsx',b'P':'pdf'}[sys.stdin.buffer.read(1)]
        raw=sys.stdin.buffer.read(12*1024**2+1)
        if not 0<len(raw)<=12*1024**2:raise ValueError()
        sys.stdout.buffer.write(isolated(t,raw))
    except Exception as e:
        sys.exit(1)
