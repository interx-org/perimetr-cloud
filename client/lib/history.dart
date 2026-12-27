import 'dart:convert';

import 'core.dart';

/// Версия файла. Время и автор есть, только если сервер их хранит.
class FileVersion {
  const FileVersion({
    required this.version,
    required this.size,
    this.time,
    this.author,
    this.coauthors = const [],
    this.opened = false,
    this.restored,
  });

  final int version;
  final int size;
  final DateTime? time;
  final String? author;
  final List<String> coauthors;

  /// С этой версии сотрудник начинал правку.
  final bool opened;

  /// Номер версии, содержимое которой здесь возвращено.
  final int? restored;
}

class FileHistory {
  const FileHistory({
    required this.head,
    required this.write,
    required this.versions,
    this.point,
    this.pointTime,
    this.restored,
    this.before,
  });

  /// Текущая версия на Диске.
  final int head;
  final bool write;

  /// Версия на момент последнего открытия документа этим сотрудником.
  final int? point;
  final DateTime? pointTime;

  /// Если текущая версия сама является возвратом: к какой версии.
  final int? restored;
  final List<FileVersion> versions;

  /// Граница следующей, более старой страницы.
  final int? before;
}

sealed class RollbackResult {
  const RollbackResult();
}

class RollbackDone extends RollbackResult {
  const RollbackDone(this.version);
  final int version;
}

/// Документ открыт в редакторе или ещё сохраняется. Ничего не изменено.
class RollbackEditing extends RollbackResult {
  const RollbackEditing(this.names);
  final List<String> names;
}

/// После выбранной версии есть чужие правки. Нужно подтверждение.
class RollbackOthers extends RollbackResult {
  const RollbackOthers(this.names, this.unknown);
  final List<String> names;

  /// Число версий, автор которых не записан.
  final int unknown;
}

/// Появилась новая версия. Ничего не изменено.
class RollbackConflict extends RollbackResult {
  const RollbackConflict();
}

const _malformed = CloudException(
  CloudErrorKind.protocol,
  'Сервер прислал неожиданный ответ. Операция остановлена.',
);

T _guard<T>(T Function() read) {
  try {
    return read();
  } on CloudException {
    rethrow;
  } catch (_) {
    throw _malformed;
  }
}

String _name(Object? value) =>
    (value! as String).replaceAll(RegExp(r'[\u0000-\u001f\u007f-\u009f\u200e\u200f\u202a-\u202e\u2066-\u2069]'), ' ').trim();

int _positive(Object? value) =>
    value is int && value > 0 ? value : throw _malformed;

int? _optional(Object? value) => value == null ? null : _positive(value);

DateTime? _time(Object? value) =>
    value == null ? null : DateTime.parse(value as String);

List<String> _names(Object? value) =>
    List.unmodifiable((value! as List).map(_name));

FileHistory parseHistory(List<int> bytes, String id) => _guard(() {
  final data = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  if (data['id'] != id) throw _malformed;
  final head = _positive(data['head']);
  final point = data['point'] as Map<String, dynamic>?;
  final versions = [
    for (final row in data['versions'] as List)
      FileVersion(
        version: _positive((row as Map)['version']),
        size: row['size'] as int,
        time: _time(row['time']),
        author: row['author'] == null ? null : _name(row['author']),
        coauthors: _names(row['coauthors']),
        opened: row['opened'] as bool,
        restored: _optional(row['restored']),
      ),
  ];
  if (versions.any((v) => v.version > head)) throw _malformed;
  return FileHistory(
    head: head,
    write: data['write'] as bool,
    point: _optional(point?['version']),
    pointTime: _time(point?['time']),
    restored: _optional(data['restored']),
    versions: List.unmodifiable(versions),
    before: _optional(data['before']),
  );
});

/// [status] — 200 или 409. Любой другой ответ обрабатывается раньше.
RollbackResult parseRollback(int status, List<int> bytes) => _guard(() {
  final data = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  if (status == 200) return RollbackDone(_positive(data['version']));
  return switch (data['error']) {
    'editing' => RollbackEditing(_names(data['names'])),
    'others' => RollbackOthers(_names(data['names']), data['unknown'] as int),
    'conflict' => const RollbackConflict(),
    _ => throw _malformed,
  };
});
