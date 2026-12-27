import socket, time, unittest, threading, subprocess
from unittest.mock import patch
import cloud, office, private_pg as pg

class LaunchChecks(unittest.TestCase):
    def test_self_check_retries_cold_path_not_permanent_denial(self):
        with patch.object(cloud, 'local_probe',side_effect=[TimeoutError(),True]) as probe:
            cloud.lan_preflight('192.168.1.12',2)
            self.assertEqual(probe.call_count,2)
        with patch.object(cloud, 'local_probe',side_effect=TimeoutError()):
            with self.assertRaisesRegex(pg.Refused,'Local Network'):
                cloud.lan_preflight('192.168.1.12',0)
        with self.assertRaises((ValueError,pg.Refused)):cloud.lan_preflight('1.1.1.1')

    def test_probe_challenge(self):
        self.assertTrue(cloud.local_probe('127.0.0.1'))

    def test_missing_image_pulls_exact_digest(self):
        calls=[]
        def run(*args,**kw):
            calls.append(args)
            if args[0]=='info':return b'linux aarch64 8589934592 4'
            if args[0]=='image':return b'present' if len(calls)>3 else None
            return b''
        image=office.provision(run)
        self.assertEqual(image,'onlyoffice/documentserver@sha256:'+office.IMAGES['aarch64'])
        self.assertEqual(calls[2],('pull',image))
        self.assertEqual(calls[1],calls[3])

    def test_offline_image_no_registry_contact(self):
        calls=[]
        def run(*args,**kw):
            calls.append(args)
            if args[0]=='info':return b'linux aarch64 8589934592 4'
            if args[0]=='image':return b'present'
            self.fail('unexpected Docker action')
        office.provision(run);self.assertEqual(len(calls),2)

    def test_partial_frame_does_not_block_another_reader(self):
        with office.bridge(lambda k,b:b'OK') as srv:
            with socket.create_connection(srv.server_address,timeout=1) as first:
                first.sendall(b'\x00')
                with socket.create_connection(srv.server_address,timeout=1) as second:
                    second.sendall(office.frame(srv.key+b'P%PDF-1.6'))
                    self.assertEqual(second.recv(100),office.frame(b'OK'))

    def test_conversions_never_share_cache_concurrently(self):
        started=threading.Event();release=threading.Event()
        def job(k,b):
            started.set();release.wait(3);return b'OK'
        with office.bridge(job) as srv:
            def send():
                sock=socket.create_connection(srv.server_address,timeout=2)
                sock.sendall(office.frame(srv.key+b'P%PDF-1.6'));return sock
            with send() as a:
                self.assertTrue(started.wait(1))
                with send() as b:
                    b.settimeout(.18)
                    with self.assertRaises(socket.timeout):b.recv(10)
                    release.set();b.settimeout(1)
                    self.assertEqual(a.recv(10),office.frame(b'OK'))
                    self.assertEqual(b.recv(10),office.frame(b'OK'))

    def test_expired_lease(self):
        self.assertEqual(office.lease_args()[0],'--entrypoint=/usr/bin/python3')
        self.assertIn('monotonic',office.LEASE)
        self.assertIn('run-document-server.sh',office.LEASE)
