import os, ssl, stat, subprocess as sp, tempfile, unittest
from pathlib import Path
import backup
import cloud

HOST = '192.168.50.4'


def lasts(cert, days):
    return sp.run(['/usr/bin/openssl', 'x509', '-in', str(cert), '-noout', '-checkend', str(days * 86400)],
                  stdout=sp.DEVNULL).returncode == 0


@unittest.skipIf(os.name != 'posix', 'permanent installation is Linux only')
class Certificate(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(); self.addCleanup(tmp.cleanup)
        self.d = Path(tmp.name).resolve()

    def pair(self):
        return [(self.d / x).read_bytes() for x in ('ca.crt', 'server.crt', 'server.key')]

    def valid(self):
        ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(self.d / 'server.crt', self.d / 'server.key')
        return sp.run(['/usr/bin/openssl', 'verify', '-CAfile', str(self.d / 'ca.crt'), '-verify_ip', HOST,
                       str(self.d / 'server.crt')], stdout=sp.DEVNULL, stderr=sp.DEVNULL).returncode == 0

    def test_evaluation_keeps_no_signing_key_and_is_never_renewed(self):
        cloud.make_cert(self.d, HOST); before = self.pair()
        self.assertFalse((self.d / 'ca.key').exists())
        self.assertFalse(cloud.renew_cert(self.d, HOST)); self.assertEqual(self.pair(), before)

    def test_permanent_installation_outlives_the_evaluation_period(self):
        cloud.make_cert(self.d, HOST, permanent=True)
        self.assertEqual(stat.S_IMODE((self.d / 'ca.key').stat().st_mode), 0o600)
        self.assertTrue(lasts(self.d / 'ca.crt', 3600) and lasts(self.d / 'server.crt', 700))
        self.assertFalse(lasts(self.d / 'server.crt', 825))  # Apple refuses longer server certificates
        self.assertTrue(self.valid())
        before = self.pair(); self.assertFalse(cloud.renew_cert(self.d, HOST)); self.assertEqual(self.pair(), before)

    def test_expiring_certificate_is_replaced_under_the_same_ca(self):
        cloud.make_cert(self.d, HOST, permanent=True, days=30); before = self.pair()
        self.assertTrue(cloud.renew_cert(self.d, HOST)); after = self.pair()
        self.assertEqual(after[0], before[0]); self.assertNotEqual(after[1:], before[1:])
        self.assertTrue(self.valid() and lasts(self.d / 'server.crt', 700))

    def test_renewal_cut_between_the_two_files_heals_on_the_next_start(self):
        cloud.make_cert(self.d, HOST, permanent=True); old = (self.d / 'server.crt').read_bytes()
        cloud.make_cert(self.d, HOST, permanent=True); (self.d / 'server.crt').write_bytes(old)
        self.assertTrue(cloud.renew_cert(self.d, HOST)); self.assertTrue(self.valid())

    def test_new_server_address_is_signed_by_the_same_ca(self):
        cloud.make_cert(self.d, '192.168.50.9', permanent=True); ca = (self.d / 'ca.crt').read_bytes()
        self.assertFalse(self.valid())
        self.assertTrue(cloud.renew_cert(self.d, HOST, force=True))
        self.assertTrue(self.valid()); self.assertEqual((self.d / 'ca.crt').read_bytes(), ca)

    def test_copies_include_the_signing_key(self):
        self.assertIn('ca.key', backup.OPTIONAL)


if __name__ == '__main__': unittest.main()
