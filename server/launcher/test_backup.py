import json, os, shutil, tempfile, threading, unittest
from pathlib import Path
from unittest.mock import patch
import private_pg as pg

JAR = Path(os.environ.get('PERIMETR_PG_JAR', '/nonexistent'))
REV = 'a' * 40


@unittest.skipUnless(JAR.is_file() and os.name == 'posix', 'set PERIMETR_PG_JAR to the packaged postgres.jar')
class RealBackup(unittest.TestCase):
    """Every case runs against a real private PostgreSQL, never a mock."""

    @classmethod
    def setUpClass(cls):
        import backup
        cls.b = backup
        old = os.umask(0o077); cls.addClassCleanup(os.umask, old)
        tmp = tempfile.TemporaryDirectory(); cls.addClassCleanup(tmp.cleanup)
        cls.top = Path(tmp.name).resolve()
        cls.jar = JAR.read_bytes()
        cls.state = cls.top / 'state'
        cls.ident, n = pg.fresh(cls.state, cls.jar)
        try:
            c = pg.identify(cls.state, n, cls.ident, 'perimetr_base_qa')
            c.sql('CREATE TABLE t (id bigint PRIMARY KEY, body bytea NOT NULL, digest text NOT NULL)')
            c.sql("INSERT INTO t SELECT i, b, md5(b) FROM (SELECT i, decode(repeat(md5(i::text), 4096), 'hex') b FROM generate_series(1, 400) i) x")
            c.close()
        finally:
            pg.stop_db(cls.state, n, cls.ident)
        (cls.state / 'data/setup.code').unlink()
        for name in ('ca.crt', 'server.crt', 'server.key'):
            pg.atomic(cls.state / name, b'synthetic ' + name.encode())
        pg.atomic(cls.state / 'docs-recovery.key', b'k' * 32)
        pg.mkdir(cls.state / 'pending-docs')
        pg.atomic(cls.state / 'pending-docs' / ('c' * 32 + '.pending'), b'unpublished edit')
        pg.atomic(cls.state / 'installation.json', json.dumps(dict(
            root=str(cls.state), cluster=cls.ident, target=pg.TARGET, host='192.168.1.9',
            clients='192.168.1.9/32', port=0, revision=REV)).encode())
        cls.out = cls.top / 'copies'; pg.mkdir(cls.out)

    def fresh_path(self, name):
        path = self.top / (name + '-' + os.urandom(4).hex())
        self.addCleanup(shutil.rmtree, path, True)
        return path

    def rows(self, state):
        n = pg.start_db(state, self.ident)
        try:
            c = pg.identify(state, n, self.ident, 'perimetr_base_qa')
            try:
                return tuple(int(x) for x in c.sql(
                    "SELECT count(*)||' '||max(id)||' '||count(*) FILTER (WHERE md5(body)<>digest) FROM t").split())
            finally: c.close()
        finally: pg.stop_db(state, n, self.ident)

    def test_running_database_with_concurrent_writes(self):
        n = pg.start_db(self.state, self.ident)
        stop = threading.Event(); done = []; errors = []
        base = 0
        try:
            c = pg.identify(self.state, n, self.ident, 'perimetr_base_qa')
            base = int(c.sql('SELECT max(id)::text FROM t'))
            def write():
                i = base
                try:
                    while not stop.is_set():
                        i += 1
                        c.sql(f"INSERT INTO t SELECT {i}, b, md5(b) FROM (SELECT decode(repeat(md5('{i}'), 1024), 'hex') b) x")
                        done.append(i)
                        if i % 40 == 0: c.sql('CHECKPOINT')
                except Exception as e: errors.append(e)
            t = threading.Thread(target=write); t.start()
            while len(done) < 20 and t.is_alive(): pass
            before = done[-1]
            copy = self.b.create(self.state, self.out)
            after = done[-1]
            stop.set(); t.join(); c.close()
            self.assertEqual(errors, [])
            self.assertGreater(after, before, 'no write happened during the copy')
            # The original stays up and owned by its launcher.
            pg.identify(self.state, n, self.ident).close()
        finally:
            stop.set(); pg.stop_db(self.state, n, self.ident)
        new = self.fresh_path('restored')
        self.b.restore(copy, new, self.jar, REV)
        count, last, broken = self.rows(new)
        self.assertEqual(broken, 0)
        self.assertEqual(count, last, 'a hole means an inconsistent copy')
        self.assertGreaterEqual(last, before)

    def test_stopped_database_and_private_files(self):
        copy = self.b.create(self.state, self.out)
        self.assertFalse((self.state / 'db/postmaster.pid').exists())
        new = self.fresh_path('restored')
        self.b.restore(copy, new, self.jar, REV)
        self.assertEqual(self.rows(new), self.rows(self.state))
        self.assertEqual((new / 'docs-recovery.key').read_bytes(), b'k' * 32)
        self.assertEqual((new / 'pending-docs' / ('c' * 32 + '.pending')).read_bytes(), b'unpublished edit')
        for name in ('installation.json', 'provisioned'):
            self.assertEqual(json.loads((new / name).read_bytes())['root'], str(new))
        self.assertEqual((new / 'data/RESTORE').read_bytes(), b'')
        code = (new / 'data/setup.code').read_bytes()
        self.assertRegex(code, rb'\A[0-9a-f]{64}\n\Z')
        for path in [new, *new.rglob('*')]:
            if path.is_symlink() or (new / 'pg') in path.parents: continue
            self.assertEqual(path.stat().st_mode & 0o077, 0, path)

    def test_restore_gate_accepts_only_the_receipt_of_this_restore(self):
        import cloud
        copy = self.b.create(self.state, self.out)
        new = self.fresh_path('restored')
        self.b.restore(copy, new, self.jar, REV)
        self.assertEqual(cloud.existing(new, REV)['root'], str(new))
        receipt = (new / 'restored.json').read_bytes()
        for change in (dict(root=str(self.state)), dict(cluster='1'), dict(manifest='')):
            (new / 'restored.json').write_bytes(json.dumps({**json.loads(receipt), **change}).encode())
            with self.assertRaisesRegex(pg.Refused, 'restore'): cloud.existing(new, REV)
        (new / 'restored.json').unlink()
        with self.assertRaisesRegex(pg.Refused, 'restore'): cloud.existing(new, REV)

    def test_damaged_missing_or_added_file_is_refused_before_anything_is_created(self):
        copy = self.b.create(self.state, self.out)
        manifest = json.loads((copy / 'manifest.json').read_bytes())
        name = max(manifest['files'], key=lambda k: manifest['files'][k][0])
        target = copy / 'files' / name; raw = target.read_bytes()
        def refused():
            new = self.fresh_path('bad')
            with self.assertRaises(pg.Refused): self.b.verify(copy)
            with self.assertRaises(pg.Refused): self.b.restore(copy, new, self.jar, REV)
            self.assertFalse(new.exists())
            self.assertEqual([p for p in self.top.iterdir() if p.name.startswith('.restore-')], [])
        target.write_bytes(raw[:-1] + bytes([raw[-1] ^ 1])); refused()
        target.unlink(); refused()
        target.write_bytes(raw); self.b.verify(copy)
        extra = copy / 'files/db/extra'; extra.write_bytes(b'x'); refused(); extra.unlink()
        self.b.verify(copy)

    def test_never_overwrites_and_never_crosses_builds(self):
        copy = self.b.create(self.state, self.out)
        with self.assertRaises(pg.Refused): self.b.restore(copy, self.state, self.jar, REV)
        with self.assertRaisesRegex(pg.Refused, 'build'):
            self.b.restore(copy, self.fresh_path('other'), self.jar, 'b' * 40)

    def test_unknown_state_file_stops_the_copy(self):
        odd = self.state / 'new-secret.key'; odd.write_bytes(b'x'); self.addCleanup(odd.unlink)
        before = sorted(self.out.iterdir())
        with self.assertRaisesRegex(pg.Refused, 'new-secret.key'): self.b.create(self.state, self.out)
        self.assertEqual(sorted(self.out.iterdir()), before)

    def test_unfinished_setup_or_restore_is_not_copied(self):
        for name in ('setup.code', 'RESTORE'):
            mark = self.state / 'data' / name; mark.write_bytes(b'')
            try:
                with self.assertRaisesRegex(pg.Refused, 'setup'): self.b.create(self.state, self.out)
            finally: mark.unlink()

    def test_lost_wal_leaves_no_copy(self):
        before = sorted(self.out.iterdir())
        with patch.object(self.b, 'segments', return_value=['0000000100000000000000FF']):
            with self.assertRaises(pg.Refused): self.b.create(self.state, self.out)
        self.assertEqual(sorted(self.out.iterdir()), before)
        self.assertFalse((self.state / 'db/postmaster.pid').exists())


class Segments(unittest.TestCase):
    def test_range_crosses_log_file_boundary(self):
        import backup
        self.assertEqual(backup.segments('0000000100000000000000FE', '000000010000000100000001'),
                         ['0000000100000000000000FE', '0000000100000000000000FF',
                          '000000010000000100000000', '000000010000000100000001'])

    def test_rejects_reversed_or_other_timeline(self):
        import backup
        for a, b in [('000000010000000000000002', '000000010000000000000001'),
                     ('000000010000000000000002', '000000020000000000000002'), ('x', 'y')]:
            with self.assertRaises(pg.Refused): backup.segments(a, b)


if __name__ == '__main__':
    unittest.main()
