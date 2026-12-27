import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:perimetr_qa/core.dart';

import 'support.dart';

String multistatus(String responses) =>
    '<?xml version="1.0" encoding="utf-8"?>'
    '<D:multistatus xmlns:D="DAV:">$responses</D:multistatus>';

String item(String href, {bool folder = false, String extra = ''}) =>
    '<D:response><D:href>$href</D:href><D:propstat><D:prop>'
    '<D:resourcetype>${folder ? '<D:collection/>' : ''}</D:resourcetype>'
    '$extra</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>'
    '</D:response>';

CloudListing parse(String xml, [List<String> folder = const []]) =>
    parseMultistatus(utf8.encode(xml), folder);

Matcher cloudError(CloudErrorKind kind) =>
    throwsA(isA<CloudException>().having((e) => e.kind, 'kind', kind));

// Функции верхнего уровня: они выполняются в отдельном изоляте.
String? _pairLine() => '$deviceId:$secret';
String? _noLine() => null;
String? _failingLine() => throw StateError(secret);
String? _slowLine() {
  sleep(const Duration(seconds: 2));
  return '$deviceId:$secret';
}

void main() {
  group('Профиль', () {
    test('принимает частные адреса и точный loopback', () {
      for (final ip in [
        '10.0.0.5',
        '172.16.0.1',
        '172.31.255.1',
        '192.168.1.2',
        '127.0.0.1',
      ]) {
        expect(CloudProfile.parse(profileJson(ip: ip)).ip, ip);
      }
      expect(
        CloudProfile.parse(profileJson(ip: '10.0.0.5', host: '10.0.0.5')).host,
        '10.0.0.5',
      );
    });

    test('отклоняет прочие адреса', () {
      for (final ip in [
        '8.8.8.8',
        '127.0.0.2',
        '172.32.0.1',
        '172.15.0.1',
        '192.169.0.1',
        '010.0.0.1',
        '10.0.0.256',
        '10.0.0',
        'localhost',
        '::1',
        '10.0.0.1 ',
      ]) {
        expect(
          () => CloudProfile.parse(profileJson(ip: ip)),
          throwsA(isA<ProfileException>()),
          reason: ip,
        );
      }
    });

    test('проверяет порт, имя узла, сертификат и организацию', () {
      final bad = <String>[
        '',
        'не json',
        '[]',
        '{}',
        profileJson(port: 443),
        profileJson(port: 65536),
        profileJson(port: '8443'),
        profileJson(host: '10.0.0.9'),
        profileJson(host: 'https://p.example.test'),
        profileJson(host: 'a.test/evil'),
        profileJson(host: 'user@a.test'),
        profileJson(host: '-a.test'),
        profileJson(ca: 'нет'),
        profileJson(ca: '$fakePem$fakePem'),
        profileJson(ca: '-----BEGIN PRIVATE KEY-----\nAAAA'),
        profileJson(org: ' '),
        profileJson(org: 'a\nb'),
      ];
      for (final text in bad) {
        expect(
          () => CloudProfile.parse(text),
          throwsA(isA<ProfileException>()),
        );
      }
    });

    test('непригодный сертификат даёт безопасную ошибку', () {
      final profile = CloudProfile.parse(profileJson());
      expect(
        () => DavClient(profile, credentials()),
        throwsA(isA<ProfileException>()),
      );
    });
  });

  group('Учётные данные', () {
    test('проверяет формат и не раскрывает значение', () {
      final value = DeviceCredentials.fromPair('$deviceId:$secret');
      expect(value.id, deviceId);
      expect(value.toString(), isNot(contains(secret)));
      expect(value.toString(), isNot(contains(deviceId)));
      for (final pair in [
        '',
        deviceId,
        '${deviceId.toUpperCase()}:$secret',
        '$deviceId:short',
        '$deviceId:$secret\n',
        '$deviceId:$secret:x',
      ]) {
        expect(
          () => DeviceCredentials.fromPair(pair),
          throwsA(isA<ProfileException>()),
        );
      }
    });
  });

  group('Пара доступа из канала', () {
    Matcher safeFailure() => throwsA(
      isA<ProfileException>().having(
        (e) => e.message,
        'message',
        isNot(contains(secret)),
      ),
    );

    test('читает строку только из канала', () async {
      expect(
        await readPairFromPipe(
          inputType: () => StdioType.pipe,
          readLine: _pairLine,
        ),
        '$deviceId:$secret',
      );
      for (final type in [
        StdioType.terminal,
        StdioType.file,
        StdioType.other,
      ]) {
        await expectLater(
          readPairFromPipe(inputType: () => type, readLine: _pairLine),
          safeFailure(),
        );
      }
    });

    test('закрытый, сбойный и молчащий канал дают безопасную ошибку', () async {
      for (final readLine in [_noLine, _failingLine, _slowLine]) {
        await expectLater(
          readPairFromPipe(
            inputType: () => StdioType.pipe,
            readLine: readLine,
            timeout: const Duration(milliseconds: 500),
          ),
          safeFailure(),
        );
      }
    });
  });

  group('Разбор каталога', () {
    test('читает свойства, исключает саму папку, папки идут первыми', () {
      final listing = parse(
        multistatus(
          item('/dav/', folder: true) +
              item(
                '/dav/%D0%9E%D1%82%D1%87%D1%91%D1%82%20100%25.txt',
                extra:
                    '<D:displayname>Отчёт 100%.txt</D:displayname>'
                    '<D:getcontentlength>42</D:getcontentlength>'
                    '<D:getlastmodified>Sun, 06 Nov 1994 08:49:37 GMT'
                    '</D:getlastmodified><D:getetag>"v1"</D:getetag>',
              ) +
              item('/dav/%D0%AF/', folder: true),
        ),
      );
      expect(listing.skipped, 0);
      expect(listing.entries.map((e) => e.name), ['Я', 'Отчёт 100%.txt']);
      final file = listing.entries.last;
      expect(file.isFolder, isFalse);
      expect(file.size, 42);
      expect(file.etag, '"v1"');
      expect(file.modified, DateTime.utc(1994, 11, 6, 8, 49, 37));
    });

    test('принимает только прямых потомков запрошенной папки', () {
      final listing = parse(
        multistatus(
          item('/dav/a%20b/', folder: true) +
              item('/dav/a%20b/ok.txt') +
              item('/dav/a%20b/ok.txt') +
              item('/dav/a%20b/deep/file') +
              item('/dav/other') +
              item('/dav/a%20b/..') +
              item('/dav/a%20b/%2e%2e') +
              item('/dav/a%20b/x%2Fy') +
              item('/dav/a%20b/%ZZ') +
              item('/dav/a%20b/q?x=1') +
              item('//evil.test/dav/a') +
              item('https://evil.test/dav/a%20b/z'),
        ),
        ['a b'],
      );
      expect(listing.entries.single.segments, ['a b', 'ok.txt']);
      expect(listing.skipped, 9);
    });

    test('не использует свойства со статусом ошибки', () {
      final listing = parse(
        multistatus(
          '<D:response><D:href>/dav/x</D:href>'
          '<D:propstat><D:prop><D:getcontentlength>9</D:getcontentlength>'
          '</D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat>'
          '</D:response>',
        ),
      );
      expect(listing.entries.single.size, isNull);
    });

    test('отклоняет DTD, чужое пространство имён и битый XML', () {
      for (final xml in [
        '<!DOCTYPE x [<!ENTITY a "b">]><D:multistatus xmlns:D="DAV:"/>',
        '<multistatus/>',
        '<html></html>',
        '<D:multistatus',
        '',
      ]) {
        expect(() => parse(xml), cloudError(CloudErrorKind.protocol));
      }
    });
  });

  test('коды HTTP преобразуются в понятные ошибки', () {
    expect(errorForStatus(401).kind, CloudErrorKind.unauthorized);
    expect(errorForStatus(403).kind, CloudErrorKind.forbidden);
    expect(errorForStatus(404).kind, CloudErrorKind.notFound);
    expect(errorForStatus(412).kind, CloudErrorKind.exists);
    expect(errorForStatus(302).kind, CloudErrorKind.protocol);
    expect(errorForStatus(503).kind, CloudErrorKind.server);
  });

  test('адрес кодирует специальные символы внутри сегмента', () {
    final profile = CloudProfile.parse(profileJson());
    expect(
      davUri(profile, ['a?b#c', '100% я']).toString(),
      'https://p-123.example.test:18443/dav/a%3Fb%23c/100%25%20%D1%8F',
    );
    expect(davUri(profile, [], folder: true).path, '/dav/');
    expect(
      () => davUri(profile, ['..']),
      cloudError(CloudErrorKind.invalidName),
    );
  });

  test('имя файла для загрузки проверяется', () {
    for (final name in ['', '.', '..', 'a/b', 'a\u0000', 'я' * 128]) {
      expect(isSafeName(name), isFalse);
    }
    expect(isSafeName('Договор № 5 «итог» 📄.txt'), isTrue);
  });

  group('Транспорт', () {
    test('ничего не отправляет открытым текстом', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final received = Completer<Uint8List>();
      server.listen((socket) {
        socket.listen((data) {
          if (!received.isCompleted) received.complete(data);
          socket.destroy();
        }, onError: (Object _) {});
      });
      final client = DavClient(
        CloudProfile.parse(profileJson(port: server.port)),
        credentials(),
        context: SecurityContext(withTrustedRoots: false),
      );
      addTearDown(() async {
        client.close();
        await server.close();
      });
      Object? error;
      try {
        await client.list(const []);
      } catch (e) {
        error = e;
      }
      final bytes = await received.future;
      expect(bytes.first, 0x16, reason: 'первым идёт TLS handshake');
      final text = latin1.decode(bytes);
      expect(text, isNot(contains('PROPFIND')));
      expect(text, isNot(contains('Basic')));
      expect(text, contains('p-123.example.test'), reason: 'SNI');
      expect(error, isA<CloudException>());
      expect('$error', isNot(contains(secret)));
      expect('$error', isNot(contains(deviceId)));
    });

    test('закрытый порт даёт сетевую ошибку', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      await server.close();
      final client = DavClient(
        CloudProfile.parse(profileJson(port: port)),
        credentials(),
        context: SecurityContext(withTrustedRoots: false),
      );
      addTearDown(client.close);
      await expectLater(
        client.list(const []),
        cloudError(CloudErrorKind.network),
      );
    });

    test('предел вмещает большие рабочие документы', () {
      expect(maxFileBytes, 128 * 1024 * 1024);
      expect('${errorForStatus(413)}', contains('128 МБ'));
    });

    test('время передачи растёт с размером файла', () {
      expect(transferTimeout(0), const Duration(seconds: 90));
      // 100 МиБ по слабому Wi-Fi, около 0,5 МиБ/с.
      expect(
        transferTimeout(100 * 1024 * 1024),
        greaterThan(const Duration(seconds: 200)),
      );
    });

    test('слишком большой файл не отправляется', () async {
      final client = DavClient(
        CloudProfile.parse(profileJson()),
        credentials(),
        context: SecurityContext(withTrustedRoots: false),
      );
      addTearDown(client.close);
      await expectLater(
        client.upload(const [], 'a.bin', Uint8List(maxFileBytes + 1)),
        cloudError(CloudErrorKind.tooLarge),
      );
    });
  });
}
