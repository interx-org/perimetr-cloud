"""Build a Perimetr Cloud package from this checkout. Needs Docker, curl and the network."""
import argparse, hashlib, io, json, os, platform, secrets, shutil, subprocess as sp, sys, tarfile, tempfile
from pathlib import Path
SRC = Path(__file__).resolve().parent
sys.path.insert(0, str(SRC / 'launcher'))
import private_pg as pg
import office

# Everything not in this repository is pinned by content.
ELIXIR = 'hexpm/elixir@sha256:bd1b5148ad2d59acb23ec591357dca36e6061133081decba9ef7c24a8a556c21'  # 1.20.5, OTP 29.2, Debian 12
PYTHON = ('https://github.com/astral-sh/python-build-standalone/releases/download/20261215/'
          'cpython-3.13.18+20261215-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz',
          'ff74eb4cbfedf13968cb04545b4626bbcd1c05bf976f7dbaa625cb5143ef44b7')
POSTGRES = ('https://repo1.maven.org/maven2/io/zonky/test/postgres/embedded-postgres-binaries-linux-amd64/18.7.0/'
            'embedded-postgres-binaries-linux-amd64-18.7.0.jar', pg.VENDOR['ubuntu'][1])
RELEASE = '''set -e
mkdir /src; tar -x -C /src; cd /src/base
{ mix local.hex --force; mix local.rebar --force; mix deps.get --only prod --check-locked; mix release --quiet; } >/tmp/log 2>&1 || { tail -c 4000 /tmp/log; exit 1; }
tar -c -C _build/prod/rel perimetr_base'''
SKIP = shutil.ignore_patterns('*.pyc', '__pycache__', '_build', 'deps')


def say(text): print(text, flush=True)


def fetch(cache, name, url, digest):
    path = cache / name
    if path.exists() and hashlib.sha256(path.read_bytes()).hexdigest() == digest: return path
    part = cache / (name + '.part')
    try:
        sp.run(['curl', '-fsSL', '--retry', '3', '--proto', '=https', '-o', str(part), url], check=True, timeout=1800)
        pg.need(hashlib.sha256(part.read_bytes()).hexdigest() == digest, 'download does not match the pinned hash: ' + name)
        os.replace(part, path)
    finally: part.unlink(missing_ok=True)
    return path


def source():
    out = io.BytesIO()
    def keep(i): return None if any(x in ('__pycache__', '_build', 'deps') for x in i.name.split('/')) or i.name.endswith('.pyc') else i
    with tarfile.open(fileobj=out, mode='w') as t:
        for name in ('base', 'drive', 'launcher', 'build.py', 'test_build.py', 'provision-drive.sql'):
            t.add(SRC / name, name, filter=keep)
    return out.getvalue()


def container(run, image, args, body, seconds):
    name = 'perimetr-build-' + secrets.token_hex(6)
    child = run.stream('run', '--rm', '-i', '--name', name, *args)
    try: out, _ = child.communicate(body, timeout=seconds)
    except BaseException:
        child.kill(); run('rm', '-f', name, optional=True); raise
    if child.returncode:
        sys.stderr.write(out[-4000:].decode('utf8', 'replace') + '\n')
        raise pg.Refused('build step failed in ' + image.split('@')[0])
    return out


def release(run):
    run('pull', '-q', ELIXIR, timeout=1800)
    return container(run, ELIXIR, ['--memory=2g', '-e', 'MIX_ENV=prod', '-e', 'HOME=/tmp', '-e', 'LANG=C.UTF-8',
                                   ELIXIR, 'sh', '-c', RELEASE], source(), 1800)


def thumbnails(run, image, cache):
    script = (SRC / 'launcher/office_themes.sh').read_bytes()
    path = cache / ('themes-' + hashlib.sha256(image.encode() + script).hexdigest()[:24] + '.tar')
    if not path.exists():
        raw = container(run, image, ['--network=none', '--entrypoint=/bin/sh', image, '-s'], script, 1800)
        with tarfile.open(fileobj=io.BytesIO(raw)) as t: pg.need(len(t.getnames()) > 100, 'thumbnails missing')
        part = path.with_suffix('.part'); part.write_bytes(raw); os.replace(part, path)
    return path.read_bytes()


def assemble(out, python, jar, runtime, themes, themes_name):
    pg.need(not out.exists(), 'package folder already exists: ' + str(out))
    part = Path(tempfile.mkdtemp(prefix='.package-', dir=out.parent))
    try:
        work = part / 'work'; work.mkdir(); root = part / 'root'; root.mkdir()
        with tarfile.open(python) as t: t.extractall(work / 'py', filter='data')
        with tarfile.open(fileobj=io.BytesIO(runtime)) as t: t.extractall(work / 'rel', filter='data')
        pg.need((work / 'rel/perimetr_base/bin/perimetr_base').is_file() and (work / 'py/python/bin/python3.13').is_file(), 'incomplete build')
        # Links are copied as files: the launcher checks every file by hash.
        shutil.copytree(work / 'py/python', root / 'python', ignore=SKIP)
        shutil.copytree(work / 'rel/perimetr_base', root / 'runtime', ignore=shutil.ignore_patterns('COOKIE'))
        for name in ('launcher', 'drive'): shutil.copytree(SRC / name, root / name, ignore=SKIP)
        shutil.copyfile(SRC / 'provision-drive.sql', root / 'provision-drive.sql')
        shutil.copyfile(jar, root / 'postgres.jar')
        (root / themes_name).write_bytes(themes)
        with tarfile.open(root / 'source.tar.gz', 'w:gz') as t:
            with tarfile.open(fileobj=io.BytesIO(source())) as s:
                for item in s: t.addfile(item, s.extractfile(item) if item.isfile() else None)
        files = {}
        for f in sorted(root.rglob('*')):
            pg.need(not f.is_symlink() and f.name not in ('COOKIE', 'setup.code', 'credentials.json'), 'unexpected file: ' + f.name)
            if f.is_file(): files[f.relative_to(root).as_posix()] = hashlib.sha256(f.read_bytes()).hexdigest()
        (root / 'package.json').write_text(json.dumps(dict(target='ubuntu', qa_profile='docs28-disposable', files=files), sort_keys=True))
        os.rename(root, out)
    finally: shutil.rmtree(part, ignore_errors=True)


def make(out, cache):
    pg.need(sys.platform == 'linux' and platform.machine() == 'x86_64', 'Linux x86-64 required')
    pg.need(not out.exists() and out.parent.is_dir(), 'choose a new package folder')
    cache.mkdir(parents=True, exist_ok=True)
    run = office.docker()
    say('1/4 Python and PostgreSQL'); python = fetch(cache, 'python.tar.gz', *PYTHON); jar = fetch(cache, 'postgres.jar', *POSTGRES)
    say('2/4 Document engine image (about 3 GB on the first run)'); image = office.provision(run)
    say('3/4 Server application'); runtime = release(run)
    say('4/4 Presentation thumbnails'); themes = thumbnails(run, image, cache)
    assemble(out, python, jar, runtime, themes, 'office-themes-' + image.rsplit(':', 1)[1][:16] + '.tar')

def main():
    os.umask(0o077)
    arg = argparse.ArgumentParser(description=__doc__)
    arg.add_argument('out', type=Path); arg.add_argument('--cache', type=Path, default=Path.home() / '.cache/perimetr-build')
    args = arg.parse_args(); out = args.out.absolute(); make(out, args.cache.absolute())
    say('Package ready: ' + str(out))


if __name__ == '__main__':
    try: main()
    except (pg.Refused, OSError, sp.SubprocessError) as e:
        sys.exit('Build failed: ' + (str(e) if isinstance(e, pg.Refused) else type(e).__name__))
