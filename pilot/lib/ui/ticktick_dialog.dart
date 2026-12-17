import 'package:flutter/material.dart';

import '../data/task_store.dart';
import '../io/ticktick_import.dart';
import '../platform/backup_files.dart';

class TickTickDialog extends StatefulWidget {
  const TickTickDialog({super.key, required this.store, this.chooseCsv});

  final TaskStore store;
  final Future<String?> Function()? chooseCsv;

  @override
  State<TickTickDialog> createState() => _TickTickDialogState();
}

class _TickTickDialogState extends State<TickTickDialog> {
  bool _busy = false;
  String? _error;
  TickImportResult? _summary;
  int _parserWarnings = 0;
  Future<TickImportResult> Function()? _commit;

  Future<void> _perform(Future<void> Function() action, String failure) async {
    if (!mounted || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (_) {
      if (mounted) setState(() => _error = failure);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _choose() => _perform(
    () async {
      final choose = widget.chooseCsv ?? const BackupFiles().readCsv;
      final csv = await choose();
      if (!mounted || csv == null) return;
      if (widget.chooseCsv != null) BackupFiles.validateText(csv);
      if (csv.trim().isEmpty) throw const FormatException();
      final preview = parseTickTickCsv(csv);
      final store = widget.store;
      final summary = await store.importTickTick(preview, apply: false);
      if (!mounted) return;
      setState(() {
        _summary = summary;
        _parserWarnings = preview.warnings.length;
        _commit = () => store.importTickTick(preview, apply: true);
      });
    },
    'Не удалось прочитать CSV. Проверьте формат экспорта TickTick, кодировку UTF-8 и размер файла до 8 МиБ.',
  );

  Future<void> _confirm() async {
    final commit = _commit;
    if (_busy || commit == null || (_summary?.imported ?? 0) == 0) return;
    await _perform(() async {
      await commit();
      if (mounted) Navigator.of(context).pop(true);
    }, 'Не удалось импортировать задачи. Попробуйте ещё раз.');
  }

  void _back() {
    if (_busy) return;
    if (_summary == null) {
      Navigator.of(context).pop(false);
      return;
    }
    setState(() {
      _summary = null;
      _commit = null;
      _parserWarnings = 0;
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final summary = _summary;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        scrollable: true,
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        title: Text(
          summary == null ? 'Импорт из TickTick' : 'Проверка импорта',
        ),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (summary == null) ...[
                const Text(
                  'Выберите CSV-файл экспорта TickTick в кодировке UTF-8 размером до 8 МиБ.',
                ),
                const SizedBox(height: 12),
                const Text(
                  'Сначала DoTo покажет результат проверки. До подтверждения данные не изменятся.',
                ),
              ] else ...[
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: colors.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Новых задач: ${summary.imported}',
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 4),
                        Text('Новых списков: ${summary.lists}'),
                        Text('Дубликатов: ${summary.duplicates}'),
                        Text('Пропущено строк: ${summary.skipped}'),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                if (summary.imported == 0) ...[
                  const Text('Нет новых задач для импорта.'),
                  const SizedBox(height: 12),
                ],
                Text('Предупреждений при разборе CSV: $_parserWarnings'),
                if (_parserWarnings > 0)
                  const Text(
                    'Некоторые значения не удалось распознать полностью. Проверьте исходный файл перед импортом.',
                  ),
                if (summary.warnings.isNotEmpty)
                  Text(
                    'Предупреждений о неподдерживаемых полях: ${summary.warnings.length}',
                  ),
              ],
              const SizedBox(height: 16),
              Text('Что переносится', style: theme.textTheme.titleSmall),
              const SizedBox(height: 4),
              const Text(
                'Название, заметки, список, срок и время, приоритет, теги и статус выполнения.',
              ),
              const SizedBox(height: 12),
              Text('Что не переносится', style: theme.textTheme.titleSmall),
              const SizedBox(height: 4),
              const Text(
                'Подзадачи, чек-листы, напоминания, повторы и вложения.',
              ),
              const SizedBox(height: 16),
              const Text(
                'Импорт выполняется на устройстве без сети. Добавляются только новые задачи и списки. Дубликаты пропускаются. Существующие данные и история не изменяются.',
              ),
              if (_busy) ...[
                const SizedBox(height: 16),
                LinearProgressIndicator(
                  semanticsLabel: summary == null
                      ? 'Проверка файла'
                      : 'Импорт задач',
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 16),
                Semantics(
                  liveRegion: true,
                  child: Text(_error!, style: TextStyle(color: colors.error)),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : _back,
            child: Text(summary == null ? 'Закрыть' : 'Назад'),
          ),
          if (summary == null)
            FilledButton.icon(
              onPressed: _busy ? null : _choose,
              icon: const Icon(Icons.file_open_outlined),
              label: const Text('Выбрать CSV'),
            )
          else
            FilledButton(
              onPressed: _busy || summary.imported == 0 ? null : _confirm,
              child: const Text('Импортировать'),
            ),
        ],
      ),
    );
  }
}
