import io, unittest, socket, struct, secrets, zipfile, time
from unittest.mock import patch
import office as o
import private_pg as pg

class OfficeTests(unittest.TestCase):
    def test_requirements(self):
        for mem,space in [(None,80),(4,80),(6,3),(6,None)]:
            with self.assertRaises(pg.Refused):
                o.resources(mem and mem*2**30,space and space*2**30)
        o.resources(7*2**30,55*2**30)

    def test_source(self):
        for fmt,data in [(b'W',b'PK'),(b'P',b'html'),(b'W',b'%PDF-1.6'),(b'X',b'PK\x03\x04'),(b'?',b'%PDF-1.4')]:
            with self.assertRaises(ValueError):o.validate(fmt,data)

    def test_bad_reply(self):
        for data in [b'',b'{}',b'PK',b'html']:
            with self.assertRaises(ValueError):o.images(data)
        for file in ['../page1.png','page1.png','page500.png','page1.jpg']:
            z=io.BytesIO()
            with zipfile.ZipFile(z,'w') as w:w.writestr(file,b'not an image')
            with self.assertRaises(ValueError):o.images(z.getvalue())

    def test_frame(self):
        def request(server,payload):
            with socket.create_connection(server.server_address,timeout=3) as sock:
                sock.sendall(struct.pack('>I',len(payload))+payload);sock.shutdown(socket.SHUT_WR)
                res=sock.recv(100);return res
        with o.bridge(lambda code,body:b'OK') as srv:
            self.assertEqual('127.0.0.1',srv.server_address[0]);self.assertEqual(len(srv.key),64)
            self.assertNotIn(b'OK',request(srv,b'a'*64+b'P%PDF-1.7'))
            self.assertEqual(request(srv,srv.key+b'P%PDF-1.7'),b'\x00\x00\x00\x02OK')

    def test_missing_engine(self):
        with patch.object(o,'docker',side_effect=pg.Refused('missing')):
            with self.assertRaises(pg.Refused):
                with o.service():self.fail('started without ONLYOFFICE')

    @unittest.skipUnless(__import__('os').name == 'posix','Linux image worker')
    def test_isolated_cache(self):
        import tempfile,office_worker as worker
        from pathlib import Path
        for fail in (True,False):
            with tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp);cache=root/'files';cache.mkdir()
                foreign=cache/'other';foreign.mkdir();(foreign/'keep').write_bytes(b'keep')
                def operation(kind,body):
                    job=cache/'data'/('conv_'+'a'*43);job.mkdir(parents=True)
                    (job/'origin.pdf').write_bytes(body)
                    (job/'output.zip').write_bytes(b'preview')
                    if fail:raise ValueError('conversion')
                    return b'preview'
                if fail:
                    with self.assertRaises(ValueError):worker.isolated('pdf',b'qa',cache,operation)
                else:self.assertEqual(worker.isolated('pdf',b'qa',cache,operation),b'preview')
                self.assertEqual(list((cache/'data').iterdir()),[])
                self.assertEqual((foreign/'keep').read_bytes(),b'keep')
                (cache/'data').rmdir();(cache/'data').symlink_to(foreign, target_is_directory=True)
                with self.assertRaises((ValueError,OSError)):worker.isolated('pdf',b'qa',cache,self.fail)
                self.assertEqual((foreign/'keep').read_bytes(),b'keep')

    def test_timeout_removes_only_verified_launch(self):
        import subprocess
        calls=[]
        tag='c'*32
        cid='1'*64
        def run(*args, **kwargs):
            calls.append(args)
            if args[0]=='info':return b'linux aarch64 8589934592 4'
            if args[0]=='image':return b'image'
            if args[0]=='run':raise subprocess.TimeoutExpired('run',45)
            if args[0]=='ps':
                self.assertIn('label=perimetr.office='+tag,args)
                return (cid+'\n').encode()
            if args[0]=='inspect':return tag.encode()
            return b''
        with patch.object(o,'docker',return_value=run),patch.object(o.secrets,'token_hex',return_value=tag):
            with self.assertRaises(subprocess.TimeoutExpired):
                with o.service():self.fail('started after timeout')
        self.assertIn(('stop','-t','8',cid),calls)
    def test_fonts_before_editor(self):
        # Stock image forces generation when AllFonts.js is missing. Its
        # normal post-start generation restarts the server under active users.
        self.assertIn('documentserver-generate-allfonts.sh',o.LEASE)
        self.assertLess(o.LEASE.index('documentserver-generate-allfonts.sh'),o.LEASE.index('run-document-server.sh'))
        self.assertIn('GENERATE_FONTS',o.LEASE)
        self.assertIn('AllFonts.js',o.LEASE)

    def launch(self,themes):
        calls=[];cid='1'*64;tag='c'*32
        image='onlyoffice/documentserver@sha256:'+o.IMAGES['x86_64']
        def run(*args,body=None,**kw):
            calls.append((args,body))
            if args[0]=='run':return cid.encode()
            if args[0]=='inspect' and len(args)==2:
                return __import__('json').dumps([dict(Id=cid,Mounts=[],Config=dict(Image=image,Labels={'perimetr.office':tag}),
                    HostConfig=dict(NetworkMode='none',Privileged=False,PortBindings={}))]).encode()
            if args[0]=='inspect':return tag.encode()
            if 'http://127.0.0.1/healthcheck' in args:return b'true'
            return b''
        with patch.object(o,'themes',return_value=themes),patch.object(o.secrets,'token_hex',return_value=tag):
            with o.service(run,image,live=True) as got:self.assertEqual(got,cid)
        return cid,calls

    def test_packaged_themes_are_unpacked_before_the_editor_starts(self):
        cid,calls=self.launch(b'tar')
        args=[a for a,_ in calls]
        self.assertIn('PERIMETR_THEMES=1',args[0])
        unpack=next(i for i,(a,body) in enumerate(calls) if body==b'tar')
        ready=args.index(('exec',cid,'/usr/bin/touch','/run/perimetr-themes'))
        self.assertLess(unpack,ready)
        self.assertLess(ready,next(i for i,a in enumerate(args) if 'http://127.0.0.1/healthcheck' in a))

    def test_without_packaged_themes_the_image_generates_them(self):
        _,calls=self.launch(None)
        self.assertNotIn('PERIMETR_THEMES=1',calls[0][0])
        self.assertFalse(any('/run/perimetr-themes' in a for a,_ in calls))

    def test_themes_belong_to_one_exact_image(self):
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp).resolve();digest=o.IMAGES['x86_64']
            (root/('office-themes-'+digest[:16]+'.tar')).write_bytes(b'tar')
            with patch.object(o,'ROOT',root):
                self.assertEqual(o.themes('onlyoffice/documentserver@sha256:'+digest),b'tar')
                self.assertIsNone(o.themes('onlyoffice/documentserver@sha256:'+o.IMAGES['aarch64']))
