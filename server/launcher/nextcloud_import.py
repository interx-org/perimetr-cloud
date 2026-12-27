"""Copy one Nextcloud folder into one Perimetr folder. Nextcloud is only read.

Every file is read back from Perimetr and compared by SHA-256. A repeat copies only
what changed in Nextcloud and never touches what people changed in Perimetr.
"""
import argparse, base64, collections, concurrent.futures, contextlib, csv, fcntl, getpass, hashlib, http.client
import json, os, re, ssl, stat, sys, tempfile, threading, time, unicodedata
from email.utils import parsedate_to_datetime
from pathlib import Path
from typing import NamedTuple
from urllib.parse import quote, unquote, urlsplit
import xml.etree.ElementTree as ET

PAUSE = 1.0
TRIES = 5
BLOCK = 1 << 20
MAX_CHILDREN, MAX_DEPTH, MAX_PATH = 2000, 64, 8192
FORBIDDEN = set('<>:"/\\|?*')
RESERVED = re.compile(r'(?:con|conin\$|conout\$|clock\$|prn|aux|nul|com[0-9]|lpt[0-9]) *(?:\.|\Z)', re.I)
D, OC, NC = '{DAV:}', '{http://owncloud.org/ns}', '{http://nextcloud.org/ns}'
ASK = (b'<?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">'
       b'<d:prop><d:resourcetype/><d:getetag/><d:getcontentlength/><d:getlastmodified/><oc:fileid/><oc:checksums/>'
       b'<oc:permissions/><nc:is-encrypted/></d:prop></d:propfind>')


class Stop(Exception): 'The import cannot go on.'
class Failed(Exception): 'One item could not be copied.'
class Conflict(Exception): 'Perimetr holds something the import must not replace.'
class Lost(Exception): 'The answer did not arrive: the write may or may not have happened.'


class Entry(NamedTuple):
    name: str
    folder: bool
    etag: str
    size: int = 0
    mtime: int = 0
    id: str = ''
    checksum: str = ''
    encrypted: bool = False
    readable: bool = True


# Names. The rules are those of PerimetrDrive.Input.

def _bad(c): return c in FORBIDDEN or unicodedata.category(c) in ('Cc', 'Cf', 'Co', 'Cn', 'Cs', 'Zl', 'Zp')
def _fold(name): return unicodedata.normalize('NFKC', name)
def key(name): return unicodedata.normalize('NFC', ''.join(c.lower() for c in unicodedata.normalize('NFC', name)))


def cut(name, tail=''):
    """Fit the name and a tail before its extension into 255 bytes."""
    stem, ext = os.path.splitext(name)
    if len(ext.encode()) > 32: stem, ext = name, ''
    while len((stem + tail + ext).encode()) > 255: stem = stem[:-1]
    return (stem.rstrip(' .') if not tail else stem) + tail + ext


def fix_name(name):
    name = unicodedata.normalize('NFC', name); out = ''
    for c in name:
        if unicodedata.category(c) == 'Cf': continue
        out += '_' if _bad(c) or any(_bad(x) for x in _fold(c)) else c
    while True:
        before = out; out = out.strip()
        if out and (_fold(out).endswith('.') or _fold(out)[-1].isspace()): out = out[:-1]
        if out and _fold(out)[0].isspace(): out = out[1:]
        if out == before: break
    if RESERVED.match(out) or RESERVED.match(_fold(out)): out = '_' + out
    return cut(out) if len(out.encode()) > 255 else out or '_'


def assign(names, kept, taken):
    """Target names for one folder: earlier choices stay, allowed names win, the rest get a number."""
    result, used = {n: kept[n] for n in names if n in kept}, {key(x) for x in taken}
    for n in sorted((n for n in names if n not in kept), key=lambda n: (fix_name(n) != unicodedata.normalize('NFC', n), n)):
        base = pick = fix_name(n); i = 1
        while key(pick) in used: i += 1; pick = cut(base, f' ({i})')
        used.add(key(pick)); result[n] = pick
    return result


# HTTP

class Http:
    def __init__(self, url, user, password, ca=None):
        u = urlsplit(url)
        if u.scheme not in ('http', 'https') or not u.hostname or u.username or u.query or u.fragment: raise Stop('wrong server address')
        if u.scheme == 'http' and u.hostname not in ('127.0.0.1', '::1', 'localhost'): raise Stop('a password is sent only over https')
        self.host, self.port, self.base = u.hostname, u.port, u.path.rstrip('/')
        try: self.tls = ssl.create_default_context(cafile=ca) if u.scheme == 'https' else None
        except (OSError, ssl.SSLError): raise Stop('cannot read the certificate file') from None
        self.auth = 'Basic ' + base64.b64encode(f'{user}:{password}'.encode()).decode(); self.local = threading.local(); self.open = set()

    def _connection(self):
        c = getattr(self.local, 'c', None)
        if c is None:
            c = self.local.c = http.client.HTTPSConnection(self.host, self.port, timeout=180, context=self.tls) if self.tls \
                else http.client.HTTPConnection(self.host, self.port, timeout=180)
            self.open.add(c)
        return c

    def close(self):
        c, self.local.c = getattr(self.local, 'c', None), None
        if c: c.close(); self.open.discard(c)

    def close_all(self):
        for c in list(self.open): c.close()
        self.open.clear(); self.local = threading.local()

    def once(self, method, path, headers={}, body=None, sink=None):
        """One attempt. Lost means that the outcome is unknown."""
        try:
            c = self._connection()
            c.request(method, self.base + path, body=body, headers={'Authorization': self.auth, 'Accept-Encoding': 'identity', **headers})
            r = c.getresponse(); size = 0; parts = []; good = r.status == 200 and sink is not None
            while data := r.read(BLOCK):
                size += len(data)
                if good: sink(data)
                elif size <= 64 << 20: parts.append(data)
                else: raise Lost('the answer is too large')
            length = r.getheader('Content-Length')
            if method != 'HEAD' and length is not None and int(length) != size: raise Lost('the answer was cut short')
            if r.will_close: self.close()
        except ssl.SSLCertVerificationError: self.close(); raise Stop(f'the certificate of {self.host} is not trusted') from None
        except (OSError, http.client.HTTPException) as e: self.close(); raise Lost(type(e).__name__) from None
        except BaseException: self.close(); raise
        if r.status == 401: raise Stop(f'{self.host} refused the name or password')
        if r.status == 507: raise Stop(f'{self.host} has no free space')
        if 300 <= r.status < 400: raise Stop(f'{self.host} redirects to another address; give the final one')
        if r.status in (423, 429) or r.status >= 500:
            wait = r.getheader('Retry-After') or ''; e = Lost(f'answer {r.status}'); e.wait = min(int(wait), 60) if wait.isdigit() else 0; raise e
        return r.status, r.headers, b''.join(parts)

    def read(self, method, path, headers={}, body=None, start=None):
        """Reading is safe to repeat. `start` gives a fresh sink for every attempt."""
        for i in range(TRIES):
            try: return self.once(method, path, headers, body, start() if start else None)
            except Lost as e:
                if i == TRIES - 1: raise Failed(f'{self.host}: {e}') from None
                pause(i, e)


def pause(i, e): time.sleep(max(PAUSE * 2 ** i, getattr(e, 'wait', 0) if PAUSE else 0))
def encode(path): return '/'.join(quote(x, safe='') for x in path.split('/'))
def join(*parts): return '/'.join(p for p in parts if p)


def rows(data, own):
    """(name, properties) of a multistatus answer; the folder itself has the name None."""
    try:
        if b'<!' in data: raise ValueError
        doc = ET.fromstring(data)
    except (ET.ParseError, ValueError): raise Failed('the list of files is not readable') from None
    if doc.tag != D + 'multistatus': raise Failed('the list of files is not readable')
    for r in doc.iter(D + 'response'):
        path = unquote(r.findtext(D + 'href', '')).rstrip('/'); props = {}
        for s in r.iter(D + 'propstat'):
            if ' 200 ' in s.findtext(D + 'status', '') + ' ':
                for p in s.iterfind(f'{D}prop/*'): props[p.tag] = p
        yield (None if path == unquote(own).rstrip('/') else path.rpartition('/')[2]), props


class Digest:
    """Hashes what passes through and optionally keeps it in a file."""
    def __init__(self, file=None, extra=()):
        self.sha, self.size, self.file = hashlib.sha256(), 0, file; self.extra = {n: hashlib.new(n) for n in extra}
        if file: file.seek(0); file.truncate()
    def __call__(self, data):
        self.sha.update(data); self.size += len(data)
        for h in self.extra.values(): h.update(data)
        if self.file: self.file.write(data)


class Source:
    def __init__(self, url, user, password, folder, ca=None):
        self.http, self.user, self.folder = Http(url, user, password, ca), user, folder.strip('/')
        self.files = '/remote.php/dav/files/' + quote(user, safe=''); self.old = f'/remote.php/dav/versions/{quote(user, safe="")}/versions/'

    def _list(self, url):
        status, _, data = self.http.read('PROPFIND', url, {'Depth': '1', 'Content-Type': 'application/xml'}, ASK)
        if status == 404: return None
        if status != 207: raise Failed(f'Nextcloud answered {status}')
        out = []
        for name, p in rows(data, self.http.base + url):
            if name is None: continue
            text = lambda tag, p=p: (p[tag].text or '') if tag in p else ''
            kind = p.get(D + 'resourcetype'); folder = kind is not None and kind.find(D + 'collection') is not None
            when = text(D + 'getlastmodified'); perms = text(OC + 'permissions')
            out.append(Entry(name, folder, text(D + 'getetag'), int(text(D + 'getcontentlength') or 0),
                             max(0, int(parsedate_to_datetime(when).timestamp())) if when else 0, text(OC + 'fileid'),
                             p[OC + 'checksums'].findtext(OC + 'checksum', '') if OC + 'checksums' in p else '',
                             text(NC + 'is-encrypted') == '1', 'G' in perms if perms else True))
        return out

    def children(self, path):
        found = self._list(f'{self.files}/{encode(join(self.folder, path))}/')
        if found is None: raise Failed('the folder is not found in Nextcloud')
        return found

    def versions(self, id): return sorted((e for e in self._list(self.old + quote(id, safe='')) or [] if e.name.isdigit()), key=lambda e: int(e.name))

    def _get(self, url, file, sums=()):
        box = []
        def start(): box[:] = [Digest(file, sums)]; return box[0]
        status, _, _ = self.http.read('GET', url, start=start)
        return box[0] if status == 200 else status

    def fetch(self, path, e, file=None):
        known = dict(x.split(':', 1) for x in e.checksum.split() if ':' in x)
        known = {k: v for k, v in ((k.lower().replace('-', '_'), v.lower()) for k, v in known.items()) if k in ('sha1', 'md5', 'sha256', 'sha3_256')}
        got = self._get(f'{self.files}/{encode(join(self.folder, path))}', file, known)
        if isinstance(got, int): raise Failed(f'Nextcloud answered {got}')
        if any(got.extra[k].hexdigest() != v for k, v in known.items()): raise Failed('the content does not match the checksum kept by Nextcloud')
        return got

    def fetch_version(self, id, name, file):
        got = self._get(f'{self.old}{quote(id, safe="")}/{name}', file)
        if got == 404: return None  # Nextcloud thins old versions out by itself.
        if isinstance(got, int): raise Failed(f'Nextcloud answered {got} for an old version')
        return got

    def _ocs(self, path):
        status, _, data = self.http.read('GET', path, {'OCS-APIRequest': 'true', 'Accept': 'application/json'})
        try: return json.loads(data)['ocs']['data'] if status == 200 else None
        except (ValueError, KeyError, TypeError): return None

    def keeps_history(self):
        try: return bool(self._ocs('/ocs/v2.php/cloud/capabilities?format=json')['capabilities']['files']['versioning'])
        except (KeyError, TypeError): return False

    def shares(self): return self._ocs('/ocs/v2.php/apps/files_sharing/api/v1/shares?format=json&reshares=true')


class Target:
    def __init__(self, url, root, password, ca=None): self.http = Http(url, root, password, ca)
    def url(self, path, folder=False): return '/dav/' + encode(path) + ('/' if folder and path else '')

    def list(self, path, depth='1'):
        """{name: (is folder, etag)}; the item itself has the name None. None when it is absent."""
        status, _, data = self.http.read('PROPFIND', self.url(path), {'Depth': depth})
        if status == 404: return None
        if status != 207: raise Failed(f'Perimetr answered {status} for a list')
        return {key(n) if n else None: (p[D + 'resourcetype'].find(D + 'collection') is not None, p[D + 'getetag'].text)
                for n, p in rows(data, self.http.base + self.url(path))}

    def digest(self, path):
        box = []
        def start(): box[:] = [Digest()]; return box[0]
        status, headers, _ = self.http.read('GET', self.url(path), start=start)
        if status != 200: raise Failed(f'Perimetr answered {status} when the copy was read back')
        return box[0].sha.hexdigest(), headers['ETag']

    def mkdir(self, path):
        for i in range(TRIES):
            try:
                status = self.http.once('MKCOL', self.url(path, True), {'If-None-Match': '*'})[0]
                if status != 201: raise Failed(f'Perimetr answered {status} for a new folder')
                return
            except Lost as e:
                pause(i, e); here = self.list(path, '0')
                if here: return
        raise Failed('Perimetr does not answer')

    def put(self, path, file, sha, old, mtime):
        """Write one version on top of exactly `old`, then read it back."""
        for i in range(TRIES):
            size = file.seek(0, 2); file.seek(0)
            headers = {'Content-Length': str(size), 'X-OC-Mtime': str(mtime), **({'If-Match': old} if old else {'If-None-Match': '*'})}
            try: status = self.http.once('PUT', self.url(path), headers, file)[0]
            except Lost as e:
                pause(i, e); here = (self.list(path, '0') or {}).get(None)
                if (here and here[1]) == old: continue
                if not here or here[0] or self.digest(path)[0] != sha: raise Conflict from None
                status = 204
            if status == 412: raise Conflict
            if status not in (201, 204): raise Failed(f'Perimetr answered {status}')
            got, tag = self.digest(path)
            if got != sha: raise Failed('the copy differs from the original')
            return tag
        raise Failed('Perimetr does not answer')


# What is already done

def private(path, mode='w', **kw): return open(path, mode, opener=lambda p, f: os.open(p, f | os.O_NOFOLLOW, 0o600), **kw)


class Journal:
    def __init__(self, folder, about, write):
        self.items, self.lock, self.file = {}, threading.Lock(), None; path = folder / 'journal.jsonl'
        if write:
            self.file = private(path, 'a+', encoding='utf-8')
            try: fcntl.flock(self.file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError: self.close(); raise Stop('this import is already running') from None
        first = None
        if path.exists():
            for line in path.read_text(encoding='utf-8', errors='replace').split('\n'):
                try: item = json.loads(line)
                except ValueError: continue  # A line cut by a power failure.
                if first is None: first = item
                else: self.items[item['path']] = item
        if first is not None and first != about: self.close(); raise Stop('the report folder belongs to another import; choose a new one with --report')
        if write: self.file.write('\n' if first is not None else json.dumps(about, ensure_ascii=False) + '\n'); self.file.flush()

    def close(self):
        if self.file: self.file.close()

    def get(self, path): return self.items.get(path, {})
    def put(self, path, **item):
        item['path'] = path
        with self.lock: self.items[path] = item; self.file.write(json.dumps(item, ensure_ascii=False) + '\n'); self.file.flush()


def table(folder, name, columns, lines):
    with private(folder / (name + '.part'), encoding='utf-8-sig', newline='') as f:
        w = csv.writer(f, delimiter=';'); w.writerow(columns); w.writerows(lines)
    os.replace(folder / (name + '.part'), folder / name)


def rights(shares, folder):
    kinds = {0: 'user', 1: 'group', 3: 'public link', 4: 'email link', 6: 'other server', 7: 'team', 10: 'Talk chat'}; out = []; top = '/' + folder
    for s in shares or []:
        path = '/' + str(s.get('path') or '').strip('/'); kind = int(s.get('share_type', -1)); perms = int(s.get('permissions') or 0)
        inside, above = path != top and (path + '/').startswith(top.rstrip('/') + '/'), path != top and (top + '/').startswith(path.rstrip('/') + '/')
        if path != top and not inside and not above: continue
        need = 3 if s.get('item_type') == 'file' else 15
        access = 'write' if perms & need == need else 'read' if perms & 15 == 1 else 'partial'; note = ''
        if kind not in (0, 1, 7): note = 'not moved: Perimetr gives access to employees only'
        elif inside: note = 'needs a separate root folder: Perimetr gives rights to a whole root folder'
        elif access == 'partial': note = 'choose read or write'
        elif above: note = 'given on a folder above'
        out.append((path, kinds.get(kind, 'other'), 'public link' if kind == 3 else s.get('share_with_displayname') or s.get('share_with') or '', access, note))
    return sorted(out)


class Import:
    def __init__(self, source, target, journal, folder, verify, workers):
        self.src, self.dst, self.log, self.folder, self.verify, self.workers = source, target, journal, folder, verify, workers
        self.tree, self.names, self.problems, self.results, self.unread = {}, {'': ''}, [], {}, set(); self.history = False

    def pool(self): return concurrent.futures.ThreadPoolExecutor(self.workers)

    def scan(self):
        """Read the whole folder tree and choose the names."""
        kept = collections.defaultdict(dict)
        for path, item in self.log.items.items(): kept[path.rpartition('/')[0]][path.rpartition('/')[2]] = item['target']
        def look(path):
            try: return path, self.src.children(path)
            except Failed as e:
                if not path: raise Stop(str(e)) from None
                return path, str(e)
        level = ['']
        with self.pool() as pool:
            while level:
                following = []
                for path, found in pool.map(look, level):
                    if isinstance(found, list) and len(found) > MAX_CHILDREN: found = f'{len(found)} items in one folder, the limit is {MAX_CHILDREN}'
                    if isinstance(found, str): self.problems.append((path, found)); self.unread.add(path); continue
                    here = self.names[path]; old = {n: t.rpartition('/')[2] for n, t in kept[path].items() if t.rpartition('/')[0] == here}
                    chosen = assign([e.name for e in found], old, old.values()); self.tree[path] = []
                    for e in found:
                        full, target = join(path, e.name), join(here, chosen[e.name]); why = None
                        if e.encrypted: why = 'end-to-end encrypted: only its owner can read it'
                        elif not e.readable: why = 'this account may not download it'
                        elif target.count('/') >= MAX_DEPTH or len(encode(target)) > MAX_PATH - 16: why = 'the path is too long'
                        if why: self.problems.append((full, why)); self.unread.add(full); continue
                        self.names[full] = target; self.tree[path].append(e)
                        if e.folder: following.append(full)
                level = following

    def renamed(self): return sorted((s, t) for s, t in self.names.items() if unicodedata.normalize('NFC', s.rpartition('/')[2]) != t.rpartition('/')[2])
    def files(self): return [(join(p, e.name), e) for p, found in self.tree.items() for e in found if not e.folder]

    def run(self):
        self.total = len(self.files()); self.shown = time.monotonic(); jobs = {}; pool = self.pool()
        try:
            state = {'': self.dst.list('')}
            for path in self.tree:  # Parents come before their children.
                here = state.pop(path)
                for e in self.tree[path]:
                    full = join(path, e.name); there = here.get(key(self.names[full].rpartition('/')[2])) if isinstance(here, dict) else None
                    if e.folder: state[full] = self.enter(full, here, there)
                    elif isinstance(here, str): self.results[full] = (self.blocked(full, e, here), '', 0)
                    else: jobs[pool.submit(self.one, full, e, there)] = (full, e)
                self.collect(jobs, 4 * self.workers)
            self.collect(jobs, 0)
        finally: pool.shutdown(cancel_futures=True)
        missing = [p for p, i in self.log.items.items() if p not in self.names and not i.get('folder') and not any((p + '/').startswith(u + '/') for u in self.unread)]
        for p in missing: self.results[p] = ('gone from the source', self.log.get(p).get('sha', ''), 0)

    def collect(self, jobs, leave):
        while len(jobs) > leave:
            for f in concurrent.futures.wait(jobs, return_when=concurrent.futures.FIRST_COMPLETED).done:
                full, e = jobs.pop(f); self.results[full] = f.result()
                if time.monotonic() - self.shown > 10: self.shown = time.monotonic(); print(f'  {len(self.results)} of {self.total} files', flush=True)

    def enter(self, full, parent, there):
        """Contents of the matching folder in Perimetr, or the reason to leave it alone."""
        target = self.names[full]
        if isinstance(parent, str): return parent
        try:
            if there:
                if not there[0]: self.problems.append((full, 'Perimetr has a file with this name')); return 'conflict'
                found = self.dst.list(target)
                if not self.verify and not self.log.get(full): self.log.put(full, target=target, folder=True)
                return found if found is not None else 'deleted here'
            if self.log.get(full): return 'deleted here'
            if self.verify: return 'failed: not copied yet'
            self.dst.mkdir(target); self.log.put(full, target=target, folder=True); return {}
        except Failed as e: self.problems.append((full, str(e))); return f'failed: {e}'

    def blocked(self, full, e, why):
        j = self.log.get(full)
        return ('deleted here' if j.get('dst') and j.get('etag') == e.etag else 'conflict') if why == 'deleted here' else why

    def one(self, full, e, there):
        try: return (self.check if self.verify else self.copy)(full, e, there)
        except Conflict: return 'conflict', '', 0
        except Failed as x: return f'failed: {x}', '', 0

    def check(self, full, e, there):
        j = self.log.get(full)
        if not j.get('sha'): return 'failed: not copied yet', '', 0
        if not there: return 'deleted here', j['sha'], 0
        if there[1] != j['dst']: return 'edited here', j['sha'], 0
        if e.etag != j['etag']: return 'failed: changed in the source, repeat the import', j['sha'], 0
        if self.src.fetch(full, e).sha.hexdigest() != j['sha']: raise Failed('the original differs from what was copied')
        if self.dst.digest(self.names[full])[0] != j['sha']: raise Failed('the copy differs from the original')
        return 'verified', j['sha'], 0

    def copy(self, full, e, there):
        j = self.log.get(full); target = self.names[full]; tag = j.get('dst'); seen = list(j.get('seen', [])); last = j.get('last', '')
        current = bool(j.get('sha')) and j['etag'] == e.etag; written = 0
        if there and there[0]: raise Conflict
        if not there:
            if tag: return ('deleted here' if current else 'conflict'), j.get('sha', ''), 0
        elif there[1] == tag:
            if current: return 'same', j['sha'], 0
        else:
            here, now = self.dst.digest(target)
            if j.get('pending') and j['pending'][0] == here: tag, last = now, here; seen.append(j['pending'][1])  # Stopped right after our own write.
            elif current: return 'edited here', j['sha'], 0
            else:
                sha = self.src.fetch(full, e).sha.hexdigest()
                if sha != here: raise Conflict
                self.log.put(full, target=target, etag=e.etag, sha=sha, last=sha, dst=now, seen=seen + self.known(e)); return 'same', sha, 0
        with tempfile.TemporaryFile(dir=self.folder) as file:
            def write(got, name, when):
                nonlocal tag, last, written
                sha = got.sha.hexdigest()
                if sha != last:
                    self.log.put(full, target=target, dst=tag, seen=seen, last=last, pending=[sha, name])
                    tag = self.dst.put(target, file, sha, tag, when); last = sha; written += 1
                seen.append(name); return sha
            if self.history:
                for v in self.src.versions(e.id):
                    if v.name in seen or v.name == str(e.mtime): continue
                    got = self.src.fetch_version(e.id, v.name, file)
                    if got: write(got, v.name, int(v.name)); self.log.put(full, target=target, dst=tag, seen=seen, last=last)
            sha = write(self.src.fetch(full, e, file), str(e.mtime), e.mtime)
        self.log.put(full, target=target, etag=e.etag, sha=sha, last=last, dst=tag, seen=seen)
        return ('same' if not written else 'updated' if there else 'copied'), sha, written

    def known(self, e): return [v.name for v in self.src.versions(e.id)] + [str(e.mtime)] if self.history else [str(e.mtime)]


def passwords(path):
    if path is None: return getpass.getpass('Nextcloud app password: '), getpass.getpass('Perimetr folder password: ')
    try: mode = os.stat(path).st_mode; lines = Path(path).read_text(encoding='utf-8').splitlines()
    except OSError: raise Stop('cannot read the file with passwords') from None
    if not stat.S_ISREG(mode) or mode & 0o77: raise Stop('the file with passwords must be readable only by you: chmod 600')
    if len(lines) != 2 or not all(lines): raise Stop('the file must hold two lines: the Nextcloud app password and the Perimetr folder password')
    return lines


def main(argv=None):
    p = argparse.ArgumentParser(description='Copy a Nextcloud folder into a Perimetr folder and compare every file.')
    p.add_argument('--from', dest='source', required=True, metavar='URL', help='address of Nextcloud')
    p.add_argument('--user', required=True, help='Nextcloud user')
    p.add_argument('--folder', required=True, help='folder in Nextcloud')
    p.add_argument('--to', required=True, metavar='URL', help='address of Perimetr')
    p.add_argument('--root', required=True, help='name shown in the folder connection details')
    p.add_argument('--ca', help='certificate of Perimetr: state/ca.crt'); p.add_argument('--from-ca', help='certificate of Nextcloud, when it is private')
    p.add_argument('--report', required=True, help='private folder for the journal and the tables')
    p.add_argument('--secrets', help='file with both passwords, one per line; asked for when omitted')
    p.add_argument('--workers', type=int, choices=range(1, 9), default=4)
    g = p.add_mutually_exclusive_group()
    g.add_argument('--check', action='store_true', help='only read and report'); g.add_argument('--verify', action='store_true', help='compare everything again, write nothing')
    a = p.parse_args(argv)
    if not re.fullmatch('[0-9a-f]{32}', a.root): raise Stop('wrong --root: copy the name from the folder connection details')
    theirs, ours = passwords(a.secrets); folder = Path(a.report); folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    if folder.stat().st_mode & 0o77: raise Stop('the report folder must be private: chmod 700')
    src, dst = Source(a.source, a.user, theirs, a.folder, a.from_ca), Target(a.to, a.root, ours, a.ca)
    with contextlib.closing(Session(src.http, dst.http)) as held: return perform(a, src, dst, folder, held)


class Session:
    'Everything that must be closed at the end.'
    def __init__(self, *servers): self.servers, self.journal = servers, None
    def close(self):
        for s in self.servers: s.close_all()
        if self.journal: self.journal.close()


def perform(a, src, dst, folder, held):
    about = dict(source=a.source.rstrip('/'), user=a.user, folder=src.folder, target=a.to.rstrip('/'), root=a.root)
    try:
        if dst.list('', '0') is None: raise Stop('the Perimetr folder is not found')
        held.journal = Journal(folder, about, not (a.check or a.verify))
        job = Import(src, dst, held.journal, folder, a.verify, a.workers)
        job.history = src.keeps_history(); shares = src.shares()
    except Failed as e: raise Stop(str(e)) from None
    print('Reading the list of files…', flush=True); job.scan(); files = job.files()
    print(f'Found: {len(job.tree) - 1} folders, {len(files)} files, {sum(e.size for _, e in files) / 1e6:.1f} MB')
    if not job.history: print('Nextcloud reports no version history: only the current files are copied.')
    if shares is None: print('Nextcloud did not give the list of shares: rights.csv is empty.')
    try:
        if not a.check: job.run()
    except Failed as e: raise Stop(str(e)) from None
    finally:
        table(folder, 'renamed.csv', ('source', 'target'), job.renamed())
        table(folder, 'problems.csv', ('source', 'problem'), sorted(job.problems))
        table(folder, 'rights.csv', ('path', 'kind', 'who', 'access', 'note'), rights(shares, src.folder))
        if not a.check:
            about = dict(files); lines = []
            for path, (status, sha, written) in sorted(job.results.items()):
                e = about.get(path); lines.append((path, job.names.get(path) or job.log.get(path).get('target', ''), e.size if e else '',
                                                  time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(e.mtime)) if e else '', sha, written, status))
            table(folder, 'files.csv', ('source', 'target', 'size', 'modified', 'sha256', 'versions_written', 'status'), lines)
    count = collections.Counter(s.split(':')[0] for s, _, _ in job.results.values())
    for status, n in sorted(count.items()): print(f'  {status}: {n}')
    print(f'Renamed: {len(job.renamed())}. Problems: {len(job.problems)}. Report: {folder}')
    return 3 if job.problems or count['conflict'] or count['failed'] else 0


if __name__ == '__main__':
    try: sys.exit(main())
    except Stop as e: sys.exit(f'Stopped: {e}')
    except KeyboardInterrupt: sys.exit('Stopped. Repeat the same command to go on.')
