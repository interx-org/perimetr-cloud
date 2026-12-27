import unittest,docs,threading,io,types,hashlib
from email.message import Message
from unittest.mock import Mock,patch
class AssetDelivery(unittest.TestCase):
 def setUp(self):
  b=self.b=Mock(authority='192.168.10.1:8000',origin='https://192.168.10.1:8000');b.auth.side_effect=PermissionError();b.call.return_value=dict(code=200,data=docs.enc(b'js'),headers={'Content-Type':'application/javascript','Cache-Control':'public, max-age=31536000, immutable','Vary':'Accept-Encoding'})
  self.server=types.SimpleNamespace(bridge=b,assets=docs.Assets())
  pin=hashlib.sha256(b'js').hexdigest()
  pins=patch.dict(docs.BOOT_UI,{p:pin for p in set(docs.WARM_FILES)|set(docs.WARM_SCRIPTS)});pins.start();self.addCleanup(pins.stop)
 def get(self,path,method='GET',hdr=None):
  h=object.__new__(docs.Gateway);h.requestline=method+' '+path+' HTTP/1.1';h.path=path;h.command=method;h.server=self.server;h.headers=Message();h.headers['Host']=self.b.authority;h.headers['Accept-Encoding']='gzip';h.rfile=io.BytesIO();h.wfile=io.BytesIO();h.request_version='HTTP/1.1';h.close_connection=False
  for k,v in (hdr or {}).items():h.headers[k]=v
  h.do_GET();return h.wfile.getvalue()
 def test_no_document_without_session(self):
  for p in ['/doc/xx/foo.js','/cache/files/data/a/a.js','/web-apps/test.js','/sdkjs/word/sdk-all.js?x','/sdkjs/word/../sdk-all.js','/sdkjs/word/sdk-all.js%3f','/session-state','/sdkjs/word/sdk-all.js/abc']:
   data=self.get(p);self.assertIn(b'403',data);self.assertIn(b'no-store',data)
  self.b.call.assert_not_called()
 def test_warm_assets_only(self):
  for p in ['/sdkjs/word/sdk-all-min.js','/sdkjs/word/sdk-all.js','/web-apps/apps/api/documents/api.js']:
   data=self.get(p);self.assertIn(b'200 OK',data);self.assertIn(b'max-age=',data);self.assertNotIn(b'Set-Cookie',data)
  self.assertEqual(self.b.call.call_count,3)
 def test_bad_origin_or_range_still_private(self):
  for hdr in [{'Origin':'https://example.net'},{'Range':'bytes=1-2'},{'Upgrade':'websocket'}]:self.assertIn(b'403',self.get('/sdkjs/word/sdk-all.js',hdr=hdr))
  self.b.call.assert_not_called()
 def test_cache_hit_never_sends_cookie_upstream(self):
  path='/sdkjs/word/sdk-all.js';self.get(path);self.get(path,hdr={'Cookie':'a=b'});self.assertEqual(self.b.call.call_count,1);self.assertEqual(self.b.call.call_args.kwargs['headers'],{'Accept-Encoding':'gzip'})
 def test_wrong_mime_is_not_cached(self):
  self.b.call.return_value['headers']['Content-Type']='text/html';self.assertIn(b'403',self.get('/sdkjs/word/sdk-all.js'))
 def test_no_post(self):self.assertIn(b'403',self.get('/sdkjs/word/sdk-all.js','POST'))
 def test_private_paths_never_matched(self):
  for p in ['/doc/xx/cache.js','/cache/files/a.js','/start','/session-state','/sdkjs/../any.js','/sdkjs/abc.js?x','/web-apps/apps/test/index.html','/web-apps/apps/test/me.json']:
   self.assertFalse(docs.static_path(p))
 def test_no_session_no_additional_scripts(self):
  self.assertIn(b'403',self.get('/10.0.0-abcdef/sdkjs/word/sdk-all.js'))
  self.b.call.assert_not_called()
 def test_authorized_assets_require_rights_even_on_hits(self):
  self.b.auth.side_effect=None;self.b.auth.return_value='room'
  h={'Cookie':'__Host-PerimetrDocs=fake'};p='/10.0.0-abcdef/sdkjs/word/sdk-all.js'
  self.assertIn(b'no-store',self.get(p,hdr=h));self.b.auth.side_effect=PermissionError();self.assertIn(b'403',self.get(p,hdr=h))
 def test_reject_dirty_response(self):
  self.b.call.return_value['headers']['Set-Cookie']='bad';self.assertIn(b'403',self.get('/sdkjs/word/sdk-all.js'));self.assertFalse(self.server.assets.items)
 def test_no_cache_when_not_public(self):
  for name,value in [('Cache-Control','private, no-store'),('Vary','Cookie'),('Cache-Control','public, no-cache')]:
   self.b.call.return_value['headers'][name]=value
   self.get('/sdkjs/word/sdk-all.js');self.assertFalse(self.server.assets.items)
 def test_bad_framing(self):
  self.assertIn(b'403',self.get('/sdkjs/word/sdk-all.js',hdr={'Transfer-Encoding':''}))
 def test_real_parser(self):
  for path,extra in [('//sdkjs/word/sdk-all.js',''),('/sdkjs/word/sdk-all.js','Origin: https://192.168.10.1:8000\r\nOrigin: https://no.example\r\n')]:
   h=object.__new__(docs.Gateway);h.server=self.server;h.rfile=io.BytesIO(('GET '+path+' HTTP/1.1\r\nHost: '+self.b.authority+'\r\n'+extra+'\r\n').encode());h.wfile=io.BytesIO();h.handle_one_request();self.assertIn(b'403',h.wfile.getvalue());self.assertTrue(h.close_connection)
 def test_authenticated_range_not_cached(self):
  self.b.auth.side_effect=None;self.b.auth.return_value='room'
  h={'Cookie':'__Host-PerimetrDocs=fake','Range':'bytes=1-2'}
  self.b.call.return_value['code']=206
  self.assertIn(b'206',self.get('/sdkjs/word/sdk-all.js',hdr=h));self.assertFalse(self.server.assets.items)
 def test_parser_defect(self):
  h=object.__new__(docs.Gateway);h.server=self.server;h.rfile=io.BytesIO(b'GET /sdkjs/word/sdk-all.js HTTP/1.1\r\nHost: 192.168.10.1:8000\r\nBadHeader\r\nContent-Length: 9\r\n\r\n');h.wfile=io.BytesIO();h.handle_one_request();self.assertIn(b'403',h.wfile.getvalue());self.assertTrue(h.close_connection)
 def test_duplicate_directives(self):
  import docs_node
  from unittest.mock import patch
  for bad in [('Cache-Control','no-store'),('Vary','Cookie')]:
   with patch.object(docs_node.http.client,'HTTPConnection') as conn:
    r=conn.return_value.getresponse.return_value;r.headers.defects=[];r.status=200;r.read.return_value=b'js';r.getheader.return_value='2';r.getheaders.return_value=[bad]+list(self.b.call.return_value['headers'].items());self.b.call.return_value['headers']=docs_node.fetch('/sdkjs/word/sdk-all.js')[1]
    self.get('/sdkjs/word/sdk-all.js');self.assertFalse(self.server.assets.items)
 def test_reject_incomplete_upstream_headers(self):
  import docs_node
  from unittest.mock import patch
  with patch.object(docs_node.http.client,'HTTPConnection') as conn:
   r=conn.return_value.getresponse.return_value;r.headers.defects=[ValueError()];r.status=200;r.getheaders.return_value=[];r.read.return_value=b'js';r.getheader.return_value='2'
   with self.assertRaises(ValueError):docs_node.fetch('/sdkjs/word/sdk-all.js')
   r.read.assert_not_called()
 def test_engine_version_warmup(self):
  ver='/10.0.0-'+'a'*32
  path=ver+'/sdkjs/word/sdk-all.js'
  self.server.assets.prefix=ver
  self.assertIn(b'private, max-age=3600',self.get(path))
  self.assertIn(path.encode(),self.get('/office-assets'))
  self.assertIn(b'no-store',self.get('/office-assets'))
  self.b.auth.assert_not_called()
  self.assertEqual(self.b.call.call_count,1)
  for bad in [path+'?v=1',path.replace('aaa','bbb'),ver+'/cache/files/data/a/a.js',ver+'/web-apps/apps/documenteditor/main/index.html',ver+'/sdkjs/word/../word/sdk-all.js',ver+'/sdkjs/word/other.js']:
   self.assertIn(b'403',self.get(bad))
 def test_no_public_fallback_for_private_version(self):
  self.server.assets.prefix='/10.0.0-'+'a'*32
  path=self.server.assets.prefix+'/sdkjs/word/sdk-all.js'
  self.b.call.return_value['headers']['Cache-Control']='no-store'
  self.assertIn(b'403',self.get(path))
  self.assertFalse(self.server.assets.items)
 def test_current_static_other_than_warm_still_checks_grant(self):
  self.server.assets.prefix='/10.0.0-'+'b'*32
  path=self.server.assets.prefix+'/sdkjs/word/other.js'
  self.b.auth.side_effect=None;self.b.auth.return_value='room'
  self.assertIn(b'max-age=3600',self.get(path,hdr={'Cookie':'__Host-PerimetrDocs=fake'}))
  self.b.auth.assert_called_once()

 def test_keepalive_reads_headers_in_blocks(self):
  import socket
  class Counter(socket.socket):
   calls=0
   def recv_into(self,*args,**kwargs):
    self.calls+=1
    return super().recv_into(*args,**kwargs)
  class Handler(docs.Gateway):
   disable_nagle_algorithm=False
  left,right=socket.socketpair()
  with left,Counter(fileno=right.detach()) as conn:
   conn.settimeout(2);left.settimeout(2)
   request=b'GET /sdkjs/word/sdk-all.js HTTP/1.1\r\nHost: 192.168.10.1:8000\r\nUser-Agent: '+b'a'*500+b'\r\n'
   left.sendall(request+b'\r\n'+request+b'Connection: close\r\n\r\n')
   Handler(conn,('local',0),self.server)
   conn.shutdown(socket.SHUT_WR)
   with left.makefile('rb') as reply:self.assertEqual(reply.read().count(b'HTTP/1.1 200'),2)
   self.assertEqual(self.b.call.call_count,1)
   self.assertLessEqual(conn.calls,4)

 def test_upgrade_preserves_first_frame_and_checks_grant(self):
  import socket
  class Handler(docs.Gateway):
   disable_nagle_algorithm=False
  frame=b'\x81\x82\x01\x02\x03\x04nk'
  for revoked in (False,True):
   with self.subTest(revoked=revoked):
    self.b.auth.reset_mock();self.b.auth.side_effect=['room',PermissionError() if revoked else 'room']
    closed=threading.Event();proc=Mock();out=bytearray()
    proc.stdin.write.side_effect=out.extend;proc.stdin.close.side_effect=closed.set
    def read(_):
     self.assertTrue(closed.wait(2));return b''
    proc.stdout.read1.side_effect=read;self.b.exec.return_value=proc
    left,right=socket.socketpair()
    with left,right:
     left.sendall(b'GET /doc/room/c/ HTTP/1.1\r\nHost: 192.168.10.1:8000\r\nOrigin: https://192.168.10.1:8000\r\nCookie: __Host-PerimetrDocs=fake\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n'+frame)
     left.shutdown(socket.SHUT_WR)
     Handler(right,('local',0),self.server)
     self.assertTrue(closed.is_set());self.assertEqual(self.b.auth.call_count,2)
     self.assertEqual(out.partition(b'\r\n\r\n')[2],b'' if revoked else frame)
