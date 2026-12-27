import unittest, tempfile, os
import contextlib,io
from pathlib import Path
import docs, docs_node
import test_reconcile as fixtures
from test_versions import export

class Outcomes(unittest.TestCase):
    def setUp(self):
        a=self.case=fixtures.Reliability();a.setUp();self.b=a.b;self.d=a.d
        state=tempfile.TemporaryDirectory();self.addCleanup(state.cleanup);self.b.state=Path(state.name).resolve()
        self.op=[];self.saved=[];self.stale=False;self.outcome='staged';self.raw=export(26)
        orig=self.b.base
        def rpc(op,cap,**kw):
            self.op.append(op)
            if op=='finish':self.stale=True;raise TimeoutError()
            if self.stale and op in ('info','check'):raise docs.HeadConflict()
            if op=='outcome':
                self.assertEqual(kw,dict(expected=1,upload='u'))
                if self.outcome=='unknown':raise TimeoutError()
                return dict(state=self.outcome,version=2)
            if op=='recovery_begin':return dict(upload='copy')
            if op=='recovery_chunk':self.saved.append(docs.dec(kw['data']));return dict(offset=len(self.saved[-1]))
            if op=='recovery_finish':return dict(id='recovery',version=1)
            return orig(op,cap,**kw)
        self.b.base=rpc
    def test_timeout_and_rename_rescues_staged_bytes(self):
        self.assertTrue(self.case.send(self.raw,1,2));self.assertEqual(self.saved,[self.raw]);self.assertTrue(self.d['closed'])
    def test_committed_receipt_does_not_duplicate(self):
        self.outcome='committed';self.assertTrue(self.case.send(self.raw,1,2));self.assertEqual(self.saved,[]);self.assertEqual(self.d['v'],2)
    def test_no_proof_no_publish_and_retry(self):
        self.outcome='unknown';self.assertFalse(self.case.send(self.raw,1,2));self.assertFalse(self.saved)
        self.assertEqual(len(list(self.b.state.rglob('*.pending'))),1)
        self.outcome='staged';self.b.reconcile(self.d);self.assertEqual(self.saved,[self.raw]);self.assertEqual(list(self.b.state.rglob('*.pending')),[])

class Shared(unittest.TestCase):
    def setUp(self):
        a=self.case=fixtures.Rooms();a.setUp();self.b=a.b;self.d=a.b.docs[a.k];self.sid,self.peer=a.b.start('B')
    def test_renamed_pair(self):
        a=self.case;orig=self.b.base;calls=[]
        def rpc(op,cap,**kw):
            if op=='check':raise docs.HeadConflict()
            if op.startswith('recovery_'):
                self.assertEqual(kw['peer'],'A');self.assertEqual(cap,'B');calls.append(op)
                if op=='recovery_begin':return dict(upload='copy')
                if op=='recovery_chunk':return dict(offset=len(docs.dec(kw['data'])))
                return dict(id='copy',version=1)
            return orig(op,cap,**kw)
        self.b.base=rpc;_,new=self.b.start('C');self.assertNotEqual(new['document']['key'],a.k)
        self.assertTrue(a.send(self.peer,1));self.assertEqual(calls,['recovery_begin','recovery_chunk','recovery_finish']);self.assertFalse(a.author)
    def test_leave_requires_confirmed_checkpoint(self):
        a=self.case;ident=self.peer['editorConfig']['user']['id'];remaining=self.case.a['editorConfig']['user']['id']
        self.b.event(dict(doc=a.k,op='left',event=10,departed=ident,remaining=remaining))
        self.assertTrue(a.r[-1]['ok']);self.assertIn(ident,self.d['users']);self.assertNotIn(self.sid,self.b.cookies)
        self.assertTrue(a.send(self.peer,1));self.assertIn(ident,self.d['users'])
        self.b.event(dict(doc=a.k,op='checkpoint',event=11,departed=ident,remaining=remaining,at=self.d['position']))
        self.assertTrue(a.r[-1]['ok']);self.assertNotIn(ident,self.d['users']);a.denied.add('B');self.assertTrue(a.send(a.a,2));self.assertEqual(a.author,['B','A'])
    def test_cannot_remove_without_save(self):
        a=self.case;ident=self.peer['editorConfig']['user']['id'];remaining=a.a['editorConfig']['user']['id']
        self.b.event(dict(doc=a.k,op='checkpoint',event=11,departed=ident,remaining=remaining,at=0));self.assertFalse(a.r[-1]['ok']);self.assertIn(ident,self.d['users'])
    def test_default_and_rollback(self):
        self.assertFalse(docs.coediting({}));self.assertTrue(docs.coediting({},True));self.assertFalse(docs.coediting({'PERIMETR_QA_COEDIT':'0'},True));self.assertFalse(docs.coediting({'PERIMETR_QA_COEDIT':'0'}));self.assertFalse(docs.coediting({'PERIMETR_QA_COEDIT':'bad'}))
class Handoff(unittest.TestCase):
    def test_signed_departure(self):
        who=dict(type=0,userid='b');msg=dict(actions=[who],users=['a'])
        self.assertEqual(docs_node.departure(msg),('b','a'))
        for bad in [{},dict(users=['a'],actions=[dict(type=1,userid='b')]),dict(users=['a','b'],actions=[who]),dict(users=['b'],actions=[who])]:
            self.assertIsNone(docs_node.departure(bad))
    def test_no_checkpoint_on_unrelated_save(self):
        d={'checkpoint':('b','a','nonce')}
        self.assertFalse(docs_node.matches_checkpoint(d,dict(status=6,userdata='stale',forcesavetype=0)))
        self.assertFalse(docs_node.matches_checkpoint(d,dict(status=6,userdata='nonce',forcesavetype=1)))
        self.assertTrue(docs_node.matches_checkpoint(d,dict(status=6,userdata='nonce',forcesavetype=0)))
    def dead(self):
        a=fixtures.Rooms();a.setUp();return a,a.b
    def test_dead_editor_is_never_reported_as_live(self):
        a,b=self.dead();b.pipe_closed=True;self.assertEqual(b.notice(a.s),'stopped')
        self.assertIn("stopped:'Редактор остановился.",Path(docs.__file__).read_text(encoding='utf-8'))
    def test_dead_editor_tells_nothing_to_a_session_without_rights(self):
        a,b=self.dead();b.pipe_closed=True;self.assertEqual(b.notice('unknown'),'denied')
        a.denied.add('A');self.assertEqual(b.notice(a.s),'denied')
        a.denied.clear();b.docs[a.k]['closed']=True;self.assertEqual(b.notice(a.s),'denied')
    def test_dead_editor_tells_nothing_to_a_revoked_viewer(self):
        a,b=self.dead();b.pipe_closed=True;k,cap,until,_=b.cookies[a.s];b.cookies[a.s]=(k,cap,until,False)
        self.assertEqual(b.notice(a.s),'stopped')
        a.denied.add('A');self.assertEqual(b.notice(a.s),'denied')
    def test_editor_dying_during_the_rights_check(self):
        a,b=self.dead();orig=b.base
        def rpc(op,cap,**kw):
            if op=='check':b.pipe_closed=True
            return orig(op,cap,**kw)
        b.base=rpc;self.assertEqual(b.notice(a.s),'stopped')
    def test_launch_on_dead_editor_is_named_only_after_authorization(self):
        a,b=self.dead();b.pipe_closed=True;orig=b.base
        def broken(*_,**__):raise ValueError()
        b.call=broken
        with self.assertRaises(docs.Stopped):b.start('B')
        def refuse(op,cap,**kw):raise PermissionError()
        b.base=refuse
        with self.assertRaises(PermissionError):b.start('B')
        b.base=orig
    def test_restart_advice_never_answers_a_stranger(self):
        a,b=self.dead();b.pipe_closed=True;b.authority='h:1';b.ready=None
        def ask(path,failure=None):
            h=object.__new__(docs.Gateway);h.server=type('S',(),dict(bridge=b))();h.path=path;h.command='POST';sent=[]
            h.headers=type('H',(dict,),dict(get_all=lambda s,n:['h:1'] if n=='Host' else [s[n]] if n in s else None))({'Content-Length':'0'});h.rfile=None
            h.reply=lambda code,body,*_:sent.append((code,body.decode()))
            if failure:
                def start(_):raise failure
                h.start=start
            with contextlib.redirect_stdout(io.StringIO()):h.do_GET()
            return sent[0]
        self.assertNotIn('Перезапустите',ask('/session-state')[1])
        self.assertNotIn('Перезапустите',ask('/start',PermissionError())[1])
        self.assertIn('Перезапустите',ask('/start',docs.Stopped())[1])
    def test_status_notices(self):
        a=fixtures.Rooms();a.setUp();b=a.b
        self.assertEqual(b.notice(a.s),'live')
        b.docs[a.k]['notice']='pending';self.assertEqual(b.notice(a.s),'pending')
        a.denied.add('A');self.assertEqual(b.notice(a.s),'denied')
    def test_mixed_stale_final_escrow(self):
        a=fixtures.Rooms();a.setUp();b=a.b;_,peer=b.start('B');orig=b.base
        state=tempfile.TemporaryDirectory();self.addCleanup(state.cleanup);b.state=Path(state.name).resolve()
        def rpc(op,cap,**kw):
            if op=='check':raise docs.HeadConflict()
            if op=='recovery_begin':raise PermissionError()
            return orig(op,cap,**kw)
        b.base=rpc;self.assertFalse(a.send(peer,1));self.assertEqual(len(list(b.state.rglob('*.pending'))),1)
        self.assertFalse(a.author)

class Rejected(unittest.TestCase):
    def setUp(self):
        a=self.a=fixtures.Reliability();a.setUp();self.b=a.b;self.d=a.d
        state=tempfile.TemporaryDirectory();self.addCleanup(state.cleanup);self.b.state=Path(state.name).resolve()
    def test_recovery_never_clears_another_export(self):
        orig=self.b.base
        def rpc(op,cap,**kw):
            if op=='check':raise docs.HeadConflict()
            if op=='recovery_begin':raise PermissionError()
            return orig(op,cap,**kw)
        self.b.base=rpc;raw=export(26);other=export(28,edit={'word/document.xml':b'<Next/>'})
        self.assertFalse(self.a.send(raw,1));self.assertFalse(self.a.send(other,2));self.a.send(self.a.data,3,2)
        self.assertEqual({p.read_bytes().partition(b'\n')[2] for p in self.b.state.rglob('*.pending')},{raw,other})
    def test_revocation_late_export_not_published(self):
        a=fixtures.Rooms();a.setUp();b=a.b;b.state=self.b.state;_,peer=b.start('B');a.denied.add('B');b.start('C')
        self.assertFalse(a.send(peer,1));self.assertFalse(a.author);self.assertEqual(len(list(b.state.rglob('*.pending'))),1)
    def test_recovery_only_after_restored_name(self):
        orig=self.b.base;calls=[]
        def rpc(op,cap,**kw):
            calls.append(op)
            if op=='finish':raise docs.HeadConflict()
            if op=='recovery_begin':return dict(upload='copy') if calls.count(op)==1 else dict(id='copy',version=1)
            if op=='recovery_chunk':return dict(offset=len(docs.dec(kw['data'])))
            if op=='recovery_finish':raise TimeoutError()
            if op=='outcome':return dict(state='staged')
            return orig(op,cap,**kw)
        self.b.base=rpc;self.assertFalse(self.a.send(export(26),1,2));self.b.sweep_views(1000000000)
        self.assertEqual(calls.count('finish'),1);self.assertEqual(self.d.get('copy'),'copy');self.assertTrue(self.d['closed'])
    def test_no_change_is_not_publication(self):
        from unittest.mock import patch
        sent=[]
        with patch.object(docs_node,'call',lambda **kw:sent.append(kw)),patch.object(docs_node,'inbox',b'synthetic',create=True),patch.object(docs_node,'fetch',return_value=(200,{},b'{"error":4}')),patch.object(docs_node,'emit'),patch.object(docs_node.time,'sleep'):
            docs_node.checkpoint('f',{},('gone','stay'))
        self.assertEqual([x['op'] for x in sent],['left','handoff_pending'])
    def test_after_restart_private_inventory(self):
        import io
        self.b.preserve(self.d,io.BytesIO(export(26)),None)
        self.assertEqual(len(docs.Bridge.inventory(self.b.state)),1)
        self.assertEqual(self.d['escrow'].stat().st_mode & 0o077,0)
    def test_retired_single_never_publishes_late(self):
        a=fixtures.Rooms();a.setUp();b=a.b;b.state=self.b.state;a.denied.add('A');b.start('C')
        self.assertFalse(a.send(a.a,1));self.assertFalse(a.author);self.assertEqual(len(list(b.state.rglob('*.pending'))),1)
    def test_new_callback_during_unknown_commit(self):
        a=Outcomes();a.setUp();self.addCleanup(a.doCleanups);a.outcome='unknown'
        self.assertFalse(a.case.send(export(26),1));self.assertFalse(a.case.send(export(28,edit={'word/document.xml':b'<Next/>'}),2,2))
        self.assertEqual(len(list(a.b.state.rglob('*.pending'))),2);self.assertEqual(a.op.count('finish'),1)
    def test_begin_failure_cannot_restore_original_target(self):
        orig=self.b.base;calls=[]
        def rpc(op,cap,**kw):
            calls.append(op)
            if op=='finish':raise docs.HeadConflict()
            if op=='recovery_begin':raise TimeoutError()
            if op=='outcome':return dict(state='staged')
            return orig(op,cap,**kw)
        self.b.base=rpc;self.assertFalse(self.a.send(export(26),1,2));self.b.sweep_views(1000000000)
        self.assertEqual(calls.count('finish'),1);self.assertEqual(calls.count('recovery_begin'),2)
    def test_readonly_downgrade_quarantines(self):
        orig=self.b.base
        def rpc(op,cap,**kw):
            if op=='check':return dict(orig(op,cap,**kw),edit=False)
            return orig(op,cap,**kw)
        self.b.base=rpc;self.assertFalse(self.a.send(export(26),1,2));self.assertEqual(self.a.commits,0)
        self.assertEqual(len(list(self.b.state.rglob('*.pending'))),1)
    def test_pending_newer_stays_visible(self):
        a=Outcomes();a.setUp();self.addCleanup(a.doCleanups);a.outcome='unknown'
        self.assertFalse(a.case.send(export(26),1));self.assertFalse(a.case.send(export(28,edit={'word/document.xml':b'<Next/>'}),2))
        a.stale=False;a.outcome='committed';a.b.sweep_views(1000000000)
        self.assertEqual(a.b.notice(a.case.sid),'pending')
    def test_quarantined_stream_survives_resolution_between_blocks(self):
        a=Outcomes();a.setUp();self.addCleanup(a.doCleanups);a.outcome='unknown'
        self.assertFalse(a.case.send(export(26),1,2));raw=export(28,edit={'word/document.xml':b'<Next/>'})
        from unittest.mock import patch
        with patch.object(docs,'BLOCK',len(raw)-1):
            for i in [0,len(raw)-1]:
                if i:
                    a.outcome='committed';a.b.sweep_views(1000000000);self.assertTrue(a.d['closed']);a.b.docs.clear()
                a.b.event(dict(op='save',event=2,doc=a.case.k,users=[a.case.cfg['editorConfig']['user']['id']],position=2,tx='2',status=2,total=len(raw),offset=i,data=docs.enc(raw[i:i+docs.BLOCK])))
                self.assertEqual(a.case.replies[-1]['ok'],not i)
        self.assertEqual([p.read_bytes().partition(b'\n')[2] for p in a.b.state.rglob('*.pending')],[raw])
    def test_midstream_readonly_retains_prefix(self):
        from unittest.mock import patch
        raw=export(26);orig=self.b.base
        def rpc(op,cap,**kw):
            if op=='check':return dict(orig(op,cap,**kw),edit=False)
            return orig(op,cap,**kw)
        with patch.object(docs,'BLOCK',len(raw)-1):
            for i in [0,len(raw)-1]:
                if i:self.b.base=rpc
                self.b.event(dict(op='save',event=1,doc=self.a.k,users=[self.a.cfg['editorConfig']['user']['id']],position=1,tx='x',status=2,total=len(raw),offset=i,data=docs.enc(raw[i:i+docs.BLOCK])))
                self.assertEqual(self.a.replies[-1]['ok'],not i)
        self.assertEqual(self.a.commits,0);files=list(self.b.state.rglob('*.pending'));self.assertEqual(len(files),1)
        self.assertEqual(files[0].read_bytes().partition(b'\n')[2],raw)
    def test_missing_checkpoint_after_command(self):
        from unittest.mock import patch
        sent=[]
        with patch.object(docs_node,'call',lambda **kw:sent.append(kw)),patch.object(docs_node,'inbox',b'synthetic',create=True),patch.object(docs_node,'fetch',return_value=(200,{},b'{"error":0}')),patch.object(docs_node,'emit'),patch.object(docs_node.time,'sleep'):
            docs_node.checkpoint('f',{},('gone','stay'))
        self.assertEqual([x['op'] for x in sent],['left','handoff_pending'])
    def test_denial_inside_upload(self):
        for at in ('begin','chunk'):
            with self.subTest(at=at):
                a=fixtures.Reliability();a.setUp();b=a.b;b.state=self.b.state;orig=b.base
                def rpc(op,cap,**kw):
                    if op==at:raise PermissionError()
                    return orig(op,cap,**kw)
                b.base=rpc;raw=export(26,edit={'word/document.xml':('<'+at+'/>').encode()})
                self.assertFalse(a.send(raw,1,2));self.assertEqual(a.commits,0)
                self.assertTrue(any(p.read_bytes().partition(b'\n')[2]==raw for p in b.state.rglob('*.pending')))
    def test_env_cannot_enable_regular_build(self):
        self.assertFalse(docs.coediting({'PERIMETR_QA_COEDIT':'1'}))
