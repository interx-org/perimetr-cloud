import unittest,docs,hashlib,test_assets
from unittest.mock import patch

class Boot(unittest.TestCase):
 def setUp(self):
  g=self.g=test_assets.AssetDelivery();g.setUp();self.addCleanup(g.doCleanups);self.a=g.server.assets;self.v=self.a.prefix='/10.0.0-'+'f'*32
  self.file='/web-apps/apps/common/Gateway.js';self.path=self.v+self.file
  self.h=g.b.call.return_value['headers'];self.pin=hashlib.sha256(b'js').hexdigest()
 def test_no_session_only_exact_public_bytes(self):
  with patch.dict(getattr(docs,'BOOT_UI',{}),{self.file:self.pin}):
   for _ in range(2):self.assertIn(b'private, max-age=3600',self.g.get(self.path))
   self.assertEqual(self.g.b.call.call_count,1)
   self.assertNotIn(self.path.encode(),self.g.get('/office-assets'))
   self.assertFalse(any(k.lower() in ('authorization','cookie','origin') for k in self.g.b.call.call_args.kwargs['headers']))
 def test_no_alias_or_dynamic(self):
  for p in (self.file,self.path+'?a=1',self.path.replace('fff','bbb'),self.path.replace('Gateway','../Gateway'),self.v+'/web-apps/apps/common/unknown.js',self.v+'/cache/files/data/a/a.js',self.v+'/doc/a/other.js'):
   self.assertIn(b'403',self.g.get(p))
  for h in ({'Range':'bytes=1-2'},{'Authorization':'Bearer demo'},{'Origin':'https://else.invalid'},{'Upgrade':'websocket'}):self.assertIn(b'403',self.g.get(self.path,hdr=h))
  self.g.b.call.assert_not_called()
 def test_fail_closed_and_fallback(self):
  self.assertIn(b'403',self.g.get(self.path));self.assertFalse(self.a.items)
  with patch.dict(getattr(docs,'BOOT_UI',{}),{self.file:self.pin}):
   for key,val in [('Cache-Control','private, no-store'),('Vary','Cookie'),('Set-Cookie','a=b'),('Location','/other'),('Content-Type','text/html'),('Pragma','no-cache')]:
    orig=self.h.copy();self.h[key]=val
    self.assertIn(b'403',self.g.get(self.path));self.assertFalse(self.a.items)
    self.h.clear();self.h.update(orig)
  self.g.b.auth.side_effect=None;self.g.b.auth.return_value='room'
  self.assertIn(b'private, no-store',self.g.get(self.path,hdr={'Cookie':'__Host-PerimetrDocs=fake'}))
 def test_template_and_locale(self):
  for path,mime in [('/web-apps/apps/documenteditor/main/app/template/Toolbar.template','application/octet-stream'),('/web-apps/apps/documenteditor/main/locale/ru.json','application/json')]:
   self.h['Content-Type']=mime
   with patch.dict(getattr(docs,'BOOT_UI',{}),{path:self.pin}):
    self.assertIn(b'max-age=3600',self.g.get(self.v+path))
 def test_gzip_and_truncation(self):
  import gzip
  compressed=gzip.compress(b'js');self.h['Content-Encoding']='gzip'
  with patch.dict(docs.BOOT_UI,{self.file:self.pin}):
   for bad in [compressed[:-3],compressed+compressed,gzip.compress(b'other'),gzip.compress(b'x'*1048577)]:
    self.g.b.call.return_value['data']=docs.enc(bad)
    self.assertIn(b'403',self.g.get(self.path));self.assertFalse(self.a.items)
   self.g.b.call.return_value['data']=docs.enc(compressed)
   self.assertIn(b'max-age=3600',self.g.get(self.path))
 def test_pinned_path_wrong_bytes_is_not_served(self):
  for path in (self.v+'/web-apps/apps/documenteditor/main/index.html',self.v+'/fonts/012'):
   self.h['Content-Type']='application/octet-stream'
   self.assertIn(b'403',self.g.get(path));self.assertFalse(self.a.items)
