/// Контракт сервера для автономных папок. Не зависит от Flutter, поэтому
/// core.dart может импортировать этот файл, а не offline.dart.
library;

import 'dart:typed_data';

import 'core.dart';

abstract interface class OfflineRemote implements CloudClient {
  /// Непрозрачный ключ: 64 символа 0–9 и a–f. Различается для каждой пары
  /// «учётные данные устройства + host/CA», одинаков между запусками и не
  /// позволяет восстановить секрет. Читается один раз при создании менеджера.
  String get offlineScope;

  /// GET с If-Match: возвращает ровно версию [entry.etag], не больше
  /// [maxFileBytes]. Для другой версии бросает [CloudException] с kind exists.
  Future<Uint8List> fetchVersion(CloudEntry entry);

  /// PUT с If-Match: заменяет только версию [entry.etag]. Для другой версии
  /// бросает [CloudException] с kind exists и ничего не меняет.
  Future<void> putVersion(CloudEntry entry, Uint8List bytes);
}
