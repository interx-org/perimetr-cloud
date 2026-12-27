"""Loopback RPC for bounded paragraph/cell editing. One fresh engine per job."""
import contextlib
import hmac
import re
import secrets
import socketserver
import struct
import threading
import time
from pathlib import Path

import office

LIMIT = 1024 * 1024
LABEL = 'perimetr.editor'


def pinned_images():
    return tuple('onlyoffice/documentserver@sha256:' + digest for digest in office.IMAGES.values())


def execute(run, image, payload):
    if image not in pinned_images():
        raise ValueError()
    worker = Path(__file__).with_name('editor_worker.py').read_text(encoding='utf-8')
    tag = secrets.token_hex(16)
    label = LABEL + '=' + tag
    # Foreground stdin/stdout only. No DocumentServer endpoint, shared cache,
    # credentials in argv, bind mounts or persistent writable container.
    try:
        return run('run', '--rm', '--pull=never', '-i', '--network=none',
                   '--label', label, '--read-only', '--user=ds', '--cap-drop=ALL',
                   '--security-opt=no-new-privileges', '--pids-limit=96',
                   '--memory=1024m', '--memory-swap=1024m', '--cpus=1',
                   '--log-driver=none', '--tmpfs=/tmp:rw,nosuid,nodev,noexec,size=128m,mode=1777',
                   '--workdir=/tmp', '--entrypoint=/usr/bin/python3', image,
                   '-I', '-B', '-c', worker, body=payload, timeout=42)
    except Exception:
        # The CLI can time out after Docker has already accepted the job.
        ids = run('ps', '-aq', '--no-trunc', '--filter', 'label=' + label).decode().splitlines()
        for cid in ids:
            if re.fullmatch('[0-9a-f]{64}', cid):
                owner = run('inspect', '--format', '{{index .Config.Labels "perimetr.editor"}}',
                            cid, optional=True)
                if owner and owner.strip() == tag.encode():
                    run('rm', '-f', '-v', cid, optional=True)
        raise


def request(sock, server):
    deadline = time.monotonic() + 5

    def take(count):
        data = bytearray(count)
        remaining = memoryview(data)
        while remaining:
            sock.settimeout(max(0, deadline - time.monotonic()))
            size = sock.recv_into(remaining)
            if not size:
                raise ValueError()
            remaining = remaining[size:]
        return bytes(data)

    n, = struct.unpack('>I', take(4))
    if not 69 < n <= LIMIT + 32768 + 69 or not hmac.compare_digest(take(64), server.key):
        raise ValueError()
    if not server.slot.acquire(blocking=False):
        return b'B'
    try:
        payload = take(n - 64)
        length, = struct.unpack('>I', payload[1:5])
        if payload[:1] not in (b'W', b'X') or length > 32768 or not 0 < n-69-length <= LIMIT:
            raise ValueError()
        result = server.engine(payload)
        if result == b'I':
            return result
        if length and result.startswith(b'OPK\x03\x04') and len(result) <= LIMIT+1:
            office.validate(payload[:1], result[1:])
            return result
        if not length and result.startswith(b'O[') and len(result) <= 32769:
            return result
        raise ValueError()
    finally:
        server.slot.release()


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            reply = request(self.request, self.server)
        except Exception:
            reply = b'E'
        self.request.settimeout(3)
        self.request.sendall(office.frame(reply))


class Server(socketserver.ThreadingMixIn, socketserver.TCPServer):
    request_queue_size = 3

    def handle_error(self, *_):
        pass

    def process_request(self, sock, address):
        if not self.connections.acquire(blocking=False):
            self.shutdown_request(sock)
            return
        try:
            super().process_request(sock, address)
        except Exception:
            self.connections.release()
            raise

    def process_request_thread(self, sock, address):
        try:
            super().process_request_thread(sock, address)
        finally:
            self.connections.release()


@contextlib.contextmanager
def service(run, image, host, clients, state):
    # Base handles browser HTTPS, origin, session and CSRF. No browser socket
    # here. Keep the common launcher interface for both editing strategies.
    if image not in pinned_images():
        raise ValueError('Unverified editor image')
    with Server(('127.0.0.1', 0), Handler) as server:
        server.key = secrets.token_hex(32).encode('ascii')
        server.engine = lambda data: execute(run, image, data)
        server.connections = threading.BoundedSemaphore(4)
        server.slot = threading.BoundedSemaphore(1)
        thread = threading.Thread(target=server.serve_forever, args=(.1,), daemon=True)
        thread.start()
        try:
            yield dict(CLOUD_EDITOR_PORT=str(server.server_address[1]),
                       CLOUD_EDITOR_KEY=server.key.decode('ascii'))
        finally:
            server.shutdown()
            thread.join()
