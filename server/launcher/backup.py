"""Consistent copy and restore of one managed installation.

The database is copied online with PostgreSQL's low-level backup protocol, so
the service keeps running. A copy holds document contents AND private keys:
keep it on private storage and encrypt it before it leaves the company network.
"""
import argparse, hashlib, json, os, re, secrets, shutil, signal, sys, time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import private_pg as pg

ROOT = Path(__file__).resolve().parents[1]
FORMAT = 1
SEGMENT = 16 * 1024 * 1024
REQUIRED = ('installation.json', 'cluster', 'provisioned', 'credentials.json', 'ca.crt', 'server.crt', 'server.key')
OPTIONAL = ('docs-recovery.key', 'ca.key')
# Rebuilt from the package, regenerated on start, or logs.
SKIPPED = ('pg', 'db', 'data', 'pending-docs', 'app.log', 'postgres.log', 'pg-control.log', 'restored.json')
# Contents PostgreSQL recreates; the directories themselves must exist.
EMPTY = ('pg_wal', 'pg_replslot', 'pg_dynshmem', 'pg_notify', 'pg_serial', 'pg_snapshots', 'pg_stat_tmp', 'pg_subtrans')


def segments(first, last):
    pg.need(all(re.fullmatch('[0-9A-F]{24}', x) for x in (first, last)) and first[:8] == last[:8], 'WAL range')
    a, b = (int(x[8:16], 16) * 256 + int(x[16:], 16) for x in (first, last))
    pg.need(a <= b < a + 65536, 'WAL range')
    return [f'{first[:8]}{i // 256:08X}{i % 256:08X}' for i in range(a, b + 1)]


def copy_file(src, dest):
    digest = hashlib.sha256(); size = 0
    with src.open('rb') as r, dest.open('xb') as w:
        os.chmod(dest, 0o600)
        while block := r.read(1024 * 1024):
            digest.update(block); size += len(block); w.write(block)
        w.flush(); os.fsync(w.fileno())
    return [size, digest.hexdigest()]


def write(path, raw):
    pg.atomic(path, raw); os.chmod(path, 0o600)
    return [len(raw), pg.sha(raw)]


def sync_tree(top):
    if os.name != 'posix': return
    for path in [top, *(p for p in top.rglob('*') if p.is_dir() and not p.is_symlink())]:
        fd = os.open(path, os.O_RDONLY)
        try: os.fsync(fd)
        finally: os.close(fd)


def check_state(state):
    pg.private(state); pg.private(state / 'data'); pg.private(state / 'db')
    meta = json.loads(pg.read(state / 'installation.json', 4096))
    pg.need(meta['root'] == str(state) and meta['cluster'] == pg.dbid(state / 'db'), 'installation mismatch')
    pg.need(not meta.get('dns'), 'named HTTPS profile is stored separately and is not covered')
    pg.need(not any((state / 'data' / x).exists() for x in ('setup.code', 'RESTORE')), 'finish setup first')
    # A state file added by a later build must never be left out silently.
    for path in state.iterdir():
        known = path.name in REQUIRED + OPTIONAL + SKIPPED or re.fullmatch(r'\.[a-z0-9-]+', path.name)
        pg.need(known, 'unknown installation file: ' + path.name)
    for name in REQUIRED: pg.read(state / name)
    return meta


def running_port(state):
    lock = state / 'db/postmaster.pid'
    if not lock.exists(): return None
    try:
        fields = pg.read(lock, 8192).decode().splitlines()
        if pg.foreign(state / 'db', int(fields[0])): return None
        os.kill(int(fields[0]), 0)
        return int(fields[3])
    except ProcessLookupError: return None
    except (ValueError, IndexError, OSError) as exc: raise pg.Refused('cannot establish database status') from exc


def copy_pending(state, files, record):
    source = state / 'pending-docs'
    if not source.exists(): return
    pg.private(source); (files / 'pending-docs').mkdir(mode=0o700, exist_ok=True)
    for path in sorted(source.iterdir()):
        name = 'pending-docs/' + path.name
        if name in record or path.suffix == '.tmp': continue
        try: record[name] = copy_file(pg.plain(path), files / name)
        except FileNotFoundError: (files / name).unlink(missing_ok=True)  # published meanwhile


def copy_database(state, port, ident, files, record):
    db = state / 'db'; dirs = []
    conn = pg.identify(state, port, ident)
    try:
        conn.sql('SET client_min_messages = warning')
        # Checkpoints may otherwise recycle WAL the copy still needs. The slot is
        # temporary: PostgreSQL drops it with this connection, even after a crash.
        conn.sql("SELECT slot_name::text FROM pg_create_physical_replication_slot('perimetr_copy_" + secrets.token_hex(8) + "', true, true)")
        conn.sql("SELECT pg_backup_start('perimetr', fast => true)::text")
        for folder, names, plain in os.walk(db):
            here = Path(folder); rel = here.relative_to(db)
            pg.plain(here)
            names[:] = sorted(n for n in names if n != 'pgsql_tmp')
            if str(rel) in EMPTY:
                names[:] = []; plain = []
            target = files / 'db' / rel; target.mkdir(mode=0o700)
            dirs.append((Path('db') / rel).as_posix())
            for name in names: pg.plain(here / name)
            for name in sorted(plain):
                if name in ('postmaster.pid', 'postmaster.opts', 'backup_label', 'tablespace_map') or name.startswith(('pg_internal.init', 'pgsql_tmp')): continue
                key = (Path('db') / rel / name).as_posix()
                try: record[key] = copy_file(pg.plain(here / name), target / name)
                except FileNotFoundError:
                    # A relation dropped during the copy; WAL replay repeats the drop.
                    (target / name).unlink(missing_ok=True)
        last, spaces, label = conn.sql(
            "SELECT pg_walfile_name(lsn)||E'\\n'||length(spcmapfile)||E'\\n'||labelfile FROM pg_backup_stop(false)").split('\n', 2)
        pg.need(spaces == '0', 'tablespaces are not supported')
        first = re.search(r'\(file ([0-9A-F]{24})\)', label)
        pg.need(first, 'backup label')
        for name in segments(first[1], last):
            source = db / 'pg_wal' / name; key = 'db/pg_wal/' + name
            try:
                before = source.stat(); record[key] = copy_file(source, files / key); after = source.stat()
            except FileNotFoundError: raise pg.Refused('WAL recycled during the copy; repeat it') from None
            pg.need(before.st_ino == after.st_ino and record[key][0] == SEGMENT, 'WAL recycled during the copy; repeat it')
        record['db/backup_label'] = write(files / 'db/backup_label', label.encode())
    finally: conn.close()
    return dirs


def create(state, out):
    meta = check_state(state); pg.private(out)
    pg.need(not out.is_relative_to(state), 'store copies outside the installation')
    size = 0
    for path in (state / 'db').rglob('*'):
        try: size += path.stat().st_size
        except FileNotFoundError: pass
    pg.need(shutil.disk_usage(out).free > size + 1024 ** 3, 'disk space for the copy')
    tag = time.strftime('%Y%m%dT%H%M%SZ', time.gmtime()) + '-' + secrets.token_hex(4)
    part = out / ('.partial-' + tag); pg.mkdir(part)
    port = running_port(state); own = port is None
    try:
        files = part / 'files'; pg.mkdir(files); record = {}
        for name in REQUIRED + OPTIONAL:
            if name in REQUIRED or (state / name).exists():
                record[name] = write(files / name, pg.read(state / name))
        # Before AND after: a save published in between is then in the database,
        # one still waiting is in the folder, and none falls between the two.
        copy_pending(state, files, record)
        if own: port = pg.start_db(state, meta['cluster'])
        try: dirs = copy_database(state, port, meta['cluster'], files, record)
        finally:
            if own: pg.stop_db(state, port, meta['cluster'])
        copy_pending(state, files, record)
        if (files / 'pending-docs').exists(): dirs.append('pending-docs')
        manifest = dict(format=FORMAT, created=tag, revision=meta['revision'], target=meta['target'],
                        cluster=meta['cluster'], dirs=dirs, files=record)
        write(part / 'manifest.json', json.dumps(manifest, sort_keys=True).encode())
        verify(part); sync_tree(part)
        done = out / tag; os.rename(part, done)
        if os.name == 'posix':
            fd = os.open(out, os.O_RDONLY)
            try: os.fsync(fd)
            finally: os.close(fd)
        return done
    except BaseException:
        shutil.rmtree(part, ignore_errors=True); raise


def verify(copy):
    pg.private(copy); files = copy / 'files'; pg.private(files)
    raw = pg.read(copy / 'manifest.json'); manifest = json.loads(raw)
    pg.need(manifest['format'] == FORMAT and set(REQUIRED) <= set(manifest['files']) and
            'db/backup_label' in manifest['files'] and 'db/global/pg_control' in manifest['files'], 'incomplete copy')
    for name in [*manifest['files'], *manifest['dirs']]: pg.relative(name)
    found = set()
    for path in files.rglob('*'):
        name = pg.plain(path).relative_to(files).as_posix()
        if path.is_dir(): pg.need(name in manifest['dirs'], 'unexpected folder in the copy: ' + name)
        else: found.add(name)
    pg.need(found == set(manifest['files']), 'missing or unexpected file in the copy')
    for name, (size, digest) in manifest['files'].items():
        sha = hashlib.sha256()
        with (files / name).open('rb') as f:
            while block := f.read(1024 * 1024): sha.update(block)
            pg.need(f.tell() == size and sha.hexdigest() == digest, 'damaged file in the copy: ' + name)
    return manifest, pg.sha(raw)


def restore(copy, state, jar, revision=None):
    # Without a revision the caller moves the data to its own build afterwards.
    pg.need(not pg.plain(state).exists() and state.parent.is_dir() and state.parent.resolve() / state.name == state,
            'choose a new data directory')
    manifest, digest = verify(copy)
    pg.need(revision in (None, manifest['revision']) and manifest['target'] == pg.TARGET, 'copy belongs to another build')
    pg.need(shutil.disk_usage(state.parent).free > sum(x[0] for x in manifest['files'].values()) + 1024 ** 3, 'disk space')
    part = state.parent / ('.restore-' + secrets.token_hex(8)); pg.mkdir(part)
    try:
        for name in manifest['dirs']: (part / name).mkdir(mode=0o700, parents=True, exist_ok=True)
        for name, want in manifest['files'].items():
            pg.need(copy_file(copy / 'files' / name, part / name) == want, 'copy changed during restore: ' + name)
        for name in ('installation.json', 'provisioned'):
            write(part / name, json.dumps({**json.loads(pg.read(part / name, 4096)), 'root': str(state)}).encode())
        pg.need(pg.dbid(part / 'db') == manifest['cluster'], 'database mismatch')
        pg.install_pg(jar, part / 'pg'); pg.mkdir(part / 'data')
        # Base then drops sessions, file grants and devices and blocks employees
        # until the owner sets a new password: a copy never revives old access.
        write(part / 'data/setup.code', (secrets.token_hex(32) + '\n').encode())
        write(part / 'data/RESTORE', b'')
        write(part / 'restored.json', json.dumps(dict(root=str(state), cluster=manifest['cluster'], manifest=digest)).encode())
        sync_tree(part); os.rename(part, state)
    except BaseException:
        shutil.rmtree(part, ignore_errors=True); raise


def main():
    os.umask(0o077)
    arg = argparse.ArgumentParser(description='Perimetr Cloud: copy and restore'); sub = arg.add_subparsers(dest='op', required=True)
    c = sub.add_parser('create'); c.add_argument('--state', type=Path, required=True); c.add_argument('--to', type=Path, required=True)
    v = sub.add_parser('verify'); v.add_argument('copy', type=Path)
    r = sub.add_parser('restore'); r.add_argument('copy', type=Path); r.add_argument('--state', type=Path, required=True)
    args = arg.parse_args()
    if args.op == 'create': print(create(args.state.absolute(), args.to.absolute()))
    elif args.op == 'verify':
        manifest, _ = verify(args.copy.absolute())
        print('OK', manifest['created'], len(manifest['files']), 'files', sum(x[0] for x in manifest['files'].values()), 'bytes')
    else:
        import cloud
        restore(args.copy.absolute(), args.state.absolute(), pg.read(ROOT / 'postgres.jar'), cloud.verify_package())
        print('Restored. Start the service with this data directory, then set a new owner password with the code in', args.state / 'data/setup.code')


if __name__ == '__main__':
    def stop(*_): raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, stop)
    try: main()
    except KeyboardInterrupt: sys.exit('Interrupted. No copy was kept.')
    except (pg.Refused, ValueError, OSError, KeyError) as e:
        sys.exit('Refused: ' + (str(e) if isinstance(e, pg.Refused) else type(e).__name__))
