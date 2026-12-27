import 'dart:io';
import 'dart:convert';
import 'package:perimetr_qa/core.dart';
import 'package:perimetr_qa/offline_sync.dart';
Future<void> main() async {
  final profile=CloudProfile.parse(Platform.environment['PERIMETR_QA_PROFILE']!);
  final creds=readLaunch(await readPairFromPipe(),profile);
  final client=DavClient(profile,creds);
  final dir=await Directory.current.parent.createTemp('sync32-');
  void check(bool valid,String step){if(!valid)throw StateError(step);stdout.writeln('PASS $step');}
  const folder=['Offline']; const path=['Offline','note.txt'];
  try {
    final sync=OfflineSync(client,support:dir,limits:const OfflineLimits(settle: Duration.zero));
    await sync.select(folder);
    final first=await sync.sync();
    final local=File(sync.localPath(path));
    check(first.downloaded==1 && await local.readAsString()=='initial' && !await File(sync.localPath(['Proba-32.docx'])).exists(),'selected only');
    final old=(await client.list(folder)).entries.single;
    await local.writeAsString('changed offline',flush:true);
    final second=await sync.sync();
    check(second.uploaded==1 && utf8.decode(await client.download(path))=='changed offline','offline edit uploaded');
    try{await client.putVersion(old,utf8.encode('stale'));throw StateError('stale');}on CloudException catch(e){check(e.kind==CloudErrorKind.exists,'stale PUT refused');}
    final head=(await client.list(folder)).entries.single;
    await client.putVersion(head,utf8.encode('remote change'));
    await local.writeAsString('local change',flush:true);
    final conflict=await sync.sync();
    check(conflict.issues.any((i)=>i.conflict) && await local.readAsString()=='local change' && utf8.decode(await client.download(path))=='remote change','conflict preserves both');
    await sync.unselect(folder);
    check((await sync.folders()).isEmpty && await local.exists(),'unselect without deletion');
  } on CloudException catch(e) {stderr.writeln('FAIL ${e.kind.name}');exitCode=1;}
  catch(e) {stderr.writeln('FAIL ${e.runtimeType}');exitCode=1;}
  finally {client.close();}
}
