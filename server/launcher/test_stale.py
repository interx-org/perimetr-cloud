import os, tempfile, unittest
from pathlib import Path
from unittest.mock import patch, Mock
import private_pg as pg

@unittest.skipUnless(os.name=='posix','POSIX pid probe')
class Stale(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory();self.addCleanup(tmp.cleanup)
        self.s=Path(tmp.name).resolve();self.data=self.s/'db';self.data.mkdir(mode=0o700)
        self.pid=self.data/'postmaster.pid';self.fields=['321',str(self.data),'1700000000','51001','','127.0.0.1','0 0','ready']
        self.store()
    def store(self):self.pid.write_text('\n'.join(self.fields)+'\n')
    def attempt(self,error):
        raw=self.pid.read_bytes()
        with patch.object(pg,'dbid',return_value='abc'),patch.object(pg.os,'kill',side_effect=error) as probe,patch.object(pg,'pg_call') as ctl,patch.object(pg,'identify',return_value=Mock()) as auth:
            self.ctl=ctl;self.auth=auth;self.probe=probe
            try:return pg.start_db(self.s,'abc')
            finally:self.assertEqual(self.pid.read_bytes(),raw)
    def test_dead_only_delegated_to_pg(self):
        n=self.attempt(ProcessLookupError());self.probe.assert_called_once_with(321,0)
        self.assertEqual(self.ctl.call_count,1);self.assertEqual(self.ctl.call_args.args[2][-1],'start');self.auth.assert_called_once_with(self.s,n,'abc')
    def test_live_or_ambiguous(self):
        for err in (None,PermissionError(),OSError()):
            with patch.object(pg,'foreign',return_value=False),self.assertRaises(pg.Refused):self.attempt(err)
            self.ctl.assert_not_called()
    def test_invalid_or_foreign(self):
        for i,v in [(0,'-1'),(0,'0'),(0,'1'),(0,'bad'),(0,'99999999999999999'),(1,'/tmp/other'),(3,'bad'),(5,'*')]:
            old=self.fields[i];self.fields[i]=v;self.store();self.fields[i]=old
            with self.assertRaises(pg.Refused):self.attempt(ProcessLookupError())
            self.ctl.assert_not_called();self.probe.assert_not_called()
