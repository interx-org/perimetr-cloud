"""Narrow client for the isolated Base Drive QA endpoint."""
import base64
import http.client
import re
import unicodedata
import xml.etree.ElementTree as ET
from typing import NamedTuple
from urllib.parse import quote

LIMIT = 1 << 20
XML_LIMIT = 6 << 20
MAX_ENTRIES = 2048
MAX_CHILDREN = 2000
TAG = re.compile(r'"([a-f0-9]{32})-(0|[1-9][0-9]{0,9})"')
RESERVED = re.compile(r'(con|conin\$|conout\$|clock\$|prn|aux|nul|com[0-9]|lpt[0-9]) *(\.|$)', re.I)


class Stop(Exception):
    """Only fixed, public messages may reach the terminal."""

    def __init__(self, message, code=4):
        super().__init__(message)
        self.code = code


class CreateRefused(Stop):
    """The create itself was denied before any change, per the QA contract."""


def require(condition, message='Небезопасные или неполные данные. Обмен остановлен.'):
    if not condition:
        raise Stop(message)


def endpoint(url):
    match = re.fullmatch(r'http://127\.0\.0\.1:([1-9][0-9]{3,4})/dav/', url)
    if not match or not 1024 <= int(match[1]) <= 65535:
        raise Stop('Нужен локальный адрес Диска с портом от 1024 до 65535.', 2)
    return int(match[1])


def component(raw):
    name = unicodedata.normalize('NFC', raw)
    require(0 < len(name.encode()) <= 255)
    for form in (name, unicodedata.normalize('NFKC', name)):
        require(form == form.strip() and not form.endswith('.') and not RESERVED.match(form))
        require(not any(c in '<>:"/\\|?*' or unicodedata.category(c) in
                        ('Cc', 'Cf', 'Cs', 'Co', 'Cn', 'Zl', 'Zp') for c in form))
    return name


def href(path, folder=False):
    require(len(path) <= 64)
    encoded = '/'.join(quote(part, safe='') for part in path)
    if folder and path:
        encoded += '/'
    require(len(encoded) <= 8192)
    return '/dav/' + encoded


def key(path):
    return tuple(unicodedata.normalize('NFC', part.casefold()) for part in path)


def check_paths(paths):
    """Check across sources too, including case-insensitive filesystems."""
    seen, counts = set(), {}
    require(len(paths) <= MAX_ENTRIES)
    for path in paths:
        folded = key(path)
        require(folded not in seen, 'Совпадают имена файлов или папок.')
        seen.add(folded)
        parent = path[:-1]
        counts[parent] = counts.get(parent, 0) + 1
        require(counts[parent] <= MAX_CHILDREN)
    for parent in counts:
        require(not all(key(parent + (name,)) in seen for name in ('journal', 'files', 'recovery')),
                'Вложенная папка синхронизации запрещена.')


def parse_tag(tag):
    match = TAG.fullmatch(tag)
    require(match and int(match[2]) <= 2147483647)
    return match[1], int(match[2])


class Node(NamedTuple):
    tag: str
    size: int

    @property
    def folder(self):
        return self.tag.endswith('-0"')

    @property
    def identity(self):
        return self.tag[1:33]


def fields(element, names):
    expected = {'{DAV:}' + name for name in names.split()}
    require(len(element) == len(expected) and {child.tag for child in element} == expected)
    require(not element.attrib and not (element.text or '').strip())
    require(all(not (child.tail or '').strip() for child in element))
    return {child.tag[6:]: child for child in element}


def scalar(element):
    require(not len(element) and not element.attrib and element.text)
    return element.text


def listing(data, parent, expected):
    # Base emits UTF-8, without DTDs, comments, CDATA or entity declarations.
    require(len(data) <= XML_LIMIT and b'<!' not in data and b'\0' not in data)
    require(data.count(b'<') <= 32000)
    try:
        doc = ET.fromstring(data.decode('utf-8'))
    except (ET.ParseError, UnicodeError, ValueError):
        raise Stop('Не удалось проверить список файлов.') from None
    require(doc.tag == '{DAV:}multistatus' and not doc.attrib and
            not (doc.text or '').strip() and 1 <= len(doc) <= MAX_CHILDREN + 1)
    result = {}
    for index, row in enumerate(doc):
        require(row.tag == '{DAV:}response' and not (row.tail or '').strip())
        props = fields(row, 'href propstat')
        stat = fields(props['propstat'], 'status prop')
        require(scalar(stat['status']) == 'HTTP/1.1 200 OK')
        values = fields(stat['prop'], 'displayname resourcetype getcontentlength '
                        'getcontenttype getetag getlastmodified supportedlock lockdiscovery')
        tag = scalar(values['getetag'])
        _, version = parse_tag(tag)
        folder = version == 0
        kind = fields(values['resourcetype'], 'collection' if folder else '')
        if folder:
            fields(kind['collection'], '')
        mime = 'httpd/unix-directory' if folder else 'application/octet-stream'
        require(scalar(values['getcontenttype']) == mime)
        length = scalar(values['getcontentlength'])
        require(re.fullmatch(r'0|[1-9][0-9]{0,6}', length))
        size = int(length)
        require(size == 0 if folder else size <= LIMIT)
        url = scalar(props['href'])
        name = scalar(values['displayname'])
        require(component(name) == name)
        path = parent if index == 0 else parent + (name,)
        # Round-trip against the *displayed* component. This rejects absolute,
        # aliased, doubly traversing and non-canonical percent-encoded hrefs.
        require(url == href(path, folder))
        if index == 0:
            require(folder and (not parent or name == parent[-1]))
            require(expected is None or tag == expected)
        require(path not in result)
        result[path] = Node(tag, size)
    return result


class Dav:
    def __init__(self, url, root, secret):
        self.port = endpoint(url)
        self.root = root
        self.auth = 'Basic ' + base64.b64encode(root.encode() + b':' + secret).decode('ascii')
        self.remaining = 32 << 20

    def request(self, method, path, status, headers, body=b'', folder=False):
        limit = {'GET': LIMIT, 'PROPFIND': XML_LIMIT}.get(method, 0)
        connection = http.client.HTTPConnection('127.0.0.1', self.port, timeout=10)
        connection.set_debuglevel(0)
        try:
            connection.request(method, href(path, folder), body=body,
                               headers={**headers, 'Authorization': self.auth})
            response = connection.getresponse()
            if (method in ('PUT', 'MKCOL') and 'If-None-Match' in headers
                    and response.status in (401, 403, 423)):
                raise CreateRefused('Создание запрещено или ресурс заблокирован.',
                                    4 if response.status == 423 else 3)
            if response.status in (401, 403, 404):
                raise Stop('Доступ запрещён или ресурс недоступен.', 3)
            if response.status >= 500 and response.status != 507:
                raise Stop('Сервер недоступен. Повторите позже.', 5)
            require(response.status == status, 'Сервер отклонил операцию. Проверьте состояние.')
            tags = {}
            for name, value in response.getheaders():
                name = name.lower()
                require(name not in ('content-encoding', 'transfer-encoding', 'content-range'))
                if name in ('etag', 'content-length'):
                    require(name not in tags)
                    tags[name] = value
            length = tags.get('content-length', '0' if status == 204 else '')
            require(re.fullmatch('[0-9]{1,8}', length) and int(length) <= limit)
            payload = response.read(limit + 1)
            require(len(payload) == int(length))
            return tags.get('etag', ''), payload
        except (OSError, http.client.HTTPException):
            raise Stop('Ошибка соединения. Повторите позже.', 5) from None
        finally:
            connection.close()

    def children(self, path, tag):
        headers = {'Depth': '1'}
        if tag:
            headers['If-Match'] = tag
        _, xml = self.request('PROPFIND', path, 207, headers, folder=True)
        self.remaining -= len(xml)
        require(self.remaining >= 0)
        return listing(xml, path, tag)

    def scan(self):
        result = {}
        identities = {self.root}
        stack = [((), f'"{self.root}-0"')]
        while stack:
            parent, expected = stack.pop()
            rows = self.children(parent, expected)
            del rows[parent]
            require(len(result) + len(rows) <= MAX_ENTRIES)
            for path, node in rows.items():
                require(node.identity not in identities)
                identities.add(node.identity)
                if node.folder:
                    stack.append((path, node.tag))
                result[path] = node
        check_paths(result)
        return result

    def fetch(self, path, node):
        tag, data = self.request('GET', path, 200, {'If-Match': node.tag})
        require(tag == node.tag and len(data) == node.size)
        return data

    def put(self, path, content, old=None):
        require(len(content) <= LIMIT)
        condition = {'If-Match': old.tag} if old else {'If-None-Match': '*'}
        tag, _ = self.request('PUT', path, 204 if old else 201, condition, content)
        identity, version = parse_tag(tag)
        if old:
            require(identity == old.identity and version == parse_tag(old.tag)[1] + 1)
        else:
            require(version == 1 and identity != self.root)
        return Node(tag, len(content))

    def mkdir(self, path):
        self.request('MKCOL', path, 201, {'If-None-Match': '*'}, folder=True)
        rows = self.children(path, None)
        require(len(rows) == 1)
        return rows[path]

    def move(self, source, target, node):
        self.request('MOVE', source, 201, {'If-Match': node.tag,
                     'Destination': href(target), 'Overwrite': 'F'})
