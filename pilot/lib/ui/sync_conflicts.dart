import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../sync/revisions.dart';
import '../sync/session.dart';

/// Просмотр локальных конфликтов без пароля и подключения к сети.
final class SyncConflictsPage extends StatefulWidget {
  final SyncSession session;

  const SyncConflictsPage({super.key, required this.session});

  @override
  State<SyncConflictsPage> createState() => _SyncConflictsPageState();
}

final class _SyncConflictsPageState extends State<SyncConflictsPage> {
  ConflictInspection? _inspection;
  bool _busy = false;
  bool _committing = false;
  bool _completed = false;
  bool _closing = false;
  String? _notice;
  int _request = 0;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(covariant SyncConflictsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.session, widget.session)) {
      _request++;
      _inspection = null;
      _busy = false;
      _committing = false;
      _notice = null;
      _refresh();
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _close() {
    if (_committing || _closing) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    _closing = true;
    _request++;
    Navigator.of(context).pop<bool>(_completed);
  }

  Future<void> _refresh({String? notice}) async {
    if (_busy || _closing) return;
    final request = ++_request;
    setState(() {
      _busy = true;
      _notice = notice;
      _inspection = null;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    final result = await widget.session.inspectConflicts();
    if (!mounted || request != _request) return;
    setState(() {
      _inspection = result;
      _busy = false;
    });
  }

  Future<void> _choose(SyncConflict conflict, Revision revision) async {
    if (_busy || _closing) return;
    final request = ++_request;
    final session = widget.session;
    setState(() => _busy = true);
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): () =>
              Navigator.pop(context, false),
        },
        child: FocusTraversalGroup(
          child: AlertDialog(
            scrollable: true,
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 24,
            ),
            title: Text(
              revision.deleted
                  ? 'Подтвердить удаление?'
                  : 'Сохранить эту версию целиком?',
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_title(revision)),
                const SizedBox(height: 8),
                SelectableText('Ревизия: ${revision.id}'),
                const SizedBox(height: 12),
                Text(
                  revision.deleted
                      ? 'На этом устройстве запись будет отмечена как удалённая.'
                      : 'Все поля будут взяты из выбранной версии.',
                ),
                if (conflict.entityType == 'list' && revision.deleted) ...[
                  const SizedBox(height: 8),
                  const Text('Задачи из этого списка останутся без списка.'),
                ],
                if (_missingList(conflict, revision)) ...[
                  const SizedBox(height: 8),
                  const Text(
                    'Указанный список недоступен. Задача останется без списка.',
                  ),
                ],
                const SizedBox(height: 8),
                Text(
                  'Все версии (${conflict.headIds.length}) останутся в истории. Изменения будут отправлены только после запуска синхронизации вручную.',
                ),
              ],
            ),
            actionsOverflowButtonSpacing: 8,
            actions: [
              TextButton(
                autofocus: true,
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Отмена'),
              ),
              FilledButton(
                style: revision.deleted
                    ? FilledButton.styleFrom(
                        backgroundColor: Theme.of(context).colorScheme.error,
                        foregroundColor: Theme.of(context).colorScheme.onError,
                      )
                    : null,
                onPressed: () => Navigator.pop(context, true),
                child: Text(
                  revision.deleted
                      ? 'Подтвердить удаление'
                      : 'Сохранить версию',
                  textAlign: TextAlign.center,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || request != _request) return;
    if (confirmed != true) {
      setState(() => _busy = false);
      return;
    }
    setState(() => _committing = true);
    final result = await session.chooseConflict(
      datasetId: conflict.datasetId,
      entityType: conflict.entityType,
      entityId: conflict.entityId,
      selectedRevisionId: revision.id,
      expectedHeadIds: conflict.headIds,
    );
    if (!mounted || request != _request) return;
    final notice = switch (result) {
      ConflictChoiceResult.resolved =>
        'Версия сохранена на устройстве. Чтобы отправить изменения, запустите синхронизацию вручную.',
      ConflictChoiceResult.stale =>
        'Версии изменились или есть несохранённые правки, которые можно потерять. Сравните актуальные версии и повторите выбор.',
      ConflictChoiceResult.unavailable =>
        'Привязка к набору данных недоступна или изменилась.',
      ConflictChoiceResult.busy =>
        'Уже идёт синхронизация. Дождитесь её завершения и повторите попытку.',
      ConflictChoiceResult.failed =>
        'Не удалось проверить и сохранить выбранную версию. Проверьте доступ к хранилищу и возможность создать копию для восстановления.',
    };
    if (result == ConflictChoiceResult.resolved) _completed = true;
    _committing = false;
    _busy = false;
    await _refresh(notice: notice);
  }

  @override
  Widget build(BuildContext context) {
    final inspection = _inspection;
    final conflicts = inspection?.conflicts ?? const <SyncConflict>[];
    final message = switch (inspection?.status) {
      ConflictInspectionStatus.ready =>
        conflicts.isEmpty
            ? 'На этом устройстве нет конфликтующих версий.'
            : null,
      ConflictInspectionStatus.unavailable =>
        'Для просмотра конфликтов подключите набор данных, которому соответствует локальная история изменений.',
      ConflictInspectionStatus.busy =>
        'Уже идёт синхронизация. Обновите список после её завершения.',
      ConflictInspectionStatus.failed =>
        'Не удалось проверить локальную историю изменений. Просмотр конфликтов недоступен.',
      null => null,
    };
    final compact = MediaQuery.sizeOf(context).width < 400;
    return PopScope<bool>(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _close();
      },
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _close},
        child: FocusTraversalGroup(
          child: Scaffold(
            appBar: AppBar(
              automaticallyImplyLeading: false,
              leading: IconButton(
                tooltip: 'Назад',
                onPressed: _committing ? null : _close,
                icon: const BackButtonIcon(),
              ),
              titleSpacing: compact ? 4 : 16,
              title: Text(
                compact ? 'Конфликты' : 'Конфликты синхронизации',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              actions: [
                IconButton(
                  tooltip: 'Обновить локальные версии',
                  onPressed: _busy ? null : () => _refresh(),
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
            body: SafeArea(
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1050),
                  child: Scrollbar(
                    controller: _scroll,
                    child: ListView.builder(
                      controller: _scroll,
                      padding: EdgeInsets.all(compact ? 8 : 12),
                      itemCount: conflicts.length + 1,
                      itemBuilder: (context, index) {
                        if (index == 0) {
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (_busy) const LinearProgressIndicator(),
                              const SizedBox(height: 12),
                              const Text(
                                'Сравните версии целиком. Поля с различиями выделены. Выбранная версия сохранится на устройстве, а все предыдущие останутся в истории.',
                              ),
                              if (_notice != null) ...[
                                const SizedBox(height: 12),
                                Semantics(
                                  liveRegion: true,
                                  child: Text(_notice!),
                                ),
                              ],
                              if (message != null) ...[
                                const SizedBox(height: 20),
                                Semantics(
                                  liveRegion: true,
                                  child: Text(message),
                                ),
                              ],
                              const SizedBox(height: 12),
                            ],
                          );
                        }
                        final conflict = conflicts[index - 1];
                        return _ConflictCard(
                          key: ValueKey(
                            '${conflict.datasetId}/${conflict.entityType}/${conflict.entityId}/${conflict.headIds.join(',')}',
                          ),
                          conflict: conflict,
                          onChoose: _busy
                              ? null
                              : (revision) => _choose(conflict, revision),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

String _title(Revision revision) {
  final row = revision.payload;
  final value = revision.entityType == 'list'
      ? row['name']
      : row['title'] ?? row['name'];
  if (value is String && value.trim().isNotEmpty) return value;
  return revision.entityType == 'list'
      ? 'Список без названия'
      : 'Задача без названия';
}

bool _missingList(SyncConflict conflict, Revision revision) {
  final id = revision.payload['list_id'];
  return revision.entityType == 'task' &&
      !revision.deleted &&
      id is String &&
      !conflict.listNames.containsKey(id);
}

const _labels = <String, String>{
  'name': 'Название',
  'title': 'Заголовок',
  'content': 'Содержимое',
  'description': 'Описание',
  'notes': 'Заметки',
  'date': 'Дата',
  'due_date': 'Срок выполнения',
  'due_at': 'Дата и время выполнения',
  'start_date': 'Дата начала',
  'priority': 'Приоритет',
  'subtasks': 'Подзадачи',
  'checklist': 'Чек-лист',
  'list_id': 'Список',
  'tags': 'Метки',
  'completed': 'Выполнено',
  'is_completed': 'Выполнено',
  'deleted': 'Признак удаления в данных',
};

String _label(String key, String type) {
  if (key == 'name' && type == 'list') return 'Название списка';
  if (key == 'name' && type == 'task') return 'Название задачи';
  return _labels[key] ?? 'Поле «$key»';
}

Object? _ordered(Object? value) {
  if (value is Map<String, Object?>) {
    return <String, Object?>{
      for (final key in value.keys.toList()..sort()) key: _ordered(value[key]),
    };
  }
  if (value is List) return value.map(_ordered).toList();
  return value;
}

String _comparison(Revision revision, String key) {
  if (!revision.payload.containsKey(key)) return 'absent';
  return jsonEncode(_ordered(revision.payload[key]));
}

String _display(SyncConflict conflict, Revision revision, String key) {
  final row = revision.payload;
  if (!row.containsKey(key)) return 'Поле отсутствует';
  final value = row[key];
  if (key == 'list_id') {
    if (value == null) return 'Без списка';
    final name = conflict.listNames[value];
    return name == null ? 'Список недоступен\n$value' : '$name\n$value';
  }
  if (value == null) return 'Не задано';
  if (value is bool) return value ? 'Да' : 'Нет';
  if (value is String) {
    if (value.isEmpty) return 'Пустая строка';
    if (value.trim() != value) return jsonEncode(value);
    return value;
  }
  if (value is List || value is Map) {
    return const JsonEncoder.withIndent('  ').convert(_ordered(value));
  }
  return jsonEncode(value);
}

final class _ConflictCard extends StatelessWidget {
  final SyncConflict conflict;
  final ValueChanged<Revision>? onChoose;

  const _ConflictCard({super.key, required this.conflict, this.onChoose});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final heads = conflict.heads;
    final keys = <String>{
      for (final revision in heads) ...revision.payload.keys,
    }..remove('id');
    final orderedKeys = <String>[
      for (final key in _labels.keys)
        if (keys.contains(key)) key,
      ...(keys.where((key) => !_labels.containsKey(key)).toList()..sort()),
    ];
    final different = <String>{
      for (final key in orderedKeys)
        if (heads.map((revision) => _comparison(revision, key)).toSet().length >
            1)
          key,
    };
    final deletionDiffers =
        heads.map((head) => head.deleted).toSet().length > 1;
    final fields = <String>[
      ...orderedKeys.where(different.contains),
      ...orderedKeys.where((key) => !different.contains(key)),
    ];
    return Card(
      margin: const EdgeInsets.only(bottom: 16),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${conflict.entityType == 'list' ? 'Список' : 'Задача'} · Версий: ${heads.length}',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 4),
            SelectableText(conflict.entityId, style: theme.textTheme.bodySmall),
            const SizedBox(height: 12),
            LayoutBuilder(
              builder: (context, constraints) {
                final wide =
                    constraints.maxWidth >= 680 &&
                    MediaQuery.textScalerOf(context).scale(16) <= 24;
                final width = wide
                    ? (constraints.maxWidth - 12) / 2
                    : constraints.maxWidth;
                return Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    for (var index = 0; index < heads.length; index++)
                      SizedBox(
                        width: width,
                        child: FocusTraversalGroup(
                          child: _VersionCard(
                            conflict: conflict,
                            revision: heads[index],
                            number: index + 1,
                            fields: fields,
                            different: different,
                            deletionDiffers: deletionDiffers,
                            onChoose: onChoose,
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

final class _VersionCard extends StatelessWidget {
  final SyncConflict conflict;
  final Revision revision;
  final int number;
  final List<String> fields;
  final Set<String> different;
  final bool deletionDiffers;
  final ValueChanged<Revision>? onChoose;

  const _VersionCard({
    required this.conflict,
    required this.revision,
    required this.number,
    required this.fields,
    required this.different,
    required this.deletionDiffers,
    required this.onChoose,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Версия $number', style: theme.textTheme.titleSmall),
            const SizedBox(height: 6),
            SelectableText(
              _title(revision),
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            SelectableText(
              'Ревизия: ${revision.id}\nУстройство: ${revision.deviceId}',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 10),
            _Field(
              label: 'Состояние',
              value: revision.deleted ? 'Удалено' : 'Не удалено',
              changed: deletionDiffers,
            ),
            for (final key in fields)
              _Field(
                label: _label(key, revision.entityType),
                value: _display(conflict, revision, key),
                changed: different.contains(key),
              ),
            if (_missingList(conflict, revision))
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  'Указанный список недоступен. Задача останется без списка.',
                ),
              ),
            const SizedBox(height: 8),
            if (revision.deleted)
              OutlinedButton(
                style: OutlinedButton.styleFrom(foregroundColor: colors.error),
                onPressed: onChoose == null ? null : () => onChoose!(revision),
                child: Text(
                  'Оставить удалённой (версия $number)',
                  textAlign: TextAlign.center,
                ),
              )
            else
              FilledButton.tonal(
                onPressed: onChoose == null ? null : () => onChoose!(revision),
                child: Text(
                  'Сохранить версию $number целиком',
                  textAlign: TextAlign.center,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

final class _Field extends StatelessWidget {
  final String label;
  final String value;
  final bool changed;

  const _Field({
    required this.label,
    required this.value,
    required this.changed,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: changed ? colors.secondaryContainer : null,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            changed ? '$label · есть различия' : label,
            style: theme.textTheme.labelLarge?.copyWith(
              color: changed
                  ? colors.onSecondaryContainer
                  : colors.onSurfaceVariant,
              fontWeight: changed ? FontWeight.bold : FontWeight.normal,
            ),
          ),
          const SizedBox(height: 4),
          SelectableText(
            value,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: changed ? colors.onSecondaryContainer : colors.onSurface,
            ),
          ),
        ],
      ),
    );
  }
}
