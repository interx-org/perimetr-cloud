import unittest,docs,docs_node as agent,io,hashlib,time,threading
from unittest.mock import patch
from types import SimpleNamespace
class Limits(unittest.TestCase):
 def test_roundtrip(self):
  b=object.__new__(docs.Bridge); raw=b'a'*(2*1048576+12); parts=[];saved=bytearray()
  def base(op,cap,**kw):
   if op=='read':
    start=kw['offset'];x=raw[start:start+1048576];parts.append(len(x));return dict(data=agent.enc(x))
   if op=='begin':return dict(upload='u')
   if op=='chunk':
    self.assertEqual(len(saved),kw['offset']);self.assertEqual('u',kw['upload']);saved.extend(agent.dec(kw['data']));return dict(offset=len(saved))
   if op=='finish':self.assertEqual(kw['total'],len(saved));return dict(version=3)
   self.fail(op)
  b.base=base
  self.assertEqual(b.digest('cap',len(raw)),hashlib.sha256(raw).digest());self.assertEqual(parts,[1048576,1048576,12]);self.assertEqual(b.publish_stream('cap',2,io.BytesIO(raw),len(raw),hashlib.sha256(raw).digest()),3);self.assertEqual(saved,raw)
 def test_interrupted(self):
  b=object.__new__(docs.Bridge);calls=[]
  def base(op,*a,**kw):
   calls.append(op)
   if op=='begin':return dict(upload='id')
   raise ValueError()
  b.base=base
  with self.assertRaises(ValueError):b.publish_stream('cap',1,io.BytesIO(b'b'*(1048576+5)),1048576+5,b'x')
  self.assertNotIn('finish',calls)
 def test_renewal(self):
  b=object.__new__(docs.Bridge);b.cookies={'s':('k','cap',1200,True)};b.docs={'k':dict(file='a',v=2,closed=False,until=1200,renewed=0)};b.mutex=threading.RLock();b.base=lambda *a,**kw:dict(id='a',edit=True,version=2)
  renew=[];b.call=lambda op,doc:renew.append((op,doc))
  with patch('time.monotonic') as clock:
   for tick in range(60,28400,60):clock.return_value=tick;self.assertEqual(b.auth('s'),'k')
   self.assertGreater(len(renew),100);self.assertEqual(set(renew),{('renew','k')})
   clock.return_value=31000
   with self.assertRaises(ValueError):b.auth('s')
 def test_block_guard(self):
  self.assertEqual(agent.BLOCK,1048576);self.assertEqual(agent.ENGINE_MAX,104857600)
 def test_node_failure(self):
  b=object.__new__(docs.Bridge);b.cookies={'s':('k','cap',1200,True)};b.docs={'k':dict(file='a',v=2,closed=False,until=1200,renewed=0)};b.mutex=threading.RLock();b.base=lambda *a,**kw:dict(id='a',edit=True,version=2)
  def fail(*a,**kw):raise TimeoutError()
  b.call=fail
  with patch('time.monotonic',return_value=650):
   with self.assertRaises(TimeoutError):b.auth('s')
   self.assertEqual(b.cookies['s'][2],1200)
 def test_detach_old_writer(self):
  b=object.__new__(docs.Bridge);d=dict(writer='a',closed=False,users={'u':'a','v':'b'});b.cookies={'s':('k','a',1000,True),'v':('k','b',2200,False)};b.base=lambda *a,**kw:dict(edit=False)
  self.assertTrue(b.retire_writer('k',d,500));self.assertTrue(d['closed'])
