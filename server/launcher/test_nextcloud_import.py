import base64, contextlib, csv, hashlib, io, json, tempfile, threading, unittest
from unittest import mock
from email.utils import formatdate, parsedate_to_datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import quote, unquote
from xml.sax.saxutils import escape
import nextcloud_import as imp

sha = lambda b: hashlib.sha256(b).hexdigest()


class Quiet(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *_): pass
    def answer(self, status, body=b'', **headers):
        self.send_response(status)
        for k, v in headers.items(): self.send_header(k.replace('_', '-'), v)
        self.send_header('Content-Length', str(len(body))); self.end_headers()
        if self.command != 'HEAD': self.wfile.write(body)


class Cloud(Quiet):
    """The parts of Nextcloud the import reads. Anything but a read is recorded as a violation."""
    def handle_any(self):
        s = self.server.data; path = unquote(self.path.split('?')[0]); s['calls'].append((self.command, path))
        if self.headers['Authorization'] != 'Basic ' + base64.b64encode(b'ivan:app-pass').decode(): return self.answer(401)
        if path.startswith('/ocs/'):
            data = s['shares'] if path.endswith('/shares') else dict(capabilities=dict(files=dict(versioning=s['versioning'])))
            return self.answer(200, json.dumps(dict(ocs=dict(data=data))).encode())
        for prefix, tree in (('/remote.php/dav/files/ivan/', s['files']), ('/remote.php/dav/versions/ivan/versions/', s['versions'])):
            if path.startswith(prefix): break
        else: return self.answer(404)
        name = path[len(prefix):].rstrip('/')
        if self.command == 'GET':
            if name not in tree or tree[name] is None: return self.answer(404)
            f = tree[name]
            if s['busy']: s['busy'] -= 1; return self.answer(503)
            return self.answer(200, f['body'], ETag=f'"{f["etag"]}"')
        if name and name not in tree: return self.answer(404)
        rows = [(name, tree.get(name))] + sorted((k, v) for k, v in tree.items() if k.startswith(name + '/' if name else '') and k != name and '/' not in k[len(name) + 1 if name else 0:])
        out = ''
        for k, f in rows:
            props = '<d:resourcetype><d:collection/></d:resourcetype><d:getetag>"dir"</d:getetag>' if f is None else \
                f'<d:resourcetype/><d:getetag>"{f["etag"]}"</d:getetag><d:getcontentlength>{len(f["body"])}</d:getcontentlength>' \
                f'<d:getlastmodified>{formatdate(f["mtime"], usegmt=True)}</d:getlastmodified><oc:fileid>{f["id"]}</oc:fileid>' \
                + (f'<oc:checksums><oc:checksum>{f["checksum"]}</oc:checksum></oc:checksums>' if f.get('checksum') else '')
            if f is None and k in s['encrypted']: props += '<nc:is-encrypted>1</nc:is-encrypted>'
            out += f'<d:response><d:href>{escape(quote(prefix + k + ("/" if f is None else "")))}</d:href><d:propstat><d:prop>{props}</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>'
        self.answer(207, f'<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">{out}</d:multistatus>'.encode())
    do_GET = do_PUT = do_DELETE = do_MKCOL = do_PROPFIND = do_POST = do_MOVE = handle_any
    def do_PROPFIND(self):
        self.rfile.read(int(self.headers.get('Content-Length') or 0)); self.handle_any()


class Drive(Quiet):
    """WebDAV of the Perimetr drive: strict names, no overwrite without the exact version."""
    def handle_any(self):
        s = self.server.data; path = unquote(self.path)[len('/dav/'):].rstrip('/'); tree = s['tree']; m = self.command
        body = self.rfile.read(int(self.headers.get('Content-Length') or 0))
        if self.headers['Authorization'] != 'Basic ' + base64.b64encode((ROOT + ':' + SECRET).encode()).decode(): return self.answer(401)
        with s['lock']:
            node = tree.get(path)
            if m == 'PROPFIND':
                if path not in tree: return self.answer(404)
                rows = [path] + [k for k in tree if k and k != path and k.rpartition('/')[0] == path]; out = ''
                for k in rows:
                    n = tree[k]
                    out += f'<D:response><D:href>{quote("/dav/" + k + ("/" if n["body"] is None and k else ""))}</D:href><D:propstat><D:prop><D:resourcetype>{"<D:collection/>" if n["body"] is None else ""}</D:resourcetype>' \
                           f'<D:getcontentlength>{len(n["body"] or b"")}</D:getcontentlength><D:getetag>{tag(n)}</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>'
                return self.answer(207, f'<D:multistatus xmlns:D="DAV:">{out}</D:multistatus>'.encode())
            if m in ('GET', 'HEAD'):
                if node is None: return self.answer(404)
                return self.answer(200, node['body'], ETag=tag(node))
            s['writes'].append((m, path))
            if imp.fix_name(path.rpartition('/')[2]) != path.rpartition('/')[2]: return self.answer(400)
            if path.rpartition('/')[0] not in tree: return self.answer(409)
            if m == 'MKCOL':
                if node: return self.answer(405)
                tree[path] = new(None, s); return self.answer(201)
            if m != 'PUT': return self.answer(405)
            if self.headers['If-Match'] != (tag(node) if node else None) or (not node and self.headers['If-None-Match'] != '*'): return self.answer(412)
            if s['damage']: s['damage'] -= 1; body = body[:-1] + b'?'
            if node: node['body'] = body; node['version'] += 1
            else: node = tree[path] = new(body, s)
            node['log'].append(body); node['mtime'] = self.headers['X-OC-Mtime']
            if s['drop']:
                s['drop'] -= 1; self.close_connection = True; self.connection.close(); return
            self.answer(201 if node['version'] == 1 else 204, ETag=tag(node))
    do_GET = do_HEAD = do_PUT = do_DELETE = do_MKCOL = do_PROPFIND = handle_any


ROOT, SECRET = 'a' * 32, 'S' * 43
def tag(n): return f'"{n["id"]}-{n["version"]}"'
def new(body, s): s['next'] += 1; return dict(body=body, id=f'{s["next"]:032x}', version=0 if body is None else 1, log=[], mtime=None)


class Import(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory(); self.addCleanup(t.cleanup); self.top = Path(t.name)
        self.src = dict(files={'Work': None}, versions={}, shares=[], versioning=True, busy=0, calls=[], encrypted=set())
        self.dst = dict(tree={}, writes=[], next=0, lock=threading.Lock(), damage=0, drop=0); self.dst['tree'][''] = new(None, self.dst)
        self.a, self.b = self.serve(Cloud, self.src), self.serve(Drive, self.dst); self.n = 0
        p = mock.patch.object(imp, 'PAUSE', 0); p.start(); self.addCleanup(p.stop)

    def serve(self, handler, data):
        s = ThreadingHTTPServer(('127.0.0.1', 0), handler); s.daemon_threads = True; s.data = data
        threading.Thread(target=s.serve_forever, daemon=True).start(); self.addCleanup(s.server_close); self.addCleanup(s.shutdown)
        return f'http://127.0.0.1:{s.server_port}'

    def add(self, path, body, mtime=1_500_000_000, **extra):
        self.n += 1
        for i in range(1, len(path.split('/'))): self.src['files'].setdefault('/'.join(path.split('/')[:i]))
        self.src['files'][path] = dict(body=body, mtime=mtime, id=1000 + self.n, etag=f'e{self.n}', **extra)
        return self.src['files'][path]

    def run_import(self, *extra, secret=SECRET):
        out = io.StringIO(); secrets = self.top / 'secrets'; secrets.write_text('app-pass\n' + secret + '\n'); secrets.chmod(0o600)
        with contextlib.redirect_stdout(out):
            code = imp.main(['--from', self.a, '--user', 'ivan', '--folder', 'Work', '--to', self.b, '--root', ROOT,
                             '--report', str(self.top / 'report'), '--secrets', str(secrets), *extra])
        self.text = out.getvalue(); return code

    def body(self, path): return self.dst['tree'][path]['body']
    def rows(self, name='files.csv'):
        with open(self.top / 'report' / name, encoding='utf-8-sig', newline='') as f: return list(csv.DictReader(f, delimiter=';'))
    def status(self, path): return next(r['status'] for r in self.rows() if r['source'] == path)

    def test_folders_files_and_dates_arrive_and_every_file_is_compared(self):
        big = bytes(range(256)) * 9000
        self.add('Work/Договоры/2026/Счёт №1.pdf', b'one'); self.add('Work/big.bin', big); self.add('Work/empty.txt', b''); self.src['files']['Work/Пусто'] = None
        self.assertEqual(self.run_import(), 0, self.text if hasattr(self, 'text') else '')
        self.assertEqual(self.body('Договоры/2026/Счёт №1.pdf'), b'one'); self.assertEqual(self.body('big.bin'), big)
        self.assertEqual(self.body('empty.txt'), b''); self.assertIsNone(self.body('Пусто'))
        self.assertEqual(self.dst['tree']['big.bin']['mtime'], '1500000000')
        row = next(r for r in self.rows() if r['source'] == 'big.bin'); self.assertEqual((row['sha256'], row['status']), (sha(big), 'copied'))
        self.assertEqual({m for m, _ in self.src['calls']}, {'GET', 'PROPFIND'})

    def test_repeat_writes_nothing_and_a_change_adds_one_version(self):
        f = self.add('Work/a.txt', b'one'); self.add('Work/b.txt', b'b'); self.assertEqual(self.run_import(), 0)
        self.dst['writes'].clear(); self.assertEqual(self.run_import(), 0); self.assertEqual(self.dst['writes'], []); self.assertEqual(self.status('a.txt'), 'same')
        f.update(body=b'two', etag='changed', mtime=1_600_000_000); self.assertEqual(self.run_import(), 0)
        self.assertEqual(self.dst['writes'], [('PUT', 'a.txt')]); self.assertEqual(self.dst['tree']['a.txt']['log'], [b'one', b'two'])

    def test_repeat_without_the_journal_recognizes_the_same_content(self):
        self.add('Work/a.txt', b'one'); self.run_import(); (self.top / 'report/journal.jsonl').unlink(); self.dst['writes'].clear()
        self.assertEqual(self.run_import(), 0); self.assertEqual(self.dst['writes'], [])

    def test_work_done_in_perimetr_is_never_overwritten_or_restored(self):
        a, b, _ = self.add('Work/a.txt', b'one'), self.add('Work/b.txt', b'b'), self.add('Work/c.txt', b'c'); self.run_import()
        for name in ('a.txt', 'b.txt'): self.dst['tree'][name].update(body=b'edited here', version=2)
        del self.dst['tree']['c.txt']; a.update(body=b'two', etag='changed'); self.dst['writes'].clear()
        self.assertEqual(self.run_import(), 3); self.assertEqual(self.dst['writes'], [])
        self.assertEqual([self.status(x) for x in ('a.txt', 'b.txt', 'c.txt')], ['conflict', 'edited here', 'deleted here'])

    def test_unrelated_file_with_the_same_name_is_a_conflict(self):
        self.add('Work/a.txt', b'one'); self.dst['tree']['a.txt'] = new(b'other', self.dst)
        self.assertEqual(self.run_import(), 3); self.assertEqual(self.body('a.txt'), b'other'); self.assertEqual(self.status('a.txt'), 'conflict')

    def test_history_goes_first_and_is_not_repeated(self):
        f = self.add('Work/a.txt', b'three', mtime=300); v = self.src['versions']; v[str(f['id'])] = None
        for ts, body in ((200, b'two'), (100, b'one'), (300, b'three')): v[f'{f["id"]}/{ts}'] = dict(body=body, mtime=ts, id=1, etag=str(ts))
        self.assertEqual(self.run_import(), 0); self.assertEqual(self.dst['tree']['a.txt']['log'], [b'one', b'two', b'three'])
        v[f'{f["id"]}/400'] = dict(body=b'four', mtime=400, id=1, etag='400'); f.update(body=b'five', etag='x', mtime=500)
        self.assertEqual(self.run_import(), 0); self.assertEqual(self.dst['tree']['a.txt']['log'], [b'one', b'two', b'three', b'four', b'five'])

    def test_server_without_history_is_said_plainly(self):
        self.src['versioning'] = False; self.add('Work/a.txt', b'one'); self.assertEqual(self.run_import(), 0); self.assertIn('no version history', self.text)

    def test_answer_lost_after_a_write_makes_no_duplicate(self):
        self.add('Work/a.txt', b'one'); self.dst['drop'] = 1
        self.assertEqual(self.run_import(), 0); self.assertEqual(self.dst['tree']['a.txt']['log'], [b'one'])

    def test_damaged_copy_is_reported_not_accepted(self):
        self.add('Work/a.txt', b'one'); self.dst['damage'] = 1
        self.assertEqual(self.run_import(), 3); self.assertIn('failed', self.status('a.txt'))
        self.assertEqual(self.run_import(), 3); self.assertNotIn(self.status('a.txt'), ('same', 'copied'))

    def test_source_checksum_must_match(self):
        self.add('Work/a.txt', b'one', checksum='SHA1:' + '0' * 40); self.add('Work/b.txt', b'b', checksum='SHA1:' + hashlib.sha1(b'b').hexdigest())
        self.assertEqual(self.run_import(), 3); self.assertNotIn('a.txt', self.dst['tree']); self.assertEqual(self.status('b.txt'), 'copied')

    def test_unsupported_names_are_changed_predictably_and_listed(self):
        names = {'a:b.txt': 'a_b.txt', 'A_B.txt': 'A_B.txt', 'con.txt': '_con.txt', 'end. ': 'end', 'x\u200by.txt': 'xy.txt'}
        for n in names: self.add('Work/' + n, n.encode())
        self.add('Work/bad?dir/file.txt', b'in')
        self.assertEqual(self.run_import(), 0); tree = self.dst['tree']
        self.assertEqual(self.body('A_B.txt'), b'A_B.txt'); self.assertEqual(self.body('a_b (2).txt'), b'a:b.txt')
        for n in ('con.txt', 'end. ', 'x\u200by.txt'): self.assertEqual(self.body(names[n]), n.encode())
        self.assertEqual(self.body('bad_dir/file.txt'), b'in')
        self.assertEqual({r['source'] for r in self.rows('renamed.csv')}, {'a:b.txt', 'con.txt', 'end. ', 'x\u200by.txt', 'bad?dir'})
        count = len(tree); self.dst['writes'].clear(); self.add('Work/a_b (2).txt', b'late'); self.assertEqual(self.run_import(), 0)
        self.assertEqual(self.body('a_b (2).txt'), b'a:b.txt'); self.assertEqual(len(tree), count + 1)

    def test_check_changes_nothing_and_names_what_does_not_fit(self):
        for i in range(2001): self.src['files'][f'Work/many/{i}'] = None
        self.src['files']['Work/many'] = None; self.src['files']['Work/secret'] = None; self.src['encrypted'].add('Work/secret'); self.add('Work/secret/x', b'cipher')
        self.assertEqual(self.run_import('--check'), 3); self.assertEqual(self.dst['writes'], [])
        self.assertEqual({r['source'] for r in self.rows('problems.csv')}, {'many', 'secret'})

    def test_rights_are_listed_for_a_person_to_grant(self):
        self.add('Work/sub/a.txt', b'1')
        share = lambda path, kind, who, perms: dict(path=path, share_type=kind, share_with=who, share_with_displayname=who, permissions=perms)
        self.src['shares'] = [share('/Work', 0, 'olga', 1), share('/Work', 1, 'sales', 31), share('/Work/sub', 0, 'petr', 15), share('/Work', 3, None, 1), share('/Workshop', 0, 'alien', 31), share('/Work', 0, 'part', 3)]
        self.run_import(); rows = {r['who']: r for r in self.rows('rights.csv')}
        self.assertEqual(set(rows), {'olga', 'sales', 'petr', 'public link', 'part'})
        self.assertEqual([rows[x]['access'] for x in ('olga', 'sales', 'petr', 'part')], ['read', 'write', 'write', 'partial'])
        self.assertIn('separate', rows['petr']['note']); self.assertIn('not moved', rows['public link']['note'])

    def test_files_gone_from_the_source_stay_and_are_listed(self):
        self.add('Work/a.txt', b'one'); self.run_import(); del self.src['files']['Work/a.txt']
        self.assertEqual(self.run_import(), 0); self.assertEqual(self.body('a.txt'), b'one'); self.assertEqual(self.status('a.txt'), 'gone from the source')

    def test_verify_reads_both_sides_again(self):
        self.add('Work/a.txt', b'one'); self.run_import(); self.dst['tree']['a.txt']['body'] = b'rot'
        self.assertEqual(self.run_import(), 0); self.assertEqual(self.run_import('--verify'), 3); self.assertIn('failed', self.status('a.txt'))

    def test_temporary_refusal_is_repeated_but_a_wrong_password_is_not(self):
        self.add('Work/a.txt', b'one'); self.src['busy'] = 2; self.assertEqual(self.run_import(), 0)
        self.src['calls'].clear()
        with self.assertRaises(imp.Stop): self.run_import(secret='X' * 43)
        self.src['calls'].clear()
        with self.assertRaises(imp.Stop): imp.Source(self.a, 'ivan', 'wrong', 'Work').children('')
        self.assertEqual(len(self.src['calls']), 1)

    def test_passwords_never_leave_over_plain_http_or_into_the_report(self):
        with self.assertRaises(imp.Stop): imp.Http('http://192.168.1.5', 'u', 'p')
        self.add('Work/a.txt', b'one'); self.run_import()
        for f in (self.top / 'report').iterdir():
            self.assertEqual(f.stat().st_mode & 0o77, 0); self.assertNotIn(b'app-pass', f.read_bytes()); self.assertNotIn(SECRET.encode(), f.read_bytes())
        (self.top / 'secrets').chmod(0o644)
        with self.assertRaises(imp.Stop): imp.passwords(self.top / 'secrets')

    def test_report_of_another_import_is_not_reused(self):
        self.add('Work/a.txt', b'one'); self.run_import(); self.src['files']['Other'] = None
        with self.assertRaises(imp.Stop): self.run_import('--folder', 'Other')


if __name__ == '__main__': unittest.main()
