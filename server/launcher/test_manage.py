import json, os, subprocess, tempfile, unittest
from pathlib import Path
from unittest import mock
import manage
import private_pg as pg

OLD, NEW = 'a' * 40, 'b' * 40


class Manage(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(); self.addCleanup(tmp.cleanup)
        self.top = Path(tmp.name).resolve(); self.home = self.top / 'cloud'; self.home.mkdir(mode=0o700)
        self.units = self.top / 'units'; self.calls = []; self.healthy = {NEW}
        def systemctl(*a, **_): self.calls.append(a); return ''
        def copy(cfg): self.calls.append(('copy', self.state_revision()))
        for name, value in (('UNITS', self.units), ('systemctl', systemctl), ('linger', lambda: True), ('copy_with_release', copy),
                            ('wait_ready', lambda cfg: cfg['revision'] in self.healthy and self.unit_revision() == cfg['revision'])):
            p = mock.patch.object(manage, name, value); p.start(); self.addCleanup(p.stop)

    def config(self, revision):
        return dict(home=str(self.home), name='perimetr-cloud', ip='192.168.50.4', port=8443,
                    clients='192.168.50.0/24', copies=str(self.home / 'copies'), keep=3, revision=revision)

    def unit_revision(self):
        text = (self.units / 'perimetr-cloud.service').read_text()
        return next(r for r in (OLD, NEW) if r[:12] in text)

    def state_revision(self): return json.loads((self.home / 'state/installation.json').read_text())['revision']

    def installed(self):
        (self.home / 'state/data').mkdir(parents=True)
        (self.home / 'state/installation.json').write_text(json.dumps(dict(revision=OLD)))
        manage.save(self.config(OLD)); manage.write_units(self.config(OLD))

    def test_service_starts_by_itself_and_copies_every_night(self):
        manage.install(self.config(NEW))
        service = (self.units / 'perimetr-cloud.service').read_text()
        for part in ('Restart=on-failure', 'WantedBy=default.target', '--port 8443', '--ip 192.168.50.4', 'KillMode=mixed'):
            self.assertIn(part, service)
        self.assertIn('Persistent=true', (self.units / 'perimetr-cloud-copy.timer').read_text())
        self.assertIn(('enable', '--now', 'perimetr-cloud-copy.timer'), self.calls)
        self.assertEqual(manage.load(self.home)['revision'], NEW)

    def test_connection_file_has_everything_the_desktop_client_needs(self):
        self.installed(); (self.home / 'state/ca.crt').write_text('PEM')
        manage.write_profile(self.config(OLD), 'ООО Пример')
        self.assertEqual(json.loads((self.home / 'connect.json').read_text()),
                         dict(ip='192.168.50.4', host='192.168.50.4', port=8443, officePort=8444, ca='PEM', org='ООО Пример'))

    def test_failed_first_start_is_not_reported_as_installed(self):
        with self.assertRaises(pg.Refused): manage.install(self.config(OLD))
        self.assertIn(('disable', '--now', 'perimetr-cloud.service'), self.calls)
        self.assertFalse((self.home / 'config.json').exists())

    def test_failed_first_start_can_be_repeated(self):
        with self.assertRaises(pg.Refused): manage.install(self.config(OLD))
        self.assertEqual(list(self.units.iterdir()), [])
        manage.install(self.config(NEW))
        self.assertTrue(manage.present(self.home))

    def test_address_the_server_cannot_use_is_refused_before_the_build(self):
        import cloud
        for probe in (mock.Mock(return_value=False), mock.Mock(side_effect=OSError('not here'))):
            with mock.patch.object(cloud, 'local_probe', probe), self.assertRaisesRegex(pg.Refused, '172.17.0.1'):
                manage.address('172.17.0.1')
        with mock.patch.object(cloud, 'local_probe', return_value=False), mock.patch.object(manage, 'build') as build, \
                mock.patch('sys.argv', ['manage.py', 'install', '--home', str(self.home), '--ip', '172.17.0.1']), \
                self.assertRaisesRegex(pg.Refused, '172.17.0.1'):
            manage.main()
        build.assert_not_called()

    def test_address_is_found_when_not_given(self):
        import cloud
        with mock.patch.object(cloud, 'local_probe', return_value=True), mock.patch.object(cloud, 'suggest', return_value='192.168.50.4'):
            self.assertEqual(manage.address(None), '192.168.50.4')
        with mock.patch.object(cloud, 'suggest', return_value=None), self.assertRaisesRegex(pg.Refused, '--ip'):
            manage.address(None)

    def test_update_copies_the_stopped_installation_first(self):
        self.installed(); manage.update(self.config(OLD), NEW)
        self.assertLess(self.calls.index(('stop', 'perimetr-cloud.service')), self.calls.index(('copy', OLD)))
        self.assertEqual((self.state_revision(), manage.load(self.home)['revision'], self.unit_revision()), (NEW, NEW, NEW))

    def test_update_that_does_not_start_returns_to_the_old_build(self):
        self.installed(); self.healthy = {OLD}
        with self.assertRaisesRegex(pg.Refused, 'previous version is running'): manage.update(self.config(OLD), NEW)
        self.assertEqual((self.state_revision(), manage.load(self.home)['revision'], self.unit_revision()), (OLD, OLD, OLD))

    def test_update_without_a_copy_changes_nothing_and_restarts(self):
        self.installed()
        with mock.patch.object(manage, 'copy_with_release', side_effect=pg.Refused('no space')), self.assertRaises(pg.Refused):
            manage.update(self.config(OLD), NEW)
        self.assertEqual((self.state_revision(), self.unit_revision()), (OLD, OLD))
        self.assertEqual(self.calls[-1], ('start', 'perimetr-cloud.service'))

    def test_old_copies_are_removed_but_foreign_folders_stay(self):
        copies = self.home / 'copies'; copies.mkdir()
        for day in range(1, 6): (copies / f'2026120{day}T020000Z-0000000{day}').mkdir()
        (copies / 'family photos').mkdir(); manage.prune(copies, 3)
        self.assertEqual(sorted(p.name for p in copies.iterdir()),
                         [f'2026120{d}T020000Z-0000000{d}' for d in (3, 4, 5)] + ['family photos'])

    def outside(self):
        """A finished local copy, a second disk and an ssh that runs the command here."""
        self.installed(); tag = '20261201T020000Z-00000001'
        (self.home / 'state/installation.json').write_text(json.dumps(dict(revision=OLD, cluster='7412345678901234567')))
        (self.home / 'copies' / tag / 'files').mkdir(parents=True)
        (self.home / 'copies' / tag / 'files/contract.txt').write_text('SECRET CONTRACT')
        disk = self.top / 'disk'; disk.mkdir(); tools = self.top / 'tools'; tools.mkdir()
        self.tool(tools / 'ssh', 'echo "$@" >> "$0.log"; for last; do :; done; exec sh -c "$last"')
        for patch in (mock.patch.object(manage, 'same_disk', lambda a, b: False),
                      mock.patch.dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}")):
            patch.start(); self.addCleanup(patch.stop)
        return tag, disk, tools

    def tool(self, path, text): path.write_text('#!/bin/sh\n' + text + '\n'); path.chmod(0o700)

    def test_outside_copy_is_encrypted_and_opens_with_the_key(self):
        tag, disk, tools = self.outside()
        for target in (str(disk), 'backup@nas.local:' + str(disk)):
            with self.subTest(target=target):
                manage.send(dict(self.config(OLD), outside=target), tag)
                name = f'cloud-7412345678901234567-{tag}.tar.gpg'
                self.assertEqual([x.name for x in disk.iterdir()], [name])
                self.assertNotIn(b'SECRET CONTRACT', (disk / name).read_bytes())
                self.assertEqual((self.home / 'copies.key').stat().st_mode & 0o777, 0o600)
                out = Path(tempfile.mkdtemp(dir=self.top))
                subprocess.run(['bash', '-ec', 'set -o pipefail; gpg --batch --pinentry-mode loopback --passphrase-file "$1" -d "$2" | tar -x -C "$3"',
                                '-', self.home / 'copies.key', disk / name, out], check=True, stderr=subprocess.DEVNULL)
                self.assertEqual((out / tag / 'files/contract.txt').read_text(), 'SECRET CONTRACT')
                (disk / name).unlink()
        log = (tools / 'ssh.log').read_text()
        self.assertIn('BatchMode=yes', log); self.assertIn('StrictHostKeyChecking=yes', log)
        self.assertNotIn((self.home / 'copies.key').read_text().strip(), log)

    def test_copy_damaged_on_the_way_is_not_kept(self):
        tag, disk, tools = self.outside(); self.tool(tools / 'sync', 'for f in .part-*; do printf x >> "$f"; done')
        with self.assertRaisesRegex(pg.Refused, 'damaged'): manage.send(dict(self.config(OLD), outside=str(disk)), tag)
        self.assertEqual(list(disk.iterdir()), [])

    def test_only_the_copy_itself_is_flushed(self):
        # `sync`, and in uutils (Ubuntu 26.04) even `sync FILE`, waits for every disk of the server:
        # for hours if another program keeps one busy. `sync -d FILE` flushes that file only.
        tag, disk, tools = self.outside(); self.tool(tools / 'sync', 'echo "[$*]" >> "$0.log"')
        manage.send(dict(self.config(OLD), outside=str(disk)), tag)
        name = f'cloud-7412345678901234567-{tag}.tar.gpg'
        self.assertEqual((tools / 'sync.log').read_text().split('\n'), [f'[-d .part-{name}]', '[-d .]', ''])

    def test_missing_disk_is_reported_and_nothing_is_written_in_its_place(self):
        tag, disk, _ = self.outside(); disk.rmdir()
        with self.assertRaisesRegex(pg.Refused, 'outside copy'): manage.send(dict(self.config(OLD), outside=str(disk)), tag)
        self.assertFalse(disk.exists()); self.assertTrue((self.home / 'copies' / tag).exists())

    def test_folder_on_the_same_disk_is_not_an_outside_copy(self):
        tag, disk, _ = self.outside()
        with mock.patch.object(manage, 'same_disk', lambda a, b: True), self.assertRaisesRegex(pg.Refused, 'same disk'):
            manage.send(dict(self.config(OLD), outside=str(disk)), tag)

    def test_only_old_copies_of_this_installation_are_removed_outside(self):
        tag, disk, _ = self.outside(); own = 'cloud-7412345678901234567-2026110{}T020000Z-0000000{}.tar.gpg'
        for n in range(1, 5): (disk / own.format(n, n)).touch()
        other = 'cloud-7000000000000000000-20261101T020000Z-00000001.tar.gpg'
        (disk / other).touch(); (disk / 'photo.jpg').touch()
        manage.send(dict(self.config(OLD), outside=str(disk)), tag)
        self.assertEqual({x.name for x in disk.iterdir()},
                         {own.format(3, 3), own.format(4, 4), f'cloud-7412345678901234567-{tag}.tar.gpg', other, 'photo.jpg'})

    def test_outside_place_is_remembered_only_after_the_first_good_copy(self):
        tag, disk, _ = self.outside(); (manage.release(self.config(OLD)) / 'launcher').mkdir(parents=True)
        script = manage.release(self.config(OLD)) / 'launcher/manage.py'; script.write_text('older build')
        ready = mock.patch.object(manage, 'copy_with_release', lambda cfg: str(self.home / 'copies' / tag))
        with ready, self.assertRaisesRegex(pg.Refused, 'update'): manage.outside(self.config(OLD), str(disk))
        script.write_text(Path(manage.__file__).read_text())
        with ready, self.assertRaises(pg.Refused): manage.outside(self.config(OLD), str(self.top / 'absent'))
        self.assertNotIn('outside', manage.load(self.home))
        with ready: manage.outside(self.config(OLD), str(disk))
        self.assertEqual(manage.load(self.home)['outside'], str(disk))

    def test_outside_place_cannot_carry_a_command(self):
        for bad in ('relative/path', '/disk/$(id)', '/disk/a b', "nas:/x';id", '-oProxyCommand=id:/x', 'nas:relative', '/disk\n'):
            with self.subTest(bad), self.assertRaises(pg.Refused): manage.place(bad)

    def test_uninstall_keeps_documents_and_copies(self):
        self.installed(); (self.home / 'copies').mkdir(); manage.uninstall(self.config(OLD))
        self.assertEqual(list(self.units.iterdir()), [])
        self.assertTrue((self.home / 'state/installation.json').exists() and (self.home / 'copies').exists())

    def test_removed_service_can_be_installed_again_over_its_data(self):
        self.installed(); (self.home / 'copies').mkdir(); manage.uninstall(self.config(OLD))
        self.assertFalse(manage.present(self.home))
        self.healthy = {OLD, NEW}; manage.resume(manage.load(self.home), NEW)
        self.assertTrue(manage.present(self.home))
        self.assertEqual((self.state_revision(), self.unit_revision()), (NEW, NEW))

    def test_copy_moves_to_another_build_and_address(self):
        self.installed(); path = self.home / 'state/installation.json'
        path.write_text(json.dumps(dict(revision=OLD, host='192.168.50.4', port=8443, fixed=True, clients='192.168.50.0/24')))
        signed = []
        with mock.patch('cloud.renew_cert', lambda d, host, force=False: signed.append((host, force))):
            meta = manage.adopt(self.home / 'state', NEW, '192.168.50.9', None)
        self.assertEqual((meta['revision'], meta['host'], meta['port']), (NEW, '192.168.50.9', 8443))
        self.assertEqual(json.loads(path.read_text()), meta); self.assertEqual(signed, [('192.168.50.9', True)])

    def test_evaluation_data_is_not_adopted(self):
        self.installed()
        with self.assertRaises(pg.Refused): manage.adopt(self.home / 'state', NEW, None, None)
        self.assertEqual(self.state_revision(), OLD)

    def test_only_the_running_and_previous_builds_are_kept(self):
        for name in ('1' * 12, '2' * 12, OLD[:12], NEW[:12]): (self.home / 'releases' / name).mkdir(parents=True)
        manage.prune_releases(self.config(NEW), OLD)
        self.assertEqual({p.name for p in (self.home / 'releases').iterdir()}, {OLD[:12], NEW[:12]})

    def test_paths_that_systemd_could_misread_are_refused(self):
        for bad in ('/srv/my cloud', '/srv/%h', '/srv/a"b', '/srv/a\nb'):
            with self.subTest(bad), self.assertRaises(pg.Refused): manage.write_units(dict(self.config(OLD), home=bad))


if __name__ == '__main__': unittest.main()
