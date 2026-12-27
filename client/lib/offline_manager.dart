import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'core.dart';
import 'offline_remote.dart';
import 'offline_sync.dart';

/// Единственный координатор автономных папок для одного клиента.
///
/// Создаётся один раз на сеанс (не на папку), после создания сам возобновляет
/// ранее разрешённую синхронизацию и повторяет её через [interval] после
/// окончания прошлого прохода. [dispose] вызывается один раз, до или после
/// `client.close()`; самим клиентом менеджер не владеет.
class OfflineManager extends ChangeNotifier {
  OfflineManager(
    CloudClient client, {
    Directory? support,
    OfflineLimits limits = const OfflineLimits(),
    this.interval = const Duration(minutes: 1),
    this.onRevoked,
  }) {
    if (client is OfflineRemote) {
      try {
        _sync = OfflineSync(
          client,
          support:
              support ??
              Directory(
                offlineSupportPath(
                  Platform.operatingSystem,
                  Platform.environment,
                ),
              ),
          limits: limits,
        );
      } on OfflineException catch (exception) {
        _error = exception.message;
      }
    } else {
      _error = 'Автономные папки недоступны для этого подключения.';
    }
    ready = _start();
  }

  static const _channel = MethodChannel('perimetr/offline');

  final Duration interval;

  /// Вызывается один раз, если сервер отозвал доступ; опрос прекращается.
  final VoidCallback? onRevoked;

  /// Завершается, когда прочитан сохранённый выбор папок. Ошибок не бросает.
  late final Future<void> ready;

  OfflineSync? _sync;
  Future<void> _tail = Future.value();
  Future<void>? _active;
  Timer? _timer;
  bool _disposed = false;
  bool _revoked = false;
  int _jobs = 0;
  String? _error;
  List<List<String>> _folders = const [];
  OfflineReport? _report;
  DateTime? _lastSync;

  bool get isAvailable => _sync != null;
  bool get isBusy => _jobs > 0;
  String? get error => _error;
  List<List<String>> get folders => _folders;
  OfflineReport? get report => _report;
  DateTime? get lastSync => _lastSync;

  /// Выбранная папка, которая содержит [folder], или null.
  List<String>? rootOf(List<String> folder) =>
      _folders.where((root) => offlineCovers(root, folder)).firstOrNull;

  bool isEnabled(List<String> folder) => rootOf(folder) != null;

  String localPath(List<String> folder) => _sync?.localPath(folder) ?? '';

  /// Вызывать только после явного согласия пользователя.
  Future<void> enable(List<String> folder) =>
      _change((sync) => sync.select(folder));

  /// Прекращает синхронизацию; файлы на диске остаются.
  Future<void> disable(List<String> folder) =>
      _change((sync) => sync.unselect(folder));

  /// Запускает проход или присоединяется к уже идущему.
  Future<void> syncNow() {
    final active = _active;
    if (active != null) return active;
    late final Future<void> started;
    started = _enqueue(_pass).whenComplete(() {
      if (identical(_active, started)) _active = null;
    });
    return _active = started;
  }

  Future<void> reveal(List<String> folder) async {
    final sync = _sync;
    if (sync == null || _disposed) return;
    String? problem;
    try {
      await _channel.invokeMethod<void>(
        'reveal',
        await sync.existingPath(folder),
      );
    } on OfflineException catch (exception) {
      problem = exception.message;
    } on PlatformException {
      problem = 'Системе не удалось показать папку.';
    } on MissingPluginException {
      problem = 'Показ папки недоступен в этой сборке.';
    }
    if (problem == null) return;
    _error = problem;
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _sync?.interrupt();
    super.dispose();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> _start() async {
    final sync = _sync;
    if (sync == null) return;
    await _enqueue(() async => _folders = await sync.folders());
    if (_folders.isNotEmpty) unawaited(syncNow());
  }

  Future<void> _change(
    Future<List<List<String>>> Function(OfflineSync sync) change,
  ) async {
    final sync = _sync;
    if (sync == null || _disposed) return;
    sync.interrupt();
    await _enqueue(() async => _folders = await change(sync));
    unawaited(syncNow());
  }

  Future<void> _pass() async {
    _timer?.cancel();
    if (_folders.isEmpty || _revoked) return;
    try {
      _report = await _sync!.sync();
      _lastSync = DateTime.now();
    } finally {
      if (!_disposed && !_revoked) _timer = Timer(interval, syncNow);
    }
  }

  /// Выполняет работу строго по очереди и переводит ошибки в [error].
  Future<void> _enqueue(Future<void> Function() job) =>
      _tail = _tail.then((_) async {
        if (_disposed || _revoked) return;
        _jobs++;
        _notify();
        try {
          await job();
          _error = null;
        } on OfflineInterrupted {
          // Выбор изменился: следующий проход уже в очереди.
        } on OfflineException catch (exception) {
          _error = exception.message;
        } on CloudException catch (exception) {
          _error = exception.message;
          if (exception.kind == CloudErrorKind.unauthorized) {
            _revoked = true;
            _timer?.cancel();
            if (!_disposed) onRevoked?.call();
          }
        } on FileSystemException {
          _error = 'Не удалось записать данные на диск этого компьютера.';
        } finally {
          _jobs--;
          _notify();
        }
      });
}
