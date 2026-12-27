import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:perimetr_qa/core.dart';
import 'package:perimetr_qa/history.dart';
import 'package:perimetr_qa/main.dart';

import 'support.dart';

const name = 'Договор.docx';

FileVersion version(int n, {String? author, bool opened = false, int? restored}) => FileVersion(
  version: n, size: 1000 + n, author: author, opened: opened, restored: restored,
  time: author == null ? null : DateTime.utc(2026, 12, 24, 10, n % 60));

FileHistory page({int head = 4, int? point = 1, int? restored, bool write = true, int? before, List<FileVersion>? versions}) =>
    FileHistory(head: head, write: write, point: point, pointTime: DateTime.utc(2026, 12, 24, 9), restored: restored, before: before,
      versions: versions ?? [version(4, author: 'Вадим'), version(3, author: 'Вадим'), version(2), version(1, opened: true)]);

void main() {
  late FakeClient client;
  setUp(() => client = FakeClient({
    '': [const CloudEntry(segments: [name], isFolder: false, etag: '"$deviceId-4"', size: 1004)],
  }));

  Finder byKey(String key) => find.byKey(ValueKey(key));
  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }
  Future<void> open(WidgetTester tester, {Size size = const Size(900, 700)}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(PerimetrApp(files: FakeFiles(), clientFactory: (_, _) => client,
      readEnv: (n) => n == profileVariable ? profileJson() : null, readPair: () async => '$deviceId:$secret'));
    await tester.pumpAndSettle();
    await tap(tester, byKey('demo'));
  }
  Future<void> menu(WidgetTester tester, String item) async {
    await tap(tester, byKey('more-$name'));
    await tap(tester, find.text(item));
  }
  const undo = 'Вернуть как было до правок';

  testWidgets('возврат к версии открытия публикует новую версию', (tester) async {
    client.histories[null] = page();
    client.results.add(const RollbackDone(5));
    await open(tester);
    await menu(tester, undo);
    expect(find.textContaining('Вернётся версия 1'), findsOneWidget);
    expect(client.rollbacks, isEmpty, reason: 'сначала вопрос');
    final lists = client.lists;
    await tap(tester, byKey('restore-confirm'));
    expect(client.rollbacks, [(1, 4, false)]);
    expect(client.lists, lists + 1);
    expect(find.textContaining('Теперь это версия 5'), findsOneWidget);
  });

  testWidgets('отказ от вопроса ничего не меняет', (tester) async {
    client.histories[null] = page();
    await open(tester);
    await menu(tester, undo);
    await tap(tester, byKey('restore-cancel'));
    expect(client.rollbacks, isEmpty);
  });

  for (final (label, history, text) in [
    ('нет записи об открытии', page(point: null), 'не записал'),
    ('правок не было', page(point: 4), 'правок нет'),
    ('уже возвращено', page(head: 5, restored: 1), 'уже возвращён'),
  ]) {
    testWidgets('возвращать нечего: $label', (tester) async {
      client.histories[null] = history;
      await open(tester);
      await menu(tester, undo);
      expect(find.textContaining(text), findsOneWidget);
      expect(client.rollbacks, isEmpty);
    });
  }

  for (final agree in [true, false]) {
    testWidgets('чужие правки названы до возврата, согласие=$agree', (tester) async {
      client.histories[null] = page();
      client.results.addAll([const RollbackOthers(['Екатерина Учебная'], 2), const RollbackDone(5)]);
      await open(tester);
      await menu(tester, undo);
      await tap(tester, byKey('restore-confirm'));
      expect(find.textContaining('Екатерина Учебная'), findsOneWidget);
      expect(find.textContaining('без записанного автора: 2'), findsOneWidget);
      await tap(tester, byKey(agree ? 'restore-confirm' : 'restore-cancel'));
      expect(client.rollbacks, [(1, 4, false), if (agree) (1, 4, true)]);
      expect(find.textContaining('Теперь это версия 5'), agree ? findsOneWidget : findsNothing);
    });
  }

  testWidgets('конфликт и открытый редактор объяснены, без повторов', (tester) async {
    client.histories[null] = page();
    await open(tester);
    client.results.add(const RollbackConflict());
    await menu(tester, undo);
    await tap(tester, byKey('restore-confirm'));
    expect(find.textContaining('Появилась новая версия'), findsOneWidget);
    client.results.add(const RollbackEditing(['Вадим Учебный']));
    await menu(tester, undo);
    await tap(tester, byKey('restore-confirm'));
    expect(find.textContaining('открыт в редакторе: Вадим Учебный'), findsOneWidget);
    expect(client.rollbacks.length, 2);
  });

  testWidgets('после своего закрытия ждёт, пока сервер закроет комнату', (tester) async {
    const channel = MethodChannel('perimetr/office');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => true);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    client.histories[null] = page();
    client.results.addAll([const RollbackEditing(['Вадим']), const RollbackEditing(['Вадим']), const RollbackDone(5)]);
    await open(tester);
    await tap(tester, find.text(name));
    await menu(tester, undo);
    await tap(tester, byKey('restore-confirm'));
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(client.rollbacks, List.filled(3, (1, 4, false)));
    expect(find.textContaining('Теперь это версия 5'), findsOneWidget);
  });

  testWidgets('история: страницы, честные пропуски и возврат', (tester) async {
    client.histories[null] = page(before: 3, versions: [version(4, author: 'Вадим', restored: 2), version(3, author: 'Екатерина')]);
    client.histories[3] = page(versions: [version(2, opened: true), version(1)]);
    client.results.add(const RollbackDone(5));
    await open(tester);
    await menu(tester, 'История версий');
    expect(find.textContaining('Версия 4 · текущая, возврат к версии 2'), findsOneWidget);
    expect(byKey('restore-4'), findsNothing);
    await tap(tester, byKey('history-more'));
    expect(byKey('history-more'), findsNothing);
    expect(find.textContaining('Версия 2 · до ваших правок'), findsOneWidget);
    expect(find.textContaining('время не записано · автор не записан'), findsNWidgets(2));
    await tap(tester, byKey('restore-3'));
    await tap(tester, byKey('restore-confirm'));
    expect(client.rollbacks, [(3, 4, false)]);
  });

  testWidgets('без права записи истории видны, возврата нет', (tester) async {
    client.histories[null] = page(write: false);
    await open(tester);
    await menu(tester, 'История версий');
    expect(find.text('Вернуть'), findsNothing);
    expect(find.textContaining('Версия 3'), findsOneWidget);
  });

  testWidgets('окно истории помещается в маленьком окне', (tester) async {
    client.histories[null] = page(versions: [for (var i = 4; i > 0; i--) version(i, author: 'Очень длинное имя сотрудника ' * 4)]);
    await open(tester, size: const Size(640, 480));
    await menu(tester, 'История версий');
    expect(tester.takeException(), isNull);
  });

  group('Разбор ответов', () {
    List<int> encode(Object? value) => utf8.encode(jsonEncode(value));
    Map<String, Object?> reply() => {'id': deviceId, 'head': 2, 'write': true, 'before': null, 'restored': null,
      'point': {'version': 1, 'time': '2026-12-24T19:00:00Z'},
      'versions': [{'version': 2, 'size': 10, 'time': null, 'author': null, 'coauthors': <String>[], 'opened': false, 'restored': null}]};
    test('принимает точный ответ', () {
      final h = parseHistory(encode(reply()), deviceId);
      expect((h.head, h.point, h.pointTime, h.versions.single.time), (2, 1, DateTime.utc(2026, 12, 24, 19), null));
    });
    test('отклоняет чужой файл и неверные поля', () {
      for (final change in <Map<String, Object?>>[{'id': 'f' * 32}, {'head': 0}, {'head': 1}, {'write': 'yes'}, {'versions': null}, {'point': {'version': -1}}]) {
        expect(() => parseHistory(encode({...reply(), ...change}), deviceId), throwsA(isA<CloudException>()), reason: '$change');
      }
      expect(() => parseHistory(utf8.encode('<html>'), deviceId), throwsA(isA<CloudException>()));
    });
    test('ответ на возврат', () {
      expect(parseRollback(200, encode({'version': 5})), isA<RollbackDone>());
      expect(parseRollback(409, encode({'error': 'conflict'})), isA<RollbackConflict>());
      expect((parseRollback(409, encode({'error': 'others', 'names': ['А\u202eБ'], 'unknown': 1})) as RollbackOthers).names, ['А Б']);
      for (final (status, body) in [(200, {'error': 'x'}), (409, {'version': 5}), (409, {'error': 'other'})]) {
        expect(() => parseRollback(status, encode(body)), throwsA(isA<CloudException>()));
      }
    });
  });
}
