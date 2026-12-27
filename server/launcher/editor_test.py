import io
import json
import os
import struct
import subprocess
import threading
from types import SimpleNamespace
import unittest
import zipfile
from unittest.mock import patch

import editor
import editor_worker as worker


def package(kind, body, extra=None):
    rel = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships/'
    main = 'word/document.xml' if kind == 'W' else 'xl/workbook.xml'
    mime = 'wordprocessingml.document' if kind == 'W' else 'spreadsheetml.sheet'
    files = {
        '[Content_Types].xml': '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        f'<Override PartName="/{main}" ContentType="application/vnd.openxmlformats-officedocument.{mime}.main+xml"/>'
        + ('' if kind == 'W' else '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>') + '</Types>',
        '_rels/.rels': '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        f'<Relationship Id="rId1" Type="{rel}officeDocument" Target="{main}"/></Relationships>',
    }
    if kind == 'W':
        files[main] = f'<w:document xmlns:w="{worker.W}"><w:body>{body}</w:body></w:document>'
    else:
        files[main] = f'<workbook xmlns="{worker.X}" xmlns:r="{rel[:-1]}"><sheets><sheet name="Test" sheetId="1" r:id="rId1"/></sheets></workbook>'
        files['xl/_rels/workbook.xml.rels'] = '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' + f'<Relationship Id="rId1" Type="{rel}worksheet" Target="worksheets/sheet1.xml"/></Relationships>'
        files['xl/worksheets/sheet1.xml'] = f'<worksheet xmlns="{worker.X}"><sheetData><row r="1">{body}</row></sheetData></worksheet>'
    stream = io.BytesIO()
    with zipfile.ZipFile(stream, 'w', zipfile.ZIP_DEFLATED) as archive:
        for name, data in {**files, **(extra or {})}.items():
            archive.writestr(name, data)
    return stream.getvalue()


WORD = '<w:p><w:r><w:t>old</w:t></w:r></w:p>'
SHEET = '<c r="A1" t="inlineStr"><is><t>old</t></is></c><c r="B1"><v>42</v></c>'


class EditTests(unittest.TestCase):
    def test_edit_requires_engine_result_with_exact_values(self):
        for kind, body, values in [('W', WORD, {'p1': 'new & <é>'}),
                                   ('X', SHEET, {'A1': 'новый', 'B1': '99'})]:
            original = package(kind, body)
            seen = []
            def engine(fmt, data):
                seen.append(fmt)
                return data
            result = worker.edit(kind, original, values, engine)
            self.assertEqual(seen, [kind])
            self.assertEqual(worker.fields(kind, result), values)
            self.assertNotEqual(worker.fields(kind, original), values)
            with self.assertRaises(ValueError):
                worker.edit(kind, original, values, lambda *_: original)
            with self.assertRaises(ValueError):
                worker.edit(kind, result, values, self.fail)

    def test_refuse_unsafe_or_lossy_documents_and_requests(self):
        for kind, body, extra in [
                ('W', WORD + '<w:tbl/>', {}), ('W', WORD, {'word/vbaProject.bin': 'bad'}),
                ('W', WORD, {'word/_rels/document.xml.rels': '<Relationships><Relationship TargetMode="External" Target="https://invalid"/></Relationships>'}),
                ('X', SHEET.replace('<v>', '<f>NOW()</f><v>'), {}),
                ('X', SHEET, {'../evil.xml': 'bad'}),
                ('X', SHEET, {'xl/sharedStrings.xml': '<!DOCTYPE evil><sst/>'})]:
            with self.assertRaises(ValueError):
                worker.fields(kind, package(kind, body, extra))
        for changes in [{'A1': 'x'}, {'A1': '=SUM(A1)', 'B1': '1'}, {'A1': 'x', 'B1': 'bad'}]:
            with self.assertRaises(ValueError):
                worker.edit('X', package('X', SHEET), changes, self.fail)

    def test_reject_new_active_parts_from_an_engine_result(self):
        old = package('W', WORD)
        added = package('W', WORD.replace('old','new'), {'word/evil.xml':'<malicious/>'})
        with self.assertRaises(ValueError):
            worker.edit('W', old, {'p1':'new'}, lambda *_:added)

    def test_preserve_sheet_identity_and_numeric_types(self):
        source = package('X',SHEET)
        edited = SHEET.replace('old','new')
        result = package('X',edited.replace('<c r="B1"><v>42</v></c>', '<c r="B1" t="inlineStr"><is><t>42</t></is></c>'))
        with self.assertRaises(ValueError):
            worker.edit('X', source, {'A1':'new','B1':'42'}, lambda *_:result)

    def test_shared_strings_stay_independent(self):
        sheet = '<c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>0</v></c>'
        original = package('X', sheet, {'xl/sharedStrings.xml': f'<sst xmlns="{worker.X}"><si><t>old</t></si></sst>'})
        wanted = {'A1':'new','B1':'old'}
        result = worker.edit('X', original, wanted, lambda _, data: data)
        self.assertEqual(worker.fields('X', result), wanted)

    def test_unsupported_synthetic_features_and_mismatched_container(self):
        for kind, source in [('X', package('X', SHEET, {'xl/vbaProject.bin': 'bad'})),
                             ('W', package('W', WORD.replace('old', 'x') + '<w:ins/>')),
                             ('X', package('X', SHEET.replace('A1','B1'))),
                             ('W', package('W', WORD, {'word/settings.xml': f'<w:settings xmlns:w="{worker.W}"><w:documentProtection/></w:settings>'})),
                             ('W', package('X', SHEET))]:
            with self.assertRaises(ValueError):
                worker.fields(kind, source)
        with self.assertRaises(ValueError):
            editor.execute(self.fail, 'onlyoffice/documentserver:latest', b'bad')

    def test_rpc_auth_and_release_without_network(self):
        class Stream(io.BytesIO):
            def settimeout(self, seconds):
                pass

            def recv_into(self, buf):
                return self.readinto(buf[:29])

        key = b'a' * 64
        server = SimpleNamespace(key=key, slot=threading.BoundedSemaphore(1), engine=self.fail)
        data = b'W' + struct.pack('>I',0) + package('W',WORD)
        def request(token=key, payload=data):
            return editor.request(Stream(editor.office.frame(token+payload)),server)
        for token, payload in [(b'b'*64, data), (key, b'P'+data[1:]), (key, data[:-1][:5]),
                               (key, b'W'+struct.pack('>I',32769)+b'a')]:
            with self.assertRaises(ValueError):
                request(token, payload)
        with server.slot:
            self.assertEqual(request(), b'B')
        server.engine = lambda _: b'Ogarbage'
        with self.assertRaises(ValueError):
            request()
        server.engine = lambda payload: worker.main(io.BytesIO(payload))
        with patch.object(worker, 'convert', side_effect=lambda _,doc:doc):
            self.assertEqual(json.loads(request()[1:]), [['p1','old']])

    def test_reject_broken_output_at_bridge(self):
        class Stream(io.BytesIO):
            def settimeout(self,seconds):
                pass
            def recv_into(self,buf):
                return self.readinto(buf)
        key = b'd' * 64
        payload = key + b'W' + struct.pack('>I',2) + b'{}' + package('W', WORD)
        server = SimpleNamespace(key=key,slot=threading.BoundedSemaphore(1))
        for result in (b'OPK\x03\x04oops', b'O' + package('X', SHEET)):
            server.engine = lambda _: result
            with self.assertRaises(ValueError):
                editor.request(Stream(editor.office.frame(payload)),server)

    def test_native_conversion_requires_two_jobs_and_changed_round_trip(self):
        tasks = []
        def fake_run(args, **kwargs):
            root = worker.ET.parse(args[-1]).getroot()
            before = worker.Path(root.findtext('m_sFileFrom'))
            after = worker.Path(root.findtext('m_sFileTo'))
            self.assertEqual(worker.Path(args[0]).name, 'x2t')
            self.assertTrue(kwargs['check'])
            self.assertNotIn('payload', str(args))
            tasks.append((before.suffix, after.suffix))
            after.write_bytes(before.read_bytes())
        with patch.object(worker.subprocess, 'run', side_effect=fake_run):
            for kind, body, values in [('W', WORD, {'p1':'payload'}), ('X', SHEET, {'A1':'payload','B1':'8'})]:
                original = package(kind, body)
                encoded = json.dumps(values).encode()
                stream = io.BytesIO(kind.encode() + struct.pack('>I',len(encoded)) + encoded + original)
                result = worker.main(stream)
                self.assertEqual(result[:1], b'O')
                self.assertEqual(worker.fields(kind, result[1:]),values)
        self.assertEqual(tasks, [('.docx','.bin'),('.bin','.docx'),('.xlsx','.bin'),('.bin','.xlsx')])

    @unittest.skipUnless(os.environ.get('CLOUD_TEST_EDITOR_IMAGE'), 'physical image test is opt-in')
    def test_physical_editor(self):
        image = os.environ['CLOUD_TEST_EDITOR_IMAGE']
        self.assertIn(image, editor.pinned_images())
        run = editor.office.docker()
        for kind, body, values in [('W', WORD, {'p1':'New & updated'}), ('X', SHEET, {'A1':'New','B1':'99'})]:
            original = package(kind, body)
            def job(data, edits=None):
                buf = json.dumps(edits).encode() if edits else b''
                result = editor.execute(run, image, kind.encode() + struct.pack('>I',len(buf)) + buf + data)
                self.assertEqual(result[:1], b'O', kind)
                return result[1:]
            self.assertEqual(dict(json.loads(job(original))), worker.fields(kind, original))
            result = job(original, values)
            self.assertEqual(worker.fields(kind, result),values)
            self.assertEqual(dict(json.loads(job(result))),values)

    def test_container_timeout_only_removes_verified_owner(self):
        calls = []
        def run(*args, **kwargs):
            calls.append(args)
            if args[0] == 'run':
                self.assertIn('--network=none', args)
                self.assertIn('--pull=never', args)
                self.assertNotIn('old', ' '.join(args))
                raise subprocess.TimeoutExpired('run', 10)
            if args[0] == 'ps':
                return (('a' * 64) + '\n' + ('b' * 64)).encode()
            if args[0] == 'inspect':
                return b'f'*32 if args[-1] == 'a'*64 else b'other'
            return b''
        with patch.object(editor.secrets, 'token_hex', return_value='f'*32):
            with self.assertRaises(subprocess.TimeoutExpired):
                editor.execute(run, editor.pinned_images()[0], b'old')
        self.assertEqual([a[-1] for a in calls if a[0] in ('rm','stop','kill')], ['a'*64])


if __name__ == '__main__':
    unittest.main()
