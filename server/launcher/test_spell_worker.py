import unittest,hashlib,docs,test_assets
from unittest.mock import patch

SPELL='/sdkjs/common/spell/spell/spell.js'
class SpellWorker(unittest.TestCase):
 """WebKit may leave a SharedWorker process behind after its page closes."""
 def setUp(self):
  g=self.g=test_assets.AssetDelivery();g.setUp();self.addCleanup(g.doCleanups)
  self.v=g.server.assets.prefix='/10.0.0-'+'f'*32
  pin=patch.dict(docs.BOOT_UI,{SPELL:hashlib.sha256(b'js').hexdigest()});pin.start();self.addCleanup(pin.stop)
 def test_shared_worker_is_refused_with_or_without_session(self):
  self.g.b.auth.side_effect=None;self.g.b.auth.return_value='room'
  for extra in ({},{'Cookie':'__Host-PerimetrDocs=fake'}):
   out=self.g.get(self.v+SPELL,hdr=dict(extra,**{'Sec-Fetch-Dest':'sharedworker'}))
   self.assertIn(b'403',out);self.assertIn(b'no-store',out)
  self.g.b.call.assert_not_called()
 def test_page_worker_is_served_but_never_cached_by_the_browser(self):
  # A cached copy would satisfy the next SharedWorker without asking us.
  for hdr in ({'Sec-Fetch-Dest':'worker'},{}):
   out=self.g.get(self.v+SPELL,hdr=hdr)
   self.assertIn(b'200 OK',out);self.assertIn(b'private, no-store',out);self.assertNotIn(b'max-age',out)
  self.assertEqual(self.g.b.call.call_count,1)
 def test_other_assets_keep_their_policy(self):
  path='/sdkjs/word/sdk-all.js'
  self.assertIn(b'max-age=3600',self.g.get(path,hdr={'Sec-Fetch-Dest':'script'}))
