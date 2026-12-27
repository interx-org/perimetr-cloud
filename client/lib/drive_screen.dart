import 'dart:io';
import 'offline.dart';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'brand.dart';
import 'core.dart';
import 'files_bridge.dart';
import 'history.dart';
import 'history_dialog.dart';

const _previewBytes = 1024 * 1024;
const _previewChars = 100000;
const _textExtensions = {
  'txt', 'md', 'csv', 'tsv', 'json', 'xml', 'yaml', 'yml', 'log', 'ini', //
  'conf', 'html', 'css', 'js', 'dart', 'py', 'sh', 'sql',
};

String formatSize(int? bytes) {
  if (bytes == null) return '—';
  if (bytes < 1024) return '$bytes Б';
  final kb = bytes / 1024;
  final (value, unit) = kb < 1024 ? (kb, 'КБ') : (kb / 1024, 'МБ');
  return '${value.toStringAsFixed(1).replaceAll('.', ',')} $unit';
}

String formatDate(DateTime? date) {
  if (date == null) return '—';
  final d = date.toLocal();
  String two(int n) => '$n'.padLeft(2, '0');
  return '${two(d.day)}.${two(d.month)}.${d.year} '
      '${two(d.hour)}:${two(d.minute)}';
}

class DriveScreen extends StatefulWidget {
  const DriveScreen({
    super.key,
    required this.client,
    required this.files,
    required this.initial,
    required this.org,
    required this.isQa,
    required this.onLogout,
    required this.onRevoked,
  });

  final CloudClient client;
  final FilesBridge files;
  final CloudListing initial;
  final String org;
  final bool isQa;
  final VoidCallback onLogout;
  final VoidCallback onRevoked;

  @override
  State<DriveScreen> createState() => _DriveScreenState();
}

class _DriveScreenState extends State<DriveScreen> {
  OfflineManager? _offline;
  static const _channel = MethodChannel('perimetr/office');
  static const _restoring = 'Возвращаем версию…';
  @override
  void initState() {
    super.initState();
    final client = widget.client;
    if (client is OfflineRemote) {
      _offline = OfflineManager(client, onRevoked: widget.onRevoked);
    }
    if (client is DavClient) {
      final target = client.warmTarget;
      if (target != null && widget.isQa && Platform.environment['PERIMETR_AB45']=='1') {
        _bench(target);
        return;
      }
      if (target != null) _channel.invokeMethod<bool>('warm', target).ignore();
    }
  }
  Future<void> _bench(Map<String,String> target) async {
    try {
      if(await _channel.invokeMethod<bool>('abInit')!=true) throw StateError('init');
      final entry = widget.initial.entries.singleWhere((e)=>e.name=='Proba-32.docx');
      if(entry.isFolder || entry.etag==null) throw StateError('fixture');
      final order = [1,1,1,1,1,1,1,1,1,1,1,1];
      for(int n=0;n<order.length;n++) {
        if(!mounted || _path.isNotEmpty || _transfer!=null) throw StateError('inactive');
        final disk=order[n]==1;
        if(await _channel.invokeMethod<bool>('abPick',disk)!=true) throw StateError('store');
        if(n.isEven && n<10) await _channel.invokeMethod<bool>('warm',target);
        final watch=Stopwatch()..start();
        while(n!=11 && await _channel.invokeMethod<bool>('abReady')!=true) {
          if(watch.elapsed.inSeconds>35) throw StateError('warm');
          await Future<void>.delayed(const Duration(milliseconds:100));
        }
        if(n!=11) await Future<void>.delayed(const Duration(milliseconds:600));
        if(!mounted || _path.isNotEmpty || _transfer!=null) throw StateError('inactive');
        final current=_listing!.entries.singleWhere((e)=>e.name==entry.name);
        if(current.etag!=entry.etag) throw StateError('changed');
        stderr.writeln('AB45 attempt=$n arm=${order[n]} wait=${watch.elapsedMilliseconds}');
        await _open(current);
        if(!mounted || _notice?.$2==true || _loadError!=null) throw StateError('open');
        stderr.writeln('AB45 closed=$n');
        if(n!=10) await Future<void>.delayed(const Duration(milliseconds:2600));
        if(n.isOdd && n<9) {
          if(await _channel.invokeMethod<bool>('abEnd')!=true) throw StateError('cleanup');
          stderr.writeln('AB45 removed=$n');
        }
      }
      stderr.writeln('AB45 complete=12');
    } catch (e) {
      stderr.writeln('AB45 stopped=1');
    } finally {
      final clean=await _channel.invokeMethod<bool>('abEnd');
      stderr.writeln('AB45 cleanup=${clean==true?1:0}');
    }
  }
  final _search = TextEditingController();
  late CloudListing? _listing = widget.initial;
  List<String> _path = const [];
  String? _loadError;
  String? _transfer;
  (String, bool)? _notice;
  int _generation = 0;
  String? _lastOfficeId;
  final _sinceOfficeClose = Stopwatch();

  String? _fileId(CloudEntry entry) => RegExp(r'^"([0-9a-f]{32})-[1-9][0-9]*"$')
      .firstMatch(entry.etag ?? '')?.group(1);

  @override
  void dispose() {
    _offline?.dispose();
    if (widget.client is DavClient) _channel.invokeMethod<void>('reset').ignore();
    _search.dispose();
    super.dispose();
  }

  Future<void> _load(List<String> path) async {
    final generation = ++_generation;
    setState(() {
      if (path.join('/') != _path.join('/')) _search.clear();
      _path = path;
      _listing = null;
      _loadError = null;
    });
    try {
      final listing = await widget.client.list(path);
      if (!mounted || generation != _generation) return;
      setState(() => _listing = listing);
    } on CloudException catch (error) {
      if (!mounted) return;
      if (error.kind == CloudErrorKind.unauthorized) return widget.onRevoked();
      if (generation != _generation) return;
      setState(() => _loadError = error.message);
    }
  }

  /// Общая обработка передачи: занятость, отзыв доступа и сообщения.
  Future<void> _run(String label, Future<String?> Function() action) async {
    if (_transfer != null) return;
    setState(() {
      _transfer = label;
      _notice = null;
    });
    (String, bool)? notice;
    try {
      final done = await action();
      if (done != null) notice = (done, false);
    } on CloudException catch (error) {
      if (!mounted) return;
      if (error.kind == CloudErrorKind.unauthorized) return widget.onRevoked();
      notice = (error.message, true);
    } on PlatformException catch (error) {
      notice = (
        error.code == 'too_large'
            ? 'Файл больше $maxFileLabel.'
            : error.code == 'exists'
            ? 'Файл с таким именем уже есть. Выберите другое имя.'
            : 'Системе не удалось обработать файл.',
        true,
      );
    } on MissingPluginException {
      notice = ('Системный диалог файлов недоступен.', true);
    }
    if (!mounted) return;
    setState(() {
      _transfer = null;
      _notice = notice;
    });
  }

  Future<void> _upload() {
    final folder = _path;
    return _run('Загружаем файл…', () async {
      final file = await widget.files.pick();
      if (file == null || !mounted) return null;
      await widget.client.upload(folder, file.name, file.data);
      if (mounted && folder.join('/') == _path.join('/')) await _load(folder);
      return 'Файл «${file.name}» загружен.';
    });
  }

  Future<void> _download(CloudEntry entry) => _run('Скачиваем файл…', () async {
    final data = await widget.client.download(entry.segments);
    if (!mounted) return null;
    final saved = await widget.files.save(entry.name, data);
    return saved ? 'Файл «${entry.label}» сохранён.' : null;
  });

  /// Вопрос внутри операции: она остаётся занятой, но индикатор не крутится.
  Future<T> _ask<T>(String next, Future<T> Function() question) async {
    setState(() => _transfer = '');
    final answer = await question();
    if (mounted) setState(() => _transfer = next);
    return answer;
  }

  static String _version(int number, DateTime? time) =>
      time == null ? 'версии $number' : 'версии $number от ${formatDate(time)}';

  /// «Вернуть как было до правок»: версия на момент последнего открытия.
  Future<void> _undoEdits(CloudEntry entry) => _run('Проверяем историю…', () async {
    final history = await widget.client.history(entry);
    final point = history.point;
    if (point == null) {
      return 'Сервер не записал, когда вы открывали «${entry.label}». Выберите версию в истории.';
    }
    if (point == history.head) return 'После вашего последнего открытия правок нет.';
    if (history.restored == point) return 'Документ уже возвращён к версии $point.';
    if (!mounted) return null;
    final opened = history.pointTime;
    final agreed = await _ask(_restoring, () => askRestore(context,
      title: 'Вернуть документ как было до правок?',
      text: 'Вернётся версия $point. Она была текущей, когда вы открыли документ'
          '${opened == null ? '' : ' ${formatDate(opened)}'}. '
          'Нынешняя версия ${history.head} останется в истории, к ней можно вернуться.',
      action: 'Вернуть'));
    return agreed ? _restore(entry, point, history.head) : null;
  });

  Future<void> _showHistory(CloudEntry entry) => _run('Загружаем историю…', () async {
    final history = await widget.client.history(entry);
    if (!mounted) return null;
    final chosen = await _ask('', () => showDialog<FileVersion>(context: context,
      builder: (_) => HistoryDialog(entry: entry, client: widget.client, first: history)));
    if (chosen == null || !mounted) return null;
    final agreed = await _ask(_restoring, () => askRestore(context,
      title: 'Вернуть документ к ${_version(chosen.version, chosen.time)}?',
      text: 'Нынешняя версия ${history.head} останется в истории, к ней можно вернуться.',
      action: 'Вернуть'));
    return agreed ? _restore(entry, chosen.version, history.head) : null;
  });

  /// Сервер сам проверяет права, закрытие редактора, версию и чужие правки.
  Future<String?> _restore(CloudEntry entry, int source, int head) async {
    var confirmed = false;
    // Только что закрытый редактор может ещё сдавать последнюю версию.
    var waits = _fileId(entry) == _lastOfficeId && _sinceOfficeClose.isRunning &&
        _sinceOfficeClose.elapsed.inSeconds < 20 ? 30 : 0;
    while (true) {
      if (!mounted) return null;
      final result = await widget.client.rollback(entry,
        source: source, expected: head, confirmed: confirmed);
      if (!mounted) return null;
      switch (result) {
        case RollbackDone(:final version):
          await _load(_path);
          return 'Версия $source возвращена. Теперь это версия $version. '
              'Версия $head осталась в истории.';
        case RollbackConflict():
          throw const CloudException(CloudErrorKind.exists,
            'Появилась новая версия документа. Ничего не изменено. Откройте историю и проверьте.');
        case RollbackEditing(:final names):
          if (waits-- > 0) {
            setState(() => _transfer = 'Ждём закрытия редактора…');
            await Future<void>.delayed(const Duration(milliseconds: 500));
            continue;
          }
          throw CloudException(CloudErrorKind.exists,
            'Документ открыт в редакторе${names.isEmpty ? '' : ': ${names.join(', ')}'}. '
            'Ничего не изменено. Закройте редактор и повторите.');
        case RollbackOthers(:final names, :final unknown):
          if (confirmed) throw errorForStatus(500);
          confirmed = await _ask(_restoring, () => askRestore(context,
            title: 'В документе есть чужие правки',
            text: '${names.isEmpty ? '' : 'После версии $source документ меняли: ${names.join(', ')}. '}'
                '${unknown == 0 ? '' : 'Версий без записанного автора: $unknown. '}'
                'Эти правки уйдут из текущей версии и останутся в истории.',
            action: 'Всё равно вернуть'));
          if (!confirmed) return null;
      }
    }
  }

  Future<void> _open(CloudEntry entry) async {
    if (entry.isFolder) return _load(entry.segments);
    if (RegExp(r'\.(docx|xlsx|pptx|pdf)$',caseSensitive:false).hasMatch(entry.name)) {
      final generation=_generation;
      final elapsed = Stopwatch()..start();
      return _run('Открываем ONLYOFFICE…',() async {
        final id = _fileId(entry);
        final recentlyClosed = id != null && id == _lastOfficeId &&
            _sinceOfficeClose.isRunning && _sinceOfficeClose.elapsed.inSeconds < 20;
        var selected = entry;
        var refreshedVersion = false;
        // Half-second turns shared by all refusals: the former eight-second bound.
        var waits = 16;
        while (true) {
          if (!mounted || generation != _generation) return null;
          var waitingForWriter = false;
          try {
            final args = await widget.client.office(selected);
            if (!mounted || generation != _generation) return null;
            if (widget.isQa) stderr.writeln('PERF32 tap_to_bridge_ms=${elapsed.elapsedMilliseconds}');
            final closed = await const MethodChannel('perimetr/office')
                .invokeMethod<bool>('open', args);
            if (closed != true) {
              throw const CloudException(CloudErrorKind.server, 'Не удалось открыть ONLYOFFICE.');
            }
            _lastOfficeId = id;
            _sinceOfficeClose..reset()..start();
            break;
          } on PlatformException catch (error) {
            if (error.code != 'OFFICE_START_REFUSED' || !recentlyClosed || waits == 0) {
              throw const CloudException(CloudErrorKind.server,
                'Редактор не открыл документ. Проверьте доступ и обновите папку.');
            }
            waitingForWriter = true;
          } on CloudException catch (error) {
            if (id == null || refreshedVersion || error.kind != CloudErrorKind.exists) rethrow;
            refreshedVersion = true;
          } on MissingPluginException {
            throw const CloudException(CloudErrorKind.server, 'В этой сборке нет встроенного ONLYOFFICE.');
          }
          // A stale ETag needs an immediate refresh. Only a busy writer needs time.
          if (!mounted || generation != _generation) return null;
          if (waitingForWriter) {
            setState(() => _transfer = 'Ждём завершения предыдущего сеанса…');
          }
          // Try again as soon as a new version is published. It may be a manual
          // save of a room that is still closing, so further refusals keep waiting.
          CloudEntry? current;
          do {
            if (waitingForWriter) {
              waits--;
              await Future<void>.delayed(const Duration(milliseconds: 500));
            }
            if (!mounted || generation != _generation) return null;
            final CloudListing latest;
            try {
              latest = await widget.client.list(_path);
            } on CloudException catch (error) {
              final passing = error.kind == CloudErrorKind.network || error.kind == CloudErrorKind.timeout;
              if (!waitingForWriter || waits == 0 || !passing) rethrow;
              continue;
            }
            if (!mounted || generation != _generation) return null;
            setState(() => _listing = latest);
            final same = latest.entries.where((e) => !e.isFolder && _fileId(e) == id &&
                e.segments.join('/') == entry.segments.join('/'));
            if (same.length != 1) throw errorForStatus(404);
            current = same.single;
          } while (waitingForWriter && waits > 0 && (current == null || current.etag == selected.etag));
          if (!waitingForWriter && current!.etag == selected.etag) {
            throw const CloudException(CloudErrorKind.exists, 'Не удалось подтвердить версию документа. Обновите папку.');
          }
          selected = current!;
        }
        if(mounted && generation==_generation) await _load(_path);
        return null;
      });
    }
    final download = await showDialog<bool>(
      context: context,
      builder: (_) => _FileDialog(
        entry: entry,
        client: widget.client,
        onRevoked: widget.onRevoked,
      ),
    );
    if (download == true && mounted) await _download(entry);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: LayoutBuilder(
      builder: (context, box) => Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: box.maxWidth < 720 ? 168 : 216,
            child: _Sidebar(
              org: widget.org,
              isQa: widget.isQa,
              onDisk: () => _load(const []),
              onLogout: widget.onLogout,
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 20, 24, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _breadcrumbs(),
                  const SizedBox(height: 14),
                  _toolbar(),
                  const SizedBox(height: 14),
                  if (_transfer case final label? when label.isNotEmpty) ...[
                    Text(label, style: const TextStyle(color: Brand.muted)),
                    const SizedBox(height: 6),
                    const LinearProgressIndicator(minHeight: 3),
                    const SizedBox(height: 12),
                  ],
                  if (_notice case (final text, final isError)?) ...[
                    Notice(
                      text,
                      isError: isError,
                      onClose: () => setState(() => _notice = null),
                    ),
                    const SizedBox(height: 12),
                  ],
                  Expanded(child: _content()),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _breadcrumbs() => SizedBox(
    height: 40,
    child: Align(
      alignment: Alignment.centerLeft,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        // Прокрутка от конца: текущая папка видна при глубокой вложенности.
        reverse: true,
        child: Row(
          children: [
            for (var i = 0; i <= _path.length; i++) ...[
              if (i > 0)
                const Icon(Icons.chevron_right, size: 20, color: Brand.muted),
              TextButton(
                key: ValueKey(i == 0 ? 'crumb-root' : 'crumb-$i'),
                onPressed: i == _path.length
                    ? null
                    : () => _load(_path.sublist(0, i)),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  minimumSize: const Size(0, 40),
                  disabledForegroundColor: Brand.ink,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 260),
                  child: Text(
                    i == 0 ? 'Все файлы' : _path[i - 1],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    ),
  );

  Widget _toolbar() => Row(
    children: [
      Expanded(
        child: TextField(
          key: const ValueKey('search'),
          controller: _search,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            hintText: 'Поиск в этой папке',
            prefixIcon: const Icon(Icons.search, size: 20),
            suffixIcon: _search.text.isEmpty
                ? null
                : IconButton(
                    onPressed: () => setState(_search.clear),
                    tooltip: 'Очистить поиск',
                    icon: const Icon(Icons.close, size: 18),
                  ),
          ),
        ),
      ),
      const SizedBox(width: 8),
      if (_offline != null) OfflineButton(key: ValueKey('offline:${_path.join('/')}'), manager: _offline!, folder: _path),
      IconButton(
        key: const ValueKey('refresh'),
        onPressed: () => _load(_path),
        tooltip: 'Обновить',
        icon: const Icon(Icons.refresh),
      ),
      const SizedBox(width: 8),
      Flexible(
        flex: 0,
        child: FilledButton.icon(
          key: const ValueKey('upload'),
          onPressed: _transfer == null ? _upload : null,
          icon: const Icon(Icons.upload, size: 18),
          label: const Text('Загрузить'),
        ),
      ),
    ],
  );

  Widget _content() {
    if (_loadError case final error?) {
      return _Message(
        icon: Icons.cloud_off_outlined,
        title: error,
        action: OutlinedButton(
          key: const ValueKey('retry'),
          onPressed: () => _load(_path),
          child: const Text('Повторить'),
        ),
      );
    }
    final listing = _listing;
    if (listing == null) {
      return const Center(
        child: CircularProgressIndicator(semanticsLabel: 'Загрузка списка'),
      );
    }
    final query = _search.text.trim().toLowerCase();
    final entries = listing.entries
        .where((entry) => entry.label.toLowerCase().contains(query))
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (listing.skipped > 0) ...[
          Notice(
            'Скрыто объектов с недопустимым путём: ${listing.skipped}.',
            isError: true,
          ),
          const SizedBox(height: 12),
        ],
        Expanded(
          child: entries.isEmpty
              ? _Message(
                  icon: query.isEmpty
                      ? Icons.folder_open_outlined
                      : Icons.search_off,
                  title: query.isEmpty ? 'Папка пуста' : 'Ничего не найдено',
                )
              : LayoutBuilder(
                  builder: (context, box) => Material(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(10),
                    clipBehavior: Clip.antiAlias,
                    child: ListView.separated(
                      itemCount: entries.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (_, index) => _EntryRow(
                        entry: entries[index],
                        wide: box.maxWidth >= 680,
                        onOpen: () => _open(entries[index]),
                        onDownload: _transfer == null
                            ? () => _download(entries[index])
                            : null,
                        onUndo: _transfer == null
                            ? () => _undoEdits(entries[index])
                            : null,
                        onHistory: _transfer == null
                            ? () => _showHistory(entries[index])
                            : null,
                      ),
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.org,
    required this.isQa,
    required this.onDisk,
    required this.onLogout,
  });

  final String org;
  final bool isQa;
  final VoidCallback onDisk;
  final VoidCallback onLogout;

  @override
  Widget build(BuildContext context) => Material(
    color: Brand.pine,
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              PerimetrMark(size: 34),
              SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Периметр\nОблако',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    height: 1.2,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 28),
          _item(
            icon: Icons.folder_outlined,
            text: 'Диск',
            onTap: onDisk,
            selected: true,
          ),
          const Spacer(),
          if (isQa) ...[const QaBadge(), const SizedBox(height: 10)],
          Text(
            org,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w600,
              height: 1.3,
            ),
          ),
          const SizedBox(height: 12),
          _item(
            key: const ValueKey('logout'),
            icon: Icons.logout,
            text: 'Выйти',
            onTap: onLogout,
          ),
        ],
      ),
    ),
  );

  Widget _item({
    Key? key,
    required IconData icon,
    required String text,
    required VoidCallback onTap,
    bool selected = false,
  }) => Material(
    key: key,
    color: selected ? Colors.white.withValues(alpha: .12) : Colors.transparent,
    borderRadius: BorderRadius.circular(8),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        child: Row(
          children: [
            Icon(icon, size: 20, color: Brand.mint),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _EntryRow extends StatelessWidget {
  const _EntryRow({
    required this.entry,
    required this.wide,
    required this.onOpen,
    required this.onDownload,
    required this.onUndo,
    required this.onHistory,
  });

  final CloudEntry entry;
  final bool wide;
  final VoidCallback onOpen;
  final VoidCallback? onDownload;
  final VoidCallback? onUndo;
  final VoidCallback? onHistory;

  @override
  Widget build(BuildContext context) {
    const muted = TextStyle(color: Brand.muted, fontSize: 13);
    final size = entry.isFolder ? 'Папка' : formatSize(entry.size);
    final date = formatDate(entry.modified);
    return InkWell(
      onTap: onOpen,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: [
            Icon(
              entry.isFolder ? Icons.folder : Icons.description_outlined,
              color: entry.isFolder ? Brand.coral : Brand.pine,
              size: 24,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  if (!wide)
                    Text(
                      entry.modified == null ? size : '$size, $date',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: muted,
                    ),
                ],
              ),
            ),
            if (wide) ...[
              const SizedBox(width: 16),
              SizedBox(
                width: 150,
                child: Text(date, maxLines: 1, style: muted),
              ),
              SizedBox(
                width: 90,
                child: Text(
                  size,
                  maxLines: 1,
                  textAlign: TextAlign.right,
                  style: muted,
                ),
              ),
              const SizedBox(width: 8),
            ],
            SizedBox.square(
              dimension: 40,
              child: entry.isFolder
                  ? const Icon(Icons.chevron_right, color: Brand.muted)
                  : IconButton(
                      onPressed: onDownload,
                      tooltip: 'Скачать',
                      icon: const Icon(Icons.download, size: 20),
                    ),
            ),
            SizedBox.square(
              dimension: 40,
              child: entry.isFolder
                  ? null
                  : PopupMenuButton<VoidCallback>(
                      key: ValueKey('more-${entry.name}'),
                      enabled: onUndo != null,
                      tooltip: 'Версии',
                      icon: const Icon(Icons.more_vert, size: 20),
                      onSelected: (action) => action(),
                      itemBuilder: (_) => [
                        if (onUndo case final undo?)
                          PopupMenuItem(value: undo, child: const Text('Вернуть как было до правок')),
                        if (onHistory case final history?)
                          PopupMenuItem(value: history, child: const Text('История версий')),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({required this.icon, required this.title, this.action});

  final IconData icon;
  final String title;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      child: Column(
        children: [
          Icon(icon, size: 44, color: Brand.muted),
          const SizedBox(height: 14),
          Text(
            title,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 16, height: 1.4),
          ),
          if (action case final action?) ...[
            const SizedBox(height: 16),
            action,
          ],
        ],
      ),
    ),
  );
}

class _FileDialog extends StatefulWidget {
  const _FileDialog({
    required this.entry,
    required this.client,
    required this.onRevoked,
  });

  final CloudEntry entry;
  final CloudClient client;
  final VoidCallback onRevoked;

  @override
  State<_FileDialog> createState() => _FileDialogState();
}

class _FileDialogState extends State<_FileDialog> {
  bool _loading = false;
  bool _truncated = false;
  String? _text;
  String _status = '';

  @override
  void initState() {
    super.initState();
    final name = widget.entry.name.toLowerCase();
    final size = widget.entry.size;
    if (!name.contains('.') ||
        !_textExtensions.contains(name.split('.').last)) {
      _status = 'Для этого типа файла просмотр недоступен.';
    } else if (size != null && size > _previewBytes) {
      _status = 'Просмотр доступен для текстов до 1 МБ.';
    } else {
      _loading = true;
      _load();
    }
  }

  Future<void> _load() async {
    String? text;
    var status = '';
    try {
      final Uint8List data = await widget.client.download(
        widget.entry.segments,
        limit: _previewBytes,
      );
      text = utf8.decode(data);
      if (text.length > _previewChars) {
        var end = _previewChars;
        // Не разрезаем суррогатную пару.
        if ((text.codeUnitAt(end - 1) & 0xFC00) == 0xD800) end--;
        text = text.substring(0, end);
        _truncated = true;
      }
      if (text.isEmpty) status = 'Файл пуст.';
    } on CloudException catch (error) {
      if (!mounted) return;
      if (error.kind == CloudErrorKind.unauthorized) return widget.onRevoked();
      status = error.kind == CloudErrorKind.tooLarge
          ? 'Просмотр доступен для текстов до 1 МБ.'
          : error.message;
    } on FormatException {
      status = 'Просмотр недоступен: текст не в кодировке UTF-8.';
    }
    if (!mounted) return;
    setState(() {
      _loading = false;
      _text = text;
      _status = status;
    });
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    final text = _text;
    return AlertDialog(
      backgroundColor: Colors.white,
      insetPadding: const EdgeInsets.all(28),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      title: Text(
        entry.label,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
      ),
      content: SizedBox(
        width: 680,
        height: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Размер: ${formatSize(entry.size)}. '
              'Изменён: ${formatDate(entry.modified)}.',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Brand.muted, fontSize: 13),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: Brand.paper,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: _loading
                    ? const Center(
                        child: CircularProgressIndicator(
                          semanticsLabel: 'Загрузка текста',
                        ),
                      )
                    : text == null || text.isEmpty
                    ? _Message(icon: Icons.description_outlined, title: _status)
                    : SingleChildScrollView(
                        padding: const EdgeInsets.all(16),
                        child: SelectableText(
                          text,
                          style: const TextStyle(fontSize: 14, height: 1.5),
                        ),
                      ),
              ),
            ),
            if (_truncated)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text(
                  'Показано начало файла. Скачайте его, чтобы увидеть всё.',
                  style: TextStyle(color: Brand.muted, fontSize: 13),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Закрыть'),
        ),
        FilledButton(
          key: const ValueKey('preview-download'),
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Скачать'),
        ),
      ],
    );
  }
}
