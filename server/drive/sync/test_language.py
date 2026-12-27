import contextlib
import io
import unittest
from unittest.mock import patch
import drive_sync as client


class LocalizedCLI(unittest.TestCase):
    def test_select_language(self):
        help_texts = set()
        for lang in 'ru en tr zh fr de es pt ar'.split():
            with self.subTest(lang=lang), contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(client.main(['--lang', lang, '--help']), 0)
                self.assertIn('drive_sync.py', out.getvalue())
                help_texts.add(out.getvalue())
        self.assertEqual(len(help_texts), 9)

    def test_invalid_language_never_reads_password(self):
        with patch.object(client, 'credential') as secret, contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertEqual(client.main(['--lang', '../bad', '--help']), 2)
            secret.assert_not_called()
            self.assertNotIn('../bad', err.getvalue())

    def test_regional_and_explicit_messages(self):
        with patch.dict('os.environ', {'PERIMETR_LANG': 'tr-TR'}):
            def error(args):
                with contextlib.redirect_stderr(io.StringIO()) as err:
                    self.assertEqual(client.main(args), 2)
                    return err.getvalue()
            self.assertEqual(error([]), error(['--lang', 'tr']))
            self.assertNotEqual(error([]), error(['--lang', 'de']))
            self.assertEqual(error([]), error(['--lang', 'tr']))
