import threading,time,unittest
import docs

class ParallelChecks(unittest.TestCase):
    """A rights check of one document must not hold up the others or their saves."""
    def setUp(self):
        b=self.b=object.__new__(docs.Bridge);b.mutex=threading.RLock();b.call=lambda op,**kw:{}
        until=time.monotonic()+600;b.docs={};b.cookies={}
        for x in 'ab':
            b.docs[x]=dict(file='f'+x,v=1,closed=False,until=until,renewed=time.monotonic(),writer='cap'+x,users={x+'-1':'cap'+x})
            b.cookies['s'+x]=(x,'cap'+x,until,True)
        self.entered=threading.Event();self.go=threading.Event();self.addCleanup(self.go.set)
        self.calls=[];self.version={'capa':1,'capb':1};self.slow={'capa'};self.denied=set()
        b.base=self.base
    def base(self,op,cap,**kw):
        self.calls.append((op,cap))
        if op!='check':return {}
        found=dict(id='f'+cap[-1],version=self.version[cap],edit=True,user=cap)
        if cap in self.slow:
            self.slow.discard(cap);self.entered.set();self.go.wait(5)
        if cap in self.denied:raise PermissionError()
        return found
    def run_auth(self,sid):
        out=[]
        def work():
            try:out.append(self.b.auth(sid))
            except Exception as exc:out.append(type(exc))
        t=threading.Thread(target=work,daemon=True);t.start();return t,out
    def begin(self):
        t,out=self.run_auth('sa');self.assertTrue(self.entered.wait(2));return t,out
    def test_another_document_is_not_held_up(self):
        first,_=self.begin();other,out=self.run_auth('sb');other.join(1)
        self.assertEqual(out,['b']);self.go.set();first.join(2)
    def test_registry_is_free_for_a_save(self):
        first,out=self.begin()
        self.assertTrue(self.b.mutex.acquire(timeout=1));self.b.mutex.release()
        self.go.set();first.join(2);self.assertEqual(out,['a'])
    def test_save_during_the_check_is_not_a_refusal(self):
        first,out=self.begin();got=self.b.mutex.acquire(timeout=1);self.assertTrue(got)
        self.b.docs['a']['v']=2;self.version['capa']=2;self.b.mutex.release()
        self.go.set();first.join(2);self.assertEqual(out,['a'])
    def test_room_closed_during_the_check_refuses(self):
        first,out=self.begin();got=self.b.mutex.acquire(timeout=1);self.assertTrue(got)
        self.b.docs['a']['closed']=True;self.b.mutex.release()
        self.go.set();first.join(2);self.assertEqual(out,[ValueError])
    def test_session_removed_during_the_check_refuses(self):
        first,out=self.begin();got=self.b.mutex.acquire(timeout=1);self.assertTrue(got)
        self.b.cookies.pop('sa');self.b.mutex.release()
        self.go.set();first.join(2);self.assertEqual(out,[KeyError])
    def test_old_answer_is_asked_again(self):
        # The registry stayed busy after the answer: rights may be gone by now.
        first,out=self.begin();got=self.b.mutex.acquire(timeout=1);self.assertTrue(got)
        self.go.set();time.sleep(docs.CHECK_FRESH+.2);self.denied.add('capa');self.b.mutex.release()
        first.join(2);self.assertEqual(out,[PermissionError])
    def test_first_answer_ages_while_the_peer_is_asked(self):
        # The own rights were confirmed first and withdrawn while the peer's answer was slow.
        self.b.docs['a']['users']['c-1']='capc';self.version['capc']=1;self.slow={'capc'}
        rpc=self.b.base;self.b.base=lambda op,cap,**kw:dict(rpc(op,cap,**kw),id='fa')
        first,out=self.begin();self.assertEqual(self.calls[0],('check','capa'))
        self.denied.add('capa');time.sleep(docs.CHECK_FRESH+.2);self.go.set()
        first.join(2);self.assertEqual(out,[PermissionError])
    def test_peer_without_rights_closes_the_room(self):
        self.slow.clear();self.b.docs['a']['users']['c-1']='capc';self.version['capc']=1;self.denied.add('capc')
        with self.assertRaises(PermissionError):self.b.auth('sa')
        self.assertTrue(self.b.docs['a']['closed'])

if __name__=='__main__':unittest.main()
