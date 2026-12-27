import contextlib,io,unittest
import docs
import test_reconcile as fixtures

class Occupied(unittest.TestCase):
    """A person with rights is told why the editor did not open. A stranger is not."""
    def setUp(self):
        a=self.case=fixtures.Rooms();a.setUp();b=self.b=a.b;orig=b.base
        # 'A2' is a second launch by the person who holds 'A'.
        def rpc(op,cap,**kw):
            out=orig(op,cap,**kw)
            return dict(out,user=out['user'][0]) if 'user' in out else out
        b.base=rpc
    def test_second_tab_of_the_same_person(self):
        with self.assertRaises(docs.Occupied) as e:self.b.start('A2')
        self.assertIn('уже открыт у вас',str(e.exception))
        self.assertEqual(self.b.auth(self.case.s),self.case.k);self.assertEqual(list(self.b.docs[self.case.k]['users'].values()),['A'])
    def test_third_editor(self):
        self.b.start('B')
        with self.assertRaises(docs.Occupied) as e:self.b.start('C')
        self.assertIn('уже правят двое',str(e.exception));self.assertEqual(len(self.b.docs[self.case.k]['users']),2)
    def test_second_tab_while_two_people_edit(self):
        self.b.start('B')
        for cap in ('A2','B2'):
            with self.assertRaises(docs.Occupied) as e:self.b.start(cap)
            self.assertIn('уже открыт у вас',str(e.exception))
    def test_reader_is_not_refused(self):
        self.b.start('B');_,cfg=self.b.start('R');self.assertEqual(cfg['editorConfig']['mode'],'view')
    def test_stranger_learns_nothing(self):
        self.case.denied.add('C');self.b.start('B')
        with self.assertRaises(PermissionError):self.b.start('C')
    def test_page_names_the_reason(self):
        self.b.authority='h:1';self.b.ready=None
        def ask(failure):
            h=object.__new__(docs.Gateway);h.server=type('S',(),dict(bridge=self.b))();h.path='/start';h.command='POST';h.rfile=None;sent=[]
            h.headers=type('H',(dict,),dict(get_all=lambda s,n:['h:1'] if n=='Host' else [s[n]] if n in s else None))({'Content-Length':'0'})
            h.reply=lambda code,body,*_:sent.append((code,body.decode()))
            def start(_):raise failure
            h.start=start
            with contextlib.redirect_stdout(io.StringIO()):h.do_GET()
            return sent[0]
        self.assertEqual(ask(docs.Occupied('Причина.')),(403,'Причина.'))
        self.assertNotIn('Причина',ask(ValueError('Причина.'))[1])

if __name__=='__main__':unittest.main()
