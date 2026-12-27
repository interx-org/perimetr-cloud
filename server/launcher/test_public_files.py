import unittest,docs,hashlib,json,test_assets
from pathlib import Path
from unittest.mock import patch

API='/web-apps/apps/api/documents/api.js'
class PublicFiles(unittest.TestCase):
 """Without a document session only pinned, inert files may be served."""
 def setUp(self):
  g=self.g=test_assets.AssetDelivery();g.setUp();self.addCleanup(g.doCleanups)
  self.a=g.server.assets;self.v=self.a.prefix='/10.0.0-'+'f'*32
 def body(self,raw):self.g.b.call.return_value['data']=docs.enc(raw)
 def test_every_sessionless_file_is_pinned(self):
  pins=json.loads(Path(docs.__file__).with_name('ui-static.json').read_bytes())
  for path in set(docs.WARM_FILES)|set(docs.WARM_SCRIPTS):self.assertIn(path,pins)
 def test_changed_warm_script_is_not_served_without_session(self):
  self.body(b'changed')
  for path in ('/sdkjs/word/sdk-all.js',self.v+'/sdkjs/word/sdk-all.js',self.v+'/sdkjs/common/AllFonts.js'):
   self.assertIn(b'403',self.g.get(path));self.assertFalse(self.a.items)
 def test_api_script_is_pinned_apart_from_the_engine_version(self):
  pin=hashlib.sha256(b"const ver = '/VERSION';").hexdigest()
  with patch.dict(docs.BOOT_UI,{API:pin}):
   self.body(b"const ver = '"+self.v.encode()+b"';");self.assertIn(b'200 OK',self.g.get(API))
   self.a.items.clear()
   self.body(b"const ver = '/10.0.0-"+b'a'*32+b"';");self.assertIn(b'403',self.g.get(API))
 def test_pinned_api_script_needs_no_session_when_engine_forbids_caching(self):
  # The engine sends no-store for this one file. The bytes are still pinned.
  self.g.b.call.return_value['headers']['Cache-Control']='no-store, no-cache, must-revalidate'
  for _ in range(2):
   out=self.g.get(API);self.assertIn(b'200 OK',out);self.assertIn(b'private, no-store',out)
  self.assertFalse(self.a.items);self.g.b.auth.assert_not_called()
  self.assertIn(b'403',self.g.get(self.v+'/sdkjs/word/sdk-all.js'))
 def test_service_worker_is_refused_before_static_files(self):
  path='/sdkjs/common/serviceworker/document_editor_service_worker.js'
  with patch.dict(docs.BOOT_UI,{path:hashlib.sha256(b'js').hexdigest()}):
   self.assertIn(b'403',self.g.get(self.v+path))
  self.g.b.call.assert_not_called()
 def test_no_html_is_public(self):
  pins=json.loads(Path(docs.__file__).with_name('ui-static.json').read_bytes())
  self.assertEqual([p for p in pins if p.lower().endswith(('.html','.htm'))],[])
 def test_full_cache_drops_the_oldest_file(self):
  names=['/sdkjs/word/sdk-all.js','/sdkjs/word/sdk-all-min.js',API]
  with patch.object(docs,'CACHE_ITEMS',2,create=True):
   self.g.get(names[0]);self.g.get(names[1]);self.g.get(names[0]);self.g.get(names[2])
  self.assertEqual([k[0] for k in self.a.items],[names[0],names[2]])
  self.assertEqual(self.a.used,sum(len(v[0]) for v in self.a.items.values()))
