import unittest,docs,docs_node as agent,time
class DocsTest(unittest.TestCase):
 def test_pins(self):
  k='a'*32
  self.assertTrue(docs.allowed('/10.0.0-abcdef/web-apps/apps/documenteditor/main/index.html',k))
  self.assertTrue(docs.allowed('/doc/'+k+'/c/',k))
  self.assertTrue(docs.allowed('/cache/files/data/'+k+'/Editor.bin/Editor.bin',k))
  self.assertFalse(docs.allowed('/cache/files/data/other/Editor.bin/Editor.bin',k))
  for p in ['/../internal','/command','/coauthoring/CommandService.ashx','/web-apps/%2e%2e/internal','/doc/other/c/','/cache/files/other/out.docx','//other','/internal','/web-apps/%252e%252e/command']:
   self.assertFalse(docs.allowed(p,k),p)
 def test_callback(self):
  key=b'1'*48; obj={'payload':{'status':2,'key':'a'},'exp':int(time.time())+5}
  t=agent.sign(key,obj); self.assertEqual(agent.verify(key,t),obj['payload'])
  for bad in [t+'x',agent.sign(b'2'*48,obj),agent.sign(key,dict(obj,exp=2))]:
   with self.assertRaises(Exception):agent.verify(key,bad)
 def test_result(self):
  k='d'*32;origin='https://192.168.1.2:9090'
  for url in ['https://outside.test/cache/files/'+k+'/output.docx',origin+'/internal',origin+'/cache/files/other/output.docx',origin+'/cache/files/'+k+'/../output.docx']:
   with self.assertRaises(Exception):agent.result_path(url,origin,k)
 def test_format_output(self):
  for ext in ['docx','pptx','xlsx']:
   with self.assertRaises(ValueError):docs.validate_package(ext,b'PK\x03\x04')
 def test_revoked(self):
  b=object.__new__(docs.Bridge);b.mutex=docs.threading.RLock();b.cookies={'s':('k','cap',time.monotonic()+22,True)};b.docs={'k':dict(file='a',v=2,closed=False)};b.base=lambda *a:dict(id='a',edit=False,version=2)
  with self.assertRaises(ValueError):b.auth('s')
 def test_order(self):
  old=dict(position=12,closed=False)
  self.assertFalse(docs.fresh(old,11))
  self.assertTrue(docs.fresh(old,13))
 def test_lost(self):
  b=object.__new__(docs.Bridge)
  def call(op,*args,**kw):
   if op=='save':raise TimeoutError()
   return dict(version=4,data='QQ==')
  b.base=call
  self.assertEqual(b.publish('cap',3,'QQ=='),4)
  with self.assertRaises(ValueError):b.publish('cap',3,'Qg==')