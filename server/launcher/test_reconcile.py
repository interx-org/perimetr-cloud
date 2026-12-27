import docs,unittest,hashlib,time,io,threading,contextlib
from test_versions import export
from types import SimpleNamespace

class Reliability(unittest.TestCase):
    def setUp(self):
        b=self.b=object.__new__(docs.Bridge)
        b.docs={};b.cookies={};b.mutex=threading.RLock();b.call=lambda op,**kw:kw
        self.head=1;self.data=export(10);self.commits=0;self.down=False;self.rights=True
        def rpc(op,cap,**kw):
            if not self.rights:raise PermissionError()
            if op=='info' and self.down:raise TimeoutError()
            if op in ('info','check'):return dict(version=self.head,edit=True,id='f',size=len(self.data),name='t.docx',user=cap,label='Test')
            if op=='read':return dict(data=docs.enc(self.data))
            if op=='begin':return dict(upload='u')
            if op=='chunk':self.next=docs.dec(kw['data']);return dict(offset=len(self.next))
            if op=='finish':
                self.assertEqual(self.head,kw['expected']);self.head+=1;self.commits+=1;self.data=self.next
                if self.down:raise TimeoutError()
                return dict(version=self.head)
            if op in ('release','abandon','opened'):return dict(ok=True)
            raise AssertionError(op)
        b.base=rpc
        self.sid,self.cfg=b.start('A');self.k=self.cfg['document']['key'];self.d=b.docs[self.k]; self.replies=[];b.emit=self.replies.append
    def send(self,data,pos,status=6,who=None):
        self.b.event(dict(op='save',event=pos,doc=self.k,users=[who or self.cfg['editorConfig']['user']['id']],position=pos,tx=str(pos),status=status,total=len(data),offset=0,data=docs.enc(data)))
        return self.replies[-1]['ok']
    def uncertain(self):
        self.down=True;self.assertFalse(self.send(export(20,edit={'word/document.xml':b'<B/>'}),1));self.assertEqual(self.head,2);self.down=False
    def test_finish_conflict_rescues_validated_stream(self):
        orig=self.b.base;copies=[]
        def rpc(op,cap,**kw):
            if op=='finish':raise docs.HeadConflict()
            if op=='recovery_begin':return dict(upload='recovery')
            if op=='recovery_chunk':copies.append(docs.dec(kw['data']));return dict(offset=len(copies[-1]))
            if op=='recovery_finish':return dict(id='copy',version=1)
            return orig(op,cap,**kw)
        self.b.base=rpc;buf=export(26)
        self.assertTrue(self.send(buf,1,2));self.assertEqual(copies,[buf]);self.assertEqual(self.commits,0)
    def test_invalid_export_does_not_latch_recovery(self):
        orig=self.b.base
        def conflict(op,cap,**kw):raise docs.HeadConflict()
        self.b.base=conflict;self.assertFalse(self.send(b'bad',1));self.b.base=orig
        self.assertTrue(self.send(export(26),2));self.assertEqual(self.commits,1)
    def test_ambiguous_finish_then_rename_never_publishes_copy(self):
        orig=self.b.base;calls=[]
        def rpc(op,cap,**kw):
            calls.append(op)
            if op=='finish':raise TimeoutError()
            if op=='info':raise docs.HeadConflict()
            return orig(op,cap,**kw)
        self.b.base=rpc
        self.assertFalse(self.send(export(26),1));self.assertNotIn('recovery_begin',calls)
        self.assertIn('uncertain',self.d)
    def test_lost_finish_then_rename_during_digest(self):
        orig=self.b.base
        def rpc(op,cap,**kw):
            if op=='read':raise docs.HeadConflict()
            if op=='finish':orig(op,cap,**kw);raise TimeoutError()
            return orig(op,cap,**kw)
        self.b.base=rpc
        self.assertFalse(self.send(export(26),1));self.assertIn('uncertain',self.d)
        self.b.base=orig;self.assertEqual(self.b.auth(self.sid),self.k);self.assertEqual(self.d['v'],2)
    def test_followup(self):
        self.uncertain();self.assertEqual(self.b.auth(self.sid),self.k);self.assertEqual(self.d['v'],2)
        self.assertTrue(self.send(export(22,edit={'word/document.xml':b'<B/>'}),2));self.assertEqual(self.commits,1)
        self.assertTrue(self.send(export(24,edit={'word/document.xml':b'<C/>'}),3,2));self.assertEqual(self.commits,2)
    def test_direct_retry(self):
        self.uncertain();self.assertTrue(self.send(export(26,edit={'word/document.xml':b'<B/>'}),2,2));self.assertEqual(self.commits,1)
    def test_other_bytes_rejected(self):
        self.uncertain();self.data=export(20,edit={'word/document.xml':b'<Z/>'});self.assertFalse(self.send(export(26),2));self.assertEqual(self.commits,1)
    def test_revocation(self):
        self.uncertain();self.rights=False;self.assertFalse(self.send(export(26),2));self.assertEqual(self.commits,1)
    def test_truncated_reply(self):
        b=self.b;b.proc=SimpleNamespace(stdout=io.BytesIO(b'{"i":"unfinished"'));event=threading.Event();b.pending={'1':(event,{})}
        with contextlib.redirect_stdout(io.StringIO()) as out:b.reader()
        self.assertTrue(event.is_set());self.assertNotIn('unfinished',out.getvalue());self.assertFalse(b.pending['1'][1].get('ok'))

class Rooms(unittest.TestCase):
    def setUp(self):
        b=self.b=object.__new__(docs.Bridge);b.docs={};b.cookies={};b.mutex=threading.RLock();b.coedit=True
        b.call=lambda op,**kw:kw;b.digest=lambda *x:b'orig';self.denied=set();self.author=[];self.head=1
        def rpc(op,cap,**kw):
            if cap in self.denied:raise PermissionError()
            if op in ('info','check'):return dict(version=self.head,edit=cap!='R',id='f',size=5,name='test.docx',user=cap,label='Test')
            if op=='begin':return dict(upload='u')
            if op=='chunk':return dict(offset=len(docs.dec(kw['data'])))
            if op=='finish':self.head+=1;self.author.append(cap);return dict(version=self.head)
            if op in ('release','abandon','opened'):return dict(ok=True)
            raise AssertionError(op)
        b.base=rpc;self.r=[];b.emit=self.r.append
        self.s,self.a=b.start('A');self.k=self.a['document']['key'];b.socket_change(self.k,1)
    def send(self,cfg,n):
        buf=export(14,edit={'word/document.xml':f'<edit n="{n}"/>'.encode()})
        self.b.event(dict(op='save',event=n,doc=self.k,users=[cfg['editorConfig']['user']['id']],position=n,tx=str(n),status=6,total=len(buf),offset=0,data=docs.enc(buf)))
        return self.r[-1]['ok']
    def test_share_authorship_and_revoke(self):
        t,c=self.b.start('B');self.assertEqual(c['document']['key'],self.k)
        _,r=self.b.start('R');self.assertNotEqual(r['document']['key'],self.k)
        self.assertFalse(self.send(r,1)); self.assertTrue(self.send(c,2));self.assertTrue(self.send(self.a,3));self.assertEqual(self.author,['B','A'])
        self.assertEqual(self.b.auth(t),self.k);self.denied.add('B');self.assertFalse(self.send(self.a,4));self.assertEqual(self.head,3)
        with self.assertRaises((PermissionError,ValueError)):self.b.auth(t)
    def test_peer_bound_at_finish(self):
        _,peer=self.b.start('B');orig=self.b.base;finishes=[]
        def rpc(op,cap,**kw):
            if op=='finish':finishes.append((cap,kw.get('peer')))
            return orig(op,cap,**kw)
        self.b.base=rpc
        self.assertTrue(self.send(peer,1)); self.assertTrue(self.send(self.a,2))
        self.assertEqual(finishes,[('B','A'),('A','B')])
    def test_submitter_downgraded_during_finish(self):
        _,peer=self.b.start('B');orig=self.b.base;downgraded=[]
        def rpc(op,cap,**kw):
            if op=='finish':downgraded.append(cap);raise PermissionError()
            reply=orig(op,cap,**kw)
            if cap in downgraded:reply['edit']=False
            return reply
        self.b.base=rpc;self.assertFalse(self.send(peer,1))
        _,new=self.b.start('C');self.assertNotEqual(new['document']['key'],self.k)
        self.assertFalse(self.send(self.a,2));self.assertEqual(self.author,[])
    def test_peer_downgraded_during_finish(self):
        _,peer=self.b.start('B');orig=self.b.base;downgraded=[]
        def rpc(op,cap,**kw):
            if op=='finish':downgraded.append(kw['peer']);raise PermissionError()
            reply=orig(op,cap,**kw)
            if cap in downgraded:reply['edit']=False
            return reply
        self.b.base=rpc;self.assertFalse(self.send(peer,1))
        self.assertEqual(downgraded,['A'])
        _,new=self.b.start('C');self.assertNotEqual(new['document']['key'],self.k)
        self.assertFalse(self.send(self.a,2));self.assertEqual(self.author,[])
    def test_rename_after_recovery_preserves_callback(self):
        self.b.docs[self.k]['recovering']=True
        self.test_rename_before_join_preserves_callback()
    def test_rename_before_join_preserves_callback(self):
        orig=self.b.base
        def rpc(op,cap,**kw):
            if op=='check' and cap=='A':raise docs.HeadConflict()
            return orig(op,cap,**kw)
        self.b.base=rpc;_,new=self.b.start('C')
        self.assertFalse(self.b.docs[self.k]['closed']);self.assertNotEqual(new['document']['key'],self.k)
    def test_immediate_reopen_without_old_traffic(self):
        self.b.start('B');self.denied.add('B');_,new=self.b.start('C')
        self.assertNotEqual(new['document']['key'],self.k);self.assertFalse(self.send(self.a,1))
    def test_stale_writer_retained_for_callback(self):
        b=self.b;b.coedit=False;orig=b.base
        def rpc(op,cap,**kw):
            if op=='check' and cap=='A':raise docs.HeadConflict()
            return orig(op,cap,**kw)
        b.base=rpc;_,new=b.start('C')
        self.assertFalse(b.docs[self.k]['closed']);self.assertNotEqual(new['document']['key'],self.k)
    def test_owner_reopens_cleanly_after_peer_revocation(self):
        _,peer=self.b.start('B');self.denied.add('B')
        with self.assertRaises(PermissionError):self.b.auth(self.s)
        _,new=self.b.start('C')
        self.assertNotEqual(new['document']['key'],self.k)
        self.assertFalse(self.send(peer,1));self.assertEqual(self.author,[])
    def test_no_join_to_recovery(self):
        self.b.docs[self.k]['recovering']=True
        with self.assertRaises(ValueError):self.b.start('B')
        self.assertEqual(len(self.b.docs[self.k]['users']),1)
    def test_join_failure_preserves_writer(self):
        def fail(*a,**kw):raise TimeoutError()
        self.b.call=fail
        with self.assertRaises(TimeoutError):self.b.start('B')
        self.assertEqual(self.b.auth(self.s),self.k);self.assertEqual(list(self.b.docs[self.k]['users'].values()),['A'])
    def test_creator_race(self):
        self.b.docs.clear();self.b.cookies.clear();saved=self.b.call
        def configure(op,**kw):
            self.b.call=saved
            with self.assertRaises(ValueError):self.b.start('B')
            raise TimeoutError()
        self.b.call=configure
        with self.assertRaises(TimeoutError):self.b.start('A')
        self.assertFalse(self.b.cookies)

class Recovery(unittest.TestCase):
    def test_conflict_copy_only(self):
        b=object.__new__(docs.Bridge);b.mutex=threading.RLock();b.cookies={};b.docs={'d':dict(file='f',writer='A',ext='docx',v=1,users={'x':'A'},closed=False,hash=b'orig')}
        out=[];b.emit=out.append;calls=[];buf=export(26)
        def rpc(op,cap,**kw):
            calls.append(op)
            if op=='check':raise docs.HeadConflict()
            if op=='recovery_begin':return dict(upload='u')
            if op=='recovery_chunk':return dict(offset=len(buf))
            if op=='recovery_finish':return dict(version=1,id='new',name='copy.docx')
            if op in ('release','opened'):return {}
            raise AssertionError(op)
        b.base=rpc
        b.event(dict(op='save',event=1,doc='d',users=['x'],position=1,tx='x',status=2,total=len(buf),offset=0,data=docs.enc(buf)))
        self.assertIn('recovery_finish',calls);self.assertNotIn('finish',calls);self.assertEqual(b.docs['d']['v'],1)
        self.assertTrue(b.docs['d']['closed']);self.assertTrue(out[-1]['ok'])

    def test_receipt_reuses_logical_save_after_response_loss(self):
        b=object.__new__(docs.Bridge);b.mutex=threading.RLock();b.cookies={};b.docs={'d':dict(file='f',writer='A',ext='docx',v=1,users={'x':'A'},closed=False,hash=b'orig')}
        out=[];b.emit=out.append;published=[];requests=[]
        def rpc(op,cap,**kw):
            if op=='check' and published:return dict(edit=True,version=1)
            if op=='check':raise docs.HeadConflict()
            if op=='recovery_begin':
                requests.append(kw.get('request_id'))
                if requests[-1] and requests[-1] in published:return dict(version=1,id='new',name='copy.docx')
                return dict(upload='u')
            if op=='recovery_chunk':return dict(offset=len(docs.dec(kw['data'])))
            if op=='recovery_finish':published.append(requests[-1]);raise TimeoutError()
            if op in ('release','opened'):return {}
            raise AssertionError(op)
        b.base=rpc
        for i in [1,2]:
            buf=export(26+i*2)
            b.event(dict(op='save',event=i,doc='d',users=['x'],position=i,tx=str(i),status=2,total=len(buf),offset=0,data=docs.enc(buf)))
            if out[-1]['ok']:break
        self.assertEqual(len(published),1);self.assertEqual(len(requests[0]),64)
        self.assertTrue(out[-1]['ok']);self.assertTrue(b.docs['d']['closed'])
