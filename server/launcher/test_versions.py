import hashlib
import io
import unittest
import zipfile
import docs


def export(second, ext='docx', edit=None):
    main = {'docx': 'word/document.xml', 'xlsx': 'xl/workbook.xml', 'pptx': 'ppt/presentation.xml'}[ext]
    parts = {'[Content_Types].xml': b'<Types/>', '_rels/.rels': b'<R/>', main: b'<A/>', 'media/image.png': b'abc', 'docProps/core.xml': b'<meta/>'}
    if edit:
        parts.update(edit)
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, 'w') as archive:
        for name, value in parts.items():
            archive.writestr(zipfile.ZipInfo(name, (2026, 12, 22, 21, 1, second)), value)
    return buf.getvalue()


class Versions(unittest.TestCase):
    def setUp(self):
        self.bridge = object.__new__(docs.Bridge)
        self.finished = []
        self.abandoned = []
        def rpc(op, cap, **kw):
            self.assertEqual(cap, 'writer')
            if op == 'begin': return {'upload': 'u'}
            if op == 'chunk': return {'offset': kw['offset'] + len(docs.dec(kw['data']))}
            if op == 'abandon':
                self.abandoned.append((kw['upload'], kw['expected']))
                return {'ok': True}
            self.assertEqual(op, 'finish')
            self.finished.append(kw['expected'])
            return {'version': kw['expected']+1}
        self.bridge.base = rpc

    def send(self, doc, data, pos, status):
        for offset in range(0, len(data), docs.BLOCK):
            self.bridge.stage(doc, 'writer', dict(doc='file', position=pos, tx=str(pos), status=status, total=len(data), offset=offset, data=docs.enc(data[offset:offset+docs.BLOCK])))

    def test_force_close(self):
        for ext in ['docx','xlsx','pptx']:
            with self.subTest(ext=ext):
                d = dict(ext=ext, closed=False, v=1, hash=b'')
                first, second = export(28, ext), export(40, ext)
                self.assertNotEqual(first, second)
                self.send(d, first, 1, 6)
                self.send(d, second, 2, 2)
                self.assertEqual(d['v'], 2)
                self.assertTrue(d['closed'])
                self.assertEqual(d['hash'], hashlib.sha256(first).digest())
                self.assertEqual(d['position'], 2)
        self.assertEqual(self.finished, [1,1,1])

    def test_more_edits(self):
        for diff in [{'word/document.xml':b'<B/>'},{'media/image.png':b'abd'},{'docProps/core.xml':b'<meta a="1"/>'},{'word/comments.xml':b'<C/>'}]:
            d = dict(ext='docx', closed=False, v=1, hash=b'')
            self.send(d, export(28), 1, 6)
            self.send(d, export(40, edit=diff), 2, 2)
            self.assertEqual(d['v'],3)

    def test_multiblock_stale_and_corrupt(self):
        d = dict(ext='docx', closed=False, v=1, hash=b'')
        edit = {'media/image.png':b'x'*(docs.BLOCK+7)}
        self.send(d, export(28, edit=edit), 2, 6)
        for data, pos in [(export(32),1), (export(32)[:-40],3)]:
            with self.assertRaises(ValueError): self.send(d, data, pos, 2)
            self.assertFalse(d['closed'])
        self.send(d, export(40, edit=edit), 4, 6)
        self.assertEqual(d['v'],2)
        self.send(d, export(44), 5, 2)
        self.assertEqual(self.finished,[1,2])
    def test_dispose(self):
        d = dict(ext='docx', closed=False, v=1, hash=b'')
        self.send(d, export(28), 1, 6)
        self.assertEqual(self.abandoned, [])
        self.send(d, export(30), 2, 6)
        self.assertEqual(self.abandoned, [('u', 2)])
        with self.assertRaises(ValueError):
            self.send(d, export(32)[:-40], 3, 2)
        self.assertEqual(self.abandoned, [('u', 2), ('u', 2)])
        self.assertEqual(self.finished, [1])

    def test_cleanup_timeout_after_confirmed_duplicate(self):
        d = dict(ext='docx', closed=False, v=1, hash=b'')
        self.send(d, export(28), 1, 6)
        rpc = self.bridge.base
        def timeout(op, *args, **kw):
            if op == 'abandon':
                raise TimeoutError()
            return rpc(op, *args, **kw)
        self.bridge.base = timeout
        self.send(d, export(40), 2, 2)
        self.assertTrue(d['closed'])
        self.assertEqual(d['position'], 2)
        self.assertEqual(self.finished, [1])

    def test_uncertain_finish_never_discards(self):
        d = dict(ext='docx', closed=False, v=1, hash=b'')
        rpc = self.bridge.base
        def timeout(op, *args, **kw):
            if op in ('finish', 'info'):
                raise TimeoutError()
            return rpc(op, *args, **kw)
        self.bridge.base = timeout
        with self.assertRaises(TimeoutError):
            self.send(d, export(28), 1, 2)
        self.assertEqual(self.abandoned, [])
        self.assertFalse(d['closed'])
        self.assertNotIn('parts', d)
        self.assertEqual(d['v'], 1)

class IndependentViews(unittest.TestCase):
    def setUp(self):
        b = self.bridge = object.__new__(docs.Bridge)
        b.docs, b.cookies, b.mutex = {}, {}, docs.threading.RLock()
        b.digest = lambda *args: b'hash'
        self.head = 2
        self.revoked = set()
        def base(op, cap):
            if cap in self.revoked:
                raise PermissionError()
            return dict(size=100, name='test.docx', id='file', version=self.head,
                        user=cap, label='test', edit=cap.startswith('w'))
        b.base = base
        b.call = lambda op, **kw: kw

    def start(self, cap):
        sid, cfg = self.bridge.start(cap)
        return sid, cfg['document']['key']

    def test_writer_close_does_not_end_reading(self):
        b = self.bridge
        _, writer = self.start('writer')
        sid, viewer = self.start('reader')
        b.docs[writer]['closed'] = True
        self.assertNotEqual(viewer, writer)
        self.assertEqual(b.auth(sid), viewer)
        self.revoked.add('reader')
        with self.assertRaises(PermissionError): b.auth(sid)

    def test_viewer_cannot_hide_active_writer(self):
        self.start('reader')
        _, writer = self.start('writer')
        self.start('another')
        with self.assertRaises(ValueError): self.start('writer2')
        self.assertFalse(self.bridge.docs[writer]['closed'])

    def test_new_head_invalidates_old_view(self):
        sid, _ = self.start('reader')
        self.head += 1
        with self.assertRaises(ValueError): self.bridge.auth(sid)

    def test_dead_sessions_do_not_count_toward_capacity(self):
        for i in range(70):
            self.start('reader')
            self.head += 1
        for i in range(70):
            _, key = self.start('reader')
            self.bridge.docs[key]['closed'] = True
        self.start('writer')
        self.assertEqual(len(self.bridge.cookies), 1)
        self.assertEqual(len(self.bridge.docs), 1)

    def test_live_sessions_still_bounded(self):
        for i in range(64): self.start('reader')
        with self.assertRaises(ValueError): self.start('reader')
        self.assertEqual(len(self.bridge.cookies), 64)

    def test_actual_late_close(self):
        for changed in [False, True]:
            b = self.bridge
            _, key = self.start('writer')
            ws = b.docs[key]
            sid, view_key = self.start('reader')
            original = export(28)
            ws.update(parts=docs.validate_package('docx',original),hash=hashlib.sha256(original).digest())
            data = export(40,edit={'word/document.xml':b'<B/>'} if changed else None)
            saved = b.base
            def rpc(op, cap, **kw):
                if op=='begin':return dict(upload='u')
                if op=='chunk':return dict(offset=len(data))
                if op=='abandon':return dict(ok=True)
                if op=='finish':
                    self.head += 1
                    return dict(version=self.head)
                return saved(op,cap)
            replies=[]
            b.emit=replies.append
            b.base=rpc
            b.event(dict(op='save',event=1,doc=key,users=list(ws['users']),position=4,tx='x',status=2,total=len(data),offset=0,data=docs.enc(data)))
            b.base=saved
            self.assertTrue(replies[0]['ok'])
            self.assertTrue(ws['closed'])
            if changed:
                with self.assertRaises(ValueError): b.auth(sid)
            else: self.assertEqual(b.auth(sid),view_key)

    def test_terminal_callback_releases_one_slot_not_on_forcesave(self):
        b = self.bridge
        _, writer = self.start('writer')
        sid, reader = self.start('reader')
        saved = b.base
        released, replies = [], []
        def rpc(op, cap, **kw):
            if op=='opened': return {'ok': True}
            if op == 'release': released.append(cap); return {'ok': True}
            if op == 'begin': return {'upload':'u'}
            if op == 'chunk': return {'offset': len(docs.dec(kw['data']))}
            if op == 'abandon': return {'ok': True}
            return saved(op,cap)
        b.base, b.emit = rpc, replies.append
        data = export(28)
        b.docs[writer]['hash'] = hashlib.sha256(data).digest()
        for status in (6,2):
            b.event(dict(op='save',event=status,doc=writer,users=list(b.docs[writer]['users']),position=10-status,tx='x',status=status,total=len(data),offset=0,data=docs.enc(data)))
            self.assertTrue(replies[-1]['ok'])
            self.assertEqual(released, [] if status == 6 else ['writer'])
            self.assertEqual(b.auth(sid),reader)
        b.event(dict(op='done',doc=reader,event=3))
        self.assertTrue(replies[-1]['ok'])
        self.assertEqual(released,['writer','reader'])

    def test_failed_config_is_retryable_with_fresh_grant(self):
        b=self.bridge
        saved, configure = b.base,b.call
        released=[]
        def rpc(op,cap):
            if op=='opened': return {'ok': True}
            if op == 'release': released.append(cap);return {'ok':True}
            return saved(op,cap)
        def fail(*a,**kw): raise TimeoutError()
        b.base,b.call=rpc,fail
        with self.assertRaises(TimeoutError): self.start('writer')
        self.assertEqual(released,['writer'])
        self.assertFalse(b.docs or b.cookies)
        b.call=configure
        sid, key=self.start('writer2')
        self.assertEqual(b.auth(sid),key)
        with self.assertRaises(ValueError): self.start('writer2')
        with self.assertRaises(ValueError): self.start('writer3')
        self.assertEqual(released,['writer','writer3'])
        self.assertEqual(b.auth(sid),key)

    def test_release_outage_does_not_change_done(self):
        b=self.bridge
        sid,key=self.start('reader')
        replies=[]
        def fail(op,cap): raise TimeoutError()
        b.base,b.emit=fail,replies.append
        b.event(dict(op='done',doc=key,event=3))
        self.assertTrue(replies[-1]['ok'])
        self.assertTrue(b.docs[key]['closed'])

    def test_disconnect_sweep_respects_reconnect_and_late_writer_save(self):
        b = self.bridge
        previous = b.base
        released = []
        def rpc(op, cap):
            if op=='opened': return {'ok': True}
            if op == 'release': released.append(cap); return {'ok': True}
            return previous(op,cap)
        b.base=rpc
        sid,writer=self.start('writer')
        _,reader=self.start('reader')
        b.socket_change(writer,1)
        b.socket_change(writer,-1)
        b.socket_change(reader,1)
        b.socket_change(reader,-1)
        now=docs.time.monotonic()
        b.sweep_views(now+5)
        self.assertEqual(released,[])
        b.socket_change(reader,1)
        b.sweep_views(now+120)
        self.assertEqual(released,[])
        b.socket_change(reader,-1)
        b.sweep_views(now+120)
        self.assertEqual(released,['reader'])
        self.assertEqual(b.auth(sid),writer)
        for i in range(64):
            _,k=self.start('r'+str(i))
            b.socket_change(k,1)
            b.socket_change(k,-1)
            b.sweep_views(docs.time.monotonic()+120)
        self.assertEqual(len(released),65)
        self.assertEqual(b.auth(sid),writer)

    def test_only_unconnected_launch_expires(self):
        b = self.bridge
        real = b.base
        released = []
        def rpc(op, cap):
            if op=='opened': return {'ok': True}
            if op == 'release': released.append(cap); return {'ok': True}
            return real(op,cap)
        b.base=rpc
        sid, key=self.start('writer1')
        _, abandoned=self.start('reader')
        now=docs.time.monotonic()
        b.sweep_views(now+100)
        self.assertEqual(released,[])
        b.sweep_views(now+190)
        self.assertCountEqual(released,['writer1','reader'])
        self.assertTrue(b.docs[key]['closed'])
        self.assertTrue(b.docs[abandoned]['closed'])
        sid, key=self.start('writer2')
        b.socket_change(key,1)
        b.socket_change(key,-1)
        b.sweep_views(now+500)
        self.assertEqual(b.auth(sid),key)
        with self.assertRaises(ValueError): self.start('writer3')
        self.assertNotIn('writer2',released)
