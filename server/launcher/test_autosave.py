"""Autosave and confirmed save state. Synthetic rooms only: no engine, network, threads or sleeps."""
import contextlib,io,json,os,struct,unittest
from pathlib import Path
from unittest.mock import patch
import docs,docs_node as agent
import test_reconcile as fixtures
import test_result_retry as wire
from test_versions import export

CHANGE=b'42["message",{"type":"saveChanges","changes":"[]","startSaveChanges":true}]'
def edit(n):return export(20,edit={'word/document.xml':f'<edit n="{n}"/>'.encode()})
def frame(payload,op=1,fin=True,rsv=0,mask=b'\x01\x02\x03\x04'):
    n=len(payload);head=bytes([fin<<7|rsv<<4|op])
    head+=bytes([128|n]) if n<126 else bytes([254])+struct.pack('>H',n) if n<65536 else bytes([255])+struct.pack('>Q',n)
    return head+mask+bytes(b^mask[i&3] for i,b in enumerate(payload))

class Clock(unittest.TestCase):
    def setUp(self):
        self.now=5000.0;self.jobs=[];self.sent=[];self.reply=dict(state='sent')
        for p in (patch.object(docs.time,'monotonic',lambda:self.now),patch.object(docs,'background',lambda fn,*a:self.jobs.append((fn,a)))):
            p.start();self.addCleanup(p.stop)
        out=contextlib.redirect_stdout(io.StringIO());out.__enter__();self.addCleanup(out.__exit__,None,None,None)
        self.room=self.fixture();self.room.setUp();self.b=self.room.b;self.d=self.b.docs[self.room.k]
        self.sid=getattr(self.room,'sid',None) or self.room.s
        def call(op,**kw):
            if op!='forcesave':return kw
            self.sent.append(kw)
            if isinstance(self.reply,Exception):raise self.reply
            return self.reply
        self.b.call=call
    fixture=fixtures.Reliability
    def tick(self,seconds=0,command=True):
        """Time passes; the watcher runs once; a due command is exchanged with the engine."""
        self.now+=seconds;self.b.autosave(self.now)
        if command:
            while self.jobs:fn,a=self.jobs.pop(0);fn(*a)
    def callback(self,raw,nonce=None,who=None,status=6,room=None):
        cfg=who or getattr(self.room,'cfg',None) or self.room.a
        msg=dict(op='save',event='e',doc=self.room.k,users=[cfg['editorConfig']['user']['id']],position=int(self.now*1e9),tx='t',status=status,total=len(raw),offset=0,data=docs.enc(raw))
        if nonce:msg['auto']=nonce
        self.b.event(msg);return (self.room.replies if hasattr(self.room,'replies') else self.room.r)[-1]['ok']
    def state(self):return self.b.notice(self.sid)

class Trigger(Clock):
    def test_saves_after_a_pause_and_only_then_reports_saved(self):
        self.assertEqual(self.state(),'live');self.b.changed(self.sid);self.assertEqual(self.state(),'saving')
        self.tick(docs.AUTOSAVE_QUIET-.1);self.assertEqual(self.sent,[])
        self.tick(.2);self.assertEqual(len(self.sent),1);self.assertEqual(self.sent[0]['doc'],self.room.k)
        # Neither the accepted command nor time is a receipt.
        self.tick(5);self.assertEqual(self.state(),'saving');self.assertEqual(len(self.sent),1)
        self.assertTrue(self.callback(edit(1),self.sent[0]['nonce']))
        self.assertEqual((self.room.commits,self.state()),(1,'saved'))
        self.tick(500);self.assertEqual(len(self.sent),1)
    def test_long_typing_is_saved_at_the_limit(self):
        for _ in range(int(docs.AUTOSAVE_LIMIT/.5)-1):self.b.changed(self.sid);self.tick(.5)
        self.assertEqual(self.sent,[]);self.b.changed(self.sid);self.tick(.6);self.assertEqual(len(self.sent),1)
    def test_slow_typing_is_no_pause(self):
        # Measured: at 270 ms a key the engine hands changes over every 2.0 to 2.1 s.
        sent=0
        for i in range(29):
            self.b.changed(self.sid)
            for _ in range(8):
                self.tick(.2625)
                if len(self.sent)>sent:sent=len(self.sent);self.assertTrue(self.callback(edit(sent),self.sent[-1]['nonce']))
        self.assertLessEqual(sent,2);self.assertGreaterEqual(sent,1)
    def test_one_command_in_flight(self):
        self.b.changed(self.sid);self.tick(3);self.b.changed(self.sid);self.tick(10);self.assertEqual(len(self.sent),1)
        self.assertTrue(self.callback(edit(1),self.sent[0]['nonce']))
        self.assertEqual(self.state(),'saving','the second change is not in this export')
        self.tick(3);self.assertEqual(len(self.sent),2);self.assertNotEqual(self.sent[0]['nonce'],self.sent[1]['nonce'])
        self.assertTrue(self.callback(edit(2),self.sent[1]['nonce']));self.assertEqual((self.room.commits,self.state()),(2,'saved'))
    def test_equal_content_publishes_no_version(self):
        self.b.changed(self.sid);self.tick(3);self.callback(edit(1),self.sent[0]['nonce'])
        self.b.changed(self.sid);self.tick(3);self.assertTrue(self.callback(edit(1),self.sent[1]['nonce']))
        self.assertEqual((self.room.commits,self.d['v'],self.state()),(1,2,'saved'))
    def test_unsaved_race_with_the_command_is_sent_again(self):
        # The change reaches the engine by another pipe than the command.
        self.b.changed(self.sid);self.now+=.1;self.b.save_now(self.sid);self.tick()
        self.assertTrue(self.callback(edit(1),self.sent[0]['nonce']));self.assertEqual(self.state(),'saving')
        self.reply=dict(state='none');self.now+=.1;self.tick(3);self.assertEqual(self.state(),'saved')
    def test_viewer_and_stranger_never_trigger(self):
        k,cap,until,_=self.b.cookies[self.sid];self.b.cookies[self.sid]=(k,cap,until,False)
        self.b.changed(self.sid);self.b.changed('unknown');self.b.save_now(self.sid);self.tick(100);self.assertEqual(self.sent,[]);self.assertNotIn('first',self.d)
    def test_closed_room_is_not_saved(self):
        self.b.changed(self.sid);self.d['closed']=True;self.tick(100);self.assertEqual(self.sent,[])
    def test_request_before_closing_skips_the_pause(self):
        self.b.changed(self.sid);self.now+=.6;self.assertEqual(self.b.save_now(self.sid),'saving');self.tick();self.assertEqual(len(self.sent),1)
        self.assertTrue(self.callback(edit(1),self.sent[0]['nonce']));self.assertEqual(self.b.save_now(self.sid),'saved')
        self.tick(9);self.assertEqual(len(self.sent),1)

class Failures(Clock):
    def begin(self):self.b.changed(self.sid);self.tick(3);return self.sent[-1]['nonce']
    def test_lost_command_reply_waits_for_the_callback(self):
        self.reply=dict(state='unknown');n=self.begin();self.tick(20);self.assertEqual(len(self.sent),1)
        self.assertTrue(self.callback(edit(1),n));self.assertEqual(self.state(),'saved')
    def test_adapter_failure_is_not_a_save(self):
        self.reply=ValueError();self.begin();self.assertEqual(self.state(),'saving')
        self.reply=dict(state='sent');self.tick(docs.AUTOSAVE_WAIT+1);self.assertEqual(self.state(),'pending')
        self.tick(61);self.assertEqual(len(self.sent),2);self.assertTrue(self.callback(edit(1),self.sent[1]['nonce']));self.assertEqual(self.state(),'saved')
    def test_no_changes_without_a_receipt_is_not_saved(self):
        self.reply=dict(state='none');self.begin();self.assertNotEqual(self.state(),'saved')
        for _ in range(4):self.tick(61)
        self.assertEqual(self.state(),'pending');self.assertEqual(self.room.commits,0)
    def test_no_changes_after_a_button_save_is_saved(self):
        self.b.changed(self.sid);self.now+=1;self.assertTrue(self.callback(edit(1)))  # Ctrl+S: no nonce
        self.assertEqual(self.state(),'saving','a save without our nonce does not name its changes')
        self.reply=dict(state='none');self.tick(3);self.assertEqual(self.state(),'saved');self.assertEqual(self.room.commits,1)
    def test_no_changes_after_a_failed_export_is_not_saved(self):
        n=self.begin();orig=self.b.base
        def down(op,cap,**kw):
            if op=='begin':raise TimeoutError()
            return orig(op,cap,**kw)
        self.b.base=down;self.assertFalse(self.callback(edit(1),n));self.b.base=orig
        # The engine believes the export was taken and has nothing newer.
        self.reply=dict(state='none');self.tick(61);self.tick(61);self.assertEqual(self.state(),'pending')
        self.reply=dict(state='sent');self.b.changed(self.sid);self.tick(61)
        self.assertTrue(self.callback(edit(1),self.sent[-1]['nonce']));self.assertEqual((self.state(),self.room.commits),('saved',1))
    def test_result_that_never_reached_the_gateway(self):
        self.begin();self.b.event(dict(op='unsaved',event='u',doc=self.room.k));self.reply=dict(state='none');self.tick(61);self.tick(61)
        self.assertEqual(self.state(),'pending')
    def test_foreign_or_late_nonce_confirms_nothing(self):
        n=self.begin()
        for other in (None,'auto-other',n+'x'):
            self.now+=1;self.assertTrue(self.callback(edit(other),other));self.assertEqual(self.state(),'saving')
        self.tick(docs.AUTOSAVE_WAIT);self.assertEqual(self.state(),'pending')
        self.now+=1;self.callback(edit('late'),n);self.assertNotEqual(self.state(),'saved')
    def test_rights_revoked_between_command_and_callback(self):
        n=self.begin();self.room.rights=False
        self.assertFalse(self.callback(edit(1),n));self.assertEqual(self.room.commits,0);self.assertEqual(self.state(),'denied')
    def test_changed_outside_becomes_a_copy_never_saved(self):
        n=self.begin();orig=self.b.base
        def outside(op,cap,**kw):
            if op=='check':raise docs.HeadConflict()
            if op=='recovery_begin':return dict(upload='r')
            if op=='recovery_chunk':return dict(offset=len(docs.dec(kw['data'])))
            if op=='recovery_finish':return dict(id='copy',version=1)
            return orig(op,cap,**kw)
        self.b.base=outside;self.assertTrue(self.callback(edit(1),n));self.assertEqual((self.room.commits,self.state()),(0,'copy'))
    def test_lost_publication_reply_is_proven_later(self):
        n=self.begin();self.room.down=True;self.assertFalse(self.callback(edit(1),n));self.assertNotEqual(self.state(),'saved')
        self.room.down=False;self.reply=dict(state='none');self.b.auth(self.sid);self.tick(61);self.assertEqual((self.state(),self.room.commits),('saved',1))
    def test_newer_warning_wins(self):
        n=self.begin();self.callback(edit(1),n);self.d['notice']='retry';self.assertEqual(self.state(),'retry')

class TwoWriters(Clock):
    fixture=fixtures.Rooms
    def setUp(self):
        super().setUp();self.sid2,self.peer=self.b.start('B')
        self.one=self.room.a['editorConfig']['user']['id'];self.two=self.peer['editorConfig']['user']['id']
    def leave(self,**kw):self.b.event(dict(op='left',event=1,doc=self.room.k,departed=self.two,remaining=self.one))
    def pending(self,**kw):self.b.event(dict(op='handoff_pending',event=2,doc=self.room.k,departed=self.two,remaining=self.one,**kw))
    def test_both_writers_share_one_command_and_both_are_rechecked(self):
        self.b.changed(self.sid);self.b.changed(self.sid2);self.tick(3);self.assertEqual(len(self.sent),1)
        self.room.denied.add('B');self.assertFalse(self.callback(edit(1),self.sent[0]['nonce'],who=self.room.a));self.assertEqual(self.room.author,[])
    def test_no_command_while_a_departure_is_being_confirmed(self):
        self.b.changed(self.sid2);self.leave();self.tick(60);self.assertEqual(self.sent,[]);self.assertEqual(self.state(),'handoff')
    def test_autosave_never_completes_a_departure(self):
        self.b.changed(self.sid2);self.tick(3);self.leave();self.assertTrue(self.callback(edit(1),self.sent[0]['nonce'],who=self.peer))
        self.assertIn(self.two,self.d['users']);self.assertIn('leaving',self.d)
    def test_departure_after_a_confirmed_autosave(self):
        self.b.changed(self.sid2);self.tick(3);self.assertTrue(self.callback(edit(1),self.sent[0]['nonce'],who=self.peer))
        self.leave();self.pending(unchanged=True)
        self.assertNotIn(self.two,self.d['users']);self.assertEqual(self.state(),'saved');self.assertEqual(self.d['writer'],'A')
    def test_room_closes_after_the_last_editor_left_first(self):
        # The engine names the last editor in the final callback, even after a handover.
        self.b.changed(self.sid2);self.tick(3);self.callback(edit(1),self.sent[0]['nonce'],who=self.peer)
        self.leave();self.pending(unchanged=True);self.now+=1
        self.assertTrue(self.callback(edit(1),who=self.peer,status=2));self.assertTrue(self.d['closed']);self.assertEqual(len(self.room.author),1)
    def test_late_export_of_the_departed_uses_the_rights_of_the_remaining(self):
        self.b.changed(self.sid2);self.tick(3);self.callback(edit(1),self.sent[0]['nonce'],who=self.peer)
        self.leave();self.pending(unchanged=True);self.now+=1;self.room.denied.add('A')
        self.callback(edit(2),who=self.peer,status=2);self.assertEqual(len(self.room.author),1)
        self.assertFalse(self.callback(edit(2),who=dict(editorConfig=dict(user=dict(id='9-ffffffffffff'))),status=2))
    def test_no_handover_inside_an_export(self):
        self.b.changed(self.sid2);self.tick(3);self.callback(edit(1),self.sent[0]['nonce'],who=self.peer)
        self.leave();self.b.transfer=(('x',),);self.pending(unchanged=True);self.assertIn(self.two,self.d['users']);self.assertEqual(self.state(),'retry')
    def test_departure_without_proof_keeps_both(self):
        self.b.changed(self.sid2);self.leave();self.pending(unchanged=True);self.assertIn(self.two,self.d['users']);self.assertEqual(self.state(),'retry')
    def test_departure_not_confirmed_for_another_reason_keeps_both(self):
        self.b.changed(self.sid2);self.tick(3);self.callback(edit(1),self.sent[0]['nonce'],who=self.peer)
        self.leave();self.pending();self.assertIn(self.two,self.d['users']);self.assertEqual(self.state(),'retry')
        # Typing goes on: later edits are still saved, with both authors checked.
        self.b.changed(self.sid);self.tick(3);self.assertEqual(len(self.sent),2);self.assertTrue(self.callback(edit(2),self.sent[1]['nonce']))
        self.assertIn(self.two,self.d['users'])

class Opened(Clock):
    fixture=fixtures.Rooms
    def record(self):
        seen=[];orig=self.b.base
        def rpc(op,cap,**kw):
            if op=='opened':seen.append((cap,self.room.head))
            return orig(op,cap,**kw)
        self.b.base=rpc;return seen
    def test_each_editor_records_its_own_version_once(self):
        seen=self.record();self.room.head=4;self.d['v']=4;self.b.start('B');self.assertEqual(seen,[('B',4)])
        self.b.changed(self.sid);self.tick(3);self.callback(edit(1),self.sent[0]['nonce']);self.assertEqual(seen,[('B',4)])
    def test_viewer_records_nothing(self):
        seen=self.record();self.b.start('R');self.assertEqual(seen,[])
    def test_no_editor_without_a_recorded_version(self):
        orig=self.b.base
        def rpc(op,cap,**kw):
            if op=='opened':raise TimeoutError()
            return orig(op,cap,**kw)
        self.b.base=rpc
        with self.assertRaises(TimeoutError):self.b.start('B')
        self.assertEqual(set(self.d['users'].values()),{'A'})

class Stream(unittest.TestCase):
    def seen(self,data,step=None):
        s=docs.Changes();return [s.feed(data[i:i+(step or len(data))]) for i in range(0,len(data),step or len(data))]
    def test_change_messages(self):
        for step in (None,1,7):
            with self.subTest(step):
                self.assertTrue(any(self.seen(frame(CHANGE),step)));self.assertFalse(any(self.seen(frame(b'3')+frame(b'42["message",{"type":"isSaveLock"}]')+frame(b'',9),step)))
                self.assertTrue(any(self.seen(frame(b'3')+frame(CHANGE+b'x'*70000)+frame(b'2'),step or 4096)))
                self.assertTrue(any(self.seen(frame(CHANGE[:20],fin=False)+frame(b'ping',9)+frame(CHANGE[20:],0),step)))
    def test_text_that_quotes_the_type_is_not_a_change(self):
        self.assertFalse(any(self.seen(frame(json.dumps(['message',{'type':'cursor','cursor':CHANGE.decode()}]).encode()))))
    def test_compressed_messages_count(self):self.assertTrue(any(self.seen(frame(b'\x00\x01',rsv=4))))
    def test_large_message_is_not_buffered(self):
        s=docs.Changes();head=frame(CHANGE+b'x'*10**6);s.feed(head[:5000]);self.assertLess(len(s.buffer),200)
    def test_end_of_a_long_change_counts_too(self):
        s=docs.Changes();data=frame(CHANGE+b'x'*9000);self.assertTrue(s.feed(data[:500]));self.assertFalse(s.feed(data[500:5000]));self.assertTrue(s.feed(data[5000:]))

class Node(unittest.TestCase):
    """The adapter inside the container owns the single command slot."""
    def setUp(self):
        self.now=100.0;self.posts=[];self.answer=0;self.calls=[];self.notes=[];self.d=dict(tag='t',until=1e9)
        def fetch(path,method,data,headers,limit):
            self.posts.append(json.loads(data))
            if isinstance(self.answer,Exception):raise self.answer
            return 200,{},json.dumps(dict(error=self.answer)).encode()
        def sleep(s):self.now+=s
        def call(**kw):self.calls.append(kw);return dict(ok=True)
        for p in (patch.object(agent,'fetch',fetch),patch.object(agent.time,'monotonic',lambda:self.now),patch.object(agent.time,'sleep',sleep),patch.object(agent,'call',call),
                  patch.object(agent,'emit',self.notes.append),patch.object(agent,'inbox',b's'*48,create=True)):
            p.start();self.addCleanup(p.stop)
    def ask(self,nonce='auto-1'):return agent.autosave('k',self.d,nonce)['state']
    def test_sends_one_command(self):
        self.assertEqual(self.ask(),'sent');self.assertEqual(self.posts,[dict(c='forcesave',key='k',userdata='auto-1')])
        self.assertEqual(self.ask('auto-2'),'busy');self.assertEqual(len(self.posts),1)
        self.now+=agent.AUTO_WAIT+1;self.assertEqual(self.ask('auto-3'),'sent')
    def test_no_changes_frees_the_slot(self):
        self.answer=4;self.assertEqual(self.ask(),'none');self.answer=0;self.assertEqual(self.ask('auto-2'),'sent')
    def test_refusal_and_lost_reply(self):
        self.answer=6;self.assertEqual(self.ask(),'refused');self.answer=TimeoutError();self.assertEqual(self.ask('auto-2'),'unknown')
        self.assertEqual(self.ask('auto-3'),'busy','an accepted command may still be running')
    def test_nonces_are_never_confused(self):
        self.ask();self.d['checkpoint']=('b','a','c0'*16);ok=dict(status=6,forcesavetype=0)
        self.assertTrue(agent.matches_autosave(self.d,dict(ok,userdata='auto-1')));self.assertFalse(agent.matches_checkpoint(self.d,dict(ok,userdata='auto-1')))
        self.assertTrue(agent.matches_checkpoint(self.d,dict(ok,userdata='c0'*16)));self.assertFalse(agent.matches_autosave(self.d,dict(ok,userdata='c0'*16)))
        for bad in (dict(status=2),dict(forcesavetype=1),dict(userdata=None),dict(userdata='auto-2')):
            self.assertFalse(agent.matches_autosave(self.d,dict(dict(ok,userdata='auto-1'),**bad)))
    def test_only_a_prefixed_nonce_is_accepted(self):
        with self.assertRaises(ValueError):self.ask('c0'*16)
    def test_checkpoint_waits_for_the_autosave(self):
        self.ask();started=self.now;agent.checkpoint('k',self.d,('b','a'))
        self.assertGreaterEqual(self.now-started,agent.AUTO_WAIT);self.assertEqual(len(self.posts),2);self.assertFalse(self.posts[1]['userdata'].startswith('auto-'))
    def test_autosave_is_refused_during_a_checkpoint(self):
        seen=[]
        def call(**kw):seen.append((kw['op'],self.ask('auto-9')));return dict(ok=True)
        self.answer=4
        with patch.object(agent,'call',call):agent.checkpoint('k',self.d,('b','a'))
        self.assertEqual([s for s in seen if s[0]=='left'],[('left','busy')]);self.assertEqual(self.ask(),'none')
    def test_checkpoint_reports_that_nothing_was_left_to_save(self):
        self.answer=4;agent.checkpoint('k',self.d,('b','a'));self.assertTrue(self.calls[-1]['unchanged'])
        self.answer=0;self.d.pop('checkpoint');agent.checkpoint('k',self.d,('b','a'));self.assertEqual(self.calls[-1]['op'],'handoff_pending');self.assertFalse(self.calls[-1].get('unchanged'))

class Callback(wire.ResultRetry):
    """The nonce accompanies every block and the slot is freed whatever happens."""
    def run_auto(self,*responses,refuse=None,userdata='auto-1',status=6):
        real=agent.verify
        def verify(secret,token):
            m=real(secret,token);self.doc['auto']=('auto-1',self.now+50);m.update(forcesavetype=0,userdata=userdata,status=status);return m
        with patch.object(agent,'verify',verify):return self.run_callback(*responses,refuse=refuse)
    def test_blocks_carry_the_nonce(self):
        self.assertEqual(self.run_auto(wire.full()),0);self.assertEqual({c.get('auto') for c in self.saves()},{'auto-1'});self.assertNotIn('auto',self.doc);self.assertNotIn('checkpoint',[c['op'] for c in self.calls])
    def test_other_nonce_is_an_ordinary_save(self):
        self.assertEqual(self.run_auto(wire.full(),userdata='x'),0);self.assertEqual({c.get('auto') for c in self.saves()},{None});self.assertIn('auto',self.doc)
    def test_refused_publication_frees_the_slot(self):
        self.assertEqual(self.run_auto(wire.full(),refuse=lambda kw:ValueError() if kw['op']=='save' else None),1);self.assertNotIn('auto',self.doc)
    def test_engine_save_error_is_reported(self):
        self.assertEqual(self.run_auto(status=7),1);self.assertNotIn('auto',self.doc);self.assertEqual((self.calls,self.unsaved),([],[dict(op='unsaved',doc=wire.KEY)]))
for name in dir(wire.ResultRetry):
    if name.startswith('test_'):setattr(Callback,name,None)  # Run by its own module.

class Page(unittest.TestCase):
    def ask(self,method,path,site='same-origin',origin='https://h:1'):
        a=fixtures.Rooms();a.setUp();b=a.b;b.authority='h:1';b.origin='https://h:1';b.changed(a.s);h=object.__new__(docs.Gateway)
        h.server=type('S',(),dict(bridge=b))();h.path=path;h.command=method;sent=[];fields={'Content-Length':'0','Cookie':'__Host-PerimetrDocs='+a.s,'Host':'h:1','Sec-Fetch-Site':site}
        if origin:fields['Origin']=origin
        h.headers=type('H',(dict,),dict(get_all=lambda s,n:[s[n]] if n in s else None))(fields);h.rfile=None;h.reply=lambda code,body,*_:sent.append((code,body.decode()))
        with contextlib.redirect_stdout(io.StringIO()):h.do_GET()
        return sent[0],b.docs[a.k]
    def test_save_request(self):
        sent,d=self.ask('POST','/session-save');self.assertEqual(sent,(200,'saving'));self.assertTrue(d['urgent'])
    def test_save_request_from_another_site(self):
        for kw in (dict(site='cross-site'),dict(origin='https://other'),dict(origin=None)):
            with self.subTest(kw):sent,d=self.ask('POST','/session-save',**kw);self.assertEqual(sent[0],403);self.assertNotIn('urgent',d)
    def test_reading_the_state_requests_nothing(self):
        sent,d=self.ask('GET','/session-state');self.assertEqual(sent,(200,'saving'));self.assertNotIn('urgent',d)
    def test_saved_is_shown_for_the_confirmed_state_only(self):
        text=Path(docs.__file__).read_text(encoding='utf-8');self.assertEqual(text.count("'Сохранено"),1);self.assertNotIn('Изменения переданы',text)

if __name__=='__main__':unittest.main()
