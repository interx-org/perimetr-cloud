"""Transport recovery of signed ONLYOFFICE results. No network, threads or sleeps."""
import http.client, io, json, time, unittest
from unittest.mock import patch
import docs_node as agent

KEY='a1'*20
TAG='b2'*32
SECRET=b's'*48
ORIGIN='https://192.0.2.1:9090'
RESULT='/cache/files/data/'+KEY+'/output.docx/output.docx?md5=signature&expires=99'
RAW=b'aaaabbbbcc'  # three blocks once BLOCK is patched to 4
RealConnection=http.client.HTTPConnection


class Wire(io.RawIOBase):
    """Bytes are delivered, exceptions raised, callables run; then EOF."""
    def __init__(self,parts):self.parts=list(parts)
    def readable(self):return True
    def readinto(self,target):
        while self.parts:
            part=self.parts.pop(0)
            if isinstance(part,BaseException):raise part
            if callable(part):part();continue
            n=min(len(target),len(part));target[:n]=part[:n]
            if part[n:]:self.parts.insert(0,part[n:])
            return n
        return 0


class Socket:
    def __init__(self,parts):self.parts=parts;self.sent=b'';self.timeouts=[]
    def sendall(self,data):self.sent+=data
    def makefile(self,*a,**kw):return io.BufferedReader(Wire(self.parts))
    def settimeout(self,value):self.timeouts.append(value)
    def close(self):pass


def head(length,status='200 OK',extra=''):
    size='' if length is None else 'Content-Length: '+str(length)+'\r\n'
    return ('HTTP/1.1 '+status+'\r\n'+size+extra+'\r\n').encode()

def full(raw=RAW):return [head(len(raw)),raw]


class ResultRetry(unittest.TestCase):
    def setUp(self):
        self.now=1000.0

    def tick(self,seconds):
        def advance():self.now+=seconds
        return advance

    def run_callback(self,*responses,status=6,checkpoint=False,refuse=None):
        self.calls=[];self.unsaved=[];self.notes=[];self.replies=[];self.sockets=[]
        pending=list(responses);case=self
        self.doc=dict(tag=TAG,until=float('inf'))
        msg=dict(key=KEY,status=status,url=ORIGIN+RESULT,users=['user-1'])
        if checkpoint:
            self.doc['checkpoint']=('gone','stay','nonce')
            msg.update(forcesavetype=0,userdata='nonce')

        class Connection(RealConnection):
            def connect(self):
                case.assertTrue(pending,'unexpected extra GET')
                parts=pending.pop(0)
                self.sock=Socket(parts);case.sockets.append(self.sock)
                if isinstance(parts,BaseException):raise parts

        def call(**kw):
            # A failure report publishes and confirms nothing.
            if kw['op']=='unsaved':self.unsaved.append(kw);return dict(ok=True)
            self.calls.append(kw)
            if refuse and refuse(kw):raise refuse(kw)
            return dict(ok=True)

        handler=object.__new__(agent.Handler)
        handler.command='POST';handler.path='/out/'+KEY+'/'+TAG;handler.rfile=io.BytesIO(b'{}')
        token=agent.sign(SECRET,dict(payload=msg,exp=int(time.time())+60))
        handler.headers={'Content-Length':'2','Authorization':'Bearer '+token}
        handler.reply=lambda code,data:self.replies.append((code,json.loads(data)))
        with patch.object(agent,'BLOCK',4),patch.object(agent,'call',call),\
             patch.object(agent,'emit',self.notes.append),\
             patch.object(agent,'outbox',SECRET,create=True),patch.object(agent,'origin',ORIGIN,create=True),\
             patch.dict(agent.docs,{KEY:self.doc},clear=True),\
             patch.object(agent.http.client,'HTTPConnection',Connection),\
             patch.object(agent.time,'monotonic',lambda:self.now):
            handler.do_POST()
        self.assertEqual(len(self.replies),1);self.assertEqual(self.replies[0][0],200)
        self.assertFalse(agent.saving.locked())
        # Every attempt asks for exactly the same signed local path.
        for sock in self.sockets:
            if sock.sent:self.assertTrue(sock.sent.startswith(('GET '+RESULT+' HTTP/1.1\r\n').encode()))
        log=json.dumps(self.notes)
        for private in (KEY,TAG,'signature','/cache/','user-1','nonce',SECRET.decode()):
            self.assertNotIn(private,log)
        return self.replies[0][1]['error']

    def saves(self):return [c for c in self.calls if c['op']=='save']
    def offsets(self):return [c['offset'] for c in self.saves()]
    def retries(self):return [n['status'] for n in self.notes if n['note']=='result-read-retry']

    def assert_published(self,raw=RAW):
        rows=self.saves()
        self.assertEqual(self.offsets(),list(range(0,len(raw),4)))
        self.assertEqual(b''.join(agent.dec(r['data']) for r in rows),raw)
        for field in ('tx','position','total','status','doc'):
            self.assertEqual(len({r[field] for r in rows}),1,field)
        self.assertEqual(rows[0]['total'],len(raw))

    # Recovery
    def test_uninterrupted_uses_one_get(self):
        for status in (2,6):
            with self.subTest(status=status):
                self.assertEqual(self.run_callback(full(),status=status),0)
                self.assert_published();self.assertEqual(len(self.sockets),1);self.assertEqual(self.retries(),[])

    def test_short_read_recovers(self):
        for status in (2,6):
            with self.subTest(status=status):
                self.assertEqual(self.run_callback([head(10),b'aaaabb'],full(),status=status),0)
                self.assert_published();self.assertEqual(len(self.sockets),2);self.assertEqual(self.retries(),[1])
                self.assertEqual({r['status'] for r in self.saves()},{status})

    def test_fragmented_body_is_not_a_short_read(self):
        self.assertEqual(self.run_callback([head(10),b'a',b'aaab',b'bb',b'bc',b'c']),0)
        self.assert_published();self.assertEqual(len(self.sockets),1)

    def test_timeout_after_prefix_recovers(self):
        self.assertEqual(self.run_callback([head(10),b'aaaa',TimeoutError()],full()),0)
        self.assert_published();self.assertEqual(len(self.sockets),2)

    def test_failure_before_response_recovers(self):
        for name,first in (('connect',ConnectionRefusedError()),('reset',[ConnectionResetError()]),('closed',[])):
            with self.subTest(name):
                self.assertEqual(self.run_callback(first,full()),0)
                self.assert_published();self.assertEqual(len(self.sockets),2)

    def test_connection_close_response_recovers(self):
        closing=[head(10,extra='Connection: close\r\n'),RAW]
        self.assertEqual(self.run_callback([closing[0],b'aaaab'],closing),0);self.assert_published()

    def test_partial_block_is_never_mixed(self):
        # "bb" was read but never forwarded, so the block comes whole from the retry.
        self.assertEqual(self.run_callback([head(10),b'aaaabb'],full(b'aaaaXYZWcc')),0)
        self.assert_published(b'aaaaXYZWcc')

    def test_second_retry_after_truncated_prefix(self):
        self.assertEqual(self.run_callback([head(10),b'aaaabbbb'],[head(10),b'aaaab'],full()),0)
        self.assert_published();self.assertEqual(self.retries(),[1,2])

    # Refusal
    def test_retries_are_bounded(self):
        cut=[head(10),b'aaaab']
        self.assertEqual(self.run_callback(cut,cut,cut,full(),checkpoint=True),1)
        self.assertEqual(len(self.sockets),3);self.assertEqual(self.offsets(),[0])
        self.assertIn('checkpoint',self.doc)
        self.assertEqual(self.notes[-1],dict(note='callback-failure',stage='output-read'))

    def test_truncated_prefix_is_refused(self):
        cut=[head(10),b'aaaabb']
        self.assertEqual(self.run_callback([head(10),b'aaaabbbbc'],cut,cut,full()),1)
        self.assertEqual(self.offsets(),[0,4]);self.assertEqual(len(self.sockets),3)

    def test_changed_prefix_is_refused(self):
        for raw in (b'Xaaabbbbcc',b'aaaabbbXcc'):
            with self.subTest(raw=raw):
                self.assertEqual(self.run_callback([head(10),b'aaaabbbb'],full(raw),full(),checkpoint=True),1)
                self.assertEqual(self.offsets(),[0,4]);self.assertEqual(len(self.sockets),2)
                self.assertIn('checkpoint',self.doc)

    def test_changed_total_is_refused(self):
        for raw in (RAW+b'c',RAW[:-1]):
            for prefix in (b'',b'aaaa'):
                with self.subTest(size=len(raw),prefix=prefix):
                    self.assertEqual(self.run_callback([head(10),prefix] if prefix else [head(10)],full(raw),full()),1)
                    self.assertEqual(len(self.sockets),2);self.assertEqual(self.offsets(),[0] if prefix else [])

    def test_callback_refusal_is_not_retried(self):
        # A broken pipe inside call() is an OSError but never a read failure.
        for exc in (ValueError(),TimeoutError(),BrokenPipeError()):
            for at in (0,4,8):
                with self.subTest(type(exc).__name__,at=at):
                    refuse=lambda kw:exc if kw.get('offset')==at else None
                    self.assertEqual(self.run_callback(full(),full(),checkpoint=True,refuse=refuse),1)
                    self.assertEqual(len(self.sockets),1);self.assertEqual(self.offsets(),list(range(0,at+1,4)))
                    self.assertIn('checkpoint',self.doc)

    def test_refusal_after_recovery_is_not_retried(self):
        refuse=lambda kw:ValueError() if kw.get('offset')==4 else None
        self.assertEqual(self.run_callback([head(10),b'aaaa'],full(),full(),refuse=refuse),1)
        self.assertEqual(len(self.sockets),2);self.assertEqual(self.offsets(),[0,4])

    def test_bad_status_is_not_retried(self):
        for status in ('403 Forbidden','404 Not Found','206 Partial Content','500 Error'):
            with self.subTest(status):
                bad=[head(10,status),RAW]
                self.assertEqual(self.run_callback(bad,full()),1)
                self.assertEqual(len(self.sockets),1);self.assertEqual(self.calls,[])
                self.assertEqual(self.run_callback([head(10),b'aaaa'],bad,full()),1)
                self.assertEqual(len(self.sockets),2);self.assertEqual(self.offsets(),[0])

    def test_malformed_metadata_is_not_retried(self):
        for length in (None,'x',0,-1,agent.OUTPUT_MAX+1):
            with self.subTest(length=length):
                self.assertEqual(self.run_callback([head(length),RAW],full()),1)
                self.assertEqual(len(self.sockets),1);self.assertEqual(self.calls,[])
        self.assertEqual(self.run_callback([b'garbage\r\n\r\n'],full()),1)
        self.assertEqual(len(self.sockets),1)

    def assert_framing_refused(self,*bad):
        """Refused on the first GET and on a retry, never followed by another GET."""
        self.assertEqual(self.run_callback(list(bad),full(),checkpoint=True),1)
        self.assertEqual(len(self.sockets),1);self.assertEqual(self.calls,[]);self.assertIn('checkpoint',self.doc)
        self.assertEqual(self.run_callback([head(10),b'aaaa'],list(bad),full(),checkpoint=True),1)
        self.assertEqual(len(self.sockets),2);self.assertEqual(self.offsets(),[0]);self.assertIn('checkpoint',self.doc)

    def test_non_strict_length_is_refused(self):
        for length in ('+10','1_0','010','10,10','10, 10'):
            with self.subTest(length=length):self.assert_framing_refused(head(length),RAW)

    def test_duplicate_length_is_refused(self):
        for extra in ('Content-Length: 10\r\n','content-length: 11\r\n','Content-Length: \r\n'):
            with self.subTest(extra=extra):self.assert_framing_refused(head(10,extra=extra),RAW)

    def test_transfer_encoding_is_refused(self):
        chunked=b'a\r\naaaabbbbcc\r\n0\r\n\r\n'
        for coding,body in (('chunked',chunked),('identity',RAW),('gzip',RAW),('',RAW)):
            for length in (10,None):
                with self.subTest(coding=coding,length=length):
                    self.assert_framing_refused(head(length,extra='Transfer-Encoding: '+coding+'\r\n'),body)

    def test_unparsed_header_is_refused(self):
        # The parser stops at a malformed line, hiding any framing header from there on.
        for extra in ('Broken\r\nContent-Length: 11\r\n','Transfer-Encoding : chunked\r\n'):
            with self.subTest(extra=extra):self.assert_framing_refused(head(10,extra=extra),RAW)

    # Deadline
    def test_no_retry_without_time(self):
        with patch.object(agent,'RETRY_WINDOW',0):
            self.assertEqual(self.run_callback([head(10),b'aaaa'],full()),1)
        self.assertEqual(len(self.sockets),1);self.assertEqual(self.retries(),[])

    def test_deadline_expires_during_retry(self):
        slow=[head(10),b'aaaa',self.tick(agent.RETRY_WINDOW),b'bbbb',b'cc']
        self.assertEqual(self.run_callback([head(10),b'aaaa'],slow,full(),checkpoint=True),1)
        # The block that arrived at the deadline is discarded, not delivered late.
        self.assertEqual(len(self.sockets),2);self.assertEqual(self.offsets(),[0])
        self.assertIn('checkpoint',self.doc)

    def test_late_final_block_is_not_delivered(self):
        late=self.tick(agent.RETRY_WINDOW)
        for tail in ([late,b'cc'],[b'c',late,b'c']):
            with self.subTest(parts=len(tail)):
                self.now=1000.0
                self.assertEqual(self.run_callback([head(10),b'aaaa'],[head(10),b'aaaabbbb',*tail],full(),checkpoint=True),1)
                self.assertEqual(len(self.sockets),2);self.assertEqual(self.offsets(),[0,4])
                self.assertIn('checkpoint',self.doc)

    def test_late_response_is_not_read(self):
        late=[self.tick(agent.RETRY_WINDOW),*full()]
        self.assertEqual(self.run_callback([head(10),b'aaaa'],late,full(),checkpoint=True),1)
        self.assertEqual(len(self.sockets),2);self.assertEqual(self.offsets(),[0])
        self.assertEqual(self.sockets[1].timeouts,[]);self.assertIn('checkpoint',self.doc)

    def publishing(self,offset,seconds):
        def hook(kw):
            if kw.get('offset')==offset:self.now+=seconds
        return hook

    def test_socket_timeout_is_capped_by_deadline(self):
        responses=[head(10),b'aaaa'],full()
        self.assertEqual(self.run_callback(*responses,refuse=self.publishing(4,agent.RETRY_WINDOW-10)),0)
        self.assert_published();self.assertEqual(self.sockets[1].timeouts[-1],10)

    def test_first_attempt_keeps_no_overall_deadline(self):
        slow=self.publishing(0,agent.RETRY_WINDOW*2)
        self.assertEqual(self.run_callback(full(),refuse=slow),0);self.assert_published()

    # Checkpoint
    def test_exactly_one_checkpoint_after_recovery(self):
        self.assertEqual(self.run_callback([head(10),b'aaaabb'],[head(10),b'aaaabbbb'],full(),checkpoint=True),0)
        self.assert_published();self.assertNotIn('checkpoint',self.doc)
        self.assertEqual([c['op'] for c in self.calls],['save','save','save','checkpoint'])
        self.assertEqual(self.calls[-1],dict(op='checkpoint',doc=KEY,departed='gone',remaining='stay',at=self.calls[0]['position']))

    def test_final_save_never_confirms_checkpoint(self):
        self.assertEqual(self.run_callback([head(10),b'aaaa'],full(),status=2,checkpoint=True),0)
        self.assert_published();self.assertEqual(len(self.calls),3);self.assertIn('checkpoint',self.doc)

    def test_failed_checkpoint_is_not_retried(self):
        for exc in (ValueError(),TimeoutError()):
            with self.subTest(type(exc).__name__):
                refuse=lambda kw:exc if kw['op']=='checkpoint' else None
                self.assertEqual(self.run_callback(full(),full(),checkpoint=True,refuse=refuse),1)
                self.assertEqual(len(self.sockets),1)
                self.assertEqual([c['op'] for c in self.calls],['save','save','save','checkpoint'])
                self.assertEqual(self.doc.get('checkpoint'),('gone','stay','nonce'))

    def test_checkpoint_stays_pending_until_confirmed(self):
        seen=[]
        def observe(kw):
            if kw['op']=='checkpoint':seen.append(self.doc.get('checkpoint'))
        self.assertEqual(self.run_callback(full(),checkpoint=True,refuse=observe),0)
        self.assertEqual(seen,[('gone','stay','nonce')]);self.assertNotIn('checkpoint',self.doc)

    def test_newer_checkpoint_is_not_removed(self):
        newer=('gone','stay','newer')
        def replace(kw):
            if kw['op']=='checkpoint':self.doc['checkpoint']=newer
        self.assertEqual(self.run_callback(full(),checkpoint=True,refuse=replace),0)
        self.assertEqual(self.doc.get('checkpoint'),newer)

class Trickled(unittest.TestCase):
    """The engine keeps sending, so no single socket read ever times out."""
    def run_trickle(self,prefix):
        import socket,threading
        left,right=socket.socketpair();stop=threading.Event()
        def send():
            try:
                right.sendall(prefix);end=time.monotonic()+3
                while time.monotonic()<end and not stop.wait(.04):right.sendall(b'H')
                right.shutdown(socket.SHUT_WR)
            except OSError:pass
        class Trickle(RealConnection):
            def connect(self):self.sock=left
        t=threading.Thread(target=send,daemon=True);got=[]
        try:
            with patch.object(agent.http.client,'HTTPConnection',Trickle),patch.object(agent,'READ_TIMEOUT',.3),patch.object(agent,'RESULT_RETRIES',0):
                t.start();started=time.monotonic()
                try:
                    for block in agent.result_blocks(RESULT):got.append(block)
                    error=None
                except Exception as e:error=type(e)
                took=time.monotonic()-started
        finally:stop.set();left.close();right.close();t.join(1)
        # Ended by the limit itself, not by the peer and not before the limit.
        self.assertTrue(.29<=took<1.5,took);self.assertEqual((error,got),(ValueError,[]))

    def test_status_line(self):self.run_trickle(b'')
    def test_headers(self):self.run_trickle(b'HTTP/1.1 200 OK\r\nContent-Length: 500\r\nX: ')
    def test_first_attempt_body(self):self.run_trickle(b'HTTP/1.1 200 OK\r\nContent-Length: 500\r\n\r\n')

class LateTimer(unittest.TestCase):
    def test_result_past_the_limit_is_refused_even_if_the_timer_lags(self):
        now=[1000.0]
        class Never:
            def __init__(self,*a):pass
            def start(self):pass
            def cancel(self):pass
            def join(self):pass
        with patch.object(agent.threading,'Timer',Never),patch.object(agent.time,'monotonic',lambda:now[0]):
            with self.assertRaises(agent.Interrupted):
                with agent.cut_after(None,40):now[0]+=40

if __name__=='__main__':unittest.main()
