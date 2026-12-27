"""Descriptor-relative access to a private QA sandbox. No path-based fallbacks."""
import contextlib
import ctypes
import hashlib
import hmac
import json
import os
import secrets
import stat
import sys
from typing import NamedTuple

from qa_dav import (LIMIT, MAX_CHILDREN, MAX_ENTRIES, Stop, check_paths,
                    component, href, parse_tag, require)

if sys.platform in ('linux', 'darwin'):
    import fcntl


def exclusive_rename():
    """Use a kernel no-clobber operation, including on case-folding volumes."""
    if sys.platform not in ('linux', 'darwin') or sys.version_info < (3, 9):
        raise Stop('Поддерживаются только macOS и Linux с Python 3.9 или новее.', 2)
    libc = ctypes.CDLL(None, use_errno=True)
    symbol, flag = ('renameatx_np', 4) if sys.platform == 'darwin' else ('renameat2', 1)
    function = getattr(libc, symbol, None)
    if function is None:
        raise Stop('Система не поддерживает безопасное переименование.', 2)
    function.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int,
                         ctypes.c_char_p, ctypes.c_uint)
    function.restype = ctypes.c_int

    def move(source, old, target, new):
        if function(source, os.fsencode(old), target, os.fsencode(new), flag) != 0:
            raise OSError(ctypes.get_errno(), 'rename')
        os.fsync(target)
        if source != target:
            os.fsync(source)
    return move


def digest(data):
    return hashlib.sha256(data).hexdigest()


def identity(info):
    return (info.st_dev, info.st_ino)


def stamp(info):
    return (identity(info), info.st_size, info.st_ctime_ns, info.st_mtime_ns)


def at(parent, name):
    return os.stat(name, dir_fd=parent, follow_symlinks=False)


def directory(parent, name):
    return os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)


def trusted(info, device, private=False):
    require(info.st_dev == device and info.st_uid == os.getuid())
    require(not info.st_mode & (0o077 if private else 0o022))
    if not stat.S_ISDIR(info.st_mode):
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1)


def read(parent, name, device, limit=LIMIT, private=False):
    before = at(parent, name)
    trusted(before, device, private)
    require(stat.S_ISREG(before.st_mode) and before.st_size <= limit)
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    with os.fdopen(fd, 'rb') as stream:
        require(stamp(os.fstat(fd)) == stamp(before))
        data = stream.read(limit + 1)
        require(len(data) == before.st_size and stamp(os.fstat(fd)) == stamp(before))
        require(stamp(at(parent, name)) == stamp(before))
        return data, before


def write_new(parent, name, data):
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
    fd = os.open(name, flags, 0o600, dir_fd=parent)
    with os.fdopen(fd, 'wb') as stream:
        stream.write(data)
        stream.flush()
        os.fsync(fd)
        info = os.fstat(fd)
        require(info.st_nlink == 1 and stamp(info) == stamp(at(parent, name)))
        return info


def entries(fd, limit):
    names = []
    with os.scandir(fd) as listing:
        for entry in listing:
            require(len(names) < limit, 'Слишком много объектов в папке.')
            names.append(entry.name)
    return names


class Local(NamedTuple):
    digest: str  # None for a directory
    inode: int

    @property
    def folder(self):
        return self.digest is None


class Previous(NamedTuple):
    tag: str
    local: Local


# Authenticate before parsing. A device-specific MAC binds the opaque credential
# even when a second employee uses exactly the same root and label.
STATE_LIMIT = 8 << 20


class Sandbox:
    def __init__(self, path, account, root, url, secret):
        self.move = exclusive_rename()
        self.path = path
        self.root = root
        self.binding = ['drive-qa-v1', account, root, url]
        self.secret = secret
        self.previous = {}
        self.pending = {}
        self.names = {}
        self.dirs = {}
        self.state_stamp = None

    @contextlib.contextmanager
    def open(self, create=False):
        parts = self.path.split('/')
        require('..' not in parts and parts[-1] not in ('', '.'))
        with contextlib.ExitStack() as stack:
            def keep(fd):
                stack.callback(os.close, fd)
                return fd

            self.lineage = []
            parent = keep(directory(None, '/' if self.path.startswith('/') else '.'))
            for name in parts[:-1]:
                if name and name != '.':
                    child = keep(directory(parent, name))
                    self.lineage.append((parent, name, identity(os.fstat(child))))
                    parent = child
            name = parts[-1]
            if create:
                os.mkdir(name, 0o700, dir_fd=parent)
            self.box = keep(directory(parent, name))
            fcntl.flock(self.box, fcntl.LOCK_EX | fcntl.LOCK_NB)
            info = os.fstat(self.box)
            self.device = info.st_dev
            self.lineage.append((parent, name, identity(info)))
            trusted(info, self.device, True)
            require(identity(at(parent, name)) == identity(info))
            if create:
                require(not entries(self.box, 0))
                for subdir in ('files', 'recovery'):
                    os.mkdir(subdir, 0o700, dir_fd=self.box)
            else:
                require(set(entries(self.box, 3)) == {'files', 'recovery', 'journal'})
            self.files = keep(directory(self.box, 'files'))
            self.recovery = keep(directory(self.box, 'recovery'))
            for fd in (self.files, self.recovery):
                trusted(os.fstat(fd), self.device, True)
            self.dirs[()] = os.fstat(self.files).st_ino
            ids = [identity(os.fstat(fd)) for fd in (self.box, self.files, self.recovery)]
            context = json.dumps(self.binding + ids, separators=(',', ':')).encode()
            self.key = hmac.digest(self.secret, context, 'sha256')
            if create:
                self.save()
                os.fsync(parent)
            else:
                self.load()
            yield self

    def check_dirs(self):
        for parent, name, expected in self.lineage:
            require(identity(at(parent, name)) == expected)
        trusted(os.fstat(self.box), self.device, True)
        for fd, name in ((self.files, 'files'), (self.recovery, 'recovery')):
            info = at(self.box, name)
            trusted(info, self.device, True)
            require(identity(info) == identity(os.fstat(fd)))

    def load(self):
        raw, info = read(self.box, 'journal', self.device, STATE_LIMIT, True)
        self.state_stamp = stamp(info)
        mac, data = raw[:32], raw[32:]
        require(hmac.compare_digest(mac, hmac.digest(self.key, data, 'sha256')),
                'Не совпадает привязка папки или повреждён журнал.')
        records, pending = json.loads(data)
        require(isinstance(records, list) and len(records) <= MAX_ENTRIES)
        ids = {self.root}
        for parts, tag, checksum, inode in records:
            path = tuple(parts)
            require(path and path not in self.previous and all(component(p) == p for p in path))
            node, version = parse_tag(tag)
            require(node not in ids and type(inode) is int and inode > 0)
            ids.add(node)
            require(checksum is None if version == 0 else
                    isinstance(checksum, str) and len(checksum) == 64)
            href(path, version == 0)
            self.previous[path] = Previous(tag, Local(checksum, inode))
        for parts, tag in pending:
            path = tuple(parts)
            require(path and path not in self.previous and path not in self.pending)
            require(all(component(p) == p for p in path))
            if tag is not None:
                parse_tag(tag)
            href(path)
            self.pending[path] = tag
        check_paths(self.previous.keys() | self.pending.keys())
        for path in self.previous:
            if len(path) > 1:
                require(self.previous[path[:-1]].local.folder)

    def save(self):
        self.check_dirs()
        records = [(path, item.tag, *item.local) for path, item in self.previous.items()]
        data = json.dumps([records, list(self.pending.items())], ensure_ascii=False,
                          separators=(',', ':')).encode()
        raw = hmac.digest(self.key, data, 'sha256') + data
        require(len(raw) <= STATE_LIMIT)
        tmp = '.journal-' + secrets.token_hex(16)
        info = write_new(self.box, tmp, raw)
        if self.state_stamp is None:
            self.move(self.box, tmp, self.box, 'journal')
        else:
            require(self.state_stamp == stamp(at(self.box, 'journal')))
            os.replace(tmp, 'journal', src_dir_fd=self.box, dst_dir_fd=self.box)
            os.fsync(self.box)
        live = at(self.box, 'journal')
        require(identity(live) == identity(info))
        self.state_stamp = stamp(live)

    def name(self, path):
        return self.names.get(path, path[-1])

    @contextlib.contextmanager
    def parent(self, path):
        self.check_dirs()
        with contextlib.ExitStack() as stack:
            fd = self.files
            for depth in range(1, len(path)):
                part = path[:depth]
                fd = directory(fd, self.name(part))
                stack.callback(os.close, fd)
                info = os.fstat(fd)
                trusted(info, self.device)
                require(info.st_ino == self.dirs[part])
            yield fd

    def scan(self):
        self.check_dirs()
        require(stamp(at(self.box, 'journal')) == self.state_stamp)
        self.names.clear()
        self.dirs = {(): os.fstat(self.files).st_ino}
        result = {}

        def visit(parent, fd):
            start = stamp(os.fstat(fd))
            names = entries(fd, MAX_CHILDREN)
            require(not {'files', 'journal', 'recovery'}.issubset(names),
                    'Вложенная папка синхронизации запрещена.')
            for raw in names:
                path = parent + (component(raw),)
                require(path not in result and len(result) < MAX_ENTRIES)
                self.names[path] = raw
                info = at(fd, raw)
                trusted(info, self.device)
                folder = stat.S_ISDIR(info.st_mode)
                href(path, folder)
                if folder:
                    self.dirs[path] = info.st_ino
                    result[path] = Local(None, info.st_ino)
                    child = directory(fd, raw)
                    try:
                        require(stamp(os.fstat(child)) == stamp(info))
                        visit(path, child)
                    finally:
                        os.close(child)
                else:
                    data, info = read(fd, raw, self.device)
                    result[path] = Local(digest(data), info.st_ino)
            require(stamp(os.fstat(fd)) == start)
        visit((), self.files)
        check_paths(result)
        return result

    def content(self, path, expected):
        with self.parent(path) as fd:
            data, info = read(fd, self.name(path), self.device)
            require(Local(digest(data), info.st_ino) == expected,
                    'Файл изменился во время обмена.')
            return data

    def mkdir(self, path):
        with self.parent(path) as fd:
            os.mkdir(path[-1], 0o700, dir_fd=fd)
            os.fsync(fd)
            info = at(fd, path[-1])
            trusted(info, self.device, True)
            require(stat.S_ISDIR(info.st_mode))
            self.dirs[path] = info.st_ino
            return Local(None, info.st_ino)

    def rename(self, source, target, expected):
        self.content(source, expected)
        with self.parent(source) as old, self.parent(target) as new:
            self.move(old, self.name(source), new, target[-1])
        self.content(target, expected)

    def install(self, path, data, expected=None):
        """Never replace in place. Preserve even a concurrent writer's open inode."""
        if expected:
            self.content(path, expected)
        entries(self.recovery, MAX_ENTRIES - 1)
        token = secrets.token_hex(16)
        tmp = token + '.new'
        info = write_new(self.recovery, tmp, data)
        with self.parent(path) as fd:
            name = self.name(path)
            if expected:
                self.content(path, expected)
                backup = token + '.old'
                self.move(fd, name, self.recovery, backup)
                saved, old = read(self.recovery, backup, self.device)
                require(Local(digest(saved), old.st_ino) == expected,
                        'Файл изменился. Проверьте папку recovery.')
            require(stamp(at(self.recovery, tmp)) == stamp(info))
            self.move(self.recovery, tmp, fd, name)
        current = Local(digest(data), info.st_ino)
        self.content(path, current)
        return current
