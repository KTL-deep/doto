import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../data/task_store.dart';
import '../platform/backup_files.dart';

class BackupDialog extends StatefulWidget {
  const BackupDialog({
    super.key,
    required this.store,
    required this.recoveryDirectory,
    this.android = false,
    this.files = const BackupFiles(),
  });

  final TaskStore store;
  final Directory recoveryDirectory;
  final bool android;
  final BackupFiles files;

  @override
  State<BackupDialog> createState() => _BackupDialogState();
}

class _BackupDialogState extends State<BackupDialog> {
  bool _busy = false;
  bool _error = false;
  String? _message;
  String? _input;
  int _tasks = 0;
  int _lists = 0;

  Future<void> _perform(Future<void> Function() action, String failure) async {
    if (_busy || !mounted) return;
    setState(() {
      _busy = true;
      _message = null;
      _error = false;
    });
    try {
      await action();
    } catch (_) {
      if (mounted) {
        setState(() {
          _message = failure;
          _error = true;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _export() => _perform(() async {
    final text = await widget.store.exportBackup();
    if (!mounted) return;
    final saved = await widget.files.save(text);
    if (mounted && saved) {
      setState(() => _message = 'Резервная копия сохранена.');
    }
  }, 'Не удалось сохранить резервную копию.');

  Future<void> _preview() => _perform(() async {
    final input = await widget.files.read();
    if (!mounted || input == null) return;
    final summary = await widget.store.restoreBackup(input, apply: false);
    if (!mounted) return;
    setState(() {
      _input = input;
      _tasks = summary.tasks;
      _lists = summary.lists;
    });
  }, 'Не удалось прочитать резервную копию. Проверьте файл и его формат.');

  Future<void> _saveRecovery() async {
    final text = await widget.store.exportBackup();
    final root = widget.recoveryDirectory;
    await root.create(recursive: true);
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const FileSystemException('Recovery directory unavailable');
    }
    final directory = await root.createTemp('restore-');
    final file = File(p.join(directory.path, 'before-restore.json'));
    await file.create(exclusive: true);
    await file.writeAsBytes(utf8.encode(text), flush: true);
    final verified = await file.readAsString(encoding: utf8);
    if (verified != text) {
      throw const FileSystemException('Recovery verification failed');
    }
    await widget.store.restoreBackup(verified, apply: false);
  }

  Future<void> _restore() async {
    final input = _input;
    if (input == null || _busy) return;
    await _perform(() async {
      try {
        await _saveRecovery();
      } catch (_) {
        if (mounted) {
          setState(() {
            _error = true;
            _message =
                'Не удалось сохранить и проверить копию текущих данных. Восстановление отменено.';
          });
        }
        return;
      }
      if (!mounted) return;
      await widget.store.restoreBackup(input, apply: true);
      if (mounted) Navigator.of(context).pop(true);
    }, 'Не удалось восстановить данные из файла.');
  }

  void _cancelPreview() {
    if (_busy) return;
    setState(() {
      _input = null;
      _message = null;
      _error = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final preview = _input != null;
    final colors = Theme.of(context).colorScheme;
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        scrollable: true,
        title: Text(preview ? 'Восстановить данные?' : 'Резервная копия'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (preview) ...[
                Text('Задач в файле: $_tasks'),
                Text('Списков в файле: $_lists'),
                const SizedBox(height: 16),
                const Text(
                  'Все текущие задачи и списки будут заменены данными из файла. Перед заменой DoTo сохранит копию текущих данных в папке восстановления приложения.',
                ),
                if (widget.android) ...[
                  const SizedBox(height: 12),
                  const Text(
                    'Напоминания хранятся только на этом устройстве. При замене данных DoTo отменит напоминания для текущих задач.',
                  ),
                ],
              ] else ...[
                const Text(
                  'Сохраните задачи и списки в файл или выберите ранее созданную копию.',
                ),
                const SizedBox(height: 20),
                FilledButton.icon(
                  onPressed: _busy ? null : _export,
                  icon: const Icon(Icons.file_upload_outlined),
                  label: const Text('Экспорт'),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: _busy ? null : _preview,
                  icon: const Icon(Icons.file_download_outlined),
                  label: const Text('Восстановить из файла'),
                ),
              ],
              if (_busy) ...[
                const SizedBox(height: 16),
                const LinearProgressIndicator(
                  semanticsLabel: 'Выполняется операция',
                ),
              ],
              if (_message != null) ...[
                const SizedBox(height: 16),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    _message!,
                    style: TextStyle(
                      color: _error ? colors.error : colors.onSurface,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy
                ? null
                : preview
                ? _cancelPreview
                : () => Navigator.of(context).pop(false),
            child: Text(preview ? 'Отмена' : 'Закрыть'),
          ),
          if (preview)
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: colors.error,
                foregroundColor: colors.onError,
              ),
              onPressed: _busy ? null : _restore,
              child: const Text('Заменить данные'),
            ),
        ],
      ),
    );
  }
}
