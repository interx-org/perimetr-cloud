"""Runs as ds inside a fresh networkless Docs Community image."""
import io
import json
import os
from pathlib import Path
import re
import signal
import struct
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile

W = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main'
X = 'http://schemas.openxmlformats.org/spreadsheetml/2006/main'
R = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
SPACE = '{http://www.w3.org/XML/1998/namespace}space'
LIMIT = 1024 * 1024
BIN = Path('/var/www/onlyoffice/documentserver/server/FileConverter/bin')
ET.register_namespace('', X)
ET.register_namespace('w', W)
ET.register_namespace('r', R)


def require(condition):
    if not condition:
        raise ValueError()


def archive(kind, data):
    require(kind in ('W', 'X') and 0 < len(data) <= LIMIT and data.startswith(b'PK\x03\x04'))
    main = 'word/document.xml' if kind == 'W' else 'xl/workbook.xml'
    allowed = (r'word/(document|styles|stylesWithEffects|settings|webSettings|fontTable|theme/theme1|numbering|footnotes|endnotes)\.xml|word/_rels/document\.xml\.rels|customXml/(item1\.xml|itemProps1\.xml|_rels/item1\.xml\.rels)'
               if kind == 'W' else
               r'xl/(workbook|styles|sharedStrings|theme/theme1?|worksheets/sheet1)\.xml|xl/_rels/workbook\.xml\.rels')
    parts = {}
    trees = {}
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        require(len(z.infolist()) <= 96 and sum(i.file_size for i in z.infolist()) <= 8*LIMIT)
        for item in z.infolist():
            name = item.filename
            require(name == item.orig_filename and name not in parts and item.compress_type in (0, 8)
                    and not item.flag_bits & 1 and '..' not in name and not name.startswith('/')
                    and re.fullmatch(r'[a-zA-Z0-9/_.\[\]-]+', name))
            if item.is_dir():
                continue
            if name not in ('[Content_Types].xml', '_rels/.rels', 'docProps/app.xml',
                                               'docProps/core.xml', 'docProps/meta.xml', 'docProps/custom.xml', 'docProps/thumbnail.jpeg'):
                require(re.fullmatch(allowed, name))
            raw = parts[name] = z.read(item)
            if name.endswith(('.xml', '.rels')):
                # UTF-8 only. No DTD, processing instructions or entity declarations.
                text = raw.decode('utf-8-sig')
                require('\x00' not in text and '<!' not in text and
                        '<?' not in re.sub(r'^<\?xml [^?]*\?>', '', text))
                root = trees[name] = ET.fromstring(text)
                if name.endswith('.rels'):
                    require(root.tag == '{http://schemas.openxmlformats.org/package/2006/relationships}Relationships')
                    for rel in root:
                        target = rel.get('Target', '')
                        if (name == 'word/_rels/document.xml.rels' and target == '../customXml/item1.xml'
                                and rel.get('Type') == R + '/customXml'):
                            target = 'customXml/item1.xml'
                        if (name == 'word/_rels/document.xml.rels' and target == '../docProps/meta.xml'
                                and rel.get('Type') == R + '/customXml'):
                            target = 'docProps/meta.xml'
                        require(rel.get('TargetMode', 'Internal') == 'Internal' and
                                re.fullmatch(r'/?[\w.-]+(?:/[\w.-]+)*', target, re.ASCII)
                                and '..' not in target and rel.get('Type','').split('/')[-1] not in
                                ('oleObject','externalLink','attachedTemplate','hyperlink','vbaProject'))
                if name in ('customXml/item1.xml','docProps/meta.xml') and root.tag == '{http://schemas.apple.com/cocoa/2006/metadata}meta':
                    require(kind == 'W' and len(root) == 1 and not root.attrib and not len(root[0])
                            and root[0].tag == '{http://schemas.apple.com/cocoa/2006/metadata}generator'
                            and not root[0].attrib and re.fullmatch(r'CocoaOOXMLWriter/[0-9.]{1,24}',root[0].text or ''))
                elif name == 'docProps/meta.xml':
                    raise ValueError()
                elif name == 'customXml/item1.xml':
                    # The default empty bibliography shipped by Word templates.
                    require(root.tag == '{http://schemas.openxmlformats.org/officeDocument/2006/bibliography}Sources'
                            and not len(root))
                if name in ('word/footnotes.xml', 'word/endnotes.xml'):
                    require(all(child.get('{'+W+'}type') in ('separator','continuationSeparator')
                                for child in root))
                if name == 'word/settings.xml':
                    require(all(t.tag not in ('{%s}documentProtection'%W, '{%s}trackRevisions'%W,
                                              '{%s}writeProtection'%W) for t in root.iter()))
            else:
                require(name == 'docProps/thumbnail.jpeg' and raw.startswith(b'\xff\xd8'))
    require(main in trees and '_rels/.rels' in trees and '[Content_Types].xml' in trees)
    mime = 'wordprocessingml.document' if kind == 'W' else 'spreadsheetml.sheet'
    require(not any(re.search(r'macroEnabled|vbaProject|oleObject|activeX', t.get('ContentType', ''), re.I)
                    for t in trees['[Content_Types].xml'] if not (
                        t.tag == '{http://schemas.openxmlformats.org/package/2006/content-types}Default'
                        and t.attrib == {'Extension':'bin','ContentType':'application/vnd.openxmlformats-officedocument.oleObject'}
                        and not any(n.lower().endswith('.bin') for n in parts))))
    require(any(t.get('PartName') == '/' + main and t.get('ContentType') ==
                'application/vnd.openxmlformats-officedocument.' + mime + '.main+xml'
                for t in trees['[Content_Types].xml'] if not (
                        t.tag == '{http://schemas.openxmlformats.org/package/2006/content-types}Default'
                        and t.attrib == {'Extension':'bin','ContentType':'application/vnd.openxmlformats-officedocument.oleObject'}
                        and not any(n.lower().endswith('.bin') for n in parts))))
    require(any(t.get('Type') == R + '/officeDocument' and t.get('Target','').lstrip('/') == main
                for t in trees['_rels/.rels']))
    return parts, trees


def valid(value):
    require(isinstance(value, str) and len(value) <= 1024 and
            not re.search(r'[\x00-\x1f\x7f\ud800-\udfff\ufffe\uffff]', value))


def word(trees, changes):
    w = '{' + W + '}'
    doc = trees['word/document.xml']
    require(not any(t.tag in (w+'del', w+'ins', w+'moveFrom', w+'moveTo', w+'vanish',
                              w+'pPrChange', w+'rPrChange', w+'sectPrChange') for t in doc.iter()))
    require(doc.tag == w+'document' and len(doc) == 1 and doc[0].tag == w+'body')
    values = {}
    for p in doc[0]:
        if p.tag == w+'sectPr':
            continue
        require(p.tag == w+'p' and all(c.tag in (w+'pPr', w+'r') for c in p))
        runs = p.findall(w+'r')
        require(len(runs) <= 1 and all(c.tag in (w+'rPr', w+'t') for r in runs for c in r))
        texts = p.findall(w+'r/'+w+'t')
        require(len(texts) <= 1)
        key = 'p%d' % (len(values)+1)
        values[key] = (texts[0].text or '') if texts else ''
        if changes is not None and changes.get(key) != values[key]:
            run = runs[0] if runs else ET.SubElement(p, w+'r')
            text = texts[0] if texts else ET.SubElement(run, w+'t')
            text.set(SPACE, 'preserve')
            text.text = changes.get(key)
    return values


def spreadsheet(trees, changes):
    x = '{' + X + '}'
    book = trees['xl/workbook.xml']
    sheets = book.findall(x+'sheets/'+x+'sheet')
    require(book.tag == x+'workbook' and len(sheets) == 1 and sheets[0].get('state','visible') == 'visible')
    require(all(not el.attrib and not len(el) and not el.text for el in book.findall(x+'workbookProtection')))
    require(all(book.find(x+t) is None for t in ('externalReferences', 'fileSharing'))
            and not book.findall('.//'+x+'definedName'))
    require(not any(t.get('hidden','0') not in ('0','false') for t in trees['xl/worksheets/sheet1.xml'].iter(x+'col')))
    rels = trees['xl/_rels/workbook.xml.rels']
    require(any(r.get('Id') == sheets[0].get('{'+R+'}id') and r.get('Type') == R+'/worksheet'
                and r.get('Target') in ('worksheets/sheet1.xml', '/xl/worksheets/sheet1.xml') for r in rels))
    sheet = trees['xl/worksheets/sheet1.xml']
    for header in sheet.findall(x+'headerFooter'):
        require(all(c.tag in (x+'oddHeader',x+'oddFooter') and not len(c)
                    and c.text in ('&C&"Times New Roman"&12&A','&C&"Times New Roman"&12Page &P') for c in header))
    require(sheet.tag == x+'worksheet' and all(c.tag in
            (x+'sheetPr', x+'dimension', x+'sheetViews', x+'sheetFormatPr', x+'cols',
             x+'sheetData', x+'pageMargins', x+'pageSetup', x+'printOptions', x+'headerFooter') for c in sheet))
    require(len(sheet.findall(x+'sheetData')) == 1)
    strings = trees.get('xl/sharedStrings.xml', [])
    values = {}
    for row in sheet.find(x+'sheetData'):
        require(row.tag == x+'row' and row.get('hidden','0') in ('0','false'))
        for cell in row:
            key = cell.get('r','')
            require(cell.tag == x+'c' and key not in values and re.fullmatch(r'[A-Z]{1,2}[1-9]\d{0,3}', key)
                    and re.search(r'\d+', key).group() == row.get('r') and len(cell) == 1)
            dtype = cell.get('t','n')
            child = cell[0]
            if dtype == 'n':
                require(child.tag == x+'v' and not len(child))
                value = child.text or ''
                new = changes.get(key,'') if changes is not None else value
                for number in (value, new):
                    require(re.fullmatch(r'-?(?:0|[1-9]\d{0,13})(?:\.\d{1,10})?', number, re.ASCII)
                            and len(number.replace('-','').replace('.','')) <= 15)
                child.text = new
            else:
                if dtype == 's':
                    require(child.tag == x+'v' and re.fullmatch(r'[0-9]{1,5}', child.text or '')
                            and int(child.text) < len(strings))
                    string = strings[int(child.text)]
                    require(string.tag == x+'si')
                else:
                    require(dtype == 'inlineStr' and child.tag == x+'is')
                    string = child
                require(len(string) == 1 and string[0].tag == x+'t' and not len(string[0]))
                value = string[0].text or ''
                new = changes.get(key,'') if changes is not None else value
                require(new and not new.lstrip().startswith(('=', '+', '-', '@')))
                if new != value:
                    # Detach only this reference, including when siblings share its string.
                    cell.remove(child)
                    cell.set('t','inlineStr')
                    ET.SubElement(ET.SubElement(cell,x+'is'),x+'t',{SPACE:'preserve'}).text = new
            values[key] = value
    return values


def model(kind, data, changes=None):
    parts, trees = archive(kind, data)
    if changes is not None:
        require(isinstance(changes, dict))
        for value in changes.values():
            valid(value)
    values = (word if kind == 'W' else spreadsheet)(trees, changes)
    require(1 <= len(values) <= 64)
    for value in values.values():
        valid(value)
    require(sum(len(v.encode()) for v in values.values()) <= 8192)
    if changes is None:
        return values
    require(values.keys() == changes.keys() and values != changes and
            sum(len(v.encode()) for v in changes.values()) <= 8192)
    path = 'word/document.xml' if kind == 'W' else 'xl/worksheets/sheet1.xml'
    parts[path] = ET.tostring(trees[path], encoding='utf-8', xml_declaration=True)
    stream = io.BytesIO()
    with zipfile.ZipFile(stream, 'w', zipfile.ZIP_DEFLATED) as z:
        for name, content in parts.items():
            z.writestr(name, content)
    return stream.getvalue()


def fields(kind, data):
    return model(kind, data)


def convert(kind, data):
    """Force native editor serialization, never a same-extension copy."""
    extension, ooxml, canvas = ('docx', 65, 8193) if kind == 'W' else ('xlsx', 257, 8194)
    with tempfile.TemporaryDirectory(dir='/tmp') as tmp:
        root = Path(tmp)
        source = root / ('source.' + extension)
        source.write_bytes(data)
        binary = root / 'Editor.bin'
        saved = root / ('saved.' + extension)
        for src, dst, before, after in [(source, binary, ooxml, canvas), (binary, saved, canvas, ooxml)]:
            task = ET.Element('TaskQueueDataConvert')
            for key, value in [('m_sFileFrom', src), ('m_sFileTo', dst), ('m_nFormatFrom', before),
                               ('m_nFormatTo', after), ('m_bPaid', 'false'), ('m_bFromChanges', 'false'),
                               ('m_sFontDir', '/usr/share/fonts'), ('m_bDontSaveAdditional', 'true')]:
                ET.SubElement(task, key).text = str(value)
            params = root / 'params.xml'
            ET.ElementTree(task).write(params, encoding='utf-8', xml_declaration=True)
            subprocess.run([str(BIN/'x2t'), str(params)], cwd=tmp, check=True, timeout=15,
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           env=dict(os.environ, HOME=tmp, LD_LIBRARY_PATH=str(BIN)))
            require(dst.is_file() and not dst.is_symlink() and 0 < dst.stat().st_size <= 8*LIMIT)
        require(saved.stat().st_size <= LIMIT)
        return saved.read_bytes()


def sheet_identity(data):
    _, trees = archive('X', data)
    name = trees['xl/workbook.xml'].find('.//{'+X+'}sheet').get('name')
    numbers = {cell.get('r') for cell in trees['xl/worksheets/sheet1.xml'].iter('{'+X+'}c')
               if cell.get('t','n') == 'n'}
    return name, numbers


def verify(kind, source, result, expected):
    require(fields(kind, result) == expected)
    if kind == 'X':
        require(sheet_identity(source) == sheet_identity(result))


def edit(kind, original, changes, engine=convert):
    staged = model(kind, original, changes)
    result = engine(kind, staged)
    verify(kind, original, result, changes)
    return result


def main(stream):
    kind = stream.read(1).decode('ascii')
    size, = struct.unpack('>I', stream.read(4))
    require(size <= 32768)
    changes = stream.read(size)
    source = stream.read(LIMIT+1)
    if size:
        return b'O' + edit(kind, source, json.loads(changes))
    values = fields(kind, source)
    verify(kind, source, convert(kind, source), values)
    return b'O' + json.dumps(list(values.items()), ensure_ascii=False).encode()


if __name__ == '__main__':
    # Protect the one-shot PID 1 even if the client disappears mid-frame.
    signal.signal(signal.SIGALRM, lambda *_: os._exit(1))
    signal.alarm(38)
    try:
        output = main(sys.stdin.buffer)
    except (ValueError, KeyError, ET.ParseError, zipfile.BadZipFile, IndexError):
        output = b'I'
    except Exception:
        output = b'E'
    sys.stdout.buffer.write(output)
