import os, subprocess as sp, sys, tempfile, time, unittest
from pathlib import Path
import backup
import private_pg as pg


@unittest.skipUnless(sys.platform == 'linux', 'uses /proc')
class Lock(unittest.TestCase):
    """After a power cut the old postmaster PID may belong to any other program."""
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(); self.addCleanup(tmp.cleanup)
        self.state = Path(tmp.name).resolve(); self.data = self.state / 'db'; self.data.mkdir()

    def lock(self, pid):
        path = self.data / 'postmaster.pid'
        path.write_text(f'{pid}\n{self.data}\n1700000000\n40000\n\n127.0.0.1\n  1 2\nready   \n')
        return path

    def test_pid_reused_by_our_own_program_does_not_block_the_start(self):
        path = self.lock(os.getpid()); pg.check_start_lock(self.data)
        self.assertFalse(path.exists()); self.lock(os.getpid())
        self.assertIsNone(backup.running_port(self.state))

    def test_pid_reused_by_another_user_does_not_block_the_start(self):
        # PID 1 is never a valid lock owner, so take any later process.
        other = next((int(p.name) for p in Path('/proc').iterdir() if p.name.isdigit() and int(p.name) > 1
                      and p.stat().st_uid != os.getuid()), None)
        if other is None: self.skipTest('no process of another user')
        self.lock(other); pg.check_start_lock(self.data)
        self.lock(other); self.assertIsNone(backup.running_port(self.state))

    def test_surviving_database_worker_blocks_the_start(self):
        child = sp.Popen(['/usr/bin/sleep', '30'], cwd=self.data); self.addCleanup(child.wait); self.addCleanup(child.kill)
        time.sleep(.2); path = self.lock(os.getpid())
        with self.assertRaises(pg.Refused): pg.check_start_lock(self.data)
        self.assertTrue(path.exists())

    def test_live_database_is_still_protected(self):
        child = sp.Popen(['/usr/bin/sleep', '30'], cwd=self.data); self.addCleanup(child.wait); self.addCleanup(child.kill)
        time.sleep(.2); path = self.lock(child.pid)
        with self.assertRaises(pg.Refused): pg.check_start_lock(self.data)
        self.assertTrue(path.exists()); self.assertEqual(backup.running_port(self.state), 40000)


if __name__ == '__main__': unittest.main()
