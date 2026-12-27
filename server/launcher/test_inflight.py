import tempfile,unittest,os,errno
from pathlib import Path
from unittest.mock import patch
import docs,test_reconcile as fix
from test_versions import export

class Prefix(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory();self.addCleanup(tmp.cleanup);self.state=Path(tmp.name).resolve()
        self.data=export(22,edit={'word/document.xml':b'<power/>','media/raw':b'q'*(docs.BLOCK*2)})
        self.fresh()
    def fresh(self):
        a=self.a=fix.Reliability();a.setUp();b=self.b=a.b;b.state=self.state
        b.docs.clear();b.cookies.clear();a.sid,a.cfg=b.start('A');a.k=a.cfg['document']['key'];a.d=b.docs[a.k]
        rpc=b.base
        def base(op,cap,**kw):
            if op=='begin':a.next=b''
            if op=='chunk':
                self.assertEqual(len(a.next),kw['offset']);a.next+=docs.dec(kw['data']);return dict(offset=len(a.next))
            return rpc(op,cap,**kw)
        b.base=base
    def send(self,i,tx='first'):
        a=self.a;offset=i*docs.BLOCK
        self.b.event(dict(op='save',event=i,doc=a.k,users=[a.cfg['editorConfig']['user']['id']],position=11,tx=tx,status=6,total=len(self.data),offset=offset,data=docs.enc(self.data[offset:offset+docs.BLOCK])))
        return a.replies[-1]['ok']
    def blocks(self):return sorted(self.state.rglob('*.prefix'))
    def test_interruption(self):
        self.assertTrue(self.send(0));self.assertTrue(self.send(1));self.assertEqual(len(self.blocks()),2)
        self.assertEqual(self.b.notice(self.a.sid),'incomplete');self.assertEqual(self.a.commits,0)
        self.assertFalse(self.b.inventory(self.state));self.fresh();self.assertEqual(self.b.notice(self.a.sid),'incomplete')
        self.assertFalse(self.send(2));self.assertEqual(self.a.commits,0)
        for i in range(3):self.assertTrue(self.send(i,'replay'))
        self.assertEqual(self.a.commits,1);self.assertEqual(self.a.data,self.data);self.assertFalse(self.blocks());self.assertEqual(self.b.notice(self.a.sid),'live')
    def test_full(self):
        with patch.object(docs,'ESCROW_LIMIT',99):self.assertFalse(self.send(0))
        self.assertEqual(self.b.notice(self.a.sid),'full');self.assertFalse(self.blocks());self.assertEqual(self.a.commits,0)
    def test_bad_prefix_never_spliced(self):
        self.assertTrue(self.send(0));self.assertTrue(self.blocks());p=self.blocks()[0];p.write_bytes(b'bad')
        self.fresh();self.assertFalse(self.send(1));self.assertEqual(self.a.commits,0);self.assertTrue(p.exists())
    def test_private_outage(self):
        with patch.object(self.b,'base',side_effect=TimeoutError()):self.assertTrue(self.send(0))
        self.assertEqual(len(self.blocks()),1);self.assertFalse(self.b.inventory(self.state));self.assertEqual(self.a.commits,0)
    def test_changed_prefix(self):
        self.assertTrue(self.send(0));self.assertTrue(self.blocks());p=self.blocks()[0]
        self.fresh();self.data=export(22,edit={'word/document.xml':b'<other/>','media/raw':b'q'*(docs.BLOCK*2)});self.assertIn(b'<other/>',self.data)
        for i in range(3):self.assertTrue(self.send(i,'new'))
        self.assertTrue(p.exists());self.assertEqual(self.a.data,self.data);self.assertEqual(self.b.notice(self.a.sid),'incomplete')
    def test_bad_zip(self):
        self.data=self.data.replace(b'<power/>',b'<other/>')
        self.assertTrue(self.send(0));self.assertTrue(self.send(1));self.assertFalse(self.send(2))
        self.assertEqual(self.a.commits,0);self.assertEqual(len(self.blocks()),2)
    def test_unknown_membership_change(self):
        self.assertTrue(self.send(0));self.assertTrue(self.send(1))
        self.a.d['users']['B-test']='B'
        self.assertFalse(self.send(2));self.assertEqual(self.a.commits,0)
    def test_quota_retry(self):
        self.assertTrue(self.send(0));p=self.blocks()[0];old=p.read_bytes()
        with patch.object(docs,'ESCROW_LIMIT',len(old)):
            self.assertFalse(self.send(1));self.assertEqual(p.read_bytes(),old)
        self.assertEqual(self.a.commits,0);self.assertEqual(self.b.notice(self.a.sid),'full')
        for i in range(3):self.assertTrue(self.send(i,'another'))
        self.assertEqual(self.a.commits,1);self.assertFalse(self.blocks())
    def test_retained_membership_change(self):
        with patch.object(self.b,'base',side_effect=TimeoutError()):
            self.assertTrue(self.send(0));self.assertTrue(self.send(1));self.a.d['users']['B-test']='B'
            self.assertFalse(self.send(2))
        self.assertFalse(self.b.inventory(self.state));self.assertEqual(len(self.blocks()),2)
    def test_retained_no_leaked_prefix(self):
        with patch.object(self.b,'base',side_effect=TimeoutError()):
            self.assertTrue(self.send(0));self.assertTrue(self.send(1));self.assertFalse(self.send(2))
        self.assertEqual(len(self.b.inventory(self.state)),1);self.assertFalse(self.blocks())
    def test_shared_chain(self):
        def make(value):return export(22,edit={'media/raw':b'q'*docs.BLOCK,'media/extra':value*docs.BLOCK})
        self.data=make(b'a');self.assertTrue(self.send(0));self.assertTrue(self.send(1));prior=set(self.blocks())
        self.fresh();self.assertEqual(self.data[:docs.BLOCK],make(b'b')[:docs.BLOCK]);self.assertNotEqual(self.data[docs.BLOCK:2*docs.BLOCK],make(b'b')[docs.BLOCK:2*docs.BLOCK]);self.data=make(b'b')
        for i in range(3):self.assertTrue(self.send(i,'new'))
        self.assertTrue(prior<=set(self.blocks()));self.assertEqual(self.b.notice(self.a.sid),'incomplete')
    def test_bad_reference(self):
        import json
        self.assertTrue(self.send(0));self.assertTrue(self.send(1));prior=set(self.blocks())
        for p in prior:
            h,raw=p.read_bytes().split(b'\n',1);info=json.loads(h)
            if info[8]:
                info[8]='';p.write_bytes(json.dumps(info).encode()+b'\n'+raw)
        self.fresh();self.assertTrue(self.send(0));self.assertTrue(self.blocks())
        self.b.retire_prefixes(self.a.d,dict(doc=self.a.k,tx='first',position=11,users=[self.a.cfg['editorConfig']['user']['id']],total=len(self.data),status=6,offset=docs.BLOCK))
        self.assertTrue(prior<=set(self.blocks()))
    def test_orphan(self):
        with self.assertRaises(ValueError):
            self.b.retain_only(self.a.d,dict(doc=self.a.k,tx='x',position=11,users=list(self.a.d['users']),total=len(self.data),status=6,offset=docs.BLOCK))
    def test_cleanup_retry_after_restart(self):
        with patch.object(self.b,'base',side_effect=TimeoutError()),patch.object(self.b,'prune_chain',side_effect=OSError()):
            self.assertTrue(self.send(0));self.assertTrue(self.send(1));self.assertFalse(self.send(2))
        records=self.b.inventory(self.state);self.assertEqual(len(records),1);self.assertEqual(len(self.blocks()),2)
        def reopen(fail):
            a=fix.Reliability();a.setUp();b=a.b;b.state=self.state;b.docs.clear();b.cookies.clear();orig=b.base
            def rpc(op,cap,**kw):
                if op=='restart_begin':return dict(id='recovered',name='copy.docx',version=1)
                return orig(op,cap,**kw)
            b.base=rpc
            if fail:
                with patch.object(b,'prune_chain',side_effect=OSError()):b.start('A')
            else:b.start('A')
        reopen(True);self.assertTrue(records[0].exists());reopen(False);self.assertFalse(self.blocks());self.assertFalse(records[0].exists())
