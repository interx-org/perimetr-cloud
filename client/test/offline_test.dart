import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:perimetr_qa/core.dart';
import 'package:perimetr_qa/history.dart';
import 'package:perimetr_qa/offline.dart';

import 'support.dart';

final _scopeA = 'a' * 64;
final _scopeB = 'b' * 64;
const _limits = OfflineLimits(settle: Duration.zero);

/// Сервер в памяти: точные ETag и условные операции, как у OfflineRemote.
class _Remote implements OfflineRemote {
  _Remote(this.offlineScope);

  @override
  final String offlineScope;
  final files = <String, (int, Uint8List)>{};
  final sizes = <String, int>{};
  int fetches = 0;
  int puts = 0;
  CloudException? failure;
  void Function()? beforePut;
  bool loseReply = false;

  @override
  Future<FileHistory> history(CloudEntry entry, {int? before}) => throw UnimplementedError();

  @override
  Future<RollbackResult> rollback(CloudEntry entry,
      {required int source, required int expected, bool confirmed = false}) => throw UnimplementedError();

  void write(String path, String text) => files[path] = (
    (files[path]?.$1 ?? 0) + 1,
    utf8.encode(text),
  );

  String text(String path) => utf8.decode(files[path]!.$2);

  String _tag(String path) => '"${path.hashCode}-${files[path]!.$1}"';

  void _match(CloudEntry entry) {
    if (failure case final error?) throw error;
    final path = entry.segments.join('/');
    if (!files.containsKey(path)) throw errorForStatus(404);
    if (_tag(path) != entry.etag) throw errorForStatus(412);
  }

  @override
  Future<CloudListing> list(List<String> folder) async {
    if (failure case final error?) throw error;
    final prefix = folder.isEmpty ? '' : '${folder.join('/')}/';
    final entries = <CloudEntry>[];
    final folders = <String>{};
    for (final path in files.keys.where((p) => p.startsWith(prefix))) {
      final rest = path.substring(prefix.length).split('/');
      if (rest.length > 1) {
        folders.add(rest.first);
      } else {
        entries.add(
          CloudEntry(
            segments: [...folder, rest.single],
            isFolder: false,
            size: sizes[path] ?? files[path]!.$2.length,
            etag: _tag(path),
          ),
        );
      }
    }
    if (folder.isNotEmpty && entries.isEmpty && folders.isEmpty) {
      throw errorForStatus(404);
    }
    for (final name in folders) {
      entries.add(CloudEntry(segments: [...folder, name], isFolder: true));
    }
    return CloudListing(entries, 0);
  }

  @override
  Future<Uint8List> fetchVersion(CloudEntry entry) async {
    fetches++;
    _match(entry);
    return files[entry.segments.join('/')]!.$2;
  }

  @override
  Future<void> putVersion(CloudEntry entry, Uint8List bytes) async {
    beforePut?.call();
    _match(entry);
    puts++;
    final path = entry.segments.join('/');
    files[path] = (files[path]!.$1 + 1, Uint8List.fromList(bytes));
    if (loseReply) throw const CloudException(CloudErrorKind.network, 'lost');
  }

  @override
  Future<Uint8List> download(List<String> path, {int limit = maxFileBytes}) =>
      throw UnimplementedError();

  @override
  Future<void> upload(List<String> folder, String name, Uint8List data) =>
      throw UnimplementedError();

  @override
  Future<Map<String, String>> office(CloudEntry entry) =>
      throw UnimplementedError();

  @override
  void close() {}
}

void main() {
  late Directory temp;
  late Directory support;
  late _Remote remote;
  late OfflineSync sync;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('perimetr-offline-test-');
    support = Directory('${temp.path}${Platform.pathSeparator}support');
    remote = _Remote(_scopeA);
    sync = OfflineSync(remote, support: support, limits: _limits);
  });

  tearDown(() => temp.delete(recursive: true));

  File local(String path) => File(sync.localPath(path.split('/')));

  group('имена и расположение', () {
    test('опасные для macOS и Windows имена отклоняются', () {
      for (final name in [
        'Отчёт за март.docx', 'a b.txt', '.config', 'connect.txt', //
        'com10.txt', 'версия~1 черновик.txt',
      ]) {
        expect(isPortableName(name), isTrue, reason: name);
      }
      for (final name in [
        '', '.', '..', 'a/b', r'a\b', 'a:b', 'CON', 'nul.txt', 'com1.log', //
        'LPT¹', 'aux .txt', 'a.', 'a ', 'a?', 'a*', 'a|b', 'a<b', 'a"b',
        'a\nb', 'PROGRA~1', 'REPORT~1.TXT', 'desktop.ini', '.DS_Store',
        'ярлык.lnk', 'site.url', 'cod\u202egpj.exe',
      ]) {
        expect(isPortableName(name), isFalse, reason: name);
      }
    });

    test('каталог берётся из HOME или LOCALAPPDATA', () {
      expect(
        offlineSupportPath('macos', {'HOME': '/Users/u'}),
        '/Users/u/Library/Application Support',
      );
      expect(
        offlineSupportPath('windows', {'LOCALAPPDATA': r'C:\Users\u\L'}),
        r'C:\Users\u\L',
      );
      for (final (os, env) in [
        ('macos', <String, String>{}),
        ('macos', {'HOME': 'relative'}),
        ('windows', {'LOCALAPPDATA': r'\\server\share'}),
        ('linux', {'HOME': '/home/u'}),
      ]) {
        expect(
          () => offlineSupportPath(os, env),
          throwsA(isA<OfflineException>()),
        );
      }
    });

    test('каталоги разных учётных данных не пересекаются', () async {
      final other = OfflineSync(
        _Remote(_scopeB),
        support: support,
        limits: _limits,
      );
      expect(other.localPath(const []), isNot(sync.localPath(const [])));
      await sync.select(const []);
      expect(await other.folders(), isEmpty);

      // Совпал сокращённый каталог, но не полный ключ.
      final twin = OfflineSync(
        _Remote('a' * 63 + 'b'),
        support: support,
        limits: _limits,
      );
      expect(twin.localPath(const []), sync.localPath(const []));
      await expectLater(twin.folders(), throwsA(isA<OfflineException>()));
    });

    test('неверный ключ учётных данных отклоняется', () {
      for (final scope in ['', 'A' * 64, '../${'a' * 61}', 'a' * 65]) {
        expect(
          () => OfflineSync(_Remote(scope), support: support),
          throwsA(isA<OfflineException>()),
        );
      }
    });

    test('каталог учётных данных закрыт для других пользователей', () async {
      await sync.select(const []);
      final mode = (await local('x').parent.parent.stat()).mode;
      expect(mode & 0x3f, 0);
    }, skip: Platform.isWindows);
  });

  group('синхронизация', () {
    test('скачиваются только выбранные папки, рекурсивно', () async {
      remote
        ..write('Документы/Отчёт.txt', 'один')
        ..write('Документы/Архив/2025.txt', 'два')
        ..write('Общие/план.txt', 'три')
        ..write('личное.txt', 'не выбрано');
      await sync.select(['Документы']);
      await sync.select(['Общие']);
      final report = await sync.sync();
      expect(report.downloaded, 3);
      expect(report.issues, isEmpty);
      expect(await local('Документы/Отчёт.txt').readAsString(), 'один');
      expect(await local('Документы/Архив/2025.txt').readAsString(), 'два');
      expect(await local('Общие/план.txt').readAsString(), 'три');
      expect(await local('личное.txt').exists(), isFalse);

      final fetches = remote.fetches;
      final second = await sync.sync();
      expect(second.current, 3);
      expect(remote.fetches, fetches, reason: 'неизменённое не скачивается');
    });

    test('корень поглощает вложенный выбор', () async {
      await sync.select(['A', 'B']);
      expect(await sync.select(const []), [isEmpty]);
      expect(await sync.select(['A']), [isEmpty]);
      expect(await sync.unselect(const []), isEmpty);
    });

    test('same size and timestamp still uploads new bytes', () async {
      remote.write('a.txt', 'v1');
      await sync.select(const []);
      await sync.sync();
      final file=local('a.txt');
      final old=DateTime(2020);
      await file.setLastModified(old);
      await sync.sync();
      await file.writeAsString('xx');
      await file.setLastModified(old);
      expect((await sync.sync()).uploaded, 1);
      expect(remote.text('a.txt'), 'xx');
    });

    test('previous inode is retained when replacing a local copy', () async {
      remote.write('a.txt','v1');
      await sync.select(const []);
      await sync.sync();
      remote.write('a.txt','v2');
      expect((await sync.sync()).downloaded, 1);
      final saved=await support.list(recursive:true).where((f)=>f is File && f.parent.path.endsWith('${Platform.pathSeparator}recovery')).toList();
      expect(saved,hasLength(1));
      expect(await File(saved.single.path).readAsString(),'v1');
    });

    test('rotation preserves diverged backups and allows later downloads', () async {
      remote.write('a.txt','v0');
      await sync.select(const []);
      await sync.sync();
      remote.write('a.txt','v1');
      await sync.sync();
      final saved=(await support.list(recursive:true).where((f)=>f is File && f.parent.path.endsWith('${Platform.pathSeparator}recovery')).toList()).single;
      await File(saved.path).writeAsString('late edit');
      final report=await sync.sync();
      expect(report.issues.any((i)=>i.conflict && i.path.last=='a.txt'),isTrue);
      for (var n=2;n<132;n++) {
        remote.write('a.txt','v$n');
        expect((await sync.sync()).downloaded,1);
      }
      expect(await File(saved.path).readAsString(),'late edit');
      expect((await sync.sync()).issues.any((i)=>i.conflict),isTrue);
    },timeout:const Timeout(Duration(minutes:2)));

    test('late save on an open descriptor survives later updates', () async {
      remote.write('a.txt','v0');
      await sync.select(const []);
      await sync.sync();
      final held=await local('a.txt').open(mode:FileMode.append);
      try {
        for (var n=1;n<12;n++) {
          remote.write('a.txt','v$n');
          expect((await sync.sync()).downloaded,1);
        }
        await held.writeString('late edit');
      } finally { await held.close(); }
      expect((await sync.sync()).issues.any((i)=>i.conflict && i.path.last=='a.txt'),isTrue);
    },skip:!Platform.isMacOS);

    test('interrupted confirmation keeps baseline for a followup edit', () async {
      remote.write('a.txt','v0');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('edit1');
      remote.beforePut=sync.interrupt;
      await expectLater(sync.sync(),throwsA(isA<OfflineInterrupted>()));
      remote.beforePut=null;
      expect(remote.text('a.txt'),'edit1');
      await local('a.txt').writeAsString('edit2');
      expect((await sync.sync()).uploaded,1);
      expect(remote.text('a.txt'),'edit2');
    });

    test('rejected matching PUT cannot turn a revert into an overwrite', () async {
      remote.write('a.txt','A');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('B');
      remote.beforePut=()=>remote.write('a.txt','B');
      expect((await sync.sync()).issues.single.conflict,isTrue);
      remote.beforePut=null;
      await local('a.txt').writeAsString('A');
      expect((await sync.sync()).uploaded,0);
      expect(remote.text('a.txt'),'B');
    });
    test('copying the current server version resolves a rejected PUT', () async {
      remote.write('a.txt','A');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('B');
      remote.beforePut=()=>remote.write('a.txt','C');
      expect((await sync.sync()).issues.single.conflict,isTrue);
      remote.beforePut=null;
      await local('a.txt').writeAsString('C');
      expect((await sync.sync()).issues,isEmpty);
    });

    test('unresolved PUT survives a 412 on a later retry', () async {
      remote.write('a.txt','A');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('B');
      remote.beforePut=()=>throw const CloudException(CloudErrorKind.network,'lost');
      await expectLater(sync.sync(),throwsA(isA<CloudException>()));
      remote.beforePut=()=>remote.write('a.txt','B');
      expect((await sync.sync()).issues.single.conflict,isTrue);
      remote.beforePut=null;
      await local('a.txt').writeAsString('A');
      expect((await sync.sync()).issues.single.conflict,isTrue);
      expect(await local('a.txt').readAsString(),'A');
      expect(remote.text('a.txt'),'B');
    });

    test('lost reply then revert preserves local and server state', () async {
      remote.write('a.txt','A');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('B');
      remote.loseReply=true;
      await expectLater(sync.sync(),throwsA(isA<CloudException>()));
      remote.loseReply=false;
      await local('a.txt').writeAsString('A');
      expect((await sync.sync()).issues.single.conflict,isTrue);
      expect(await local('a.txt').readAsString(),'A');
      expect(remote.text('a.txt'),'B');
      await local('a.txt').writeAsString('B');
      expect((await sync.sync()).issues,isEmpty);
    });
    test('rejected followup never revives a confirmed receipt', () async {
      remote.write('a.txt','A');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('B');
      remote.beforePut=sync.interrupt;
      await expectLater(sync.sync(),throwsA(isA<OfflineInterrupted>()));
      await local('a.txt').writeAsString('C');
      remote.beforePut=()=>remote.write('a.txt','D');
      expect((await sync.sync()).issues.single.conflict,isTrue);
      final journal = File((await support.list(recursive:true).firstWhere((f)=>f.path.endsWith('state.json'))).path);
      expect(jsonDecode(await journal.readAsString())['pending'],isEmpty);
    });

    test('legacy pending records are never successful receipts', () async {
      remote.write('a.txt','A');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('B');
      remote.beforePut=sync.interrupt;
      await expectLater(sync.sync(),throwsA(isA<OfflineInterrupted>()));
      remote.beforePut=null;
      final journal = File((await support.list(recursive:true).firstWhere((f)=>f.path.endsWith('state.json'))).path);
      final data=jsonDecode(await journal.readAsString()) as Map;
      data['version']=1;
      await journal.writeAsString(jsonEncode(data));
      await local('a.txt').writeAsString('A');
      expect((await sync.sync()).uploaded,0);
      expect(remote.text('a.txt'),'B');
    });

    test('новая версия сервера заменяет нетронутую копию', () async {
      remote.write('a.txt', 'v1');
      await sync.select(const []);
      await sync.sync();
      remote.write('a.txt', 'v2');
      expect((await sync.sync()).downloaded, 1);
      expect(await local('a.txt').readAsString(), 'v2');
      expect(remote.puts, 0);
    });

    test('локальная правка отправляется один раз при той же версии', () async {
      remote.write('a.txt', 'v1');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('правка');
      final report = await sync.sync();
      expect(report.uploaded, 1);
      expect(report.issues, isEmpty);
      expect(remote.text('a.txt'), 'правка');
      await sync.sync();
      expect(remote.puts, 1);
      // Подтверждённая версия стала новой базой: обновления снова приходят.
      remote.write('a.txt', 'v3');
      await sync.sync();
      expect(await local('a.txt').readAsString(), 'v3');
    });

    test('двусторонняя правка сохраняет обе версии', () async {
      remote.write('a.txt', 'v1');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('локально');
      remote.write('a.txt', 'на сервере');
      final report = await sync.sync();
      expect(report.issues.single.conflict, isTrue);
      expect(await local('a.txt').readAsString(), 'локально');
      expect(remote.text('a.txt'), 'на сервере');
      expect(remote.puts, 0);
    });

    test('правка на сервере в момент отправки не затирается', () async {
      remote.write('a.txt', 'v1');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('локально');
      remote.beforePut = () => remote.write('a.txt', 'чужая');
      final report = await sync.sync();
      expect(report.uploaded, 0);
      expect(report.issues.single.conflict, isTrue);
      expect(remote.text('a.txt'), 'чужая');
      expect(await local('a.txt').readAsString(), 'локально');
    });

    test('удаления не распространяются ни в одну сторону', () async {
      remote
        ..write('a.txt', 'a')
        ..write('b.txt', 'b');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').delete();
      remote.files.remove('b.txt');
      final report = await sync.sync();
      expect(remote.text('a.txt'), 'a');
      expect(await local('a.txt').readAsString(), 'a');
      expect(await local('b.txt').readAsString(), 'b');
      expect(report.issues.single.path, ['b.txt']);
    });

    test('опустевший файл не затирает версию на сервере', () async {
      remote.write('a.txt', 'v1');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('');
      expect((await sync.sync()).issues, hasLength(1));
      expect(remote.text('a.txt'), 'v1');
    });

    test('посторонний локальный файл не затирается и не уходит', () async {
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('моё');
      await local('new.txt').writeAsString('новое');
      remote.write('a.txt', 'серверное');
      final report = await sync.sync();
      expect(report.issues, hasLength(2));
      expect(await local('a.txt').readAsString(), 'моё');
      expect(remote.text('a.txt'), 'серверное');
      expect(remote.files.keys, ['a.txt']);
    });

    test('после обрыва связи синхронизация продолжается', () async {
      remote.write('a.txt', 'v1');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('без сети');
      remote.failure = const CloudException(CloudErrorKind.network, 'нет');
      await expectLater(sync.sync(), throwsA(isA<CloudException>()));
      expect(await local('a.txt').readAsString(), 'без сети');
      remote.failure = null;
      expect((await sync.sync()).uploaded, 1);
      expect(remote.text('a.txt'), 'без сети');
    });

    test('повреждённый журнал не приводит к потере файлов', () async {
      remote.write('a.txt', 'v1');
      await sync.select(const []);
      await sync.sync();
      await local('a.txt').writeAsString('правка');
      final home = local('a.txt').parent.parent;
      await File(
        '${home.path}${Platform.pathSeparator}state.json',
      ).writeAsString('{');
      await expectLater(sync.folders(), throwsA(isA<OfflineException>()));
      expect(await sync.folders(), isEmpty);
      await sync.select(const []);
      expect((await sync.sync()).issues.single.conflict, isTrue);
      expect(await local('a.txt').readAsString(), 'правка');
      expect(remote.text('a.txt'), 'v1');
    });
  });

  group('пределы', () {
    test('неподдерживаемое пропускается с отчётом', () async {
      remote
        ..write('ok.txt', 'ok')
        ..write('CON', 'x')
        ..write('Same.txt', '1')
        ..write('same.TXT', '2')
        ..write('big.bin', 'x')
        ..write('a:b/c.txt', 'x');
      remote.sizes['big.bin'] = maxFileBytes + 1;
      await sync.select(const []);
      final report = await sync.sync();
      expect(report.downloaded, 1);
      expect(report.issues, hasLength(5));
      expect(remote.fetches, 1);
    });

    test('файл больше прежних 8 МБ скачивается, правка уходит на сервер', () async {
      remote.files['big.bin'] = (1, Uint8List(9 * 1024 * 1024)..[5] = 7);
      await sync.select(const []);
      expect((await sync.sync()).downloaded, 1);
      final edited = Uint8List(10 * 1024 * 1024)..[6] = 8;
      await local('big.bin').writeAsBytes(edited, flush: true);
      final report = await sync.sync();
      expect(report.uploaded, 1);
      expect(report.issues, isEmpty);
      expect(remote.files['big.bin']!.$2, edited);
    });

    test('число файлов, объём и вложенность ограничены', () async {
      remote
        ..write('a.txt', '12345')
        ..write('b.txt', '12345')
        ..write('c.txt', '12345')
        ..write('1/2/3/d.txt', 'x');
      for (final limits in const [
        OfflineLimits(settle: Duration.zero, files: 2, depth: 2),
        OfflineLimits(settle: Duration.zero, bytes: 11, depth: 2),
      ]) {
        final scope = limits.files == 2 ? _scopeA : _scopeB;
        final fresh = _Remote(scope)..files.addAll(remote.files);
        final bounded = OfflineSync(fresh, support: support, limits: limits);
        await bounded.select(const []);
        final report = await bounded.sync();
        expect(report.downloaded, 2);
        expect(report.issues, hasLength(2));
      }
    });

    test('ссылки не читаются и не перезаписываются', () async {
      final outside = Directory('${temp.path}/outside');
      await outside.create();
      final target = File('${outside.path}/a.txt');
      await target.writeAsString('снаружи');
      remote
        ..write('dir/a.txt', 'сервер')
        ..write('file.txt', 'сервер');
      await sync.select(const []);
      await Link(local('dir').path).create(outside.path);
      await Link(local('file.txt').path).create(target.path);
      final report = await sync.sync();
      expect(report.issues, hasLength(2));
      expect(remote.fetches, 0);
      expect(remote.puts, 0);
      expect(await target.readAsString(), 'снаружи');
    }, skip: Platform.isWindows);
  });

  group('менеджер и кнопка', () {
    OfflineManager manage(CloudClient client, {VoidCallback? onRevoked}) =>
        OfflineManager(
          client,
          support: support,
          limits: _limits,
          onRevoked: onRevoked,
        );

    test('до согласия диск не трогается, выбор сохраняется', () async {
      remote.write('Папка/a.txt', 'v1');
      final manager = manage(remote);
      await manager.ready;
      expect(await support.exists(), isFalse);
      await manager.enable(['Папка']);
      await manager.syncNow();
      expect(manager.error, isNull);
      expect(await local('Папка/a.txt').readAsString(), 'v1');
      manager.dispose();

      final next = manage(remote);
      await next.ready;
      expect(next.isEnabled(['Папка', 'вложенная']), isTrue);
      expect(next.isEnabled(const []), isFalse);
      await next.disable(['Папка']);
      expect(next.folders, isEmpty);
      expect(await local('Папка/a.txt').exists(), isTrue);
      next.dispose();
    });

    test('отзыв доступа останавливает опрос', () async {
      remote.failure = errorForStatus(401);
      var revoked = 0;
      final manager = manage(remote, onRevoked: () => revoked++);
      await manager.ready;
      await manager.enable(const []);
      await manager.syncNow();
      await manager.syncNow();
      expect(revoked, 1);
      expect(manager.error, isNotNull);
      manager.dispose();
    });

    test('показ папки передаёт путь строкой', () async {
      const channel = MethodChannel('perimetr/offline');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      remote.write('Папка/a.txt', 'v1');
      final manager = manage(remote);
      await manager.enable(['Папка']);
      await manager.syncNow();
      await manager.reveal(['Папка']);
      expect(calls.single.method, 'reveal');
      expect(calls.single.arguments, sync.localPath(['Папка']));
      manager.dispose();
    });

    testWidgets('включение требует явного согласия', (tester) async {
      final manager = (await tester.runAsync(() async {
        final created = manage(remote);
        await created.ready;
        return created;
      }))!;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: OfflineButton(manager: manager, folder: const ['Папка']),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('offline')));
      await tester.pumpAndSettle();
      final path = tester.widget<SelectableText>(
        find.byKey(const ValueKey('offline-path')),
      );
      expect(path.data, sync.localPath(['Папка']));
      FilledButton enable() => tester.widget<FilledButton>(
        find.byKey(const ValueKey('offline-enable')),
      );
      expect(enable().onPressed, isNull);
      final consent = find.byKey(const ValueKey('offline-consent'));
      await tester.ensureVisible(consent);
      await tester.tap(consent);
      await tester.pumpAndSettle();
      expect(enable().onPressed, isNotNull);
      await tester.tap(find.text('Закрыть'));
      await tester.pumpAndSettle();
      expect(manager.folders, isEmpty);
      expect(support.existsSync(), isFalse);
      await tester.pumpWidget(const SizedBox());
      manager.dispose();
    });

    testWidgets('select one folder in Flutter and synchronize through the button', (tester) async {
      remote.write('Offline/note.txt','initial');
      remote.write('Proba-32.docx','outside');
      final manager=(await tester.runAsync(() async {
        final instance=manage(remote);
        await instance.ready;
        return instance;
      }))!;
      addTearDown(manager.dispose);
      tester.view.physicalSize=const Size(1200,1000);
      tester.view.devicePixelRatio=1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home:Scaffold(body:OfflineButton(manager:manager,folder:const ['Offline']))));
      Finder key(String k)=>find.byKey(ValueKey('offline$k'));
      await tester.tap(key(''));
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(key('-enable')).onPressed,isNull);
      await tester.tap(key('-consent'));
      await tester.pumpAndSettle();
      final enable=tester.widget<FilledButton>(key('-enable')).onPressed!;
      await tester.runAsync(() async {
        final done=Completer<void>();
        manager.addListener(() { if (!done.isCompleted && manager.lastSync!=null && !manager.isBusy) done.complete(); });
        enable();
        await done.future.timeout(const Duration(seconds:5));
        expect(await local('Offline/note.txt').readAsString(),'initial');
        expect(await local('Proba-32.docx').exists(),isFalse);
      });
      await tester.pumpAndSettle();
      expect(manager.folders.single,['Offline']);
      expect(find.textContaining('скачано 1'),findsOneWidget);
      expect(key('-disable'),findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('клиент без OfflineRemote отключает кнопку', (tester) async {
      final manager = manage(FakeClient({}));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: OfflineButton(manager: manager, folder: const []),
          ),
        ),
      );
      final button = tester.widget<IconButton>(
        find.byKey(const ValueKey('offline')),
      );
      expect(button.onPressed, isNull);
      await tester.pumpWidget(const SizedBox());
      manager.dispose();
    });
  });
}
