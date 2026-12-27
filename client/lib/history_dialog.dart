import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'brand.dart';
import 'core.dart';
import 'drive_screen.dart' show formatDate, formatSize;
import 'history.dart';

String authorLine(FileVersion v) => switch ((v.author, v.coauthors)) {
  (null, _) => 'автор не записан',
  (final author?, []) => author,
  (final author?, final others) => '$author, ${others.join(', ')}',
};

/// Возвращает выбранную версию вместе с версией, которая была на экране текущей.
class HistoryDialog extends StatefulWidget {
  const HistoryDialog({
    super.key,
    required this.entry,
    required this.client,
    required this.first,
  });

  final CloudEntry entry;
  final CloudClient client;
  final FileHistory first;

  @override
  State<HistoryDialog> createState() => _HistoryDialogState();
}

class _HistoryDialogState extends State<HistoryDialog> {
  late final _versions = [...widget.first.versions];
  late int? _before = widget.first.before;
  bool _loading = false;
  String? _error;

  Future<void> _more() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.client.history(widget.entry, before: _before);
      if (!mounted) return;
      setState(() {
        _versions.addAll(page.versions);
        _before = page.before;
      });
    } on CloudException catch (error) {
      if (!mounted) return;
      setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    backgroundColor: Colors.white,
    insetPadding: const EdgeInsets.all(28),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    title: Text(
      'История версий: ${widget.entry.label}',
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
    ),
    content: SizedBox(
      width: 680,
      height: 420,
      child: ListView.separated(
        itemCount: _versions.length + 1,
        separatorBuilder: (_, _) => const Divider(height: 1),
        itemBuilder: (_, index) =>
            index < _versions.length ? _row(_versions[index]) : _footer(),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Закрыть'),
      ),
    ],
  );

  Widget _footer() => Padding(
    padding: const EdgeInsets.symmetric(vertical: 10),
    child: Column(
      children: [
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(error, style: const TextStyle(color: Brand.coral)),
          ),
        if (_before != null)
          OutlinedButton(
            key: const ValueKey('history-more'),
            onPressed: _loading ? null : _more,
            child: Text(_loading ? 'Загружаем…' : 'Показать более старые'),
          ),
      ],
    ),
  );

  Widget _row(FileVersion v) {
    final current = v.version == widget.first.head;
    final marks = [
      if (current) 'текущая',
      if (v.opened) 'до ваших правок',
      if (v.restored case final source?) 'возврат к версии $source',
    ].join(', ');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  marks.isEmpty
                      ? 'Версия ${v.version}'
                      : 'Версия ${v.version} · $marks',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${v.time == null ? 'время не записано' : formatDate(v.time)}'
                  ' · ${authorLine(v)} · ${formatSize(v.size)}',
                  style: const TextStyle(color: Brand.muted, fontSize: 13),
                ),
              ],
            ),
          ),
          if (widget.first.write && !current) ...[
            const SizedBox(width: 12),
            OutlinedButton(
              key: ValueKey('restore-${v.version}'),
              onPressed: () => Navigator.pop(context, v),
              child: const Text('Вернуть'),
            ),
          ],
        ],
      ),
    );
  }
}

Future<bool> askRestore(
  BuildContext context, {
  required String title,
  required String text,
  required String action,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): () =>
              Navigator.pop(context, false),
        },
        child: AlertDialog(
          backgroundColor: Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          title: Text(
            title,
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
          ),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Text(text, style: const TextStyle(height: 1.45)),
            ),
          ),
          actions: [
            TextButton(
              key: const ValueKey('restore-cancel'),
              autofocus: true,
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Отмена'),
            ),
            FilledButton(
              key: const ValueKey('restore-confirm'),
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      ),
    ) ??
    false;
