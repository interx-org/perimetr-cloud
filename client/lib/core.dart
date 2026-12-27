/// Ядро клиента: профиль, учётные данные и WebDAV поверх проверяемого TLS.
/// Не зависит от Flutter, поэтому используется и в tool/probe.dart.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:xml/xml.dart';
import 'history.dart';
import 'offline_remote.dart';

const maxFileBytes = 128 * 1024 * 1024;
const maxFileLabel = '${maxFileBytes ~/ (1024 * 1024)} МБ';

/// Предел времени на передачу: запас 90 с и не меньше 256 КиБ/с.
Duration transferTimeout(int bytes) =>
    Duration(seconds: 90 + bytes ~/ (256 * 1024));

/// Сколько ждать очередную часть ответа, прежде чем считать связь потерянной.
const _stall = Duration(seconds: 60);
const _maxListingBytes = 4 * 1024 * 1024;
const _maxProfileChars = 64 * 1024;

final _control = RegExp(r'[\u0000-\u001f\u007f-\u009f]');

/// Ошибка входных данных. Текст никогда не содержит введённых значений.
class ProfileException implements Exception {
  const ProfileException(this.message);

  final String message;

  @override
  String toString() => message;
}

class CloudProfile {
  const CloudProfile._(this.ip, this.port, this.host, this.ca, this.org, this.officePort);

  factory CloudProfile.parse(String text) {
    if (text.trim().isEmpty) {
      throw const ProfileException('Вставьте профиль подключения.');
    }
    if (text.length > _maxProfileChars) {
      throw const ProfileException('Профиль слишком большой.');
    }
    final Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException {
      throw const ProfileException('Профиль не является корректным JSON.');
    }
    if (json is! Map<String, dynamic>) {
      throw const ProfileException('Профиль должен быть объектом JSON.');
    }
    final ip = json['ip'];
    if (ip is! String || !_isAllowedAddress(ip)) {
      throw const ProfileException(
        'Поле ip: нужен частный IPv4-адрес или 127.0.0.1.',
      );
    }
    final port = json['port'];
    if (port is! int || port < 1024 || port > 65535) {
      throw const ProfileException('Поле port: нужно число от 1024 до 65535.');
    }
    final host = json['host'];
    if (host is! String || !(host == ip || _isDnsName(host))) {
      throw const ProfileException(
        'Поле host: нужно DNS-имя или тот же адрес, что в ip.',
      );
    }
    final ca = json['ca'];
    if (ca is! String || !_isSingleCertificate(ca)) {
      throw const ProfileException(
        'Поле ca: нужен один корневой сертификат в формате PEM.',
      );
    }
    final org = json['org'];
    if (org is! String ||
        org.trim().isEmpty ||
        org.length > 120 ||
        _control.hasMatch(org)) {
      throw const ProfileException('Поле org: укажите название организации.');
    }
    final office = json['officePort'];
    if (office != null && (office is! int || office < 1024 || office > 65535 || office == port)) {
      throw const ProfileException('Неверный порт редактора.');
    }
    return CloudProfile._(ip, port, host, ca, org.trim(), office as int?);
  }

  final String ip;
  final int port;
  final String host;
  final int? officePort;
  final String ca;
  final String org;

  bool get isLoopback => ip == '127.0.0.1';

  static bool _isAllowedAddress(String ip) {
    if (ip == '127.0.0.1') return true;
    final parts = ip.split('.');
    if (parts.length != 4) return false;
    final octets = <int>[];
    for (final part in parts) {
      final value = int.tryParse(part);
      if (value == null || value < 0 || value > 255 || '$value' != part) {
        return false;
      }
      octets.add(value);
    }
    return octets[0] == 10 ||
        (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31) ||
        (octets[0] == 192 && octets[1] == 168);
  }

  static bool _isDnsName(String host) {
    if (host.length > 253) return false;
    final labels = host.split('.');
    final label = RegExp(r'^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$');
    return labels.length > 1 &&
        labels.every(label.hasMatch) &&
        !RegExp(r'^[0-9]+$').hasMatch(labels.last);
  }

  static bool _isSingleCertificate(String pem) {
    final match = RegExp(
      r'^\s*-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]+)'
      r'-----END CERTIFICATE-----\s*$',
    ).firstMatch(pem);
    if (match == null) return false;
    try {
      return base64.decode(match[1]!.replaceAll(RegExp(r'\s'), '')).isNotEmpty;
    } on FormatException {
      return false;
    }
  }

  /// Доверяет только сертификату из профиля, без системных корней.
  SecurityContext createSecurityContext() {
    try {
      return SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificatesBytes(ascii.encode(ca));
    } catch (_) {
      throw const ProfileException('Поле ca: сертификат не удалось прочитать.');
    }
  }

  @override
  String toString() => 'CloudProfile(скрыт)';
}

class DeviceCredentials {
  const DeviceCredentials._(this.id, this.secret,[this.officeSession]);
  final OfficeSession? officeSession;

  factory DeviceCredentials.parse(String id, String secret) {
    if (id.length != 32 || !RegExp(r'^[0-9a-f]+$').hasMatch(id)) {
      throw const ProfileException(
        'ID устройства: нужны 32 символа 0–9 и a–f.',
      );
    }
    if (secret.length != 43 || !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(secret)) {
      throw const ProfileException(
        'Секрет устройства: нужны 43 символа base64url.',
      );
    }
    return DeviceCredentials._(id, secret);
  }

  factory DeviceCredentials.fromPair(String pair) {
    final parts = pair.split(':');
    if (parts.length != 2) {
      throw const ProfileException('Некорректная пара доступа устройства.');
    }
    return DeviceCredentials.parse(parts[0], parts[1]);
  }

  final String id;
  final String secret;

  @override
  String toString() => 'DeviceCredentials(скрыты)';
}

// The QA launcher obtains a signed employee session from the same Base.
// This session is never sent to WebKit, WebView2 or the editor server.
final class OfficeSession {
  const OfficeSession._(this.cookie,this.csrf);
  final String cookie;
  final String csrf;
  @override
  String toString()=>'OfficeSession(скрыт)';
}

DeviceCredentials readLaunch(String line,CloudProfile profile) {
  if(!line.startsWith('{')) return DeviceCredentials.fromPair(line);
  try {
    final data=jsonDecode(line) as Map<String,dynamic>;
    final device=DeviceCredentials.fromPair(data['pair'] as String);
    final cookie=data['cookie'] as String;
    final csrf=data['csrf'] as String;
    final prefix='_perimetr_cloud_${profile.port}=';
    if (data.length==3 && cookie.startsWith(prefix) &&
      RegExp(r'^[A-Za-z0-9._=-]{10,4096}$').hasMatch(cookie.substring(prefix.length)) &&
      RegExp(r'^[a-zA-Z0-9_-]{43}$').hasMatch(csrf)) {
      return DeviceCredentials._(device.id,device.secret,OfficeSession._(cookie,csrf));
    }
  } catch (_) { /* never expose the pipe payload */ }
  throw const ProfileException('Недействительный сеанс сотрудника.');
}

Map<String,String> parseOfficeLaunch(Uri home,String name,String leaf,String page) {
  final match=RegExp(r'<form method="post" action="(https://[0-9.]+:[1-9][0-9]{3,4})/start"><input type="hidden" name="cap" value="([A-Za-z0-9_-]{43})">').firstMatch(page);
  if(match==null) throw _protocolError;
  final uri=Uri.tryParse(match[1]!);
  if(uri==null || uri.host!=home.host || uri.port<1024 || uri.port>65535 || uri.port==home.port || uri.origin!=match[1]) throw _protocolError;
  return {'base':home.origin,'origin':uri.origin,'cap':match[2]!,'title':name,'leaf':leaf};
}

const _noPipe = ProfileException(
  'Демо доступно только при запуске через проверочный лаунчер.',
);

String? _readStdinLine() => stdin.readLineSync();

/// Читает одну строку с парой доступа QA из канала, открытого лаунчером.
///
/// Терминал, файл и отсутствующий stdin отклоняются без чтения. Синхронное
/// чтение идёт в отдельном изоляте, чтобы пустой канал не остановил интерфейс.
/// [readLine] должна быть функцией верхнего уровня.
Future<String> readPairFromPipe({
  StdioType Function()? inputType,
  String? Function() readLine = _readStdinLine,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final String? line;
  try {
    final type = inputType == null ? stdioType(stdin) : inputType();
    if (type != StdioType.pipe) throw _noPipe;
    line = await Isolate.run(readLine).timeout(timeout);
  } on ProfileException {
    rethrow;
  } catch (_) {
    // Исходная ошибка не передаётся дальше: в ней могут быть данные канала.
    throw const ProfileException('Лаунчер не передал пару доступа устройства.');
  }
  if (line == null || line.isEmpty) {
    throw const ProfileException(
      'Пара доступа уже использована или не передана. Перезапустите лаунчер.',
    );
  }
  return line;
}

enum CloudErrorKind {
  unauthorized,
  forbidden,
  notFound,
  exists,
  tooLarge,
  noSpace,
  server,
  certificate,
  network,
  timeout,
  protocol,
  invalidName,
}

/// Ошибка с заранее заданным текстом: детали запроса в неё не попадают.
class CloudException implements Exception {
  const CloudException(this.kind, this.message);

  final CloudErrorKind kind;
  final String message;

  @override
  String toString() => message;
}

const _protocolError = CloudException(
  CloudErrorKind.protocol,
  'Сервер прислал неожиданный ответ. Операция остановлена.',
);
const _tooLarge = CloudException(
  CloudErrorKind.tooLarge,
  'Превышен допустимый размер. Предел для файла — $maxFileLabel.',
);
const _networkError = CloudException(
  CloudErrorKind.network,
  'Нет связи с сервером. Проверьте сеть организации.',
);
const _certificateError = CloudException(
  CloudErrorKind.certificate,
  'Защищённое соединение не установлено: сервер не прошёл проверку. '
  'Данные доступа не отправлены.',
);
const _timeoutError = CloudException(
  CloudErrorKind.timeout,
  'Сервер не ответил вовремя. Повторите попытку.',
);
const _invalidName = CloudException(
  CloudErrorKind.invalidName,
  'Недопустимое имя файла.',
);

CloudException errorForStatus(int status) => switch (status) {
  401 => const CloudException(
    CloudErrorKind.unauthorized,
    'Доступ отклонён: он отозван или данные устройства неверны.',
  ),
  423 => const CloudException(
    CloudErrorKind.exists,
    'Файл сейчас занят другой программой. Ничего не изменено.',
  ),
  403 => const CloudException(
    CloudErrorKind.forbidden,
    'Недостаточно прав для этого действия.',
  ),
  404 => const CloudException(
    CloudErrorKind.notFound,
    'Объект не найден. Возможно, его переместили или удалили.',
  ),
  412 => const CloudException(
    CloudErrorKind.exists,
    'Файл с таким именем уже существует. Он не был перезаписан.',
  ),
  413 => _tooLarge,
  507 => const CloudException(
    CloudErrorKind.noSpace,
    'На сервере закончилось место.',
  ),
  >= 500 => const CloudException(
    CloudErrorKind.server,
    'На сервере произошла ошибка. Повторите попытку позже.',
  ),
  _ => _protocolError,
};

class CloudEntry {
  const CloudEntry({
    required this.segments,
    required this.isFolder,
    this.displayName,
    this.size,
    this.modified,
    this.etag,
  });

  final List<String> segments;
  final bool isFolder;
  final String? displayName;
  final int? size;
  final DateTime? modified;
  final String? etag;

  String get name => segments.last;

  /// Имя для интерфейса; для запросов всегда используется [segments].
  String get label => displayName ?? name;
}

class CloudListing {
  const CloudListing(this.entries, this.skipped);

  final List<CloudEntry> entries;

  /// Сколько записей сервера отброшено из-за недопустимого пути.
  final int skipped;
}

bool isSafeName(String name) =>
    name.isNotEmpty &&
    name != '.' &&
    name != '..' &&
    !name.contains('/') &&
    !_control.hasMatch(name) &&
    utf8.encode(name).length <= 255;

Uri davUri(CloudProfile profile, List<String> path, {bool folder = false}) {
  if (!path.every(isSafeName)) throw _invalidName;
  final encoded = path.map(Uri.encodeComponent).join('/');
  return Uri(
    scheme: 'https',
    host: profile.host,
    port: profile.port,
    path: '/dav/$encoded${folder && path.isNotEmpty ? '/' : ''}',
  );
}

List<String>? _decodeHref(String href) {
  if (href == '/dav' || href == '/dav/') return const [];
  if (!href.startsWith('/dav/') || href.contains(RegExp(r'[?#\\]'))) {
    return null;
  }
  var tail = href.substring(5);
  if (tail.endsWith('/')) tail = tail.substring(0, tail.length - 1);
  try {
    final segments = tail.split('/').map(Uri.decodeComponent).toList();
    return segments.every(isSafeName) ? segments : null;
  } catch (_) {
    // decodeComponent сообщает о битой кодировке через ArgumentError.
    return null;
  }
}

bool _samePath(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Возвращает только прямых потомков [folder]; прочие href не используются.
CloudListing parseMultistatus(List<int> bytes, List<String> folder) {
  final XmlElement root;
  try {
    final text = utf8.decode(bytes);
    if (text.contains('<!DOCTYPE')) throw _protocolError;
    root = XmlDocument.parse(text).rootElement;
  } catch (_) {
    throw _protocolError;
  }
  if (root.name.local != 'multistatus' || root.name.namespaceUri != 'DAV:') {
    throw _protocolError;
  }

  Iterable<XmlElement> children(XmlElement parent, String name) => parent
      .childElements
      .where((e) => e.name.local == name && e.name.namespaceUri == 'DAV:');

  final entries = <CloudEntry>[];
  final seen = <String>{};
  var skipped = 0;
  for (final response in children(root, 'response')) {
    final href = children(response, 'href').firstOrNull?.innerText.trim();
    final path = href == null ? null : _decodeHref(href);
    if (path != null && _samePath(path, folder)) continue;
    if (path == null ||
        path.length != folder.length + 1 ||
        !_samePath(path.sublist(0, folder.length), folder)) {
      skipped++;
      continue;
    }
    if (!seen.add(path.last)) continue;

    final props = <XmlElement>[];
    for (final propstat in children(response, 'propstat')) {
      final status = children(propstat, 'status').firstOrNull?.innerText;
      if (status != null && !RegExp(r'^\s*HTTP/\S+ 200\b').hasMatch(status)) {
        continue;
      }
      for (final prop in children(propstat, 'prop')) {
        props.addAll(prop.childElements);
      }
    }
    XmlElement? property(String name) => props
        .where((e) => e.name.local == name && e.name.namespaceUri == 'DAV:')
        .firstOrNull;
    String? value(String name) {
      final text = property(name)?.innerText.trim();
      return text == null || text.isEmpty ? null : text;
    }

    final type = property('resourcetype');
    final size = int.tryParse(value('getcontentlength') ?? '');
    final displayName = value('displayname')?.replaceAll(_control, ' ').trim();
    DateTime? modified;
    try {
      final raw = value('getlastmodified');
      if (raw != null) modified = HttpDate.parse(raw);
    } on HttpException {
      modified = null;
    }
    entries.add(
      CloudEntry(
        segments: List.unmodifiable(path),
        isFolder: type != null && children(type, 'collection').isNotEmpty,
        displayName: displayName == null || displayName.isEmpty
            ? null
            : displayName,
        size: size != null && size >= 0 ? size : null,
        modified: modified,
        etag: value('getetag'),
      ),
    );
  }
  entries.sort((a, b) {
    if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
    return a.label.toLowerCase().compareTo(b.label.toLowerCase());
  });
  return CloudListing(entries, skipped);
}

/// Единственные адреса, на которые уходит сеанс сотрудника.
const _employeePaths = {'/drive/docs', '/drive/versions', '/drive/rollback'};

abstract interface class CloudClient {
  Future<Map<String,String>> office(CloudEntry entry);
  Future<CloudListing> list(List<String> folder);
  Future<Uint8List> download(List<String> path, {int limit = maxFileBytes});
  Future<void> upload(List<String> folder, String name, Uint8List data);

  /// История версий, новые первыми. [before] — граница страницы.
  Future<FileHistory> history(CloudEntry entry, {int? before});

  /// Публикует содержимое версии [source] новой версией поверх [expected].
  Future<RollbackResult> rollback(CloudEntry entry,
      {required int source, required int expected, bool confirmed = false});
  void close();
}

class DavClient implements OfflineRemote {
  DavClient(
    this._profile,
    DeviceCredentials credentials, {
    SecurityContext? context,
  }) : _context = context ?? _profile.createSecurityContext(),
       offlineScope = sha256.convert(utf8.encode(jsonEncode([
         _profile.host, _profile.port, _profile.ca, credentials.id, credentials.secret,
       ]))).toString(),
       _officeSession=credentials.officeSession,
       _authorization =
           'Basic '
           '${base64.encode(ascii.encode('${credentials.id}:${credentials.secret}'))}' {
    _http
      ..autoUncompress = false
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 5)
      ..findProxy = ((_) => 'DIRECT')
      ..connectionFactory = _connect;
  }

  @override
  final String offlineScope;
  String? _verifiedLeaf;

  Map<String, String>? get warmTarget {
    final port = _profile.officePort;
    final leaf = _verifiedLeaf;
    if (port == null || leaf == null || _authorization == null || _officeSession == null ||
        _profile.isLoopback || _profile.ip != _profile.host) { return null; }
    return {'base': 'https://${_profile.host}:${_profile.port}',
      'origin': 'https://${_profile.host}:$port', 'leaf': leaf};
  }

  String _version(CloudEntry entry) {
    final tag = entry.etag ?? '';
    if (entry.isFolder || entry.segments.isEmpty ||
        !RegExp(r'^"[0-9a-f]{32}-[1-9][0-9]{0,9}"$').hasMatch(tag)) { throw _protocolError; }
    return tag;
  }

  @override
  Future<Uint8List> fetchVersion(CloudEntry entry) async {
    final tag = _version(entry);
    return _send('GET', davUri(_profile, entry.segments), expected: 200,
      limit: maxFileBytes, timeout: transferTimeout(entry.size ?? maxFileBytes),
      headers: {'If-Match': tag}, check: (r) {
        if (r.headers.value('etag') != tag) {
          throw const CloudException(CloudErrorKind.exists, 'Версия файла изменилась.');
        }
      });
  }

  @override
  Future<void> putVersion(CloudEntry entry, Uint8List bytes) async {
    if (bytes.length > maxFileBytes) throw _tooLarge;
    final tag = _version(entry);
    await _send('PUT', davUri(_profile, entry.segments), expected: 204,
      headers: {'If-Match': tag, 'Content-Type': 'application/octet-stream'},
      body: bytes, timeout: transferTimeout(bytes.length));
  }

  final CloudProfile _profile;
  final SecurityContext _context;
  final HttpClient _http = HttpClient();
  String? _authorization;
  OfficeSession? _officeSession;

  /// При заданной connectionFactory HttpClient сам TLS не включает, поэтому
  /// фабрика обязана вернуть уже проверенный SecureSocket.
  Future<ConnectionTask<Socket>> _connect(
    Uri url,
    String? proxyHost,
    int? proxyPort,
  ) async {
    if (url.scheme != 'https' ||
        url.host != _profile.host ||
        url.port != _profile.port ||
        proxyHost != null) {
      throw _protocolError;
    }
    if (_profile.ip == _profile.host) {
      return SecureSocket.startConnect(
        InternetAddress(_profile.ip, type: InternetAddressType.IPv4),
        _profile.port, context: _context,
      );
    }
    final task = await Socket.startConnect(
      InternetAddress(_profile.ip, type: InternetAddressType.IPv4),
      _profile.port,
    );
    Socket? raw;
    Future<Socket> secure() async {
      raw = await task.socket;
      return SecureSocket.secure(raw!, host: _profile.host, context: _context);
    }

    return ConnectionTask.fromSocket<Socket>(secure(), () {
      task.cancel();
      raw?.destroy();
    });
  }

  @override
  Future<CloudListing> list(List<String> folder) async {
    final bytes = await _send(
      'PROPFIND',
      davUri(_profile, folder, folder: true),
      expected: 207,
      headers: const {'Depth': '1'},
      body: Uint8List(0),
      limit: _maxListingBytes,
      check: (r) {
        final cert = r.certificate;
        if (cert != null && folder.isEmpty) _verifiedLeaf = base64Encode(cert.der);
      },
    );
    return parseMultistatus(bytes, folder);
  }

  @override
  Future<Uint8List> download(
    List<String> path, {
    int limit = maxFileBytes,
  }) async {
    if (path.isEmpty) throw _invalidName;
    return _send(
      'GET',
      davUri(_profile, path),
      expected: 200,
      limit: limit,
      timeout: transferTimeout(limit),
    );
  }

  @override
  Future<void> upload(List<String> folder, String name, Uint8List data) async {
    if (data.length > maxFileBytes) throw _tooLarge;
    try {
      await _send(
        'PUT',
        davUri(_profile, [...folder, name]),
        expected: 201,
        headers: const {
          'If-None-Match': '*',
          'Content-Type': 'application/octet-stream',
        },
        body: data,
        timeout: transferTimeout(data.length),
      );
    } on CloudException catch (error) {
      if (error.kind == CloudErrorKind.network ||
          error.kind == CloudErrorKind.timeout) {
        throw CloudException(
          error.kind,
          'Связь прервалась, результат загрузки неизвестен. '
          'Обновите список перед повтором.',
        );
      }
      rethrow;
    }
  }

  @override
  Future<Map<String,String>> office(CloudEntry entry) async {
    final session = _officeSession;
    if (session == null) {
      throw const CloudException(CloudErrorKind.forbidden,
        'Для ONLYOFFICE нужен вход сотрудника. Одного доступа WebDAV недостаточно.');
    }
    final tag = RegExp(r'^"([0-9a-f]{32})-([1-9][0-9]{0,9})"$').firstMatch(entry.etag ?? '');
    if (tag == null || entry.isFolder || _profile.ip != _profile.host || _profile.isLoopback) throw _protocolError;
    final home = Uri(scheme:'https',host:_profile.host,port:_profile.port);
    await _send('HEAD', davUri(_profile, entry.segments), expected:200,
      headers:{'If-Match':entry.etag!}, check:(response){
        if (response.headers.value('etag') != entry.etag) throw const CloudException(CloudErrorKind.exists, 'Версия документа изменилась. Обновите папку.');
      });
    String? leaf;
    final bytes = await _send('POST',home.replace(path:'/drive/docs'),expected:200,
      employee:session,
      headers:{'Content-Type':'application/x-www-form-urlencoded','Origin':home.origin},
      body:utf8.encode(Uri(queryParameters:{'_csrf_token':session.csrf,'id':tag[1]!, 'expected':tag[2]!}).query),
      limit:16384,check:(response){
        final cert=response.certificate;
        if(cert==null || response.headers.contentType?.mimeType!='text/html') throw _protocolError;
        leaf=base64Encode(cert.der);
      });
    if(_authorization==null || leaf==null) throw _networkError;
    return parseOfficeLaunch(home,entry.name,leaf!,utf8.decode(bytes,allowMalformed:true));
  }

  /// История и возврат идут от имени сотрудника. Пара WebDAV их не открывает.
  Future<(int, Uint8List)> _employeeJson(CloudEntry entry, String path,
      Map<String, String> fields, {Set<int> refusals = const {}}) async {
    final session = _officeSession;
    if (session == null) {
      throw const CloudException(CloudErrorKind.forbidden,
        'Для истории версий нужен вход сотрудника. Одного доступа WebDAV недостаточно.');
    }
    final id = _version(entry).substring(1, 33);
    final home = Uri(scheme: 'https', host: _profile.host, port: _profile.port);
    var status = 0;
    final bytes = await _send('POST', home.replace(path: path), expected: 200,
      refusals: refusals, employee: session,
      headers: {'Content-Type': 'application/x-www-form-urlencoded', 'Origin': home.origin},
      body: utf8.encode(Uri(queryParameters: {'_csrf_token': session.csrf, 'id': id, ...fields}).query),
      limit: 262144, check: (response) {
        if (response.headers.contentType?.mimeType != 'application/json') throw _protocolError;
        status = response.statusCode;
      });
    return (status, bytes);
  }

  @override
  Future<FileHistory> history(CloudEntry entry, {int? before}) async {
    final (_, bytes) = await _employeeJson(entry, '/drive/versions',
      {if (before != null) 'before': '$before'});
    return parseHistory(bytes, _version(entry).substring(1, 33));
  }

  @override
  Future<RollbackResult> rollback(CloudEntry entry,
      {required int source, required int expected, bool confirmed = false}) async {
    try {
      final (status, bytes) = await _employeeJson(entry, '/drive/rollback', {
        'source': '$source', 'expected': '$expected', if (confirmed) 'confirmed': '1',
      }, refusals: const {409});
      return parseRollback(status, bytes);
    } on CloudException catch (error) {
      if (error.kind != CloudErrorKind.network && error.kind != CloudErrorKind.timeout) rethrow;
      throw CloudException(error.kind,
        'Связь прервалась, результат возврата неизвестен. Откройте историю версий и проверьте.');
    }
  }

  /// [limit] равен null, если тело ответа не нужно.
  Future<Uint8List> _send(
    String method,
    Uri uri, {
    required int expected,
    Set<int> refusals = const {},
    OfficeSession? employee,
    void Function(HttpClientResponse)? check,
    Map<String, String> headers = const {},
    Uint8List? body,
    int? limit,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final authorization = _authorization;
    if (authorization == null) throw _networkError;
    HttpClientRequest? request;
    HttpClientResponse? unread;
    StreamIterator<List<int>>? reader;
    var expired = false;

    Future<Uint8List> run() async {
      final req = request = await _http.openUrl(method, uri);
      req.done.ignore();
      if (expired) {
        req.abort();
        throw _timeoutError;
      }
      req.followRedirects = false;
      headers.forEach(req.headers.set);
      if(employee==null){
        req.headers.set(HttpHeaders.authorizationHeader,authorization);
      } else {
        if(method!='POST' || !_employeePaths.contains(uri.path)) throw _protocolError;
        req.headers.set(HttpHeaders.cookieHeader,employee.cookie);
      }
      req.headers.set(HttpHeaders.acceptEncodingHeader,'identity');
      if (body != null) {
        req.contentLength = body.length;
        req.add(body);
      }
      final response = unread = await req.close();
      if (response.statusCode != expected && !refusals.contains(response.statusCode)) {
        if (employee != null && response.statusCode == 401) {
          throw const CloudException(CloudErrorKind.forbidden,
            'Сеанс сотрудника истёк. Войдите заново для работы с ONLYOFFICE.');
        }
        if ((employee != null && response.statusCode == 409) ||
            (method == 'HEAD' && response.statusCode == 412)) {
          throw const CloudException(CloudErrorKind.exists, 'Версия документа изменилась. Обновите папку.');
        }
        throw errorForStatus(response.statusCode);
      }
      check?.call(response);
      if (limit == null) return Uint8List(0);
      if (response.contentLength > limit) throw _tooLarge;
      final encoding = response.headers.value(
        HttpHeaders.contentEncodingHeader,
      );
      if (encoding != null && encoding.toLowerCase() != 'identity') {
        throw _protocolError;
      }
      unread = null;
      final chunks = reader = StreamIterator<List<int>>(response);
      final buffer = BytesBuilder(copy: false);
      while (await chunks.moveNext().timeout(_stall)) {
        if (buffer.length + chunks.current.length > limit) throw _tooLarge;
        buffer.add(chunks.current);
      }
      return buffer.takeBytes();
    }

    try {
      return await run().timeout(
        timeout,
        onTimeout: () {
          expired = true;
          request?.abort();
          throw _timeoutError;
        },
      );
    } on CloudException {
      rethrow;
    } on TlsException catch (error) {
      if (error.toString().toUpperCase().contains('CONNECTION TERMINATED')) {
        throw const CloudException(CloudErrorKind.network,
          'Соединение прервалось до завершения TLS. Проверьте доступ приложения к локальной сети.');
      }
      throw _certificateError;
    } on TimeoutException {
      throw _timeoutError;
    } on SocketException {
      throw _networkError;
    } on HttpException {
      throw _networkError;
    } catch (_) {
      throw _protocolError;
    } finally {
      // Отмена подписки закрывает соединение с недочитанным ответом.
      unread?.listen((_) {}, onError: (Object _) {}).cancel().ignore();
      reader?.cancel().ignore();
    }
  }

  @override
  void close() {
    _officeSession=null;
    _authorization = null;
    _http.close(force: true);
  }
}
