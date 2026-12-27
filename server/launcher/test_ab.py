import unittest,docs
class Timing(unittest.TestCase):
 def test_counts(self):
  self.assertTrue(hasattr(docs,"ABMetrics"))
  m=docs.ABMetrics();m.begin();m.add("asset",1);m.add("asset",1);m.add("bytes",320);m.once("ws");first=m.snapshot();m.once("ws");self.assertEqual(m.snapshot(),first);self.assertEqual(first["asset"],2);self.assertEqual(first["bytes"],320);m.begin();self.assertNotIn("ws",m.snapshot());self.assertNotIn("asset",m.snapshot())
