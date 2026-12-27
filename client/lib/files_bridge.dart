import 'package:flutter/services.dart';

class PickedFile {
  const PickedFile(this.name, this.data);

  final String name;
  final Uint8List data;
}

abstract interface class FilesBridge {
  /// Возвращает null, если выбор отменён.
  Future<PickedFile?> pick();

  /// Возвращает false, если сохранение отменено.
  Future<bool> save(String name, Uint8List data);
}

/// Системные диалоги macOS через канал, реализованный на Swift.
class NativeFilesBridge implements FilesBridge {
  const NativeFilesBridge();

  static const _channel = MethodChannel('perimetr/files');

  @override
  Future<PickedFile?> pick() async {
    final result = await _channel.invokeMapMethod<String, Object?>('pick');
    if (result == null) return null;
    final name = result['name'];
    final data = result['data'];
    if (name is! String || data is! Uint8List) {
      throw PlatformException(code: 'invalid_result');
    }
    return PickedFile(name, data);
  }

  @override
  Future<bool> save(String name, Uint8List data) async =>
      await _channel.invokeMethod<bool>('save', {'name': name, 'data': data}) ??
      false;
}
