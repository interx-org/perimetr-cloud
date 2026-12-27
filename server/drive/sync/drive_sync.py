#!/usr/bin/env python3
"""Foreground Perimetr Drive QA client. See README.md for the supported subset."""
import getpass
import os
import re
import stat
import sys
import time
import warnings

sys.dont_write_bytecode = True

from sync_messages import LANGUAGES, language, translator
from local_store import Previous, Sandbox, digest, exclusive_rename
from qa_dav import CreateRefused, Dav, Stop, check_paths, endpoint, href, key, parse_tag, require


class Pass:
    def __init__(self, store, dav, text=translator("ru")):
        self.text = text
        self.store = store
        self.dav = dav
        self.old = store.previous
        self.remote = dav.scan()
        self.local = store.scan()
        self.paths = set(self.remote) | set(self.local) | set(self.old)
        check_paths(self.paths)
        self.ids = {node.identity for node in self.remote.values()} | {dav.root}
        self.conflicts = 0

    def record(self, path, node, local, moved_from=None):
        if path not in self.remote and not moved_from:
            require(node.identity not in self.ids)
            self.ids.add(node.identity)
        if moved_from:
            del self.old[moved_from]
            self.remote.pop(moved_from, None)
            self.local.pop(moved_from, None)
        self.remote[path] = node
        self.local[path] = local
        self.store.pending.pop(path, None)
        previous = Previous(node.tag, local)
        if previous != self.old.get(path):
            self.old[path] = previous
            self.store.save()

    def preflight(self):
        # A missing entry is ambiguous. Only an unmodified file with a unique
        # identity at a fresh destination can explain it as a move.
        by_id = {node.identity: path for path, node in self.remote.items()}
        by_inode = {item.inode: path for path, item in self.local.items()}
        moves = []
        destinations = set()
        for path, tag in self.store.pending.items():
            require(path in self.remote,
                    'Результат операции неизвестен. Проверьте папку на сервере.')
            if tag:
                before, version = parse_tag(tag)
                current = self.remote[path]
                require(current.identity == before and parse_tag(current.tag)[1] >= version)
        for path in self.local.keys() & self.remote.keys():
            require(self.local[path].folder == self.remote[path].folder)
        for path, previous in self.old.items():
            identity, version = parse_tag(previous.tag)
            remote = self.remote.get(path)
            local = self.local.get(path)
            if remote:
                require(remote.identity == identity and parse_tag(remote.tag)[1] >= version)
                require(previous.local.folder == remote.folder)
            if previous.local.folder:
                require(remote and local == previous.local, 'Папка отсутствует или заменена.')
                continue
            if local:
                require(not local.folder)
            if remote and local:
                continue
            target = by_id.get(identity) if not remote else by_inode.get(previous.local.inode)
            require(target and target not in self.old and target not in destinations,
                    'Файл отсутствует. Проверьте обе копии.')
            require(len(target) == 1 or target[:-1] in self.old)
            destinations.add(target)
            observed = local or self.local.get(target)
            node = remote or self.remote.get(target)
            require(observed == previous.local and node and node.tag == previous.tag)
            require(not local or target not in self.local)
            require(not remote or target not in self.remote)
            moves.append((path, target, node, observed))
        return moves

    def create_remote(self, path, data=None):
        # A lost acknowledgement must not turn an ambiguous absence into a
        # second create. Only the next complete scan can resolve this intent.
        self.store.pending[path] = None
        self.store.save()
        try:
            if data is None:
                return self.dav.mkdir(path)
            return self.dav.put(path, data)
        except CreateRefused:
            del self.store.pending[path]
            self.store.save()
            raise

    def rename(self, source, target, node, local):
        if source in self.remote:
            self.store.content(target, local)
            self.dav.move(source, target, node)
        else:
            require(digest(self.dav.fetch(target, node)) == local.digest)
            if source in self.local:
                self.store.rename(source, target, local)
            else:
                self.store.content(target, local)  # MOVE succeeded but the reply was lost
        self.record(target, node, local, source)

    def conflict(self, path, local):
        data = self.store.content(path, local)
        seed = digest(('/'.join(path) + '\0' + local.digest).encode())[:24]
        occupied = {key(p) for p in self.paths}
        for attempt in range(100):
            copy = path[:-1] + (f'Конфликт-{seed}-{attempt}',)
            if key(copy) in occupied and copy not in self.paths:
                continue
            node = self.remote.get(copy)
            existing = self.local.get(copy)
            if existing and existing.digest != local.digest:
                continue
            if node and (node.folder or self.dav.fetch(copy, node) != data):
                continue
            self.paths.add(copy)
            check_paths(self.paths)
            href(copy)
            if not node:
                node = self.create_remote(copy, data)
            if not existing:
                existing = self.store.install(copy, data)
            self.store.content(copy, existing)
            self.record(copy, node, existing)
            self.conflicts += 1
            return
        raise Stop('Не удалось подобрать имя для конфликтующей копии.')

    def reconcile(self, path):
        local = self.local.get(path)
        node = self.remote.get(path)
        previous = self.old.get(path)
        if (local or node).folder:
            if not local:
                local = self.store.mkdir(path)
            if not node:
                node = self.create_remote(path)
        elif not node:
            data = self.store.content(path, local)
            node = self.create_remote(path, data)
        elif previous and previous.tag == node.tag:
            if local.digest != previous.local.digest:
                node = self.dav.put(path, self.store.content(path, local), node)
        else:
            incoming = self.dav.fetch(path, node)
            if not local or local.digest != digest(incoming):
                if local and (not previous or previous.local.digest != local.digest):
                    self.conflict(path, local)
                local = self.store.install(path, incoming, local)
        self.record(path, node, local)

    def execute(self):
        moves = self.preflight()
        # Remember sightings before publishing any newly downloaded bytes.
        # A failed pass must not later reclassify them as new local files.
        unseen = self.remote.keys() - self.old.keys()
        if unseen:
            self.store.pending.update({p: self.remote[p].tag for p in unseen})
            self.store.save()
        for move in moves:
            self.rename(*move)
        for path in sorted(self.local.keys() | self.remote.keys()):
            self.reconcile(path)
        require(self.store.scan() == self.local,
                'Во время обмена изменились локальные файлы. Повторите обмен.')
        print(self.text('summary').replace('%{count}', str(len(self.old)))
              .replace('%{conflicts}', str(self.conflicts)), flush=True)


def credential(text=translator("ru")):
    if sys.stdin.isatty():
        with warnings.catch_warnings():
            warnings.simplefilter('error', getpass.GetPassWarning)
            value = getpass.getpass(text('Пароль устройства Диска: ')).encode('ascii')
    elif stat.S_ISFIFO(os.fstat(sys.stdin.fileno()).st_mode):
        value = sys.stdin.buffer.readline(45)
        if value.endswith(b'\n'):
            value = value[:-1]
    else:
        raise Stop('Введите пароль скрыто или передайте через канал.', 2)
    if not re.fullmatch(rb'[A-Za-z0-9_-]{43}', value):
        raise Stop('Неверный формат пароля устройства.', 2)
    return value


USAGE = ('Запуск: drive_sync.py init|once|run ПАПКА УЧЁТНАЯ_ЗАПИСЬ ИД_КОРНЯ АДРЕС '
         '[СЕКУНДЫ]\nИнтервал от 1 до 3600 секунд доступен только для run.')


def main(args):
    lang = language(os.environ.get('PERIMETR_LANG', 'ru'))
    if args[:1] == ['--lang']:
        if len(args) < 2 or args[1] not in LANGUAGES:
            print('--lang ' + '|'.join(LANGUAGES), file=sys.stderr)
            return 2
        lang, args = args[1], args[2:]
    text = translator(lang if lang in LANGUAGES else 'en')
    try:
        exclusive_rename()
        if args in (['-h'], ['--help']):
            print(text(USAGE), '--lang ' + '|'.join(LANGUAGES), sep='\n')
            return 0
        if len(args) not in (5, 6):
            raise Stop(USAGE, 2)
        command, path, account, root, url = args[:5]
        if (command not in ('init', 'once', 'run') or not path or
                not re.fullmatch('[A-Za-z0-9_-]{1,128}', account) or
                not re.fullmatch('[0-9a-f]{32}', root) or
                len(args) == 6 and (command != 'run' or not re.fullmatch('[0-9]{1,4}', args[5]))):
            raise Stop(USAGE, 2)
        interval = int(args[5]) if len(args) == 6 else 30
        if not 1 <= interval <= 3600:
            raise Stop(USAGE, 2)
        endpoint(url)
        secret = credential(text)
        with Sandbox(path, account, root, url, secret).open(command == 'init') as store:
            if command == 'init':
                print(text('Папка создана. Поместите файлы в каталог files.'))
                return 0
            while True:
                Pass(store, Dav(url, root, secret), text).execute()
                if command == 'once':
                    return 0
                time.sleep(interval)
    except KeyboardInterrupt:
        print(text('Обмен остановлен пользователем.'), file=sys.stderr)
        return 130
    except Stop as error:
        print(text(str(error)), file=sys.stderr)
        return error.code
    except (getpass.GetPassWarning, EOFError, UnicodeEncodeError):
        print(text('Не удалось безопасно прочитать пароль или имя.'), file=sys.stderr)
        return 2
    except Exception:
        # OS errors and malformed responses may contain sensitive or hostile text.
        print(text('Обмен остановлен. Проверьте папку, журнал и каталог recovery.'), file=sys.stderr)
        return 4


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
