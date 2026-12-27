import unittest,docs
import test_assets

class FontDelivery(unittest.TestCase):
 def setUp(self):
  from unittest.mock import patch
  self.g=test_assets.AssetDelivery();self.g.setUp();self.addCleanup(self.g.doCleanups)
  self.clean=patch.dict(docs.BOOT_UI,{},clear=True);self.clean.start();self.addCleanup(self.clean.stop)
  self.a=self.g.server.assets; self.a.prefix='/10.0.0-'+'f'*32
  self.path=self.a.prefix+'/fonts/012'
  self.g.b.auth.side_effect=None;self.g.b.auth.return_value='room'
  self.h={'Cookie':'__Host-PerimetrDocs=fake'}
  self.headers=self.g.b.call.return_value['headers'];self.headers['Content-Type']='application/octet-stream'
 def test_only_exact_font_cached_after_auth(self):
  self.assertIn(b'403',self.g.get(self.path));self.g.b.call.assert_not_called()
  for _ in range(2):self.assertIn(b'private, max-age=3600',self.g.get(self.path,hdr=self.h))
  self.assertEqual(self.g.b.call.call_count,1);self.assertEqual(self.g.b.auth.call_count,2)
  self.g.b.auth.side_effect=PermissionError();self.assertIn(b'403',self.g.get(self.path,hdr=self.h))
  self.assertNotIn(self.path,self.a.warm_paths())
 def test_private_or_dirty(self):
  for k,v in [('Vary','Cookie'),('Cache-Control','private, no-store'),('Content-Type','text/html'),('Set-Cookie','a=b'),('Location','/other'),('Pragma','no-cache')]:
   orig=self.headers.copy();self.headers[k]=v
   self.assertNotIn(b'max-age',self.g.get(self.path,hdr=self.h));self.assertFalse(self.a.items)
   self.headers.clear();self.headers.update(orig)
 def test_wrong_version_query_range_or_path(self):
  for p in ['/fonts/012',self.path+'?a=1',self.path+'0',self.path[:-1],self.path.replace('fff','bbb'),self.path.replace('012','%30xx'),self.a.prefix+'/cache/files/data/room/012']:
   self.assertNotIn(b'max-age',self.g.get(p,hdr=self.h));self.assertFalse(self.a.items)
  self.assertNotIn(b'max-age',self.g.get(self.path,hdr=dict(self.h,Range='bytes=1-2')));self.assertFalse(self.a.items)
 def test_pinned_font_served_without_session(self):
  import hashlib
  docs.BOOT_UI['/fonts/012']=hashlib.sha256(b'js').hexdigest()
  self.assertIn(b'private, max-age=3600',self.g.get(self.path))
  self.assertEqual(self.g.b.call.call_count,1);self.g.b.auth.assert_not_called()
