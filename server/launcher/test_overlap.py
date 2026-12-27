import unittest,docs,threading,time
class Checks(unittest.TestCase):
 def test_batch(self):
  self.assertTrue(hasattr(docs,"ConcurrentChecks"))
  c=docs.ConcurrentChecks();calls=[];results=[];barrier=threading.Barrier(6)
  def auth(s):
   calls.append(s)
   if s=='other':raise PermissionError()
   return 'room'
  def run():
   barrier.wait();results.append(c.check('same',auth))
  threads=[threading.Thread(target=run) for i in range(6)]
  for t in threads:t.start()
  for t in threads:t.join(2)
  self.assertEqual(results,['room']*6);self.assertLess(len(calls),6)
  with self.assertRaises(PermissionError):c.check('other',auth)
  with self.assertRaises(PermissionError):c.check('same',lambda s:(_ for _ in ()).throw(PermissionError()))
 def test_arrival_after_check_started(self):
  self.assertTrue(hasattr(docs,"ConcurrentChecks"))
  c=docs.ConcurrentChecks();started=threading.Event();release=threading.Event();out=[]
  def old(s):started.set();release.wait(2);return 'original'
  t=threading.Thread(target=lambda:out.append(c.check('same',old)));t.start();self.assertTrue(started.wait(1))
  try:self.assertEqual(c.check('same',lambda s:'new'),'new')
  finally:release.set();t.join(2)
  self.assertEqual(out,['original'])
