"""Reopening right after a confirmed close. Synthetic rooms only: no engine, network, threads or sleeps."""
import contextlib,io,tempfile,unittest
from pathlib import Path
from unittest.mock import patch
import docs,docs_node as agent
import test_reconcile as fixtures
import test_result_retry as wire
from test_autosave import Clock,edit,frame,CHANGE
from test_versions import export

class Closing(Clock):
    """'A' and 'A2' are two launches of the same person, 'B' is someone else."""
    fixture=fixtures.Rooms
    def setUp(self):
        super().setUp();orig=self.b.base;self.released=[]
        def rpc(op,cap,**kw):
            if op=='release':self.released.append(cap)
            out=orig(op,cap,**kw)
            if op=='chunk':out=dict(offset=kw['offset']+out['offset'])
            return dict(out,user=out['user'][0]) if 'user' in out else out
        self.b.base=rpc
        self.b.docs[self.room.k].pop('launch_deadline',None)
        call=self.b.call;self.engine='none';self.asked=[]
        def command(op,**kw):
            # A goodbye asks at once, an autosave through the job list.
            if op!='forcesave' or self.saving:return call(op,**kw)
            self.asked.append(kw)
            if isinstance(self.engine,Exception):raise self.engine
            if callable(self.engine):return dict(state=self.engine())
            return dict(state=self.engine)
        self.b.call=command
    saving=False
    def tick(self,*a,**kw):
        self.saving=True
        try:super().tick(*a,**kw)
        finally:self.saving=False
    def type(self,n=1,sid=None,who=None):
        self.b.changed(sid or self.sid);self.tick(3);self.assertTrue(self.callback(edit(n),self.sent[-1]['nonce'],who=who))
    def save(self,raw,status=2,key=None,who=None,step=None,**kw):
        """One export of the engine, in blocks. True if every block was accepted."""
        self.now+=1;user=(who or self.room.a)['editorConfig']['user']['id'];ok=True;step=step or docs.BLOCK
        for pos in range(0,len(raw),step):
            self.b.event(dict(dict(op='save',event='e',doc=key or self.room.k,users=[user],position=int(self.now*1e9),tx=str(self.now),status=status,total=len(raw),offset=pos,data=docs.enc(raw[pos:pos+step])),**kw))
            ok=ok and self.room.r[-1]['ok']
        return ok
    def refused(self,cap='A2'):
        with self.assertRaises(docs.Occupied) as e:self.b.start(cap)
        self.assertIn('уже открыт у вас',str(e.exception))
    def reopen(self,cap='A2'):
        sid,cfg=self.b.start(cap);key=cfg['document']['key'];self.assertNotEqual(key,self.room.k)
        self.b.docs[key].pop('launch_deadline',None);return sid,cfg,key

class Reopen(Closing):
    def test_after_a_confirmed_close(self):
        self.type();self.b.farewell(self.sid);sid,cfg,key=self.reopen()
        self.assertEqual(cfg['editorConfig']['mode'],'edit');self.assertEqual(self.b.auth(sid),key)
        self.assertEqual((self.b.docs[key]['v'],self.room.head,len(self.room.author)),(2,2,1));self.assertIn('A',self.released)
    def test_without_edits(self):
        self.b.farewell(self.sid);self.reopen()
    def test_old_session_is_over(self):
        self.type();self.b.farewell(self.sid);self.reopen()
        with self.assertRaises((KeyError,ValueError)):self.b.auth(self.sid)
        self.assertEqual(self.state(),'denied');self.assertFalse(self.b.changed(self.sid),'nothing may reach the old document any more')
    def test_another_person_gets_a_room_of_their_own(self):
        self.type();self.b.farewell(self.sid);_,_,key=self.reopen('B');self.assertEqual(list(self.b.docs[key]['users'].values()),['B'])
    def test_many_times_in_a_row(self):
        sid,cfg,key=self.sid,self.room.a,self.room.k;old=[]
        for n in range(1,7):
            self.b.changed(sid);self.tick(3);self.assertTrue(self.save(edit(n),6,key,cfg,auto=self.sent[-1]['nonce']))
            self.b.farewell(sid);old.append((key,cfg,n));sid,cfg=self.b.start('A2' if n%2 else 'A');key=cfg['document']['key'];self.b.docs[key].pop('launch_deadline',None)
        self.assertEqual(len({k for k,_,_ in old}),6)
        for k,c,n in old:self.assertTrue(self.save(edit(n),2,k,c))
        self.assertEqual((self.room.head,len(self.room.author)),(7,6));self.assertFalse(self.b.settled);self.assertEqual(self.b.auth(sid),key)

class Late(Closing):
    """The engine exports the old document about 5.5 s after its window closed."""
    def close(self,n=1):self.type(n);self.b.farewell(self.sid);return self.reopen()
    def test_same_content_is_acknowledged_without_a_version(self):
        sid,_,key=self.close();self.assertTrue(self.save(export(44,edit={'word/document.xml':b'<edit n="1"/>'})))
        self.assertEqual((self.room.head,len(self.room.author),self.b.docs[key]['v']),(2,1,2));self.assertFalse(self.b.settled)
        self.assertEqual(self.b.notice(sid),'live');self.assertEqual(self.b.auth(sid),key)
    def test_same_content_after_newer_edits(self):
        sid,cfg,key=self.close();self.b.changed(sid);self.tick(3)
        self.assertTrue(self.save(edit(2),6,key,cfg,auto=self.sent[-1]['nonce']));self.assertEqual(self.room.head,3)
        self.assertTrue(self.save(edit(1)));self.assertEqual((self.room.head,self.b.docs[key]['v'],self.b.notice(sid)),(3,3,'saved'))
    def test_no_changes(self):
        self.b.farewell(self.sid);sid,_,key=self.reopen()
        self.b.event(dict(op='done',event='d',doc=self.room.k));self.assertTrue(self.room.r[-1]['ok'])
        self.assertFalse(self.b.settled);self.assertEqual(self.b.auth(sid),key)
    def test_nobody_reopens(self):
        # Without the engine's word, or while the window may still be open, it is an ordinary save.
        for goodbye,vouched,head in ((True,True,2),(True,False,3),(False,True,3)):
            with self.subTest(goodbye=goodbye,vouched=vouched):
                case=type(self)('test_no_changes');case.setUp()
                try:
                    case.type()
                    if goodbye:case.b.farewell(case.sid)
                    self.assertTrue(case.save(edit('renumbered'),unchanged=vouched));self.assertEqual(case.room.head,head)
                    self.assertTrue(case.b.docs[case.room.k]['closed']);self.assertIn('A',case.released);self.assertFalse(getattr(case.b,'settled',None))
                finally:case.doCleanups()
    def test_forged_author(self):
        self.close();self.assertFalse(self.save(edit(1),who=dict(editorConfig=dict(user=dict(id='9-ffffffffffff')))));self.assertEqual(self.room.head,2)
    def test_different_content_is_kept_and_never_published(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.b.state=Path(tmp).resolve();self.b.restart_files=[];sid,_,key=self.close()
            self.assertFalse(self.save(edit(9)));self.assertEqual((self.room.head,len(self.room.author)),(2,1))
            self.assertEqual(len(list(self.b.state.rglob('*.pending'))),1);self.assertEqual(self.b.auth(sid),key);self.assertEqual(self.b.notice(sid),'live')
    def test_engine_vouches_for_renumbered_content(self):
        # Measured: every export of a presentation numbers its shapes at random.
        with tempfile.TemporaryDirectory() as tmp:
            self.b.state=Path(tmp).resolve();self.b.restart_files=[];sid,_,key=self.close()
            self.assertTrue(self.save(edit('renumbered'),unchanged=True));self.assertEqual((self.room.head,len(self.room.author)),(2,1))
            self.assertFalse(list(self.b.state.rglob('*.pending')));self.assertFalse(self.b.settled);self.assertEqual(self.b.notice(sid),'live')
    def test_only_the_final_export_can_be_vouched_for(self):
        for kw in (dict(status=6,unchanged=True),dict(unchanged='yes'),dict(unchanged=False)):
            with self.subTest(kw):
                case=type(self)('test_no_changes');case.setUp()
                try:case.close();case.assertFalse(case.save(edit(9),**kw));self.assertEqual(case.room.head,2)
                finally:case.doCleanups()
    def test_blocks_leave_no_traces(self):
        big={'word/document.xml':b'<edit n="1"/>','media/image.png':b'x'*(2*docs.BLOCK+9)}
        with tempfile.TemporaryDirectory() as tmp:
            self.b.state=Path(tmp).resolve();self.b.restart_files=[];self.b.changed(self.sid);self.tick(3)
            self.assertTrue(self.save(export(20,edit=big),6,auto=self.sent[-1]['nonce']));self.b.farewell(self.sid);sid,_,key=self.reopen()
            self.assertEqual(self.state(),'denied');self.assertTrue(self.save(export(40,edit=big)))
            self.assertEqual(self.room.head,2);self.assertFalse([p for p in self.b.state.rglob('pending-docs/*')]);self.assertEqual(self.b.notice(sid),'live')
    def test_interleaved_with_an_export_of_the_new_room(self):
        big=export(20,edit={'word/document.xml':b'<edit n="1"/>','media/image.png':b'x'*(docs.BLOCK+9)})
        self.b.changed(self.sid);self.tick(3);self.assertTrue(self.save(big,6,auto=self.sent[-1]['nonce']));self.b.farewell(self.sid);sid,cfg,key=self.reopen()
        part=lambda i:dict(op='save',event='e',doc=self.room.k,users=[self.room.a['editorConfig']['user']['id']],position=int(self.now*1e9)+7,tx='old',status=2,total=len(big),offset=i*docs.BLOCK,data=docs.enc(big[i*docs.BLOCK:(i+1)*docs.BLOCK]))
        old=[part(0),part(1)];self.b.event(old[0]);self.assertTrue(self.room.r[-1]['ok'])
        self.b.changed(sid);self.tick(3);self.assertTrue(self.save(edit(2),6,key,cfg,auto=self.sent[-1]['nonce']))
        self.b.event(old[1]);self.assertTrue(self.room.r[-1]['ok']);self.assertEqual(self.room.head,3)
    def test_after_a_departed_coauthor(self):
        # The engine still names the one who left first.
        sid2,peer=self.b.start('B');self.type(1,sid2,peer);one=self.room.a['editorConfig']['user']['id'];two=peer['editorConfig']['user']['id']
        self.b.event(dict(op='left',event=1,doc=self.room.k,departed=two,remaining=one));self.b.event(dict(op='handoff_pending',event=2,doc=self.room.k,departed=two,remaining=one,unchanged=True))
        self.b.farewell(self.sid);self.reopen();self.b.start('R');self.assertNotIn(self.room.k,self.b.docs);self.assertTrue(self.save(edit(1),who=peer));self.assertEqual(self.room.head,2)

class Unconfirmed(Closing):
    """Everything that is not proven keeps the former refusal."""
    def test_socket_loss_is_not_a_close(self):
        self.type();self.b.socket_change(self.room.k,-1);self.now+=3;self.refused()
        self.b.socket_change(self.room.k,1);self.assertEqual(self.b.auth(self.sid),self.room.k)
        self.b.changed(self.sid);self.tick(3);self.assertTrue(self.callback(edit(2),self.sent[-1]['nonce']));self.assertEqual(self.state(),'saved')
    def test_second_window(self):
        self.type();self.refused();self.assertEqual(self.b.auth(self.sid),self.room.k)
    def test_edit_without_a_receipt(self):
        self.b.changed(self.sid);self.b.farewell(self.sid);self.refused()
        self.b.changed(self.sid);self.tick(3);self.b.farewell(self.sid);self.refused()
        self.assertTrue(self.callback(edit(1),self.sent[-1]['nonce']));self.b.farewell(self.sid);self.reopen()
    def test_failed_export(self):
        self.type();self.b.event(dict(op='unsaved',event='u',doc=self.room.k));self.b.farewell(self.sid);self.refused()
    def test_unsettled_room(self):
        for key,value in dict(uncertain=1,escrow='x',detached=True,recovering=True,copy='c',leaving=('a','b',1),unfinished={'A'},retained_unpublished=True,restart_blocked=True,storage_full=True,notice='retry',pending_digest=b'x',auto=dict(until=9e9),export_ok=False).items():
            with self.subTest(key):
                case=type(self)('test_second_window');case.setUp()
                try:
                    case.type();d=case.b.docs[case.room.k];case.b.farewell(case.sid);self.assertTrue(case.b.vacated(case.room.k,d))
                    d[key]=value;self.assertFalse(case.b.vacated(case.room.k,d))
                finally:case.doCleanups()
    def test_export_on_its_way(self):
        self.type();self.b.farewell(self.sid);self.b.transfer=((self.room.k,'A'),io.BytesIO(),None,'u');self.refused()
        self.b.transfer=(('another',),io.BytesIO(),None,'u');self.reopen()
    def test_staying_takes_the_close_back(self):
        self.type();self.b.farewell(self.sid);self.assertEqual(self.b.save_now(self.sid),'saved');self.refused()
        self.b.farewell(self.sid);self.b.changed(self.sid);self.tick(3);self.assertTrue(self.callback(edit(2),self.sent[-1]['nonce']));self.refused()
    def test_reading_the_state_does_not_take_it_back(self):
        self.type();self.b.farewell(self.sid);self.assertEqual(self.state(),'saved');self.reopen()
    def test_foreign_session_closes_nothing(self):
        self.type();sid,_=self.b.start('R')
        with self.assertRaises(PermissionError):self.b.farewell('unknown')
        self.refused();self.b.farewell(sid);self.refused()
    def test_newer_version_from_outside(self):
        self.type();self.b.farewell(self.sid);self.room.head=7;_,_,key=self.reopen();self.assertEqual(self.b.docs[key]['v'],7)
        self.assertFalse(self.b.docs[self.room.k]['closed'],'its export still needs the former conflict rules')

    def test_engine_holds_something_newer(self):
        # A change overtaken by the command: the Drive looks complete, but the engine knows better.
        self.type()
        for answer in ('sent','busy','unknown','refused',TimeoutError()):
            with self.subTest(answer):self.engine=answer;self.b.farewell(self.sid);self.refused()
        self.now+=1;self.assertTrue(self.callback(edit(2)));self.assertEqual(self.room.head,3)
        self.engine='none';self.b.farewell(self.sid);self.reopen()
        self.assertEqual(self.asked[-1]['doc'],self.room.k);self.assertTrue(self.asked[-1]['nonce'].startswith('auto-'))
    def test_change_while_the_engine_is_asked(self):
        self.type();self.engine=lambda:(self.b.changed(self.sid),'none')[1];self.b.farewell(self.sid);self.refused()
    def test_return_while_the_engine_is_asked(self):
        # Even if everything is saved again before the answer, the window is in use.
        def types():
            self.b.changed(self.sid);self.tick(3);self.assertTrue(self.callback(edit(2),self.sent[-1]['nonce']));return 'none'
        def stays():self.b.save_now(self.sid);return 'none'
        self.type()
        for back in (types,stays):
            with self.subTest(back.__name__):self.engine=back;self.b.farewell(self.sid);self.assertEqual(self.state(),'saved');self.refused()
        self.engine='none';self.b.farewell(self.sid);self.reopen()
    def test_unsaved_room_does_not_ask(self):
        self.b.changed(self.sid);self.b.farewell(self.sid);self.assertEqual(self.asked,[])

class People(Closing):
    def setUp(self):super().setUp();self.sid2,self.peer=self.b.start('B')
    def test_one_of_two_leaves(self):
        self.type();self.b.farewell(self.sid);self.refused();self.assertEqual(self.b.auth(self.sid2),self.room.k)
        self.assertFalse(self.b.docs[self.room.k]['closed'])
    def test_farewell_of_one_never_closes_the_room_of_the_other(self):
        self.type();self.b.farewell(self.sid);one=self.room.a['editorConfig']['user']['id'];two=self.peer['editorConfig']['user']['id']
        self.b.event(dict(op='left',event=1,doc=self.room.k,departed=one,remaining=two));self.b.event(dict(op='handoff_pending',event=2,doc=self.room.k,departed=one,remaining=two,unchanged=True))
        self.assertEqual(list(self.b.docs[self.room.k]['users'].values()),['B']);self.refused('B2')
        _,cfg=self.b.start('A2');self.assertEqual(cfg['document']['key'],self.room.k);self.assertEqual(self.b.auth(self.sid2),self.room.k)

class Rights(Closing):
    def test_revoked_between_close_and_reopen(self):
        self.type();self.b.farewell(self.sid);self.room.denied|={'A','A2'}
        with self.assertRaises(PermissionError):self.b.start('A2')
        self.assertEqual(self.room.head,2)
    def test_late_export_after_revocation(self):
        self.type();self.b.farewell(self.sid);self.reopen('B');self.room.denied|={'A','A2'}
        self.assertTrue(self.save(edit(1)));self.assertEqual(len(self.room.author),1)
        with self.assertRaises(PermissionError):self.b.start('A2')
    def test_late_export_after_revocation_without_reopening(self):
        # Everything was published before. Nothing is left that could become a copy later.
        big={'word/document.xml':b'<edit n="1"/>','media/image.png':b'x'*(docs.BLOCK+9)}
        for raw,vouched,kept in ((export(40,edit=big),True,0),(edit(9),False,1)):
            with self.subTest(kept),tempfile.TemporaryDirectory() as tmp:
                case=type(self)('test_reader_does_not_end_the_room');case.setUp()
                try:
                    case.b.state=Path(tmp).resolve();case.b.restart_files=[];case.b.changed(case.sid);case.tick(3)
                    case.assertTrue(case.save(export(20,edit=big),6,auto=case.sent[-1]['nonce']));case.b.farewell(case.sid);case.room.denied|={'A','A2'}
                    self.assertEqual(case.save(raw,unchanged=vouched),not kept);self.assertEqual(len(case.room.author),1);self.assertEqual(len(list(case.b.state.rglob('pending-docs/*'))),kept)
                finally:case.doCleanups()
    def test_stranger_changes_and_learns_nothing(self):
        self.type();self.b.farewell(self.sid);self.room.denied.add('C')
        with self.assertRaises(PermissionError):self.b.start('C')
        self.assertFalse(self.b.docs[self.room.k]['closed']);self.assertEqual(self.b.auth(self.sid),self.room.k)
    def test_reader_does_not_end_the_room(self):
        self.type();self.b.farewell(self.sid);self.b.start('R');self.assertFalse(self.b.docs[self.room.k]['closed'])
    def test_failed_start_leaves_no_session(self):
        self.type();self.b.farewell(self.sid);call=self.b.call
        def fail(op,**kw):raise TimeoutError()
        self.b.call=fail
        with self.assertRaises(TimeoutError):self.b.start('A2')
        self.b.call=call;self.assertFalse(self.b.cookies);self.reopen();self.assertTrue(self.save(edit(1)));self.assertEqual(self.room.head,2)

class Wire(unittest.TestCase):
    def ask(self,method='POST',site='same-origin',origin='https://h:1',cookie=None):
        a=fixtures.Rooms();a.setUp();b=a.b;b.authority='h:1';b.origin='https://h:1';h=object.__new__(docs.Gateway)
        h.server=type('S',(),dict(bridge=b))();h.path='/session-close';h.command=method;sent=[];fields={'Content-Length':'0','Cookie':'__Host-PerimetrDocs='+(cookie or a.s),'Host':'h:1','Sec-Fetch-Site':site}
        if origin:fields['Origin']=origin
        h.headers=type('H',(dict,),dict(get_all=lambda s,n:[s[n]] if n in s else None))(fields);h.rfile=None;h.reply=lambda code,body,*_:sent.append(code);b.call=lambda op,**kw:dict(state='none')
        with contextlib.redirect_stdout(io.StringIO()):h.do_GET()
        return sent[0],b.docs[a.k].get('farewell')==(a.s,True)
    def test_close_request(self):self.assertEqual(self.ask(),(200,True))
    def test_not_from_elsewhere(self):
        for kw in (dict(method='GET'),dict(site='cross-site'),dict(origin='https://other'),dict(origin=None),dict(cookie='f'*48)):
            with self.subTest(kw):self.assertFalse(self.ask(**kw)[1])
    def test_change_of_a_finished_session_is_not_forwarded(self):
        # The rights were checked just before the room was let go.
        a=fixtures.Rooms();a.setUp();b=a.b;b.origin='https://h:1';b.authority='h:1';sent=[];jobs=[]
        class Pipe(io.BytesIO):
            def write(self,x):sent.append(bytes(x));return len(x)
        proc=type('P',(),dict(stdin=Pipe(),stdout=io.BytesIO(),terminate=lambda s:None,wait=lambda s,t:0))();b.exec=lambda *x:proc
        b.auth=lambda sid:a.k
        h=object.__new__(docs.Gateway);h.server=type('S',(),dict(bridge=b))();h.path='/doc/'+a.k+'/c';h.command='GET';h.headers={'Origin':b.origin}
        h.connection=type('C',(),dict(settimeout=lambda s,t:None,shutdown=lambda s,x:None,sendall=lambda s,x:None))()
        h.rfile=type('R',(),dict(read1=lambda s,n,data=[frame(b'2'),frame(CHANGE)]:data.pop(0) if data else b''))()
        with patch.object(docs,'background',lambda fn,*x:jobs.append(fn)),contextlib.redirect_stdout(io.StringIO()):h.ws(b,a.s,a.k)
        b.cookies.clear();jobs[-1]();self.assertIn(frame(b'2'),sent);self.assertNotIn(frame(CHANGE),sent)
    def test_page_says_goodbye_only_after_a_confirmed_save(self):
        text=Path(docs.__file__).read_text(encoding='utf-8');close=text[text.index('window.perimetrClose='):text.index('window.perimetrStay=')]
        self.assertLess(close.index('await saveAll(limit)'),close.index("'/session-close'"));self.assertRegex(close,r"if\(ok&&turn===closing\)")
        self.assertEqual(text.count("fetch('/session-close'"),1);self.assertIn('ask(true)',text[text.index('window.perimetrStay='):text.index("document.querySelector('#back')")])

class Flag(wire.ResultRetry):
    def flags(self,**fields):
        real=agent.verify
        with patch.object(agent,'verify',lambda secret,token:dict(real(secret,token),**fields)):self.assertEqual(self.run_callback(wire.full()),0)
        return {c.get('unchanged') for c in self.saves()}
    def test_signed_flag_of_the_final_export(self):
        self.assertEqual(self.flags(status=2,notmodified=True),{True})
    def test_no_flag_otherwise(self):
        for fields in (dict(status=2),dict(status=2,notmodified=False),dict(status=2,notmodified='true'),dict(status=6,notmodified=True)):
            with self.subTest(fields):self.assertEqual(self.flags(**fields),{None})
for name in dir(wire.ResultRetry):
    if name.startswith('test_'):setattr(Flag,name,None)  # Run by its own module.

if __name__=='__main__':unittest.main()
