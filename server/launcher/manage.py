"""Perimetr Cloud on a Linux server: install, update, copy, status, uninstall.

Run `install` and `update` from a checkout of the repository; the package is
built first. Everything lives in one private folder and one user service.
No root, no global packages, no changes to other services.
"""
import argparse, getpass, hashlib, json, os, re, secrets, shutil, subprocess as sp, sys, tempfile, time
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'launcher'))
import private_pg as pg

UNITS = Path.home() / '.config/systemd/user'
ORG = 'Периметр Облако'
TAG = r'\d{8}T\d{6}Z-[0-9a-f]{8}'
PYTHON = 'python/bin/python3.13'


def say(text): print(text, flush=True)


def systemctl(*args, optional=False):
    r = sp.run(['systemctl', '--user', *args], stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=sp.PIPE, text=True, timeout=300)
    pg.need(optional or r.returncode == 0, 'systemctl ' + ' '.join(args) + ': ' + r.stderr.strip()[-300:])
    return r.stdout.strip()


def linger():
    def on(): return sp.run(['loginctl', 'show-user', getpass.getuser(), '-p', 'Linger', '--value'],
                            stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=sp.DEVNULL, text=True).stdout.strip() == 'yes'
    if not on(): sp.run(['loginctl', '--no-ask-password', 'enable-linger'], stdin=sp.DEVNULL, stdout=sp.DEVNULL, stderr=sp.DEVNULL)
    return on()


def release(cfg): return Path(cfg['home']) / 'releases' / cfg['revision'][:12]
def state(cfg): return Path(cfg['home']) / 'state'
def service(cfg): return cfg['name'] + '.service'
def save(cfg): pg.atomic(Path(cfg['home']) / 'config.json', json.dumps(cfg, indent=1, sort_keys=True).encode())


def load(home):
    pg.need((home / 'config.json').is_file(), 'Perimetr Cloud is not installed in ' + str(home))
    return json.loads(pg.read(home / 'config.json', 8192))


def write_units(cfg):
    for value in (cfg['home'], cfg['copies']): pg.need(re.fullmatch(r'/[A-Za-z0-9_./+-]+', value), 'use a folder path of plain Latin letters, digits and . _ + -')
    pg.need(re.fullmatch('[a-z0-9][a-z0-9-]{0,40}', cfg['name']) and re.fullmatch('[0-9./,]+', cfg['clients']), 'invalid service settings')
    rel = release(cfg); docker = os.environ.get('DOCKER_HOST', '')
    env = f'Environment=DOCKER_HOST={docker}\n' if re.fullmatch(r'unix:///[A-Za-z0-9_./-]+', docker) else ''
    run = f'{rel}/{PYTHON} -I -B -u {rel}/launcher/'
    UNITS.mkdir(parents=True, exist_ok=True)
    files = {
        '.service': f'''[Unit]
Description=Perimetr Cloud
After=docker.service network-online.target
StartLimitIntervalSec=0

[Service]
{env}UMask=0077
ExecStart={run}cloud.py --state {state(cfg)} --ip {cfg['ip']} --port {cfg['port']} --clients {cfg['clients']}
Restart=on-failure
RestartSec=10
KillMode=mixed
TimeoutStopSec=180

[Install]
WantedBy=default.target
''',
        '-copy.service': f'''[Unit]
Description=Perimetr Cloud nightly copy

[Service]
Type=oneshot
UMask=0077
Nice=10
ExecStart={run}manage.py copy --home {cfg['home']}
''',
        '-copy.timer': '''[Unit]
Description=Perimetr Cloud nightly copy

[Timer]
OnCalendar=*-*-* 02:00:00 UTC
Persistent=true

[Install]
WantedBy=timers.target
'''}
    for suffix, text in files.items(): pg.atomic(UNITS / (cfg['name'] + suffix), text.encode())
    systemctl('daemon-reload')


def write_profile(cfg, org):
    """Public connection data for the desktop client; no passwords or private keys."""
    data = dict(ip=cfg['ip'], host=cfg['ip'], port=cfg['port'], officePort=cfg['port'] + 1, org=org,
                ca=pg.read(state(cfg) / 'ca.crt', 16384).decode())
    pg.atomic(Path(cfg['home']) / 'connect.json', json.dumps(data, ensure_ascii=False).encode())


def wait_ready(cfg, seconds=900):
    import cloud
    until = time.monotonic() + seconds
    while time.monotonic() < until:
        if (state(cfg) / 'installation.json').exists() and cloud.ready(cfg['ip'], cfg['port'], state(cfg), cfg['revision']): return True
        if int(systemctl('show', service(cfg), '-p', 'NRestarts', '--value', optional=True) or 0) >= 2: return False
        time.sleep(2)
    return False


def remove_units(cfg):
    for suffix in ('.service', '-copy.service', '-copy.timer'): (UNITS / (cfg['name'] + suffix)).unlink(missing_ok=True)
    systemctl('daemon-reload')


def address(ip):
    """The server's own address, checked before anything is built or restored."""
    import cloud
    ip = ip or cloud.suggest(); pg.need(ip, 'give the server address: --ip 192.168.x.x')
    ip = cloud.network(ip, None)[0]
    try: good = cloud.local_probe(ip)
    except OSError: good = False
    pg.need(good, f'this server cannot use the address {ip}; give the address of its network card, not of a Docker bridge')
    return ip


def start(cfg):
    systemctl('reset-failed', service(cfg), optional=True)
    systemctl('start', service(cfg))


def install(cfg):
    pg.need(linger(), 'autostart needs one administrator command: sudo loginctl enable-linger ' + getpass.getuser())
    write_units(cfg); systemctl('enable', service(cfg)); start(cfg)
    if not wait_ready(cfg):
        systemctl('disable', '--now', service(cfg), optional=True); remove_units(cfg)
        raise pg.Refused('the service did not start; see: journalctl --user -u ' + service(cfg))
    save(cfg); systemctl('enable', '--now', cfg['name'] + '-copy.timer')


def copy_with_release(cfg):
    rel = release(cfg)
    r = sp.run([str(rel / PYTHON), '-I', '-B', str(rel / 'launcher/backup.py'), 'create', '--state', str(state(cfg)), '--to', cfg['copies']],
               stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=sp.PIPE, text=True)
    pg.need(r.returncode == 0, 'copy failed: ' + r.stderr.strip()[-300:])
    return r.stdout.strip()


def set_revision(cfg, allowed, revision):
    path = state(cfg) / 'installation.json'; meta = json.loads(pg.read(path, 4096))
    pg.need(meta['revision'] in allowed, 'the data belongs to another build')
    meta['revision'] = revision; pg.atomic(path, json.dumps(meta).encode())


def update(cfg, revision):
    pg.need(not (state(cfg) / 'data/setup.code').exists(), 'finish the first setup before updating')
    new = dict(cfg, revision=revision); both = (cfg['revision'], revision)
    systemctl('stop', service(cfg))
    try: copy_with_release(cfg)
    except BaseException: start(cfg); raise
    try:
        set_revision(cfg, both, revision); write_units(new); start(new)
        pg.need(wait_ready(new), 'not ready')
    except BaseException as exc:
        # The server refuses unknown data before changing it, so the previous
        # build continues on the same data. The copy above is the second line.
        systemctl('stop', service(cfg), optional=True)
        set_revision(cfg, both, cfg['revision']); write_units(cfg); start(cfg)
        good = wait_ready(cfg)
        raise pg.Refused('update failed; ' + ('the previous version is running' if good else 'the previous version did NOT start, use the last copy')) from exc
    save(new)


def present(home):
    return (home / 'config.json').exists() and (UNITS / service(load(home))).exists()


def resume(cfg, revision):
    """Installed again after uninstall: the kept data first runs on its own build."""
    install(cfg)
    if cfg['revision'] != revision: update(cfg, revision)


def adopt(root, revision, ip, clients):
    """Move restored or not yet set up data to this build and, if needed, this address."""
    import cloud
    path = root / 'installation.json'; meta = json.loads(pg.read(path, 4096))
    pg.need(meta.get('fixed'), 'this is evaluation data, not a permanent installation')
    host, clients = cloud.network(ip or meta['host'], clients or meta['clients'])
    if host != meta['host']: cloud.renew_cert(root, host, force=True)
    meta.update(revision=revision, host=host, clients=clients); pg.atomic(path, json.dumps(meta).encode())
    return meta


def prune_releases(cfg, previous):
    keep = {cfg['revision'][:12], previous[:12]}
    for path in (Path(cfg['home']) / 'releases').iterdir():
        if re.fullmatch('[0-9a-f]{12}', path.name) and path.name not in keep: shutil.rmtree(path)


def prune(copies, keep):
    done = sorted(p for p in copies.iterdir() if re.fullmatch(TAG, p.name) and p.is_dir() and not p.is_symlink())
    for path in done[:-keep]: shutil.rmtree(path)


def copy(cfg):
    if (state(cfg) / 'data/setup.code').exists(): return say('Setup is not finished yet; nothing to copy.')
    done = copy_with_release(cfg); say('Copy ready: ' + done); prune(Path(cfg['copies']), cfg['keep'])
    if cfg.get('outside'): send(cfg, Path(done).name)


def same_disk(a, b): return os.stat(a).st_dev == os.stat(b).st_dev


def place(target):
    """`/folder` on another disk or `[user@]host:/folder` over SSH: how to run a command there, and the folder."""
    m = re.fullmatch(r'(?:((?:[A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9][A-Za-z0-9.-]*):)?(/[A-Za-z0-9_./+-]+)', target)
    pg.need(m, 'use /folder or user@host:/folder with plain Latin letters, digits and . _ + -')
    if not m[1]: return ['sh', '-c'], m[2]
    return ['ssh', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes', '-o', 'ConnectTimeout=20', '-o', 'ServerAliveInterval=30', m[1]], m[2]


def send(cfg, tag):
    """Encrypt one finished copy and store it outside this server; it appears there only after its checksum matches."""
    run, folder = place(cfg['outside']); where = 'outside copy to ' + cfg['outside'] + ': '
    def there(command):
        r = sp.run([*run, f'cd {folder} && ' + command], stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=sp.PIPE, text=True, timeout=600)
        pg.need(r.returncode == 0, where + (r.stderr.strip()[-300:] or 'failed'))
        return r.stdout
    pg.need(shutil.which('gpg'), 'install gpg')
    cluster = json.loads(pg.read(state(cfg) / 'installation.json', 4096))['cluster']
    pg.need(re.fullmatch('[0-9A-Za-z]{1,40}', cluster) and re.fullmatch(TAG, tag), 'invalid copy name')
    there('test -w .')
    pg.need(run[0] == 'ssh' or not same_disk(folder, cfg['copies']), 'this folder is on the same disk as the server data; connect another disk or use user@host:/folder')
    key = Path(cfg['home']) / 'copies.key'
    if not key.exists(): pg.atomic(key, (secrets.token_urlsafe(32) + '\n').encode()); os.chmod(key, 0o600)
    series = f'cloud-{cluster}-'; name = f'{series}{tag}.tar.gpg'; part = '.part-' + name; digest = hashlib.sha256(); jobs = []
    there(f'rm -f .part-{series}*')
    with tempfile.TemporaryFile() as errors:
        try:
            tar = sp.Popen(['tar', '-C', cfg['copies'], '-c', tag], stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=errors); jobs.append(tar)
            gpg = sp.Popen(['gpg', '--batch', '--pinentry-mode', 'loopback', '--passphrase-file', str(key), '--symmetric', '--cipher-algo', 'AES256', '-o', '-'],
                           stdin=tar.stdout, stdout=sp.PIPE, stderr=errors); jobs.append(gpg); tar.stdout.close()
            sink = sp.Popen([*run, f'cd {folder} && umask 077 && cat > {part} && sync -d {part} && sha256sum < {part}'],
                            stdin=sp.PIPE, stdout=sp.PIPE, stderr=errors); jobs.append(sink)
            while block := gpg.stdout.read(1024 * 1024): digest.update(block); sink.stdin.write(block)
            sink.stdin.close(); answer = sink.stdout.read().decode(errors='replace').split()
            good = [job.wait() for job in jobs] == [0, 0, 0]
        except BrokenPipeError: good = False
        finally:
            for job in jobs:
                if job.poll() is None: job.kill()
                job.wait()
                for pipe in (job.stdin, job.stdout):
                    try: pipe and pipe.close()
                    except BrokenPipeError: pass
        if not good:
            errors.seek(0); raise pg.Refused(where + (errors.read().decode(errors='replace').strip()[-300:] or 'interrupted'))
    if answer[:1] != [digest.hexdigest()]:
        there(f'rm -f {part}'); raise pg.Refused(where + 'damaged on the way')
    there(f'mv {part} {name} && sync -d .')
    done = sorted(x for x in there('ls').split('\n') if re.fullmatch(re.escape(series) + TAG + r'\.tar\.gpg', x))
    if done[:-cfg['keep']]: there('rm -f ' + ' '.join(done[:-cfg['keep']]))
    pg.atomic(Path(cfg['home']) / 'outside.json', json.dumps(dict(target=cfg['outside'], name=name)).encode())
    say('Outside copy ready: ' + name)


def outside(cfg, target):
    script = release(cfg) / 'launcher/manage.py'
    pg.need(script.is_file() and 'def send(' in script.read_text(), 'update the installed version first')
    pg.need(not (state(cfg) / 'data/setup.code').exists(), 'finish the first setup first')
    place(target); new = dict(cfg, outside=target); copy(new); save(new)
    say(f"Every nightly copy now also goes to {target}")
    say(f"Keep the password from {Path(cfg['home']) / 'copies.key'} away from this server: without it these copies cannot be opened")


def uninstall(cfg):
    for unit in (cfg['name'] + '-copy.timer', service(cfg)): systemctl('disable', '--now', unit)
    remove_units(cfg)
    say('Service removed. Documents and copies were kept in ' + cfg['home'])


def status(cfg):
    copies = sorted(p.name for p in Path(cfg['copies']).iterdir() if re.fullmatch(TAG, p.name))
    say(f"Address:   https://{cfg['ip']}:{cfg['port']}/")
    say('Service:   ' + systemctl('is-active', service(cfg), optional=True))
    say('Version:   ' + cfg['revision'][:12])
    say('Last copy: ' + (copies[-1] if copies else 'none yet') + f" ({len(copies)} kept in {cfg['copies']})")
    sent = Path(cfg['home']) / 'outside.json'; last = json.loads(pg.read(sent, 4096)) if sent.exists() else {}
    say('Outside:   ' + (f"{last['name'] if last.get('target') == cfg['outside'] else 'none yet'} in {cfg['outside']}" if cfg.get('outside') else 'not set up; a disk failure would lose the copies too'))


def build(home):
    """Checkout only: make releases/<revision> and return its path."""
    sys.path.insert(0, str(ROOT)); import build as builder
    pg.need(home.parent.is_dir() and home.resolve() == home, 'choose a folder inside an existing one, without links')
    if not home.exists(): pg.mkdir(home)
    pg.private(home); (home / 'releases').mkdir(mode=0o700, exist_ok=True)
    tmp = Path(tempfile.mkdtemp(prefix='.build-', dir=home / 'releases'))
    try:
        builder.make(tmp / 'package', Path.home() / '.cache/perimetr-build')
        final = home / 'releases' / pg.sha(pg.read(tmp / 'package/package.json'))[:12]
        if not final.exists(): os.rename(tmp / 'package', final)
        return final
    finally: shutil.rmtree(tmp, ignore_errors=True)


def activate(args):
    import cloud
    revision = cloud.verify_package(); home = args.home
    pg.need(ROOT == home / 'releases' / revision[:12], 'package is not in its release folder')
    if (home / 'config.json').exists():
        cfg = load(home); old = cfg['revision']
        pg.need(not args.from_copy, 'this folder already has data; choose another --home')
        if not present(home): resume(cfg, revision)
        elif old == revision: return say('This version is already installed.')
        else: update(cfg, revision)
        cfg = load(home); prune_releases(cfg, old); write_profile(cfg, cfg.get('org', ORG)); return status(cfg)
    root = state(dict(home=str(home))); port = args.port or 8443
    if args.from_copy:
        import backup
        pg.need(not root.exists(), 'this folder already has data; choose another --home')
        args.ip = address(args.ip)
        backup.restore(args.from_copy, root, pg.read(ROOT / 'postgres.jar'))
    if root.exists():
        # Only data nobody can use yet: a restored copy or an interrupted first start.
        pg.need((root / 'data/setup.code').exists() and (root / 'installation.json').exists(), 'data without an installation record; do not reinstall over it')
        meta = adopt(root, revision, args.ip, args.clients); ip, clients, port = meta['host'], meta['clients'], meta['port']
        pg.need(args.port in (None, port), f'this data uses port {port}')
    else:
        ip, clients = cloud.network(address(args.ip), args.clients)
    cloud.check_port(port)
    copies = args.copies or home / 'copies'
    if not copies.exists(): pg.mkdir(copies)
    pg.private(copies); pg.need(args.keep >= 2, 'keep at least two copies')
    cfg = dict(home=str(home), name=args.name, ip=ip, port=port, clients=clients, copies=str(copies), keep=args.keep, revision=revision, org=args.org)
    pg.need(not (UNITS / service(cfg)).exists(), 'a service with this name already exists: ' + service(cfg))
    pg.need(args.org.strip() and len(args.org) <= 120 and args.org.isprintable(), 'invalid organization name')
    install(cfg); write_profile(cfg, args.org); status(cfg)
    say(f"Connection file for the desktop client: {home / 'connect.json'}")
    say(f"Certificate for employee computers: {state(cfg) / 'ca.crt'}")
    say(f"Open the address and enter the one-time code from {state(cfg) / 'data/setup.code'}")


def main():
    os.umask(0o077)
    arg = argparse.ArgumentParser(description='Perimetr Cloud'); sub = arg.add_subparsers(dest='op', required=True)
    for op in ('install', 'update', 'activate', 'copy', 'outside', 'status', 'uninstall'):
        p = sub.add_parser(op); p.add_argument('--home', type=lambda x: Path(x).expanduser().absolute(), default=Path.home() / 'perimetr-cloud')
        if op == 'outside': p.add_argument('--to', required=True, help='/folder on another disk or user@host:/folder')
        if op in ('install', 'activate'):
            p.add_argument('--ip'); p.add_argument('--clients', help='allowed networks, for example 192.168.1.0/24,10.8.0.0/24')
            p.add_argument('--port', type=int, help='8443 by default; the document editor uses the next port'); p.add_argument('--org', default=ORG); p.add_argument('--name', default='perimetr-cloud')
            p.add_argument('--from-copy', type=lambda x: Path(x).expanduser().absolute(), help='restore this copy into a new installation')
            p.add_argument('--copies', type=lambda x: Path(x).expanduser().absolute()); p.add_argument('--keep', type=int, default=14)
    args = arg.parse_args()
    pg.need(sys.platform.startswith('linux') and os.getuid() != 0, 'run on Linux as an ordinary user, not root')
    if args.op in ('install', 'update'):
        pg.need((ROOT / 'build.py').is_file(), 'run this from a checkout of the repository')
        have = present(args.home)
        pg.need(have == (args.op == 'update'), 'already installed; use update' if have else 'not installed; use install')
        if args.op == 'install' and args.ip: address(args.ip)
        rel = build(args.home); rest = sys.argv[2:]
        os.execv(rel / PYTHON, [str(rel / PYTHON), '-I', '-B', str(rel / 'launcher/manage.py'), 'activate',
                                *(rest if args.op == 'install' else ['--home', str(args.home)])])
    if args.op == 'activate': activate(args)
    elif args.op == 'outside': outside(load(args.home), args.to)
    else: globals()[args.op](load(args.home))


if __name__ == '__main__':
    try: main()
    except KeyboardInterrupt: sys.exit('Interrupted.')
    except (pg.Refused, ValueError, OSError, KeyError, sp.SubprocessError) as e:
        sys.exit('Stopped: ' + (str(e) if isinstance(e, pg.Refused) else type(e).__name__ + ' ' + str(e)[:200]))
