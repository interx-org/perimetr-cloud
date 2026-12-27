"""Synthetic Base wire peer. No listener, name resolution or external requests."""
import base64
import contextlib
import hashlib
import io
import os
from pathlib import Path
import stat
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import quote, unquote
from xml.sax.saxutils import escape

import drive_sync as client

ROOT = 'a' * 32
SECRET = 'Q' * 43
URL = 'http://127.0.0.1:47631/dav/'
LIMIT = 1048576


class Response(io.BytesIO):
    def __init__(self, status, data=b'', tag=None):
        super().__init__(data)
        self.status = status
        self.headers = [('Content-Length', str(len(data)))]
        if tag:
            self.headers.append(('ETag', tag))

    def getheaders(self):
        return self.headers


class Peer:
    """Keys are decoded names relative to the root. None means collection."""
    def __init__(self):
        self.nodes = {'': (ROOT, 0, None)}
        self.calls = []
        self.serial = 0
        self.before = lambda *args: None
        self.after = lambda method, path, result: result

    def add(self, path, body=None):
        self.serial += 1
        self.nodes[path] = (f'{self.serial:032x}', int(body is not None), body)

    def edit(self, path, body):
        node, version, _ = self.nodes[path]
        self.nodes[path] = (node, version + 1, body)

    def tag(self, path):
        node, version, _ = self.nodes[path]
        return f'"{node}-{version}"'

    def xml(self, path):
        rows = []
        for key, (_, _, data) in self.nodes.items():
            name = key.rpartition('/')[2] or 'Root'
            if key != path and (not key or key.rpartition('/')[0] != path):
                continue
            href = '/dav/' + quote(key) + ('/' if key and data is None else '')
            kind = '<D:collection/>' if data is None else ''
            rows.append(f'''<D:response><D:href>{href}</D:href><D:propstat><D:prop>
<D:displayname>{escape(name)}</D:displayname>
<D:resourcetype>{kind}</D:resourcetype>
<D:getcontentlength>{len(data or b'')}</D:getcontentlength>
<D:getcontenttype>{"httpd/unix-directory" if kind else "application/octet-stream"}</D:getcontenttype>
<D:getetag>{self.tag(key)}</D:getetag><D:getlastmodified>Mon, 21 Dec 2026 12:00:00 GMT</D:getlastmodified>
<D:supportedlock/><D:lockdiscovery/></D:prop><D:status>HTTP/1.1 200 OK</D:status>
</D:propstat></D:response>''')
        return ('<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">'
                + ''.join(rows) + '</D:multistatus>').encode()

    def connect(self, host, port, timeout):
        assert (host, port) == ('127.0.0.1', 47631) and 0 < timeout <= 30
        peer = self

        class Connection:
            def set_debuglevel(self, level):
                assert level == 0

            def request(self, method, target, body, headers):
                expected = base64.b64encode(f'{ROOT}:{SECRET}'.encode()).decode()
                assert headers['Authorization'] == 'Basic ' + expected
                assert target.startswith('/dav/') and quote(unquote(target)) == target
                path = unquote(target[5:]).rstrip('/')
                safe = {k: v for k, v in headers.items() if k != 'Authorization'}
                peer.calls.append((method, path, safe))
                result = peer.before(method, path) or peer.handle(method, path, body, safe)
                self.response = peer.after(method, path, result)

            def getresponse(self):
                return self.response

            def close(self):
                pass
        return Connection()

    def handle(self, method, path, body, headers):
        exists = path in self.nodes
        if method == 'PROPFIND':
            assert headers['Depth'] == '1' and not body
            return Response(207, self.xml(path)) if exists else Response(404)
        if method in ('GET', 'MOVE') or 'If-Match' in headers:
            if not exists or headers['If-Match'] != self.tag(path):
                return Response(412)
        else:
            assert headers['If-None-Match'] == '*'
            if exists:
                return Response(412)
        if method == 'GET':
            return Response(200, self.nodes[path][2], self.tag(path))
        if method == 'MOVE':
            target = unquote(headers['Destination'][5:])
            assert headers['Overwrite'] == 'F' and headers['Destination'].startswith('/dav/')
            if target in self.nodes:
                return Response(412)
            self.nodes[target] = self.nodes.pop(path)
            return Response(201)
        if method == 'MKCOL':
            assert not body
            self.add(path)
            return Response(201)
        assert method == 'PUT' and len(body) <= LIMIT
        (self.edit if exists else self.add)(path, body)
        return Response(204 if exists else 201, tag=self.tag(path))

    def writes(self):
        return [(m, p) for m, p, _ in self.calls if m not in ('GET', 'PROPFIND')]


class SyncTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.parent = Path(tmp.name).resolve()
        self.box = self.parent / 'sandbox'
        self.files = self.box / 'files'
        self.peer = Peer()
        mock = patch('http.client.HTTPConnection', self.peer.connect)
        mock.start()
        self.addCleanup(mock.stop)
        self.assertEqual(self.cli('init'), 0)
        self.assertFalse(self.peer.calls)

    def cli(self, command='once', account='alice', root=ROOT, url=URL,
            secret=SECRET, box=None, extra=()):
        args = [command, str(box or self.box), account, root, url, *extra]
        reader, writer = os.pipe()
        with os.fdopen(writer, 'w') as output:
            output.write(secret + '\n')
        log = io.StringIO()
        with os.fdopen(reader) as source, patch('sys.stdin', source), \
                contextlib.redirect_stderr(log), contextlib.redirect_stdout(log):
            code = client.main(args)
        self.assertNotIn(SECRET, log.getvalue())
        self.assertNotIn(base64.b64encode(f'{ROOT}:{SECRET}'.encode()).decode(), log.getvalue())
        self.assertRegex(log.getvalue(), '[А-Яа-я]')
        return code

    def test_round_trip_and_no_replay(self):
        self.peer.add('Å & #')
        self.peer.add('Å & #/Отчёт %.txt', b'v1')
        (self.files / '本').mkdir()
        local = self.files / '本' / 'é'
        local.write_bytes(b'\x00abc')
        self.assertEqual(self.cli(), 0)
        remote = self.files / 'Å & #' / 'Отчёт %.txt'
        self.assertEqual(remote.read_bytes(), b'v1')
        self.assertEqual(self.peer.nodes['本/é'][2], b'\x00abc')
        self.peer.edit('本/é', b'v2')
        remote.write_bytes(b'new')
        self.assertEqual(self.cli(), 0)
        self.assertEqual(local.read_bytes(), b'v2')
        self.assertEqual(self.peer.nodes['Å & #/Отчёт %.txt'][2], b'new')
        self.peer.calls.clear()
        self.assertEqual(self.cli(), 0)
        self.assertFalse(self.peer.writes())

    def test_both_offline_edits(self):
        self.peer.add('note', b'base')
        self.assertEqual(self.cli(), 0)
        (self.files / 'note').write_bytes(b'local')
        self.peer.edit('note', b'other')
        self.assertEqual(self.cli(), 0)
        self.assertCountEqual([p.read_bytes() for p in self.files.iterdir()], [b'local', b'other'])
        self.assertCountEqual([v[2] for k, v in self.peer.nodes.items() if k], [b'local', b'other'])
        self.peer.calls.clear()
        self.assertEqual(self.cli(), 0)
        self.assertFalse(self.peer.writes())
        self.assertEqual(len(list(self.files.iterdir())), 2)

    def test_rename_each_way(self):
        src = self.files / 'a'
        src.write_bytes(b'payload')
        self.assertEqual(self.cli(), 0)
        src.rename(self.files / 'b')
        self.assertEqual(self.cli(), 0)
        self.assertIn(('MOVE', 'a'), self.peer.writes())
        self.peer.nodes['c'] = self.peer.nodes.pop('b')
        self.assertEqual(self.cli(), 0)
        self.assertFalse((self.files / 'b').exists())
        self.assertEqual((self.files / 'c').read_bytes(), b'payload')
        self.assertEqual(self.cli(), 0)

    def test_missing_is_unknown(self):
        self.peer.add('a', b'base')
        self.assertEqual(self.cli(), 0)
        (self.files / 'a').write_bytes(b'mine')
        del self.peer.nodes['a']
        for _ in range(2):
            self.assertNotEqual(self.cli(), 0)
        self.assertFalse(self.peer.writes())
        self.assertEqual((self.files / 'a').read_bytes(), b'mine')

    def test_same_root_wrong_account_or_device(self):
        for kw in [dict(account='bob'), dict(secret='B' * 43), dict(root='b' * 32),
                   dict(url=URL.replace('47631', '47632'))]:
            self.assertNotEqual(self.cli(**kw), 0)
        self.assertFalse(self.peer.calls)

    def test_init_never_adopts(self):
        other = self.parent / 'other'
        other.mkdir()
        (other / 'content').touch()
        self.assertNotEqual(self.cli('init', box=other), 0)
        self.assertEqual([p.name for p in other.iterdir()], ['content'])
        self.assertNotEqual(self.cli('init'), 0)
        self.assertNotEqual(self.cli(box=other), 0)

    def test_revoked_and_offline(self):
        note = self.files / 'note'
        note.write_bytes(b'mine')
        for status in (401, 403, 404, 302, 503):
            self.peer.before = lambda *args: Response(status)
            self.assertNotEqual(self.cli(), 0)
            self.assertEqual(note.read_bytes(), b'mine')
        self.assertFalse(self.peer.writes())
        self.peer.before = lambda *args: None
        self.assertEqual(self.cli(), 0)

    def test_bound(self):
        p = self.files / 'p'
        p.write_bytes(b'x' * (LIMIT + 1))
        self.assertNotEqual(self.cli(), 0)
        self.assertFalse(self.peer.writes())
        p.write_bytes(b'x' * LIMIT)
        self.assertEqual(self.cli(), 0)
        self.assertEqual(len(self.peer.nodes['p'][2]), LIMIT)

    def test_lost_create_and_missing_listing(self):
        note = self.files / 'note'
        note.write_bytes(b'mine')

        def lost(method, path, response):
            if method == 'PUT':
                raise TimeoutError(SECRET)
            return response

        self.peer.after = lost
        self.assertEqual(self.cli(), 5)
        self.peer.after = lambda m, p, result: result
        created = self.peer.nodes.pop('note')
        self.assertNotEqual(self.cli(), 0)
        self.assertEqual(self.peer.writes(), [('PUT', 'note')])
        self.assertEqual(note.read_bytes(), b'mine')
        self.peer.nodes['note'] = created
        self.assertEqual(self.cli(), 0)
        self.assertEqual(self.peer.writes(), [('PUT', 'note')])

    def test_lost_edit_then_retry(self):
        note = self.files / 'note'
        note.write_bytes(b'base')
        self.assertEqual(self.cli(), 0)
        note.write_bytes(b'new')

        def lost(method, path, response):
            if method == 'PUT':
                raise ConnectionResetError(SECRET)
            return response

        self.peer.after = lost
        self.assertEqual(self.cli(), 5)
        self.assertEqual(note.read_bytes(), b'new')
        self.peer.after = lambda m, p, result: result
        self.assertEqual(self.cli(), 0)
        self.assertEqual(self.peer.nodes['note'][1:], (2, b'new'))
        self.assertEqual(len(list(self.files.iterdir())), 1)

    def test_conflict_retry_after_loss(self):
        note = self.files / 'note'
        note.write_bytes(b'mine')
        self.peer.add('note', b'theirs')

        def lost(method, path, response):
            if method == 'PUT':
                raise TimeoutError()
            return response

        self.peer.after = lost
        self.assertEqual(self.cli(), 5)
        self.assertEqual(note.read_bytes(), b'mine')
        self.peer.after = lambda m, p, result: result
        self.assertEqual(self.cli(), 0)
        self.assertEqual(self.cli(), 0)
        self.assertEqual(len(self.peer.writes()), 1)
        self.assertCountEqual([p.read_bytes() for p in self.files.iterdir()], [b'mine', b'theirs'])

    def test_conditional_edit_race(self):
        note = self.files / 'note'
        note.write_bytes(b'base')
        self.assertEqual(self.cli(), 0)
        note.write_bytes(b'local')

        def race(method, path):
            if method == 'PUT':
                self.peer.edit(path, b'newer')

        self.peer.before = race
        self.assertEqual(self.cli(), 4)
        self.assertEqual(note.read_bytes(), b'local')
        self.assertEqual(self.peer.nodes['note'][2], b'newer')
        self.peer.before = lambda *args: None
        self.assertEqual(self.cli(), 0)
        self.assertEqual(len(list(self.files.iterdir())), 2)

    def test_destination_race_on_move(self):
        self.peer.add('a', b'mine')
        self.assertEqual(self.cli(), 0)
        (self.files / 'a').rename(self.files / 'b')

        def race(method, path):
            if method == 'MOVE':
                self.peer.add('b', b'new')

        self.peer.before = race
        self.assertEqual(self.cli(), 4)
        self.assertEqual(self.peer.nodes['a'][2], b'mine')
        self.assertEqual(self.peer.nodes['b'][2], b'new')

    def test_missing_local_entry(self):
        self.peer.add('entry', b'keep')
        self.assertEqual(self.cli(), 0)
        (self.files / 'entry').unlink()
        self.assertEqual(self.cli(), 4)
        self.assertFalse((self.files / 'entry').exists())
        self.assertFalse(self.peer.writes())

    def test_disallowed_addresses(self):
        for url in ['https://127.0.0.1:47631/dav/', 'http://127.0.0.1:80/dav/',
                    'http://127.0.0.1:65536/dav/', 'http://localhost:47631/dav/',
                    'http://127.0.0.2:47631/dav/', 'http://x@127.0.0.1:47631/dav/',
                    URL + '?', URL + '#', URL + '/', URL + '\n', URL[:-1]]:
            self.assertEqual(self.cli('init', box=self.parent / 'bad', url=url), 2)
        self.assertFalse(self.peer.calls)

    def test_usage_and_windows_gate(self):
        for extra in ([SECRET], ['--password', SECRET]):
            self.assertEqual(self.cli(extra=extra), 2)
        for value in ('', 'short', '+' * 43, 'a' * 44):
            self.assertEqual(self.cli(secret=value), 2)
        with patch('sys.platform', 'win32'):
            self.assertEqual(self.cli(), 2)
        self.assertFalse(self.peer.calls)

    def test_repeat_stops_on_revocation(self):
        def revoke(seconds):
            self.assertEqual(seconds, 2)
            (self.files / 'offline').write_bytes(b'mine')
            self.peer.before = lambda *args: Response(401)
        with patch('time.sleep', revoke):
            self.assertEqual(self.cli('run', extra=['2']), 3)
        self.assertEqual(len(self.peer.calls), 2)
        self.assertFalse(self.peer.writes())
        self.assertEqual((self.files / 'offline').read_bytes(), b'mine')

    def test_private_modes_and_no_secrets(self):
        self.peer.add('folder')
        self.peer.add('folder/file', b'body')
        self.assertEqual(self.cli(), 0)
        for path in [self.box, *self.box.rglob('*')]:
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o700 if path.is_dir() else 0o600)
        raw = (self.box / 'journal').read_bytes()
        for pattern in (SECRET.encode(), base64.b64encode(f'{ROOT}:{SECRET}'.encode()),
                        hashlib.sha256(SECRET.encode()).hexdigest().upper().encode(), b'body'):
            self.assertNotIn(pattern, raw)

    def test_corrupt_or_missing_journal(self):
        path = self.box / 'journal'
        previous = path.read_bytes()
        for data in (b'', b'[]', previous + b'!', b'x' * ((8 << 20) + 1)):
            path.write_bytes(data)
            self.assertEqual(self.cli(), 4)
        path.unlink()
        self.assertEqual(self.cli(), 4)
        self.assertFalse(self.peer.calls)

    def test_symlink_and_hardlink(self):
        outside = self.parent / 'outside'
        outside.write_bytes(b'hidden')
        link = self.files / 'link'
        for operation in (lambda: link.symlink_to(outside),
                          lambda: link.symlink_to(self.parent, target_is_directory=True),
                          lambda: os.link(outside, link),
                          lambda: os.mkfifo(link)):
            operation()
            self.assertEqual(self.cli(), 4)
            link.unlink()
        self.assertFalse(self.peer.writes())
        self.assertEqual(outside.read_bytes(), b'hidden')

    def test_no_symlink_in_sandbox_path(self):
        alias = self.parent / 'alias'
        alias.symlink_to(self.parent, target_is_directory=True)
        self.assertEqual(self.cli('init', box=alias / 'x'), 4)
        self.assertEqual(self.cli(box=alias / self.box.name), 4)
        self.assertFalse(self.peer.calls)

    def test_journal_link(self):
        outside = self.parent / 'outside'
        os.link(self.box / 'journal', outside)
        self.assertEqual(self.cli(), 4)
        self.assertFalse(self.peer.calls)

    def test_file_race_during_get(self):
        note = self.files / 'note'
        self.peer.add('note', b'base')
        self.assertEqual(self.cli(), 0)
        self.peer.edit('note', b'new')

        def race(method, path):
            if method == 'GET':
                note.write_bytes(b'concurrent')

        self.peer.before = race
        self.assertEqual(self.cli(), 4)
        self.assertEqual(note.read_bytes(), b'concurrent')
        self.assertEqual(self.peer.nodes['note'][2], b'new')

    def test_parent_swap_during_get(self):
        outside = self.parent / 'outside'
        outside.mkdir()
        folder = self.files / 'folder'
        self.peer.add('folder')
        self.peer.add('folder/x', b'body')

        def race(method, path):
            if method == 'GET':
                folder.rename(self.parent / 'moved')
                folder.symlink_to(outside, target_is_directory=True)

        self.peer.before = race
        self.assertEqual(self.cli(), 4)
        self.assertFalse(list(outside.iterdir()))
        self.assertFalse(list((self.parent / 'moved').iterdir()))

    def test_new_destination_appears_during_get(self):
        self.peer.add('x', b'remote')

        def race(method, path):
            if method == 'GET':
                (self.files / 'x').write_bytes(b'local')

        self.peer.before = race
        self.assertEqual(self.cli(), 4)
        self.assertEqual((self.files / 'x').read_bytes(), b'local')

    def test_malformed_or_incomplete_xml(self):
        self.peer.add('x', b'one')
        xml = self.peer.xml('')
        (self.files / 'upload').write_bytes(b'local')
        first = xml.index(b'<D:response>')
        last = xml.index(b'</D:response>') + len(b'</D:response>')
        for data in (b'', b'<!DOCTYPE r>' + xml, xml[:first] + xml[last:],
                     xml[:last] + xml[first:], xml.replace(b'200 OK', b'403 No'),
                     xml.replace(ROOT.encode(), b'b' * 32), xml.replace(b'DAV:', b'evil:'),
                     xml.replace(b'/dav/x', b'/dav/../x'), xml.replace(b'/dav/x', b'/dav/a%2Fx'),
                     xml.replace(b'/dav/x', b'http://evil.invalid/dav/x'),
                     xml.replace(b'>x<', b'>y<'), xml.replace(b'-1"', b'-0"'),
                     xml.replace(b'>3<', b'>1048577<'), xml.replace(b'getetag', b'absent'),
                     xml.replace(b'-1"', b'-2147483648"'), xml + b'junk'):
            self.peer.before = lambda *args: Response(207, data)
            self.peer.calls.clear()
            self.assertEqual(self.cli(), 4)
            self.assertFalse(self.peer.writes(), data)
        self.assertFalse(self.peer.writes())
        self.assertFalse((self.files / 'x').exists())

    def test_incomplete_nested_scan_blocks_all_uploads(self):
        self.peer.add('sub')
        (self.files / 'a').touch()
        self.peer.before = lambda m, p: Response(507) if p else None
        self.assertEqual(self.cli(), 4)
        self.assertFalse(self.peer.writes())

    def test_get_must_match_listing(self):
        self.peer.add('x', b'abc')
        tag = self.peer.tag('x')
        duplicate = Response(200, b'abc', tag)
        duplicate.headers.append(('ETag', tag))
        for reply in [duplicate, Response(200, b'abc'), Response(200, b'abc', 'W/' + tag),
                      Response(200, b'abc', tag.replace('-1', '-2')), Response(200, b'ab', tag),
                      Response(200, b'x' * (LIMIT + 1), tag), Response(302)]:
            self.peer.before = lambda m, p: reply if m == 'GET' else None
            self.assertEqual(self.cli(), 4)
            self.assertFalse((self.files / 'x').exists())

    def test_put_requires_next_etag(self):
        path = self.files / 'note'
        path.write_bytes(b'first')
        self.assertEqual(self.cli(), 0)
        path.write_bytes(b'mine')
        previous = (self.box / 'journal').read_bytes()
        self.peer.before = lambda m, p: Response(204, tag=self.peer.tag(p)) if m == 'PUT' else None
        self.assertEqual(self.cli(), 4)
        self.assertEqual((self.box / 'journal').read_bytes(), previous)
        self.assertEqual(path.read_bytes(), b'mine')

    def test_name_safety_and_nfc(self):
        for name in ['CON.txt', 'x.', 'a\\b', 'a\u202eb', '／', ' x', 'nul', 'x\n']:
            file = self.files / name
            file.touch()
            self.assertEqual(self.cli(), 4)
            file.unlink()
        (self.files / 'e\u0301').write_bytes(b'unicode')
        self.assertEqual(self.cli(), 0)
        self.assertEqual(self.peer.nodes['é'][2], b'unicode')
        self.peer.edit('é', b'updated')
        self.assertEqual(self.cli(), 0)
        self.assertEqual((self.files / 'e\u0301').read_bytes(), b'updated')

    def test_collisions_and_listing_bounds(self):
        self.peer.add('File', b'1')
        self.peer.add('file', b'2')
        self.assertEqual(self.cli(), 4)
        for number in range(499):
            self.peer.add(str(number), b'')
        self.assertEqual(self.cli(), 4)
        self.assertFalse(list(self.files.iterdir()))

    def test_edit_during_put_is_reported_and_kept(self):
        note = self.files / 'note'
        note.write_bytes(b'first')

        def edit(method, path):
            if method == 'PUT':
                note.write_bytes(b'second')

        self.peer.before = edit
        self.assertEqual(self.cli(), 4)
        self.assertEqual(note.read_bytes(), b'second')
        self.assertEqual(self.peer.nodes['note'][2], b'first')
        self.peer.before = lambda *args: None
        self.assertEqual(self.cli(), 0)
        self.assertEqual(self.peer.nodes['note'][2], b'second')

    def test_root_swapped_during_list(self):
        (self.files / 'local').touch()

        def replace(method, path):
            if method == 'PROPFIND':
                self.box.rename(self.parent / 'moved')
                self.box.mkdir()

        self.peer.before = replace
        self.assertEqual(self.cli(), 4)
        self.assertFalse(self.peer.writes())

    def test_recovery_keeps_replaced_inode(self):
        self.peer.add('x', b'first')
        self.assertEqual(self.cli(), 0)
        original = (self.files / 'x').stat().st_ino
        self.peer.edit('x', b'second')
        self.assertEqual(self.cli(), 0)
        backup, = (self.box / 'recovery').iterdir()
        self.assertEqual(backup.stat().st_ino, original)
        self.assertEqual(backup.read_bytes(), b'first')
        self.assertEqual((self.files / 'x').read_bytes(), b'second')

    def test_repeated_run_sees_new_files_and_stops_on_interrupt(self):
        calls = []

        def tick(seconds):
            calls.append(seconds)
            if len(calls) == 1:
                self.peer.add('note', b'from remote')
            elif len(calls) == 2:
                (self.files / 'note').write_bytes(b'local')
            else:
                raise KeyboardInterrupt

        with patch('time.sleep', tick):
            self.assertEqual(self.cli('run'), 130)
        self.assertEqual(calls, [30] * 3)
        self.assertEqual(self.peer.nodes['note'][2], b'local')

    def test_second_process_excluded(self):
        with client.Sandbox(str(self.box), 'alice', ROOT, URL, SECRET.encode()).open():
            self.assertEqual(self.cli(), 4)
        self.assertFalse(self.peer.calls)

    def test_listing_must_match_parent_etag(self):
        self.peer.add('folder')
        self.peer.add('folder/x', b'data')
        xml = self.peer.xml('folder').replace(self.peer.tag('folder').encode(),
                                              b'"' + b'b' * 32 + b'-0"')
        self.peer.before = lambda m, p: Response(207, xml) if p else None
        self.assertEqual(self.cli(), 4)
        self.assertFalse(list(self.files.iterdir()))

    def test_lost_move_reply(self):
        self.peer.add('a', b'body')
        self.assertEqual(self.cli(), 0)
        (self.files / 'a').rename(self.files / 'b')

        def lost(method, path, result):
            if method == 'MOVE':
                raise TimeoutError()
            return result

        self.peer.after = lost
        self.assertEqual(self.cli(), 5)
        self.peer.after = lambda m, p, result: result
        self.assertEqual(self.cli(), 0)
        self.assertEqual(self.peer.writes(), [('MOVE', 'a')])
        self.assertEqual((self.files / 'b').read_bytes(), b'body')

    def test_local_depth_and_count_limits(self):
        parent = self.files
        for number in range(65):
            parent = parent / 'a'
            parent.mkdir()
        self.assertEqual(self.cli(), 4)
        parent.rmdir()
        for number in range(2000):
            (self.files / str(number)).touch()
        self.assertEqual(self.cli(), 4)
        self.assertFalse(self.peer.writes())

    def test_large_server_folder_is_accepted_up_to_the_server_limit(self):
        for number in range(1201):
            self.peer.add(str(number), b'x')
        self.assertEqual(self.cli(), 0)
        self.assertEqual(len(list(self.files.iterdir())), 1201)


    def test_explicit_create_refusal_allows_later_retry(self):
        for code in (401, 403, 423):
            note = self.files / str(code)
            note.write_bytes(b'local')
            self.peer.before = lambda m, p: Response(code) if m == 'PUT' else None
            self.assertEqual(self.cli(), 4 if code == 423 else 3)
            self.assertEqual(note.read_bytes(), b'local')
            self.peer.before = lambda *args: None
            self.assertEqual(self.cli(), 0)
            self.assertEqual(self.peer.nodes[note.name][2], b'local')

    def test_nested_sandbox_cannot_be_uploaded(self):
        other = self.parent / 'second'
        self.assertEqual(self.cli('init', account='bob', box=other), 0)
        (other / 'files' / 'private').write_bytes(b'other')
        other.rename(self.files / 'nested')
        self.assertEqual(self.cli(), 4)
        self.assertFalse(self.peer.writes())

    def test_maximum_download_and_zero_length(self):
        self.peer.add('max', b'x' * LIMIT)
        self.peer.add('zero', b'')
        self.assertEqual(self.cli(), 0)
        self.assertEqual((self.files / 'max').read_bytes(), b'x' * LIMIT)
        self.assertEqual((self.files / 'zero').read_bytes(), b'')

    def test_hidden_prompt_and_no_fallback(self):
        import getpass
        with patch('getpass.getpass', return_value=SECRET) as prompt, patch('sys.stdin') as source:
            source.isatty.return_value = True
            args = ['once', str(self.box), 'alice', ROOT, URL]
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(client.main(args), 0)
            prompt.assert_called_once()
            prompt.side_effect = getpass.GetPassWarning()
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(client.main(args), 2)

    def test_plain_file_input_rejected(self):
        with tempfile.TemporaryFile() as stream, patch('sys.stdin', stream), \
                contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(client.main(['once', str(self.box), 'alice', ROOT, URL]), 2)
        self.assertFalse(self.peer.calls)


class HttpTests(unittest.TestCase):
    def test_http_client_serialization_without_network(self):
        peer = Peer()
        payload = peer.xml('')
        sent = bytearray()

        class Socket:
            def setsockopt(self, *args):
                pass

            def sendall(self, data):
                sent.extend(data)

            def makefile(self, mode):
                return io.BytesIO(b'HTTP/1.1 207 Multi-Status\r\nContent-Length: '
                                  + str(len(payload)).encode() + b'\r\n\r\n' + payload)

            def close(self):
                pass

        with patch('socket.create_connection', return_value=Socket()) as connect:
            self.assertEqual(client.Dav(URL, ROOT, SECRET.encode()).scan(), {})
        self.assertEqual(connect.call_args.args[0], ('127.0.0.1', 47631))
        self.assertTrue(sent.startswith(b'PROPFIND /dav/ HTTP/1.1\r\nHost: 127.0.0.1:47631\r\n'))
        self.assertTrue(b'\r\nDepth: 1\r\n' in sent)
        auth = base64.b64encode(f'{ROOT}:{SECRET}'.encode())
        self.assertTrue(b'\r\nAuthorization: Basic ' + auth + b'\r\n' in sent)
