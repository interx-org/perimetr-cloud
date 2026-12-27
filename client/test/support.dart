import 'dart:convert';
import 'dart:typed_data';

import 'package:perimetr_qa/core.dart';
import 'package:perimetr_qa/files_bridge.dart';
import 'package:perimetr_qa/history.dart';

const deviceId = '0123456789abcdef0123456789abcdef';
final secret = 'S' * 43;

const fakePem =
    '-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n';

DeviceCredentials credentials() => DeviceCredentials.parse(deviceId, secret);

String profileJson({
  String ip = '127.0.0.1',
  Object port = 18443,
  String host = 'p-123.example.test',
  String ca = fakePem,
  String org = 'ООО «Ромашка»',
}) => jsonEncode({'ip': ip, 'port': port, 'host': host, 'ca': ca, 'org': org});

class FakeClient implements CloudClient {
  FakeClient(this.folders, {Map<String, Uint8List>? files})
    : files = files ?? {};

  final Map<String, List<CloudEntry>> folders;
  final Map<String, Uint8List> files;
  CloudException? failure;
  bool closed = false;
  int lists = 0;
  bool staleOnce=false;
  final officeAttempts = <String?>[];
  void Function(int)? beforeGrant;
  final openTags=<String?>[];
  @override
  Future<Map<String,String>> office(CloudEntry entry) async {
    if(failure case final error?) throw error;
    officeAttempts.add(entry.etag);
    beforeGrant?.call(officeAttempts.length);
    if(staleOnce){staleOnce=false;throw errorForStatus(412);}
    openTags.add(entry.etag);
    return {'title':entry.name};
  }

  @override
  Future<CloudListing> list(List<String> folder) async {
    lists++;
    if (failure case final error?) throw error;
    return CloudListing(List.of(folders[folder.join('/')] ?? const []), 0);
  }

  @override
  Future<Uint8List> download(
    List<String> path, {
    int limit = maxFileBytes,
  }) async {
    if (failure case final error?) throw error;
    return files[path.join('/')]!;
  }

  @override
  Future<void> upload(List<String> folder, String name, Uint8List data) async {
    if (failure case final error?) throw error;
    final path = [...folder, name];
    if (files.containsKey(path.join('/'))) throw errorForStatus(412);
    files[path.join('/')] = data;
    folders
        .putIfAbsent(folder.join('/'), () => [])
        .add(CloudEntry(segments: path, isFolder: false, size: data.length));
  }

  /// Страницы истории по границе и ответы на возврат по порядку.
  final histories = <int?, FileHistory>{};
  final results = <RollbackResult>[];
  final rollbacks = <(int, int, bool)>[];

  @override
  Future<FileHistory> history(CloudEntry entry, {int? before}) async {
    if (failure case final error?) throw error;
    return histories[before]!;
  }

  @override
  Future<RollbackResult> rollback(CloudEntry entry,
      {required int source, required int expected, bool confirmed = false}) async {
    if (failure case final error?) throw error;
    rollbacks.add((source, expected, confirmed));
    return results.removeAt(0);
  }

  @override
  void close() => closed = true;
}

class FakeFiles implements FilesBridge {
  PickedFile? next;
  final Map<String, Uint8List> saved = {};
  bool acceptSave = true;

  @override
  Future<PickedFile?> pick() async => next;

  @override
  Future<bool> save(String name, Uint8List data) async {
    if (acceptSave) saved[name] = data;
    return acceptSave;
  }
}