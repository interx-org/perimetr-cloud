/// Автономные папки: кнопка для панели диска и публичный API.
///
/// Подключение: один `OfflineManager(client)` на сеанс в State экрана диска,
/// `dispose()` вместе с ним и
/// `OfflineButton(key: ValueKey(path.join('/')), manager: m, folder: path)`.
library;

import 'package:material_ui/material_ui.dart';

import 'brand.dart';
import 'core.dart' show maxFileLabel;
import 'offline_manager.dart';
import 'offline_sync.dart';

export 'offline_manager.dart';
export 'offline_remote.dart';
export 'offline_sync.dart';

String _title(List<String> folder) =>
    folder.isEmpty ? 'Все файлы' : folder.join(' / ');

class OfflineButton extends StatelessWidget {
  const OfflineButton({super.key, required this.manager, required this.folder});

  final OfflineManager manager;

  /// Путь от корня DAV; пустой список — весь диск.
  final List<String> folder;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: manager,
    builder: (context, _) {
      final enabled = manager.isEnabled(folder);
      final attention =
          manager.error != null || (manager.report?.issues.isNotEmpty ?? false);
      final (icon, tooltip) = !manager.isAvailable
          ? (Icons.cloud_off_outlined, manager.error ?? 'Недоступно')
          : !enabled
          ? (Icons.download_for_offline_outlined, 'Хранить на компьютере')
          : manager.isBusy
          ? (Icons.sync, 'Синхронизация…')
          : attention
          ? (Icons.sync_problem, 'Синхронизация требует внимания')
          : (Icons.offline_pin, 'Папка хранится на компьютере');
      return IconButton(
        key: const ValueKey('offline'),
        tooltip: tooltip,
        color: enabled && attention && !manager.isBusy ? Brand.danger : null,
        onPressed: manager.isAvailable
            ? () => showDialog<void>(
                context: context,
                builder: (_) => _OfflineDialog(manager, folder),
              )
            : null,
        icon: Icon(icon),
      );
    },
  );
}

class _OfflineDialog extends StatefulWidget {
  const _OfflineDialog(this.manager, this.folder);

  final OfflineManager manager;
  final List<String> folder;

  @override
  State<_OfflineDialog> createState() => _OfflineDialogState();
}

class _OfflineDialogState extends State<_OfflineDialog> {
  bool _consent = false;
  int _shown = 50;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.manager,
    builder: (context, _) {
      final manager = widget.manager;
      final folder = widget.folder;
      final root = manager.rootOf(folder);
      return AlertDialog(
        title: Text(
          root == null ? 'Хранить на компьютере?' : 'Папка на компьютере',
        ),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _title(folder),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                const Text('Локальный путь:'),
                SelectableText(
                  manager.localPath(folder),
                  key: const ValueKey('offline-path'),
                  style: const TextStyle(color: Brand.muted),
                ),
                const SizedBox(height: 12),
                if (manager.error case final error?) ...[
                  Notice(error, isError: true),
                  const SizedBox(height: 12),
                ],
                if (root == null) ..._request() else ..._status(root),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Закрыть'),
          ),
          if (root == null)
            FilledButton(
              key: const ValueKey('offline-enable'),
              onPressed: _consent && !manager.isBusy
                  ? () => manager.enable(folder)
                  : null,
              child: const Text('Включить'),
            )
          else ...[
            if (root.length == folder.length)
              TextButton(
                key: const ValueKey('offline-disable'),
                onPressed: () {
                  setState(() => _consent = false);
                  manager.disable(folder);
                },
                child: const Text('Отключить'),
              ),
            OutlinedButton(
              key: const ValueKey('offline-reveal'),
              onPressed: () => manager.reveal(folder),
              child: const Text('Показать папку'),
            ),
            FilledButton(
              key: const ValueKey('offline-sync'),
              onPressed: manager.isBusy ? null : manager.syncNow,
              child: const Text('Синхронизировать'),
            ),
          ],
        ],
      );
    },
  );

  List<Widget> _request() => [
    const Text(
      'Файлы этой папки и всех вложенных папок будут скачаны и доступны без '
      'сети.\n\n'
      '• Копии не шифруются приложением. Их прочитает любой, у кого есть '
      'доступ к вашей учётной записи на этом компьютере, его диску или '
      'резервным копиям.\n'
      '• Копии остаются на диске после выхода, отключения папки и отзыва '
      'доступа. Удалить их можно только вручную.\n'
      '• Пока приложение открыто, изменения сохранённых файлов отправляются '
      'на сервер автоматически, также после перезапуска.\n'
      '• При конфликте обе версии остаются на месте, удаления не '
      'передаются.\n\n'
      'Файлы больше $maxFileLabel и с неподдерживаемыми именами пропускаются.',
    ),
    CheckboxListTile(
      key: const ValueKey('offline-consent'),
      contentPadding: EdgeInsets.zero,
      controlAffinity: ListTileControlAffinity.leading,
      value: _consent,
      onChanged: (value) => setState(() => _consent = value ?? false),
      title: const Text(
        'Понимаю риски и разрешаю хранить копии на этом компьютере',
      ),
    ),
  ];

  List<Widget> _status(List<String> root) {
    final manager = widget.manager;
    final report = manager.report;
    final last = manager.lastSync;
    // Показываем только относящееся к открытой папке.
    final issues = [
      for (final issue in report?.issues ?? const <OfflineIssue>[])
        if (offlineCovers(widget.folder, issue.path)) issue,
    ];
    return [
      if (root.length != widget.folder.length) ...[
        Text(
          'Включено вместе с папкой «${_title(root)}». '
          'Отключить можно в ней.',
        ),
        const SizedBox(height: 8),
      ],
      Text(
        manager.isBusy
            ? 'Синхронизация…'
            : last == null
            ? 'Синхронизации ещё не было.'
            : 'Последняя синхронизация: '
                  '${TimeOfDay.fromDateTime(last).format(context)}.',
      ),
      if (report != null)
        Text(
          'Все папки: без изменений ${report.current}, скачано '
          '${report.downloaded}, отправлено ${report.uploaded}.',
        ),
      const SizedBox(height: 8),
      Text('Выбрано: ${manager.folders.map(_title).join('; ')}'),
      if (issues.isNotEmpty) ...[
        const SizedBox(height: 12),
        const Text(
          'Требует внимания',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        for (final issue in issues.take(_shown))
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '${_title(issue.path)} — ${issue.message}',
              style: TextStyle(color: issue.conflict ? Brand.danger : null),
            ),
          ),
        if (issues.length > _shown) TextButton(
          onPressed: () => setState(() => _shown += 50),
          child: Text('Показать ещё (осталось ${issues.length - _shown})'),
        ),
      ],
      if (report != null && report.hiddenIssues > 0)
        Text('Не показано сообщений: ${report.hiddenIssues}.'),
    ];
  }
}
