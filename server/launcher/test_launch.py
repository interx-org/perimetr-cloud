import unittest,os,ipaddress,sys,tempfile
from pathlib import Path
import cloud
class Start(unittest.TestCase):
 def test_no_wan(self):
  for ip in ('0.0.0.0','1.1.1.1','127.0.0.1','::1','192.0.2.1','169.254.1.2'):
   with self.assertRaises((ValueError,cloud.pg.Refused)): cloud.network(ip,None)
  for bad in ('0.0.0.0/0','192.168.1.2/24','10.0.0.0/7','8.8.8.8/32'):
   with self.assertRaises((ValueError,cloud.pg.Refused)): cloud.network('192.168.1.2',bad)
  self.assertEqual(cloud.network('192.168.1.3',None),('192.168.1.3','192.168.1.0/24'))
 def test_reserve(self):
  for ram,disk in [(0,2**40),(2**32,0),(None,2**32)]:
   with self.assertRaises(cloud.pg.Refused):cloud.pg.resources(ram,disk)
 def test_control_files(self):
  with tempfile.TemporaryDirectory() as t:
   state=Path(t)/'other';state.mkdir();(state/'unrelated').write_text('keep')
   with self.assertRaises((OSError,ValueError,cloud.pg.Refused)):cloud.existing(state,'test')
   self.assertEqual((state/'unrelated').read_text(),'keep')
 def test_cert(self):
  with tempfile.TemporaryDirectory() as d:
   cloud.make_cert(Path(d),'192.168.50.4')
   ctx=cloud.context(Path(d));self.assertTrue(ctx.check_hostname);self.assertEqual(ctx.verify_mode,2)
   self.assertEqual((Path(d)/'server.crt').stat().st_nlink,1)
