import unittest, tempfile, os, io, json, hashlib, subprocess, sys, errno
from pathlib import Path
from unittest.mock import patch
import docs, test_reconcile as fixtures
from test_versions import export

class Restart(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory();self.addCleanup(tmp.cleanup);self.state=Path(tmp.name).resolve()
        self.raw=export(26,edit={'word/document.xml':b'<Unsent/>'})
    def drop(self,authors=('A',),upload=None):
        start="""import io,os,docs,sys,json
from pathlib import Path
b=object.__new__(docs.Bridge);b.state=Path(sys.argv[1]);users=json.loads(sys.argv[2])
d=dict(file='f',v=1,ext='docx',original_name='old.docx',users={x+'-test':'cap'+x for x in users},submitter=users[-1])
b.preserve(d,io.BytesIO(sys.stdin.buffer.read()),sys.argv[3] or None)
os._exit(73)"""
        p=subprocess.run([sys.executable,'-B','-c',start,str(self.state),json.dumps(authors),upload or ''],input=self.raw)
        self.assertEqual(p.returncode,73);return next(self.state.rglob('*.pending'))
    def fresh(self):
        a=fixtures.Rooms();a.setUp();b=a.b;b.state=self.state;b.restart_files=b.inventory(self.state);self.calls=[];self.saved=[];orig=b.base
        def rpc(op,cap,**kw):
            if op=='restart_begin':
                self.calls.append((cap,kw));return self.answer
            if op=='recovery_chunk':self.saved.append(docs.dec(kw['data']));return dict(offset=len(self.saved[-1]))
            if op=='recovery_finish':return dict(id='copy',version=1,name='ok.docx')
            return orig(op,cap,**kw)
        b.base=rpc;self.answer={'upload':'stage'};return a,b
    def test_crash_reopen(self):
        path=self.drop();a,b=self.fresh();b.restore_pending(b.docs[a.k]);self.assertEqual(self.saved,[self.raw]);self.assertFalse(path.exists());self.assertEqual(self.calls[0][1]['original_name'],'old.docx');self.assertFalse(a.author)
    def test_committed_no_duplicate(self):
        path=self.drop(upload='b'*32);a,b=self.fresh();self.answer=dict(state='committed',version=2);b.restore_pending(b.docs[a.k]);self.assertFalse(path.exists());self.assertFalse(self.saved)
    def test_peer_required_after_restart(self):
        path=self.drop(('A','B'));a,b=self.fresh();b.restore_pending(b.docs[a.k]);self.assertTrue(path.exists());self.assertFalse(self.calls)
        b.start('B');self.assertEqual(self.saved,[self.raw]);self.assertFalse(path.exists());self.assertEqual(self.calls[0][0],'B');self.assertEqual(self.calls[0][1]['peer'],'A')
    def test_damaged_and_foreign(self):
        path=self.drop(('B',));a,b=self.fresh();b.restore_pending(b.docs[a.k]);self.assertFalse(self.calls);self.assertTrue(path.exists())
        path.write_bytes(path.read_bytes().replace(b'old.docx',b'new.docx'));b.start('B');self.assertFalse(self.calls);self.assertTrue(path.exists())
    def test_quota_and_retry(self):
        a=fixtures.Reliability();a.setUp();a.b.state=self.state
        with patch.object(docs,'ESCROW_LIMIT',1,create=True):
            self.assertFalse(a.send(self.raw,1));self.assertEqual(a.commits,0);self.assertEqual(a.b.notice(a.sid),'full')
        self.assertTrue(a.send(self.raw,2));self.assertEqual(a.commits,1);self.assertNotEqual(a.b.notice(a.sid),'full')
    def test_enospc_keeps_old(self):
        path=self.drop();before=path.read_bytes();a=fixtures.Reliability();a.setUp();a.b.state=self.state
        with patch.object(os,'fsync',side_effect=OSError(errno.ENOSPC,'full')):
            self.assertFalse(a.send(self.raw,1));self.assertEqual(a.commits,0);self.assertEqual(a.b.notice(a.sid),'full')
        self.assertEqual(path.read_bytes(),before);self.assertFalse(list(self.state.rglob('*.partial')))
    def test_partial_and_legacy(self):
        d=self.state/'pending-docs';d.mkdir(mode=0o700)
        partial=d/('b'*32+'.partial');partial.write_bytes(b'broken')
        old=d/('a'*32+'.pending');old.write_bytes(b'legacy')
        a,b=self.fresh();b.preserve(a.b.docs[a.k],io.BytesIO(self.raw),None)
        self.assertEqual(old.read_bytes(),b'legacy');self.assertFalse(partial.exists());self.assertEqual(len(list(d.glob('*.pending'))),2)
    def test_complete_partial(self):
        p=self.drop();partial=p.with_name('c'*32+'.partial');p.rename(partial)
        a,b=self.fresh();b.restore_pending(b.docs[a.k]);self.assertEqual(self.saved,[self.raw]);self.assertFalse(partial.exists())
    def test_duplicate_after_unknown(self):
        import test_safety
        o=test_safety.Outcomes();o.setUp();self.addCleanup(o.doCleanups);o.outcome='unknown'
        self.assertFalse(o.case.send(o.raw,1));self.assertFalse(o.case.send(export(28),2,2))
        self.assertEqual(len(list(o.b.state.rglob('*.pending'))),1)
    def test_supersede(self):
        import test_safety
        o=test_safety.Outcomes();o.setUp();self.addCleanup(o.doCleanups);seen=[];orig=o.b.base
        def rpc(op,cap,**kw):
            if op=='recovery_begin':seen.append(kw.get('original_upload'))
            return orig(op,cap,**kw)
        o.b.base=rpc;self.assertTrue(o.case.send(o.raw,1));self.assertEqual(seen,['u'])
    def test_key_failure_no_truncation(self):
        a,b=self.fresh();doc=b.docs[a.k]
        (self.state/'pending-docs').mkdir(mode=0o700,exist_ok=True)
        with patch.object(os,'fsync',side_effect=OSError(errno.ENOSPC,'full')):
            with self.assertRaises(OSError):b.preserve(doc,io.BytesIO(self.raw),None)
        self.assertFalse((self.state/'docs-recovery.key').exists());b.preserve(doc,io.BytesIO(self.raw),None)
        self.assertTrue(doc['escrow'].is_file())
    def test_unrelated_not_blocked(self):
        p=self.drop(('B',));p.write_bytes(b'bad');a,b=self.fresh();b.restore_pending(b.docs[a.k]);self.assertFalse(b.docs[a.k].get('restart_blocked'));self.assertTrue(p.exists())
    def test_torn_counts(self):
        d=self.state/'pending-docs';d.mkdir(mode=0o700);(d/'orphan.incomplete').write_bytes(b'z'*4096)
        a,b=self.fresh()
        with patch.object(docs,'ESCROW_LIMIT',4096):
            with self.assertRaises(OSError):b.preserve(b.docs[a.k],io.BytesIO(self.raw),None)
    def test_failed_begin_retry_same_parts(self):
        a=fixtures.Reliability();a.setUp();b=a.b;b.state=self.state;orig=b.base
        def outage(op,cap,**kw):
            if op=='begin':raise TimeoutError()
            return orig(op,cap,**kw)
        b.base=outage;self.assertFalse(a.send(self.raw,1));b.base=orig
        self.assertTrue(a.send(export(28,edit={'word/document.xml':b'<Unsent/>'}),2));self.assertEqual(a.commits,1)
        self.assertEqual(len(b.inventory(self.state)),0)
    def test_quota_net_replacement(self):
        a,b=self.fresh();doc=b.docs[a.k];b.preserve(doc,io.BytesIO(self.raw),None)
        with patch.object(docs,'ESCROW_LIMIT',doc['escrow'].stat().st_size+48):
            b.preserve(doc,io.BytesIO(self.raw),'d'*32)
        self.assertEqual(b.restart_record(doc['escrow'])[0]['upload'],'d'*32)
    def test_directory_sync_retry(self):
        a=fixtures.Reliability();a.setUp();b=a.b;b.state=self.state;orig=b.base;seq=iter(['u','v'])
        def base(op,cap,**kw):
            if op=='begin':return dict(upload=next(seq))
            return orig(op,cap,**kw)
        b.base=base;b.record_key();(self.state/'pending-docs').mkdir(mode=0o700)
        with patch.object(b,'sync_dir',side_effect=OSError(errno.ENOSPC,'full')):
            self.assertFalse(a.send(self.raw,1));self.assertEqual(a.commits,0)
        self.assertTrue(a.send(self.raw,2));self.assertEqual(a.commits,1);self.assertFalse(b.inventory(self.state))
    def test_fresh_grant_in_same_process(self):
        a,b=self.fresh();doc=b.docs[a.k];b.preserve(doc,io.BytesIO(self.raw),None);doc['closed']=True
        b.start('A');self.assertEqual(len(self.saved),1);self.assertFalse(doc['escrow'].exists())
    def test_parent_sync_retry(self):
        a,b=self.fresh();doc=b.docs[a.k];directory=self.state/'pending-docs';directory.mkdir(mode=0o700,exist_ok=True)
        with patch.object(b,'sync_dir',side_effect=OSError(errno.ENOSPC,'full')):
            with self.assertRaises(OSError):b.preserve(doc,io.BytesIO(self.raw),None)
        with patch.object(b,'sync_dir',wraps=b.sync_dir) as sync:
            b.preserve(doc,io.BytesIO(self.raw),None);sync.assert_any_call(self.state)
    def test_check_down_on_final(self):
        a=fixtures.Reliability();a.setUp();b=a.b;b.state=self.state;orig=b.base
        def outage(op,cap,**kw):
            if op=='check':raise ConnectionRefusedError()
            return orig(op,cap,**kw)
        b.base=outage;self.assertFalse(a.send(self.raw,1,2));self.assertEqual(a.commits,0)
        self.assertEqual(len(b.inventory(self.state)),1);self.assertEqual(b.restart_record(b.inventory(self.state)[0])[1],self.raw)
