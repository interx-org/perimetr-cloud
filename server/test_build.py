import hashlib, io, os, tarfile, tempfile, unittest
from pathlib import Path
from unittest import mock
import build
import cloud
import private_pg as pg


def tar_of(files):
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode='w') as t:
        for name, data in files.items():
            info = tarfile.TarInfo(name); info.size = len(data); info.mode = 0o755
            t.addfile(info, io.BytesIO(data))
    return out.getvalue()


class Build(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(); self.addCleanup(tmp.cleanup)
        self.d = Path(tmp.name).resolve()

    def test_download_with_another_hash_is_refused_and_not_kept(self):
        def curl(cmd, **_): Path(cmd[cmd.index('-o') + 1]).write_bytes(b'tampered')
        with mock.patch.object(build.sp, 'run', curl), self.assertRaises(pg.Refused):
            build.fetch(self.d, 'x.bin', 'https://example.invalid/x', hashlib.sha256(b'good').hexdigest())
        self.assertEqual(list(self.d.iterdir()), [])

    def test_damaged_cache_is_downloaded_again(self):
        (self.d / 'x.bin').write_bytes(b'damaged')
        def curl(cmd, **_): Path(cmd[cmd.index('-o') + 1]).write_bytes(b'good')
        with mock.patch.object(build.sp, 'run', curl):
            path = build.fetch(self.d, 'x.bin', 'https://example.invalid/x', hashlib.sha256(b'good').hexdigest())
        self.assertEqual(path.read_bytes(), b'good')

    def package(self, release):
        python = self.d / 'py.tgz'
        with tarfile.open(python, 'w:gz') as t:
            info = tarfile.TarInfo('python/bin/python3.13'); info.size = 2; info.mode = 0o755
            t.addfile(info, io.BytesIO(b'py'))
            link = tarfile.TarInfo('python/bin/python3'); link.type = tarfile.SYMTYPE; link.linkname = 'python3.13'
            t.addfile(link)
        jar = self.d / 'pg.jar'; jar.write_bytes(b'jar')
        out = self.d / 'package'
        build.assemble(out, python, jar, tar_of(release), b'themes', 'office-themes-x.tar')
        return out

    def test_package_passes_the_launcher_check_without_cookie_or_links(self):
        out = self.package({'perimetr_base/bin/perimetr_base': b'#!/bin/sh\n', 'perimetr_base/releases/COOKIE': b'shared'})
        with mock.patch.object(cloud, 'ROOT', out): self.assertRegex(cloud.verify_package(), '^[0-9a-f]{40}$')
        names = {p.relative_to(out).as_posix() for p in out.rglob('*')}
        self.assertTrue({'runtime/bin/perimetr_base', 'python/bin/python3', 'postgres.jar', 'provision-drive.sql',
                         'drive/priv/schema.sql', 'launcher/cloud.py', 'office-themes-x.tar', 'source.tar.gz'} <= names)
        self.assertFalse([n for n in names if n.endswith(('COOKIE', '.pyc')) or '__pycache__' in n])
        self.assertFalse([p for p in out.rglob('*') if p.is_symlink()])
        self.assertTrue(os.access(out / 'runtime/bin/perimetr_base', os.X_OK))

    def test_existing_package_is_never_overwritten(self):
        out = self.d / 'package'; out.mkdir(); (out / 'keep').write_bytes(b'1')
        with self.assertRaises(pg.Refused): self.package({'perimetr_base/bin/perimetr_base': b'x'})
        self.assertEqual((out / 'keep').read_bytes(), b'1')

    def test_failed_build_leaves_no_half_package(self):
        with self.assertRaises(pg.Refused): self.package({'something/else': b'x'})
        self.assertFalse([p for p in self.d.iterdir() if p.name.startswith(('package', '.package'))])


if __name__ == '__main__': unittest.main()
