import 'dart:convert';
import 'dart:io' show StdioType;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:perimetr_qa/core.dart';
import 'package:perimetr_qa/files_bridge.dart';
import 'package:perimetr_qa/main.dart';

import 'support.dart';

final longName = '${'Очень длинное название документа 📄 ' * 5}.txt';

FakeClient sampleClient() => FakeClient(
  {
    '': [
      const CloudEntry(segments: ['Договоры'], isFolder: true),
      CloudEntry(
        segments: const ['заметка.txt'],
        isFolder: false,
        size: 12,
        modified: DateTime.utc(2026, 1, 2),
      ),
      CloudEntry(segments: [longName], isFolder: false, size: 5000000),
    ],
    'Договоры': [
      const CloudEntry(
        segments: ['Договоры', 'вложенный.pdf'],
        isFolder: false,
      ),
    ],
  },
  files: {'заметка.txt': utf8.encode('Привет, облако!')},
);

void main() {
  late FakeClient client;
  late FakeFiles files;
  late List<String> envReads;
  late int pairReads;

  setUp(() {
    pairReads = 0;
    client = sampleClient();
    files = FakeFiles();
    envReads = [];
  });

  Finder byKey(String key) => find.byKey(ValueKey(key));

  Future<void> start(
    WidgetTester tester, {
    bool demo = true,
    Size size = const Size(800, 600),
    String? profile,
    Future<String> Function()? readPair,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      PerimetrApp(
        files: files,
        clientFactory: (_, _) => client,
        readEnv: (name) {
          envReads.add(name);
          return demo && name == profileVariable
              ? profile ?? profileJson()
              : null;
        },
        readPair: () async {
          pairReads++;
          return readPair == null ? '$deviceId:$secret' : await readPair();
        },
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> openDemo(WidgetTester tester, {Size? size}) async {
    await start(tester, size: size ?? const Size(800, 600));
    await tap(tester, byKey('demo'));
  }

  testWidgets('first listing retries only transient failures without rereading the launch pipe', (tester) async {
    await start(tester);
    client.failure = const CloudException(CloudErrorKind.network, 'network');
    await tester.ensureVisible(byKey('demo'));
    await tester.tap(byKey('demo'));
    await tester.pump();
    client.failure = null;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(pairReads, 1);
    expect(client.lists, 2);
    expect(find.text('Договоры'), findsOneWidget);
  });
  testWidgets('no retry on untrusted certificate', (tester) async {
    await start(tester);
    client.failure = const CloudException(CloudErrorKind.certificate, 'certificate');
    await tap(tester, byKey('demo'));
    await tester.pump(const Duration(seconds: 2));
    expect(client.lists, 1);
    expect(find.text('certificate'), findsOneWidget);
  });
  testWidgets('без окружения нет демо; форма проверяет поля', (tester) async {
    await start(tester, demo: false);
    expect(find.text('Периметр Облако'), findsWidgets);
    expect(byKey('demo'), findsNothing);
    await tap(tester, byKey('connect'));
    expect(find.textContaining('32 символа'), findsWidgets);
    expect(client.lists, 0);
  });

  testWidgets('ручной вход и выход очищают секреты', (tester) async {
    await start(tester, demo: false);
    await tester.enterText(byKey('profile'), profileJson());
    await tester.enterText(byKey('device'), deviceId);
    await tester.enterText(byKey('secret'), secret);
    await tap(tester, byKey('connect'));
    expect(find.text('Договоры'), findsOneWidget);
    expect(find.text('ООО «Ромашка»'), findsWidgets);
    expect(pairReads, 0, reason: 'ручной вход не читает stdin');
    await tap(tester, byKey('logout'));
    expect(client.closed, isTrue);
    expect(byKey('connect'), findsOneWidget);
    for (final field in tester.widgetList<EditableText>(
      find.byType(EditableText),
    )) {
      expect(field.controller.text, isEmpty);
    }
  });

  testWidgets('пара читается только по нажатию и не показывается', (
    tester,
  ) async {
    await start(tester);
    expect(pairReads, 0);
    expect(find.textContaining('QA'), findsWidgets);
    await tap(tester, byKey('demo'));
    expect(pairReads, 1);
    expect(envReads.toSet(), {profileVariable});
    expect(find.text('Договоры'), findsOneWidget);
    expect(find.textContaining('QA'), findsWidgets);
    for (final value in [deviceId, secret, 'Ромашка', 'example.test']) {
      expect(find.textContaining(value), findsNothing);
    }
  });

  testWidgets('ошибочный профиль не приводит к чтению пары', (tester) async {
    await start(tester, profile: '{}');
    await tap(tester, byKey('demo'));
    expect(pairReads, 0);
    expect(client.lists, 0);
    expect(find.textContaining('Поле ip'), findsOneWidget);
  });

  testWidgets('без канала демо сообщает об ошибке, форма доступна', (
    tester,
  ) async {
    await start(
      tester,
      readPair: () => readPairFromPipe(inputType: () => StdioType.terminal),
    );
    await tap(tester, byKey('demo'));
    expect(find.textContaining('лаунчер'), findsOneWidget);
    expect(client.lists, 0);
    final button = tester.widget<FilledButton>(byKey('connect'));
    expect(button.onPressed, isNotNull);
  });

  testWidgets('навигация, поиск и обновление', (tester) async {
    await openDemo(tester);
    await tester.enterText(byKey('search'), 'ЗАМЕТ');
    await tester.pumpAndSettle();
    expect(find.text('заметка.txt'), findsOneWidget);
    expect(find.text('Договоры'), findsNothing);
    await tester.enterText(byKey('search'), 'нет такого');
    await tester.pumpAndSettle();
    expect(find.text('Ничего не найдено'), findsOneWidget);
    await tester.enterText(byKey('search'), '');
    await tester.pumpAndSettle();
    await tap(tester, find.text('Договоры'));
    expect(find.text('вложенный.pdf'), findsOneWidget);
    await tap(tester, byKey('crumb-root'));
    expect(find.text('заметка.txt'), findsOneWidget);
    final before = client.lists;
    await tap(tester, byKey('refresh'));
    expect(client.lists, before + 1);
  });

  for (final replaced in [false,true]) {
    testWidgets('stale version refresh checks identity replaced=$replaced', (tester) async {
      const channel = MethodChannel('perimetr/office');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var calls=0;
      messenger.setMockMethodCallHandler(channel,(call) async {calls++;return true;});
      addTearDown(()=>messenger.setMockMethodCallHandler(channel,null));
      const name='Latest.docx';
      client.folders['']!.add(const CloudEntry(segments:[name],isFolder:false,etag:'"$deviceId-1"'));
      await openDemo(tester);
      final id = replaced ? 'ffffffffffffffffffffffffffffffff' : deviceId;
      client.folders['']!.last=CloudEntry(segments:[name],isFolder:false,etag:'"$id-2"');
      client.staleOnce=true;
      await tap(tester,find.text(name));
      expect(calls,replaced?0:1);
      expect(client.openTags,replaced?<String>[]:['"$deviceId-2"']);
      expect(files.saved,isEmpty);
    });
  }
  testWidgets('stale then busy gets independent fresh grants', (tester) async {
    const channel = MethodChannel('perimetr/office');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls=0;
    const name='Latest.docx';
    CloudEntry file(int version) => CloudEntry(segments:[name],isFolder:false,etag:'"$deviceId-$version"');
    client.folders['']!.add(file(1));
    messenger.setMockMethodCallHandler(channel,(call) async {
      calls++;
      if(calls==2) {
        client.folders['']!.last=file(3);
        throw PlatformException(code:'OFFICE_START_REFUSED');
      }
      return true;
    });
    addTearDown(()=>messenger.setMockMethodCallHandler(channel,null));
    await openDemo(tester);
    await tap(tester,find.text(name));
    client.folders['']!.last=file(2);
    client.staleOnce=true;
    await tap(tester,find.text(name));
    await tester.pump(const Duration(seconds:9));
    await tester.pumpAndSettle();
    expect(client.openTags,['"$deviceId-1"','"$deviceId-2"','"$deviceId-3"']);
    expect(calls,3);
  });
  for (final scenario in ['busy then stale', 'busy twice', 'stale twice']) {
    testWidgets('bounded reopen: $scenario', (tester) async {
      const channel = MethodChannel('perimetr/office');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const name = 'Reopen.docx';
      String tag(int v) => '"$deviceId-$v"';
      CloudEntry item(int v) => CloudEntry(segments: [name], isFolder: false, etag: tag(v));
      client.folders['']!.add(item(1));
      var opens = 0;
      client.beforeGrant = (attempt) {
        if ((scenario == 'busy then stale' && attempt == 3) ||
            (scenario == 'stale twice' && (attempt == 2 || attempt == 3))) {
          client.folders['']!.last = item(attempt);
          client.staleOnce = true;
        }
      };
      messenger.setMockMethodCallHandler(channel, (call) async {
        opens++;
        if (opens == 2 || (opens > 2 && scenario == 'busy twice')) {
          client.folders['']!.last = item(2);
          throw PlatformException(code: 'OFFICE_START_REFUSED');
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await openDemo(tester);
      await tap(tester, find.text(name));
      await tap(tester, find.text(name));
      await tester.pump(const Duration(seconds: 9));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 10));
      expect(client.officeAttempts, [tag(1), tag(1), tag(2),
        if (scenario == 'busy then stale') tag(3),
        if (scenario == 'busy twice') tag(2)]);
      expect(opens, switch (scenario) {'stale twice' => 1, 'busy twice' => 4, _ => 3});
      if (scenario == 'busy then stale') {
        expect(client.openTags, [tag(1), tag(1), tag(3)]);
      }
      expect(files.saved, isEmpty);
    });
  }

  testWidgets('rapid reopen uses fresh head and fresh grant, not the old version', (tester) async {
    const channel = MethodChannel('perimetr/office');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls=0;
    const name = 'Test.docx';
    CloudEntry file(int v)=>CloudEntry(segments: [name], isFolder:false,etag:'"$deviceId-$v"');
    client.folders['']!.add(file(1));
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls++;
      if(calls==2){
        client.folders['']!.last=file(2);
        throw PlatformException(code:'OFFICE_START_REFUSED');
      }
      return true;
    });
    addTearDown(()=>messenger.setMockMethodCallHandler(channel,null));
    await openDemo(tester);
    await tap(tester,find.text(name));
    await tap(tester,find.text(name));
    await tester.pump(const Duration(seconds: 9));
    await tester.pumpAndSettle();
    expect(calls,3);
    expect(client.openTags,['"$deviceId-1"','"$deviceId-1"','"$deviceId-2"']);
    expect(files.saved,isEmpty);
  });

  for (final saves in [true, false]) {
    testWidgets('busy reopen follows the saved version, saved=$saves', (tester) async {
      const channel = MethodChannel('perimetr/office');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const name = 'Saved.docx';
      String tag(int v) => '"$deviceId-$v"';
      CloudEntry item(int v) => CloudEntry(segments: [name], isFolder: false, etag: tag(v));
      client.folders['']!.add(item(1));
      var opens = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        opens++;
        if (opens == 2) throw PlatformException(code: 'OFFICE_START_REFUSED');
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await openDemo(tester);
      await tap(tester, find.text(name));
      await tester.tap(find.text(name));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      // The old version must never be reopened while the save is unfinished.
      expect(opens, 2);
      if (saves) client.folders['']!.last = item(2);
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(opens, saves ? 3 : 2);
      // Without a new version the previous eight-second bound still applies.
      for (var i = 0; i < 14; i++) {
        await tester.pump(const Duration(milliseconds: 500));
      }
      await tester.pumpAndSettle();
      expect(opens, 3);
      expect(client.openTags, [tag(1), tag(1), tag(saves ? 2 : 1)]);
    });
  }

  testWidgets('manual save before closing does not spend the only retry', (tester) async {
    const channel = MethodChannel('perimetr/office');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const name = 'Manual.docx';
    String tag(int v) => '"$deviceId-$v"';
    CloudEntry item(int v) => CloudEntry(segments: [name], isFolder: false, etag: tag(v));
    client.folders['']!.add(item(1));
    var opens = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      opens++;
      // Version 2 is the manual save; the closing room still publishes version 3.
      if (opens == 2 || opens == 3) throw PlatformException(code: 'OFFICE_START_REFUSED');
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await openDemo(tester);
    await tap(tester, find.text(name));
    client.folders['']!.last = item(2);
    await tester.tap(find.text(name));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(opens, 3);
    client.folders['']!.last = item(3);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(opens, 4);
    expect(client.openTags.last, tag(3));
  });

  testWidgets('a dropped listing while waiting does not abort the reopen', (tester) async {
    const channel = MethodChannel('perimetr/office');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const name = 'Dropped.docx';
    CloudEntry item(int v) => CloudEntry(segments: [name], isFolder: false, etag: '"$deviceId-$v"');
    client.folders['']!.add(item(1));
    var opens = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      opens++;
      if (opens == 2) throw PlatformException(code: 'OFFICE_START_REFUSED');
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await openDemo(tester);
    await tap(tester, find.text(name));
    await tester.tap(find.text(name));
    await tester.pump();
    client.failure = const CloudException(CloudErrorKind.network, 'offline');
    await tester.pump(const Duration(milliseconds: 600));
    client.failure = null;
    client.folders['']!.last = item(2);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(opens, 3);
    expect(client.openTags.last, '"$deviceId-2"');
  });

  testWidgets('first 403 does not retry or download', (tester) async {
    const channel = MethodChannel('perimetr/office');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls=0;
    messenger.setMockMethodCallHandler(channel,(call) async {calls++;throw PlatformException(code:'OFFICE_START_REFUSED');});
    addTearDown(()=>messenger.setMockMethodCallHandler(channel,null));
    client.folders['']!.add(const CloudEntry(segments:['Test.docx'],isFolder:false,etag:'"$deviceId-1"'));
    await openDemo(tester);
    await tap(tester,find.text('Test.docx'));
    expect(calls,1);
    expect(files.saved,isEmpty);
    expect(client.closed,isFalse);
  });

  for (final suffix in ['docx', 'XLSX', 'pptx', 'PDF']) {
    testWidgets('one tap opens ONLYOFFICE: $suffix', (tester) async {
      final name = 'Проба.$suffix';
      const channel = MethodChannel('perimetr/office');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {calls.add(call); return true;});
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      client.folders['']!.add(CloudEntry(segments: [name], isFolder: false, etag: '"$deviceId-1"'));
      await openDemo(tester, size: const Size(1080, 800));
      await tap(tester, find.text(name));
      expect(find.textContaining('просмотр недоступен'), findsNothing);
      expect(calls.map((c)=>c.method).toList(), ['open']);
      expect(files.saved, isEmpty);
      expect(calls.single.arguments['title'],name);
      expect(client.lists,2);
    });
  }

  testWidgets('просмотр текста и скачивание', (tester) async {
    await openDemo(tester);
    await tap(tester, find.text('заметка.txt'));
    expect(find.text('Привет, облако!'), findsOneWidget);
    await tap(tester, byKey('preview-download'));
    expect(utf8.decode(files.saved['заметка.txt']!), 'Привет, облако!');
    expect(find.textContaining('сохранён'), findsOneWidget);
  });

  testWidgets('загрузка и отказ от перезаписи', (tester) async {
    await openDemo(tester);
    files.next = PickedFile('новый.txt', Uint8List.fromList([1, 2]));
    await tap(tester, byKey('upload'));
    expect(client.files['новый.txt'], [1, 2]);
    expect(find.text('новый.txt'), findsOneWidget);
    await tap(tester, byKey('upload'));
    expect(find.textContaining('уже существует'), findsOneWidget);
    files.next = null;
    await tap(tester, byKey('upload'));
    expect(client.files.length, 2);
  });

  testWidgets('отзыв доступа завершает сеанс, даже из окна просмотра', (
    tester,
  ) async {
    await openDemo(tester);
    client.failure = errorForStatus(401);
    await tap(tester, find.text('заметка.txt'));
    expect(client.closed, isTrue);
    expect(byKey('connect'), findsOneWidget);
    expect(find.textContaining('отозван'), findsOneWidget);
    expect(find.text('Договоры'), findsNothing);
  });

  testWidgets('ошибка 403 остаётся внутри сеанса', (tester) async {
    await openDemo(tester);
    client.failure = errorForStatus(403);
    await tap(tester, byKey('refresh'));
    expect(client.closed, isFalse);
    expect(find.text(errorForStatus(403).message), findsOneWidget);
    client.failure = null;
    await tap(tester, byKey('retry'));
    expect(find.text('Договоры'), findsOneWidget);
  });

  for (final size in const [
    Size(640, 480),
    Size(800, 600),
    Size(1080, 700),
    Size(1680, 1000),
  ]) {
    testWidgets('длинная кириллица помещается при $size', (tester) async {
      final org = 'Щ' * 120;
      final folder = 'Согласование договоров ' * 5;
      client.folders['']!.add(CloudEntry(segments: [folder], isFolder: true));
      client.folders[folder] = [
        CloudEntry(segments: [folder, longName], isFolder: false),
      ];
      await start(tester, demo: false, size: size);
      // Все ошибки формы одновременно — самый высокий вариант экрана.
      await tap(tester, byKey('connect'));
      expect(tester.takeException(), isNull);
      await tester.enterText(byKey('profile'), profileJson(org: org));
      await tester.enterText(byKey('device'), deviceId);
      await tester.enterText(byKey('secret'), secret);
      await tap(tester, byKey('connect'));
      expect(find.text(org), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text(folder),
        80,
        scrollable: find.descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        ),
      );
      await tap(tester, find.text(folder));
      expect(byKey('crumb-1'), findsOneWidget);
      client.failure = errorForStatus(412);
      files.next = PickedFile(longName, Uint8List(1));
      await tap(tester, byKey('upload'));
      expect(find.textContaining('уже существует'), findsOneWidget);
      expect(tester.takeException(), isNull);
      final screen = Offset.zero & size;
      for (final key in ['logout', 'upload', 'refresh', 'search']) {
        final rect = tester.getRect(byKey(key));
        expect(screen.intersect(rect), rect, reason: '$key в пределах окна');
      }
    });

    testWidgets('нет переполнений при $size', (tester) async {
      await openDemo(tester, size: size);
      expect(tester.takeException(), isNull);
      expect(find.text(longName), findsOneWidget);
      expect(
        tester.getTopLeft(byKey('crumb-root')).dx,
        tester.getTopLeft(byKey('search')).dx,
        reason: 'путь выровнен по левому краю',
      );
      await tap(tester, find.text(longName));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('мост файлов соблюдает контракт канала', (tester) async {
    const channel = MethodChannel('perimetr/files');
    final calls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'save') return true;
      return {
        'name': 'a.txt',
        'data': Uint8List.fromList([7]),
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    const bridge = NativeFilesBridge();
    final picked = await bridge.pick();
    expect(picked!.name, 'a.txt');
    expect(picked.data, [7]);
    expect(await bridge.save('b.txt', Uint8List.fromList([8])), isTrue);
    expect(calls.first.arguments, isNull);
    expect(calls.last.arguments, {
      'name': 'b.txt',
      'data': Uint8List.fromList([8]),
    });
  });
}