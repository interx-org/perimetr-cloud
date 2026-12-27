// Сквозная проверка настоящего клиента на изолированном сервере:
//   dart run tool/probe.dart
// Профиль берётся из PERIMETR_QA_PROFILE, пара доступа — первой строкой из
// анонимного канала stdin, открытого лаунчером. Значения не выводятся.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:perimetr_qa/core.dart';

class _CheckFailed implements Exception {
  const _CheckFailed(this.message);

  final String message;
}

void _require(bool condition, String message) {
  if (!condition) throw _CheckFailed(message);
}

Future<CloudException> _expectFailure(
  Future<void> Function() action,
  CloudErrorKind kind,
) async {
  try {
    await action();
  } on CloudException catch (error) {
    _require(
      error.kind == kind,
      'ожидалась ошибка ${kind.name}, получена ${error.kind.name}',
    );
    return error;
  }
  throw _CheckFailed('ожидалась ошибка ${kind.name}, но запрос прошёл');
}

Future<void> main() async {
  DavClient? client;
  DavClient? wrongClient;
  var step = 'чтение профиля и пары доступа';
  void passed() => stdout.writeln('OK: $step');
  try {
    final profileText = Platform.environment['PERIMETR_QA_PROFILE'] ?? '';
    final profile = CloudProfile.parse(profileText);
    final pair = await readPairFromPipe();
    final credentials = DeviceCredentials.fromPair(pair);
    client = DavClient(profile, credentials);
    passed();

    step = 'список корневой папки';
    final before = await client.list(const []);
    _require(before.skipped == 0, 'в списке есть недопустимые пути');
    passed();

    step = 'загрузка нового файла';
    final random = Random.secure();
    final token = List.generate(
      12,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final name = 'QA проверка № 1 100% $token.txt';
    final data = Uint8List.fromList(
      utf8.encode('Синтетический маркер $token\n'),
    );
    await client.upload(const [], name, data);
    passed();

    step = 'файл появился в списке';
    final after = await client.list(const []);
    final entry = after.entries.where((e) => e.name == name).firstOrNull;
    _require(entry != null && !entry.isFolder, 'файл не найден');
    _require(entry!.size == data.length, 'размер в списке не совпадает');
    passed();

    step = 'скачанные байты совпадают';
    final received = await client.download([name]);
    _require(
      base64.encode(received) == base64.encode(data),
      'содержимое отличается',
    );
    passed();

    step = 'повторная загрузка отклонена, содержимое сохранено';
    final duplicate = await _expectFailure(
      () => client!.upload(const [], name, Uint8List.fromList([0])),
      CloudErrorKind.exists,
    );
    final unchanged = await client.download([name]);
    _require(
      base64.encode(unchanged) == base64.encode(data),
      'файл был изменён',
    );
    passed();

    step = 'неверное имя TLS отклонено';
    final wrongJson = jsonDecode(profileText) as Map<String, dynamic>
      ..['host'] = 'wrong-name.example.test';
    wrongClient = DavClient(
      CloudProfile.parse(jsonEncode(wrongJson)),
      credentials,
    );
    final certificate = await _expectFailure(
      () => wrongClient!.list(const []),
      CloudErrorKind.certificate,
    );
    passed();

    step = 'в ошибках нет секретов';
    final encoded = base64.encode(ascii.encode(pair));
    for (final text in ['$duplicate', '$certificate', '$credentials']) {
      for (final value in [credentials.id, credentials.secret, encoded]) {
        _require(!text.contains(value), 'обнаружена утечка');
      }
    }
    passed();
    stdout.writeln('Все проверки пройдены.');
  } on _CheckFailed catch (error) {
    stderr.writeln('ОШИБКА: $step: ${error.message}');
    exitCode = 1;
  } on CloudException catch (error) {
    stderr.writeln('ОШИБКА: $step: ${error.kind.name}: ${error.message}');
    exitCode = 1;
  } on ProfileException catch (error) {
    stderr.writeln('ОШИБКА: $step: ${error.message}');
    exitCode = 1;
  } catch (error) {
    // Только тип: текст стороннего исключения может содержать данные.
    stderr.writeln('ОШИБКА: $step: ${error.runtimeType}');
    exitCode = 1;
  } finally {
    wrongClient?.close();
    client?.close();
  }
  await stdout.flush();
  await stderr.flush();
  // Явный выход: изолят, ждущий пустой канал, не должен удерживать процесс.
  exit(exitCode);
}
