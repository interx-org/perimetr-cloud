import json, tempfile, unittest, os, time, socket, ssl
from pathlib import Path
from unittest.mock import patch
import cloud, private_pg as pg

class Named(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory();self.addCleanup(tmp.cleanup)
        self.d=Path(tmp.name).resolve();self.profile=self.d/'profile'

    def test_prepare(self):
        t=cloud.named_tls
        profile=t.prepare(self.profile,'office.example.test','192.168.5.4','192.168.5.2',8443)
        self.assertRegex(profile.name,r'^p-[0-9a-f]{24}\.office\.example\.test$')
        self.assertEqual(t.load(self.profile),profile)
        self.assertEqual(profile.url,'https://'+profile.name+':8443/')
        self.assertEqual((self.profile/'lan.hosts').read_text().strip(),'192.168.5.4 '+profile.name)
        self.assertEqual((self.profile/'grant.conf').read_text().strip(),f'grant {profile.name}. name _acme-challenge.{profile.name}. TXT;')
        self.assertNotIn('secret', (self.profile/'profile.json').read_text())
        with self.assertRaises((FileExistsError,pg.Refused)):t.prepare(self.profile,'office.example.test','192.168.5.4','192.168.5.2',8443)
        for bad in ['local','cloud/A.ru','a.123','foo..ru','a.ru\n','*.a.ru','bad-.test']:
            with self.assertRaises(pg.Refused):t.prepare(self.d/'other',bad,'192.168.5.4','192.168.5.2',8443)
        self.assertFalse((self.d/'other').exists())

    def test_scoped_issuer(self):
        t=cloud.named_tls
        p=t.prepare(self.profile,'office.example.test','192.168.5.4','192.168.5.2',8443)
        cmd,env=t.order(self.profile,p)
        self.assertIn('dnsupdate',cmd);self.assertEqual(cmd[cmd.index('--domains')+1],p.name)
        self.assertNotIn('--http',cmd);self.assertNotIn('--tls',cmd)
        self.assertEqual(env['DNSUPDATE_TSIG_FILE'],str(self.profile/'dns.key'))
        self.assertEqual(env['LEGO_DISABLE_CNAME_SUPPORT'],'true')
        self.assertFalse(any('PASSWORD' in k or 'SECRET' in k for k in env))
        (self.profile/'dns.key').write_text('invalid')
        with self.assertRaises(pg.Refused):t.order(self.profile,p)

    def test_deadlines(self):
        t=cloud.named_tls
        self.assertEqual(t.renew_at(0,90*t.DAY),60*t.DAY)
        self.assertEqual(t.renew_at(0,6*t.DAY),3*t.DAY)
        self.assertEqual(t.renew_at(0,45*t.DAY),30*t.DAY)
        self.assertFalse(t.due(0,90*t.DAY,59*t.DAY))
        self.assertTrue(t.due(0,90*t.DAY,61*t.DAY))
        self.assertTrue(t.due(0,90*t.DAY,91*t.DAY))

    def test_exact_name_and_dates(self):
        t=cloud.named_tls
        with patch.object(socket,'getaddrinfo',return_value=[(2,1,6,'',('10.0.0.4',0))]):
            p=t.Profile('p-'+'0'*24+'.example.test','10.0.0.4','10.0.0.2',8443)
            t.check_dns(p)
        for wrong in ['127.0.0.1','10.0.0.5','8.8.8.8','::1']:
            with patch.object(socket,'getaddrinfo',return_value=[(2,1,6,'',(p.ip,0)),(2,1,6,'',(wrong,0))]):
                with self.assertRaises(pg.Refused):t.check_dns(p)
        cloud.make_cert(self.d,p.ip)
        with self.assertRaises((pg.Refused,ssl.SSLError)):
            t.validate(self.d,p,ssl.create_default_context(cafile=str(self.d/'ca.crt')))

    def test_alert(self):
        t=cloud.named_tls
        (self.d/'data').mkdir()
        t.notify(self.d,'renewal_failed',1800000000)
        self.assertEqual(json.loads((self.d/'data/https-status.json').read_bytes()),dict(status='renewal_failed',expires=time.strftime('%Y-%m-%d',time.gmtime(1800000000))))
        with self.assertRaises(pg.Refused):t.notify(self.d,'raw provider output',1800000000)

    def test_rollover(self):
        t=cloud.named_tls
        latest=t.Pair(self.d/'next',100,200,'new')
        old=t.Pair(self.d/'old',10,130,'old')
        self.assertTrue(t.better(old,latest,110))
        self.assertFalse(t.better(old,old,110))
        self.assertFalse(t.better(old,latest,202))
        self.assertFalse(t.better(old,latest,80))
        self.assertFalse(t.better(latest,old,110))
        with t.exclusive(self.d):
            with self.assertRaises((pg.Refused,OSError)):
                with t.exclusive(self.d):self.fail('second issuer')
        with t.exclusive(self.d):pass

    def test_fixed_port(self):
        with socket.socket() as sock:
            sock.bind(('127.0.0.1',0));port=sock.getsockname()[1]
            with self.assertRaises(pg.Refused):cloud.web_port('127.0.0.1',port,fixed=True)

    def test_existing_offline(self):
        t=cloud.named_tls
        p=t.prepare(self.profile,'office.example.test','10.1.1.1','10.1.1.2',8443)
        state=self.d/'state';state.mkdir();(state/'data').mkdir()
        plan=t.Plan(self.profile,p,state)
        now=time.time();pair=t.Pair(self.profile/'pair-0123456789abcdef',now-200,now+1000,'abc')
        with patch.object(t,'validate',return_value=pair),patch.object(t,'issue',side_effect=TimeoutError()) as acme:
            plan.commit(pair);self.assertEqual(plan.initial(),pair);acme.assert_not_called()
            self.assertIsNone(plan.refresh(pair));acme.assert_not_called()
            with patch.object(t,'due',return_value=True):
                self.assertIsNone(plan.refresh(pair));acme.assert_called_once()
            self.assertEqual(json.loads((state/'data/https-status.json').read_bytes())['status'],'renewal_failed')
            self.assertEqual(plan.initial(),pair)
        (self.profile/'active').write_text('../../other')
        with self.assertRaises(pg.Refused):plan.initial()

    def test_name_downgrade(self):
        t=cloud.named_tls
        p=t.Profile('p-'+'0'*24+'.example.test','10.0.0.4','10.0.0.2',8443)
        with self.assertRaises(pg.Refused):t.match({'dns':p.name},None)
        with self.assertRaises(pg.Refused):t.match({},p)
        with self.assertRaises(pg.Refused):t.match({'dns':p.name,'port':8444,'host':p.ip},p)
        t.match({'dns':p.name,'port':8443,'host':p.ip},p)

    def test_reload_rollback(self):
        t=cloud.named_tls
        state=self.d; (state/'data').mkdir()
        plan=t.Plan(state,None,state)
        now=time.time();a=t.Pair(state/'pair-0000000000000001',now-200,now+1000,'abc')
        b=t.Pair(state/'pair-0000000000000002',now-2,now+1800,'def')
        plan.commit(a)
        with patch.object(cloud,'serve_once',side_effect=[b,pg.Refused('cannot start'),RuntimeError('test ended')]) as run:
            with self.assertRaisesRegex(RuntimeError,'test ended'):cloud.rotate(plan,a,lambda active,ready:cloud.serve_once(active,ready))
            self.assertEqual([x.args[0] for x in run.call_args_list],[a,b,a]);self.assertEqual((state/'active').read_text(),a.path.name)
        self.assertEqual(json.loads((state/'data/https-status.json').read_bytes())['status'],'rollback')

    @unittest.skipIf(pg.WIN,'OpenSSL paths on Unix')
    def test_ca_dir_only(self):
        t=cloud.named_tls
        defaults=ssl.get_default_verify_paths()._replace(openssl_cafile='/missing-file',openssl_capath=str(self.d))
        with patch.object(ssl,'get_default_verify_paths',return_value=defaults):
            ctx=t.trust();self.assertEqual(ctx.verify_mode,ssl.CERT_REQUIRED);self.assertTrue(ctx.check_hostname)
        with patch.object(ssl,'get_default_verify_paths',return_value=defaults._replace(openssl_capath=None)):
            with self.assertRaises(pg.Refused):t.trust()

    def test_transient_rollback_retry(self):
        t=cloud.named_tls
        state=self.d; (state/'data').mkdir()
        plan=t.Plan(state,None,state)
        now=time.time();a=t.Pair(state/'pair-0000000000000001',now-200,now+1000,'abc')
        b=t.Pair(state/'pair-0000000000000002',now-2,now+1800,'def')
        plan.commit(a)
        with patch.object(cloud.time,'sleep'),patch.object(cloud,'serve_once',side_effect=[b,pg.Refused('cannot start'),pg.Refused('port busy'),RuntimeError('test ended')]) as run:
            with self.assertRaisesRegex(RuntimeError,'test ended'):cloud.rotate(plan,a,lambda active,ready:cloud.serve_once(active,ready))
            self.assertEqual([x.args[0] for x in run.call_args_list],[a,b,a,a])
