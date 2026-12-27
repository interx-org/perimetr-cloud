/// Синхронизация выбранных папок с локальным диском. Не зависит от Flutter.
///
/// Ничего не удаляет ни локально, ни на сервере. Файл перезаписывается, только
/// если другая сторона не менялась с последней общей версии; иначе это
/// конфликт, и обе версии остаются на месте.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'package:crypto/crypto.dart';
import 'dart:math';
import 'dart:typed_data';

import 'core.dart';
import 'offline_remote.dart';

const _maxSelected = 50;
const _maxIssues = 4096 + 200;
const _maxLocalEntries = 10000;
const _maxStateBytes = 16 * 1024 * 1024;

// Do not use rename over an existing file: an editor can save between
// the last version check and publication. Keep the actual replaced inode.
void _install(String from, String to, String? backup) {
  using((arena) {
    if (Platform.isMacOS) {
      final rename = DynamicLibrary.process().lookupFunction<
          Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Uint32),
          int Function(Pointer<Utf8>, Pointer<Utf8>, int)>('renamex_np');
      // Darwin: RENAME_EXCL for creation; RENAME_SWAP for replacement.
      if (rename(from.toNativeUtf8(allocator: arena), to.toNativeUtf8(allocator: arena),
          backup == null ? 4 : 2) == 0) { return; }
    } else if (Platform.isWindows) {
      final dll = DynamicLibrary.open('kernel32.dll');
      final a = from.toNativeUtf16(allocator: arena);
      final b = to.toNativeUtf16(allocator: arena);
      if (backup == null) {
        final move = dll.lookupFunction<Int32 Function(Pointer<Utf16>, Pointer<Utf16>),
            int Function(Pointer<Utf16>, Pointer<Utf16>)>('MoveFileW');
        if (move(a,b) != 0) return;
      } else {
        final replace = dll.lookupFunction<
            Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Utf16>, Uint32, Pointer<Void>, Pointer<Void>),
            int Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Utf16>, int, Pointer<Void>, Pointer<Void>)>('ReplaceFileW');
        if (replace(b,a,backup.toNativeUtf16(allocator: arena),0,nullptr,nullptr) != 0) return;
      }
    }
    throw const FileSystemException('Не удалось безопасно заменить файл.');
  });
}

class OfflineException implements Exception {
  const OfflineException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Проход прерван: изменился выбор папок или менеджер закрыт.
class OfflineInterrupted implements Exception {
  const OfflineInterrupted();
}

/// Пределы одного прохода по всем выбранным папкам.
class OfflineLimits {
  const OfflineLimits({
    this.files = 2000,
    this.folders = 500,
    this.depth = 16,
    this.bytes = 512 * 1024 * 1024,
    this.settle = const Duration(seconds: 3),
  });

  final int files;
  final int folders;
  final int depth;
  final int bytes;

  /// Сколько файл должен не меняться перед отправкой.
  final Duration settle;
}

class OfflineIssue {
  const OfflineIssue(this.path, this.message, {this.conflict = false});

  final List<String> path;
  final String message;
  final bool conflict;
}

class OfflineReport {
  const OfflineReport({
    required this.current,
    required this.downloaded,
    required this.uploaded,
    required this.issues,
    required this.hiddenIssues,
  });

  /// Файлы, которые уже совпадали с сервером.
  final int current;
  final int downloaded;
  final int uploaded;
  final List<OfflineIssue> issues;

  /// Сколько сообщений не поместилось в [issues].
  final int hiddenIssues;
}

/// Каталог данных приложения. В песочнице macOS HOME указывает на контейнер.
String offlineSupportPath(String os, Map<String, String> env) {
  if (os == 'macos') {
    final home = env['HOME'] ?? '';
    if (home.startsWith('/')) return '$home/Library/Application Support';
  } else if (os == 'windows') {
    final data = env['LOCALAPPDATA'] ?? '';
    if (RegExp(r'^[A-Za-z]:[\\/]').hasMatch(data)) return data;
  }
  throw const OfflineException(
    'На этом компьютере недоступна папка для автономных файлов.',
  );
}

final _forbidden = RegExp(
  r'[<>:"/\\|?*\u200e\u200f\u202a-\u202e\u2066-\u2069]',
);
final _reserved = RegExp(
  r'^(con|prn|aux|nul|conin\$|conout\$|(com|lpt)[0-9¹²³])\s*(\.|$)',
  caseSensitive: false,
);
final _shortName = RegExp(r'^[^.]{1,6}~[0-9]{1,6}(\.[^.]{0,3})?$');
final _service = RegExp(
  r'^(desktop\.ini|thumbs\.db|autorun\.inf|\.ds_store|~\$.*)$',
  caseSensitive: false,
);

// Проводник Windows обращается по путям из этих файлов уже при показе папки.
final _shortcut = RegExp(
  r'\.(lnk|url|scf|library-ms|searchconnector-ms)$',
  caseSensitive: false,
);
final _strongTag = RegExp(r'^"[\x21\x23-\x7e\x80-\xff]+"$');

/// Имя, одинаково безопасное на macOS и Windows.
bool isPortableName(String name) =>
    isSafeName(name) &&
    !name.endsWith('.') &&
    !name.endsWith(' ') &&
    !_forbidden.hasMatch(name) &&
    !_reserved.hasMatch(name) &&
    !_shortName.hasMatch(name) &&
    !_service.hasMatch(name) &&
    !_shortcut.hasMatch(name);

/// Находится ли [path] в [root] или совпадает с ним.
bool offlineCovers(List<String> root, List<String> path) {
  if (path.length < root.length) return false;
  for (var i = 0; i < root.length; i++) {
    if (path[i] != root[i]) return false;
  }
  return true;
}

String _join(String parent, String name) =>
    '$parent${Platform.pathSeparator}$name';

int _now() => DateTime.now().millisecondsSinceEpoch;

Future<FileSystemEntityType> _type(String path) =>
    FileSystemEntity.type(path, followLinks: false);

/// Сравниваем содержимое независимо от размера и даты.
String _digest(List<int> bytes) => sha256.convert(bytes).toString();

/// Снимок локального файла.
class _Print {
  const _Print(this.size, this.modified, this.digest, this.checked);

  final int size;
  final int modified;
  final String digest;
  final int checked;
}

/// Последняя версия, совпадавшая локально и на сервере.
class _Base {
  const _Base(this.etag, this.print);

  final String etag;
  final _Print print;
}

class _State {
  _State(this.folders, this.files);
  final recovery = <String, (List<String>, String)>{};
  final pending = <String, (String, String)>{};

  final List<List<String>> folders;
  final Map<String, _Base> files;
}

class OfflineSync {
  OfflineSync(
    this._remote, {
    required Directory support,
    this.limits = const OfflineLimits(),
  }) : _support = support.absolute.path,
       _scope = _remote.offlineScope {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(_scope)) {
      throw const OfflineException('Автономные папки недоступны для сеанса.');
    }
  }

  final OfflineRemote _remote;
  final OfflineLimits limits;
  final String _support;
  final String _scope;
  int _run = 0;

  // Половина ключа экономит длину пути Windows; полный ключ — в журнале.
  late final String _vendor = _join(_support, Platform.isWindows ? 'PerimetrOffline' : 'Perimetr');
  late final String _offline = _join(_vendor, 'Offline');
  late final String _home = _join(_offline, _scope.substring(0, 32));
  late final String _files = _join(_home, 'files');
  late final String _temp = _join(_home, 'tmp');
  late final String _stateFile = _join(_home, 'state.json');

  /// Путь на диске; каталог может ещё не существовать.
  String localPath(List<String> path) => path.fold(_files, _join);

  /// Самый глубокий существующий каталог на пути к [folder].
  Future<String> existingPath(List<String> folder) async {
    if (!await _plainFolders(const [])) {
      throw const OfflineException('Локальная папка ещё не создана.');
    }
    var path = _files;
    for (final name in folder) {
      final next = _join(path, name);
      if (await _type(next) != FileSystemEntityType.directory) break;
      path = next;
    }
    return path;
  }

  /// Выбранные папки. До первого согласия ничего не создаёт на диске.
  Future<List<List<String>>> folders() async {
    if (await _type(_home) == FileSystemEntityType.notFound) return const [];
    return _locked((state) async => state.folders);
  }

  Future<List<List<String>>> select(List<String> folder) {
    if (!folder.every(isPortableName) || !_fits(localPath(folder))) {
      throw const OfflineException(
        'Имя или путь этой папки не поддерживается на диске.',
      );
    }
    return _locked((state) async {
      if (state.folders.any((root) => offlineCovers(root, folder))) {
        return state.folders;
      }
      state.folders.removeWhere((root) => offlineCovers(folder, root));
      if (state.folders.length >= _maxSelected) {
        throw const OfflineException('Можно выбрать не более 50 папок.');
      }
      state.folders.add(List.of(folder));
      await _save(state);
      return state.folders;
    });
  }

  /// Прекращает синхронизацию папки; локальные файлы остаются на диске.
  Future<List<List<String>>> unselect(List<String> folder) =>
      _locked((state) async {
        state.folders.removeWhere(
          (root) => root.length == folder.length && offlineCovers(root, folder),
        );
        await _save(state);
        return state.folders;
      });

  /// Останавливает текущий проход на ближайшем безопасном шаге.
  void interrupt() => _run++;

  /// Один проход. Вызовы должны идти последовательно: это делает менеджер.
  Future<OfflineReport> sync() {
    final run = ++_run;
    return _locked((state) async {
      await for (final item in Directory(_temp).list(followLinks: false)) {
        if (item is File) await item.delete();
      }
      final pass = _Pass(this, state, run);
      await pass.recover();
      try {
        for (final folder in List.of(state.folders)) {
          await pass.folder(folder);
        }
      } catch (error, trace) {
        try { await _save(state); } catch (_) { /* preserve original failure */ }
        Error.throwWithStackTrace(error, trace);
      }
      await _save(state);
      return pass.report();
    });
  }

  bool _fits(String path) => Platform.isWindows
      ? path.length <= 240
      : utf8.encode(path).length <= 1000;

  Future<void> _privateFolder(String parent, String path) async {
    switch (await _type(path)) {
      case FileSystemEntityType.directory:
        return;
      case FileSystemEntityType.notFound:
        // createTemp на macOS сразу создаёт каталог с правами 0700.
        final created = await Directory(parent).createTemp('.new-');
        await created.rename(path);
      default:
        throw const OfflineException(
          'Каталог автономных файлов подменён ссылкой или файлом.',
        );
    }
  }

  Future<bool> _plainFolders(List<String> path) async {
    var current = _files;
    final chain = [_vendor, _offline, _home, _files];
    for (final name in path) {
      chain.add(current = _join(current, name));
    }
    for (final folder in chain) {
      if (await _type(folder) != FileSystemEntityType.directory) return false;
    }
    return true;
  }

  Future<T> _locked<T>(Future<T> Function(_State state) body) async {
    await Directory(_support).create(recursive: true);
    await _privateFolder(_support, _vendor);
    await _privateFolder(_vendor, _offline);
    await _privateFolder(_offline, _home);
    await _privateFolder(_home, _files);
    await _privateFolder(_home, _temp);
    final path = _join(_home, 'lock');
    await _requireFile(path);
    final lock = await File(path).open(mode: FileMode.append);
    try {
      try {
        await lock.lock(FileLock.exclusive);
      } on FileSystemException {
        throw const OfflineException(
          'Синхронизация уже идёт в другом окне приложения.',
        );
      }
      return await body(await _load());
    } finally {
      await lock.close();
    }
  }

  Future<bool> _requireFile(String path) async => switch (await _type(path)) {
    FileSystemEntityType.file => true,
    FileSystemEntityType.notFound => false,
    _ => throw const OfflineException(
      'Служебный файл синхронизации подменён ссылкой.',
    ),
  };

  Future<_State> _load() async {
    if (!await _requireFile(_stateFile)) return _State([], {});
    final file = File(_stateFile);
    if (await file.length() <= _maxStateBytes) {
      final bytes = await file.readAsBytes();
      try {
        return _decode(bytes);
      } on OfflineException {
        rethrow;
      } catch (_) {
        // Разбор не удался: журнал откладывается ниже.
      }
    }
    await file.rename(_join(_home, 'state.damaged-${_now()}.json'));
    throw const OfflineException(
      'Журнал синхронизации повреждён и отложен. Локальные файлы сохранены, '
      'включите папки заново.',
    );
  }

  _State _decode(List<int> bytes) {
    final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    if (json['version'] != 1 && json['version'] != 2) throw const FormatException();
    if (json['scope'] != _scope) {
      throw const OfflineException(
        'Локальный каталог принадлежит другим данным доступа.',
      );
    }
    final folders = [
      for (final folder in json['folders'] as List)
        List<String>.of((folder as List).cast<String>()),
    ];
    if (!folders.every((folder) => folder.every(isPortableName))) {
      throw const FormatException();
    }
    final files = <String, _Base>{};
    for (final MapEntry(:key, :value)
        in (json['files'] as Map<String, dynamic>).entries) {
      final [etag, size, modified, digest, checked] = value as List;
      files[key] = _Base(
        etag as String,
        _Print(size as int, modified as int, digest as String, checked as int),
      );
    }
    final state = _State(folders, files);
    for (final item in (json['pending'] as Map? ?? {}).entries) {
      final pair = item.value as List;
      // v1 recorded attempts before sending, not confirmed receipts.
      final confirmed = json['version'] == 2 && pair.length == 3 && pair[2] == true;
      state.pending[item.key as String] = (pair.first as String, confirmed ? pair[1] as String : '');
    }
    for (final item in (json['recovery'] as Map? ?? {}).entries) {
      final name = item.key as String;
      if (!RegExp(r'^[0-9a-f]{1,8}(-[0-9a-f]{1,8}){3}$').hasMatch(name)) {
        throw const FormatException();
      }
      final pair = item.value as List;
      final path = List<String>.from(pair.first as List);
      if (path.isEmpty || !path.every(isPortableName)) throw const FormatException();
      state.recovery[name] = (path, pair.last as String);
    }
    return state;
  }

  Future<void> _save(_State state) async {
    final json = jsonEncode({
      'version': 2,
      'scope': _scope,
      'folders': state.folders,
      'pending': state.pending.map((name, v) => MapEntry(name, [v.$1, v.$2, v.$2.isNotEmpty])),
      'recovery': state.recovery.map((name, v) => MapEntry(name, [v.$1, v.$2])),
      'files': {
        for (final MapEntry(:key, :value) in state.files.entries)
          key: [
            value.etag,
            value.print.size,
            value.print.modified,
            value.print.digest,
            value.print.checked,
          ],
      },
    });
    await _requireFile(_stateFile);
    final temp = await _writeTemp(utf8.encode(json));
    await temp.rename(_stateFile);
  }

  Future<File> _writeTemp(List<int> bytes) async {
    final random = Random.secure();
    final name = [
      for (var i = 0; i < 4; i++) random.nextInt(1 << 31).toRadixString(16),
    ].join('-');
    final file = File(_join(_temp, name));
    await file.create(exclusive: true);
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  /// Внешний редактор может сохранить размер и метку времени.
  Future<(Uint8List?, _Print)> _inspect(String path) async {
    final before = await FileStat.stat(path);
    final modified = before.modified.millisecondsSinceEpoch;
    if (before.size > maxFileBytes) {
      return (null, _Print(before.size, modified, 'oversize', 0));
    }
    final checked = _now();
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in File(path).openRead(0, maxFileBytes + 1)) {
      buffer.add(chunk);
    }
    final bytes = buffer.takeBytes();
    final after = await FileStat.stat(path);
    if (after.size != bytes.length || after.modified != before.modified) {
      throw const FileSystemException('Файл меняется во время чтения.');
    }
    return (bytes, _Print(bytes.length, modified, _digest(bytes), checked));
  }
}

class _Pass {
  _Pass(this._sync, this._state, this._run);

  final OfflineSync _sync;
  final _State _state;
  final int _run;
  final _issues = <OfflineIssue>[];
  final _verified = <String>{};
  int _hidden = 0;
  int _folders = 0;
  int _files = 0;
  int _bytes = 0;
  int _current = 0;
  int _downloaded = 0;
  int _uploaded = 0;

  OfflineReport report() => OfflineReport(
    current: _current,
    downloaded: _downloaded,
    uploaded: _uploaded,
    issues: List.unmodifiable(_issues),
    hiddenIssues: _hidden,
  );

  void _check() {
    if (_run != _sync._run) throw const OfflineInterrupted();
  }

  void _issue(List<String> path, String message, {bool conflict = false}) {
    if (conflict || _issues.length < _maxIssues) {
      _issues.add(OfflineIssue(path, message, conflict: conflict));
    } else {
      _hidden++;
    }
  }

  void _conflict(List<String> path) => _issue(
    path,
    'Конфликт: локальная копия и сервер различаются. Обе версии сохранены.',
    conflict: true,
  );

  /// Выполняет шаг, превращая ошибки одного объекта в сообщение отчёта.
  Future<bool> _guard(List<String> path, Future<void> Function() step) async {
    try {
      await step();
      return true;
    } on CloudException catch (error) {
      switch (error.kind) {
        case CloudErrorKind.unauthorized ||
            CloudErrorKind.certificate ||
            CloudErrorKind.network ||
            CloudErrorKind.timeout ||
            CloudErrorKind.server:
          rethrow;
        case CloudErrorKind.exists:
          _conflict(path);
        default:
          _issue(path, error.message);
      }
    } on FileSystemException {
      _issue(
        path,
        'Нет доступа к локальному файлу. Возможно, он открыт в другой '
        'программе или на диске нет места.',
      );
    }
    return false;
  }

  // Keep displaced inodes: an external editor can still have one open.
  // Only an explicit user action can dispose of an old local copy.
  int _reserved = 0;
  Future<void> recover() async {
    if (_state.recovery.isEmpty) return;
    final directory = _join(_sync._home, 'recovery');
    await _sync._privateFolder(_sync._home, directory);
    for (final name in _state.recovery.keys.toList()) {
      _check();
      final (path, expected) = _state.recovery[name]!;
      final file = _join(directory, name);
      try {
        final type = await _type(file);
        if (type == FileSystemEntityType.notFound) {
          _state.recovery.remove(name);
          continue;
        }
        if (type == FileSystemEntityType.file) {
          final stat = await _sync._inspect(file);
          _reserved += stat.$2.size;
          if (stat.$2.digest == expected) continue;
        }
        _issue(path, 'Сохранена отдельная локальная правка: $file', conflict: true);
      } on FileSystemException {
        _reserved += maxFileBytes;
        _issue(path, 'Проверьте недоступную резервную копию: $file', conflict: true);
      }
    }
  }

  Future<void> folder(List<String> path) async {
    _check();
    if (path.length > _sync.limits.depth || _folders >= _sync.limits.folders) {
      _issue(path, 'Папка пропущена: превышен предел вложенности или числа.');
      return;
    }
    _folders++;
    var listing = const CloudListing([], 0);
    Set<String>? names;
    final ready = await _guard(path, () async {
      listing = await _sync._remote.list(path);
      _check();
      names = await _openFolder(path);
    });
    final present = names;
    if (!ready || present == null) return;
    if (listing.skipped > 0) {
      _issue(path, 'Недопустимых путей на сервере: ${listing.skipped}.');
    }

    final folded = <String, int>{};
    for (final entry in listing.entries) {
      final key = entry.name.toLowerCase();
      folded[key] = (folded[key] ?? 0) + 1;
    }
    final subfolders = <List<String>>[];
    final pushed = <String, _Print>{};
    for (final entry in listing.entries) {
      _check();
      final target = [...path, entry.name];
      if (!isPortableName(entry.name)) {
        _issue(target, 'Пропущено: имя или тип не поддерживается на диске.');
      } else if (folded[entry.name.toLowerCase()]! > 1) {
        _issue(target, 'Пропущено: имена различаются только регистром.');
      } else if (!_sync._fits(_sync.localPath(target))) {
        _issue(target, 'Пропущено: слишком длинный путь.');
      } else if (entry.isFolder) {
        subfolders.add(target);
      } else {
        await _guard(target, () => _file(entry, target, present, pushed));
      }
    }
    if (pushed.isNotEmpty) await _guard(path, () => _confirm(path, pushed));

    final remote = {for (final entry in listing.entries) entry.name};
    for (final name in present) {
      if (remote.contains(name) || _service.hasMatch(name)) continue;
      final target = [...path, name];
      _issue(
        target,
        _state.files.containsKey(target.join('/'))
            ? 'На сервере файла больше нет. Локальная копия сохранена.'
            : 'Есть только на этом компьютере: не отправляется и не '
                  'удаляется. Новые файлы добавляйте кнопкой «Загрузить».',
      );
    }
    await _sync._save(_state);
    for (final target in subfolders) {
      await folder(target);
    }
  }

  Future<Set<String>> _names(String folder) => Directory(folder)
      .list(followLinks: false)
      .take(_maxLocalEntries)
      .map((item) => item.path.split(Platform.pathSeparator).last)
      .toSet();

  /// Создаёт недостающие каталоги и возвращает точные имена внутри [path].
  Future<Set<String>?> _openFolder(List<String> path) async {
    var current = _sync._files;
    for (var i = 0; i < path.length; i++) {
      final parent = current;
      current = _join(parent, path[i]);
      final type = await _type(current);
      if (type == FileSystemEntityType.notFound) {
        await Directory(current).create();
      } else if (type != FileSystemEntityType.directory) {
        _issue(path.sublist(0, i + 1), 'Пропущено: вместо папки файл/ссылка.');
        return null;
      } else if (!_verified.contains(current) &&
          !(await _names(parent)).contains(path[i])) {
        _alias(path.sublist(0, i + 1));
        return null;
      }
      _verified.add(current);
    }
    return _names(current);
  }

  /// Диск может считать разные имена одним: регистр, Unicode, имена 8.3.
  void _alias(List<String> path) =>
      _issue(path, 'Пропущено: на диске это имя занято похожим.');

  Future<Uint8List> _fetch(CloudEntry entry) async {
    final data = await _sync._remote.fetchVersion(entry);
    _check();
    if (data.length != entry.size) {
      throw const CloudException(
        CloudErrorKind.protocol,
        'Размер файла не совпал с данными сервера.',
      );
    }
    return data;
  }

  Future<void> _file(
    CloudEntry entry,
    List<String> target,
    Set<String> names,
    Map<String, _Print> pushed,
  ) async {
    final etag = entry.etag;
    final size = entry.size;
    if (etag == null || !_strongTag.hasMatch(etag) || size == null) {
      return _issue(target, 'Пропущено: сервер не сообщил точную версию.');
    }
    if (size > maxFileBytes) {
      return _issue(target, 'Пропущено: файл больше $maxFileLabel.');
    }
    if (_files >= _sync.limits.files || _bytes + size > _sync.limits.bytes) {
      return _issue(target, 'Пропущено: превышен предел числа или объёма.');
    }
    _files++;
    _bytes += size;

    final path = _sync.localPath(target);
    final type = await _type(path);
    if (type == FileSystemEntityType.notFound) {
      return _store(entry, target, null);
    }
    if (type != FileSystemEntityType.file) {
      return _issue(target, 'Пропущено: вместо файла папка или ссылка.');
    }
    if (!names.contains(entry.name)) return _alias(target);

    final key = target.join('/');
    var base = _state.files[key];
    final pending = _state.pending[key];
    if (pending != null && base != null && pending.$1 == base.etag && etag != base.etag) {
      // A broken connection can interrupt confirmation. Only adopt the next
      // version of the same file, and only after checking its actual bytes.
      final old = base.etag;
      final dash = old.lastIndexOf('-');
      final version = dash < 1 ? null : int.tryParse(old.substring(dash+1, old.length-1));
      if (pending.$2.isNotEmpty && version != null && etag == '${old.substring(0,dash+1)}${version+1}"' &&
          _digest(await _fetch(entry)) == pending.$2) {
        base = _Base(etag, _Print(size, 0, pending.$2, 0));
        _state.files[key] = base;
        _state.pending.remove(key);
        await _sync._save(_state);
      } else {
        final local = (await _sync._inspect(path)).$2;
        if (local.size != size || _digest(await _fetch(entry)) != local.digest) {
          return _conflict(target);
        }
        _state.files[key] = _Base(etag, local);
        _state.pending.remove(key);
        _current++;
        return;
      }
    }
    final (bytes, print) = await _sync._inspect(path);
    if (base != null && print.digest == base.print.digest) {
      if (etag != base.etag) return _store(entry, target, print.digest);
      _state.files[key] = _Base(etag, print);
      _current++;
      return;
    }
    if (base != null && etag == base.etag) {
      if (bytes == null) {
        return _issue(target, 'Правка не отправлена: файл больше $maxFileLabel.');
      }
      if (bytes.isEmpty) {
        return _issue(target, 'Правка не отправлена: файл стал пустым.');
      }
      if ((_now() - print.modified).abs() <
          _sync.limits.settle.inMilliseconds) {
        return _issue(target, 'Файл ещё меняется, отправим позже.');
      }
      _check();
      // Only a successful conditional PUT authorizes resuming confirmation.
      // An absent reply, even for matching bytes, is not a receipt.
      final previousAttempt = _state.pending[key];
      _state.pending[key] = (etag, '');
      await _sync._save(_state);
      _check();
      try {
        await _sync._remote.putVersion(entry, bytes);
      } on CloudException catch (error) {
        if (error.kind == CloudErrorKind.exists) {
          // This rejection says nothing about a preceding lost reply.
          if (previousAttempt == null) {
            _state.pending.remove(key);
          } else {
            _state.pending[key] = previousAttempt;
          }
          await _sync._save(_state);
        }
        rethrow;
      }
      _state.pending[key] = (etag, print.digest);
      await _sync._save(_state);
      _uploaded++;
      pushed[entry.name] = print;
      return;
    }
    // Общей версии нет или изменились обе стороны: принимаем лишь равенство.
    if (print.size == size && _digest(await _fetch(entry)) == print.digest) {
      _state.files[key] = _Base(etag, print);
      _current++;
      return;
    }
    _conflict(target);
  }

  /// putVersion не сообщает новый ETag. Он становится базой, только если под
  /// ним лежит именно отправленное; иначе чужая правка была бы затёрта позже.
  /// При обрыве связи это же сравнение сделает следующий проход.
  Future<void> _confirm(List<String> path, Map<String, _Print> pushed) async {
    final listing = await _sync._remote.list(path);
    for (final entry in listing.entries) {
      final print = pushed[entry.name];
      final etag = entry.etag;
      if (print == null || entry.isFolder || etag == null) continue;
      _check();
      final target = [...path, entry.name];
      await _guard(target, () async {
        if (entry.size == print.size &&
            _digest(await _fetch(entry)) == print.digest) {
          _state.pending.remove(target.join('/'));
          _state.files[target.join('/')] = _Base(etag, print);
        } else {
          _conflict(target);
        }
      });
    }
  }

  /// Скачивает версию и атомарно ставит её на место. [expected] — отпечаток
  /// заменяемой копии; null означает, что файла быть не должно.
  Future<void> _store(
    CloudEntry entry,
    List<String> target,
    String? expected,
  ) async {
    final data = await _fetch(entry);
    final path = _sync.localPath(target);
    final temp = await _sync._writeTemp(data);
    try {
      _check();
      final parents = target.sublist(0, target.length - 1);
      final type = await _type(path);
      final same = expected == null
          ? type == FileSystemEntityType.notFound
          : type == FileSystemEntityType.file &&
                (await _sync._inspect(path)).$2.digest == expected;
      if (!same || !await _sync._plainFolders(parents)) {
        return _issue(target, 'Локальный файл изменился, повторим позже.');
      }
      _check();
      if (expected == null) {
        _install(temp.path, path, null);
      } else {
        final recovery = _join(_sync._home, 'recovery');
        await _sync._privateFolder(_sync._home, recovery);
        final displacedSize = await File(path).length();
        if (_reserved + displacedSize > 1024 * 1024 * 1024 || _state.recovery.length >= 4096) {
          return _issue(target, 'Место для предыдущих копий исчерпано. Проверьте копии: $recovery');
        }
        _reserved += displacedSize;
        final name = temp.uri.pathSegments.last;
        final keep = _join(recovery, name);
        _state.recovery[name] = (target, expected);
        await _sync._save(_state);
        final source = Platform.isMacOS ? (await temp.rename(keep)).path : temp.path;
        if (!await _sync._plainFolders(parents) || await _type(path) != FileSystemEntityType.file) {
          return _issue(target, 'Файл изменился перед заменой.');
        }
        _check();
        _install(source, path, keep);
        if (await _type(keep) != FileSystemEntityType.file ||
            (await _sync._inspect(keep)).$2.digest != expected) {
          return _issue(target, 'Одновременная правка. Предыдущий файл сохранён: $keep', conflict: true);
        }

      }
    } finally {
      if (await temp.exists()) await temp.delete();
    }
    final stat = await FileStat.stat(path);
    _state.files[target.join('/')] = _Base(
      entry.etag!,
      _Print(
        data.length,
        stat.modified.millisecondsSinceEpoch,
        _digest(data),
        _now(),
      ),
    );
    _downloaded++;
  }
}
