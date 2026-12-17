part of 'task_store.dart';

/// Counts describe the proposed inserts for a preview and the committed inserts
/// for an applied import. Duplicates are counted separately from invalid rows.
class TickImportResult {
  final int imported;
  final int skipped;
  final int duplicates;
  final int lists;
  final List<String> warnings;

  const TickImportResult({
    required this.imported,
    required this.skipped,
    required this.duplicates,
    required this.lists,
    this.warnings = const <String>[],
  });
}

class _TickImport {
  static const int _maxText = 65536;
  static const int _maxTags = 256;

  // A fixed UUID namespace reserved for DoTo's TickTick importer.
  static const List<int> _namespace = <int>[
    0x7d,
    0x8c,
    0x91,
    0x3a,
    0x4e,
    0x35,
    0x4a,
    0x88,
    0x9f,
    0x16,
    0x24,
    0x71,
    0x8d,
    0x55,
    0x6b,
    0x02,
  ];

  static String _uuid(String name) {
    final bytes = sha1
        .convert(<int>[..._namespace, ...utf8.encode(name)])
        .bytes
        .take(16)
        .toList();
    bytes[6] = (bytes[6] & 0x0f) | 0x50;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    return TaskStore._formatId(bytes);
  }

  static String _normalize(String value) =>
      value.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();

  static String _listKey(String name) {
    final key = name.trim().toLowerCase();
    return key == 'inbox' || key == 'default' ? '' : key;
  }

  static String _date(DateTime due) =>
      '${due.year.toString().padLeft(4, '0')}-'
      '${due.month.toString().padLeft(2, '0')}-'
      '${due.day.toString().padLeft(2, '0')}';

  static int? _priority(TickPriority value) {
    switch (value) {
      case TickPriority.none:
        return null;
      case TickPriority.low:
        return 1;
      case TickPriority.medium:
        return 2;
      case TickPriority.high:
        return 3;
    }
  }

  static String _header(Object? value) => (value ?? '')
      .toString()
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[\s_-]+'), '');

  static bool _validStatus(String raw, TickStatus parsed) {
    switch (raw.trim().toLowerCase()) {
      case '':
        // The parser resolves blank status using its documented fallback.
        return true;
      case '0':
      case 'normal':
      case 'active':
      case 'open':
      case 'incomplete':
        return parsed == TickStatus.active;
      case '1':
      case '2':
      case 'completed':
      case 'complete':
      case 'done':
        // Never reinterpret an unrecognized numeric state as active.
        return parsed == TickStatus.completed;
      default:
        return false;
    }
  }

  static void _collectWarnings(
    Map<String, String> fields,
    Set<String> warnings,
  ) {
    const unsupported = <String, String>{
      'parentid': 'Subtasks are not imported.',
      'parenttaskid': 'Subtasks are not imported.',
      'subtasks': 'Subtasks are not imported.',
      'checklist': 'Subtasks are not imported.',
      'items': 'Subtasks are not imported.',
      'reminder': 'Reminders are not imported.',
      'reminders': 'Reminders are not imported.',
      'repeat': 'Repeat rules are not imported.',
      'repeatrule': 'Repeat rules are not imported.',
      'recurrence': 'Repeat rules are not imported.',
      'attachment': 'Attachments are not imported.',
      'attachments': 'Attachments are not imported.',
    };
    for (final entry in unsupported.entries) {
      final value = fields[entry.key]?.trim() ?? '';
      if (value.isNotEmpty && value != '[]' && value != 'null') {
        warnings.add(entry.value);
      }
    }
  }

  static Future<Set<String>> _columns(DatabaseExecutor db, String table) async {
    final rows = await db.rawQuery('PRAGMA table_info($table)');
    return rows.map((row) => row['name'] as String).toSet();
  }

  static Future<bool> _exists(
    DatabaseExecutor db,
    String table,
    String id,
  ) async => (await db.query(
    table,
    columns: const <String>['id'],
    where: 'id = ?',
    whereArgs: <Object?>[id],
    limit: 1,
  )).isNotEmpty;

  static Future<TickImportResult> run(
    Database db,
    TickPreview input, {
    required bool apply,
  }) => db.transaction<TickImportResult>((txn) async {
    final taskColumns = await _columns(txn, 'tasks');
    final listColumns = await _columns(txn, 'task_lists');
    final existingLists = await txn.query(
      'task_lists',
      columns: const <String>['id', 'name'],
      orderBy: 'id ASC',
    );
    final listIds = <String, String>{};
    final occupiedListIds = <String>{};
    for (final row in existingLists) {
      final id = row['id'] as String;
      final key = _listKey(row['name'] as String);
      occupiedListIds.add(id);
      if (key.isNotEmpty) listIds.putIfAbsent(key, () => id);
    }

    final seen = <String>{};
    final warnings = <String>{};
    final now = DateTime.now().millisecondsSinceEpoch;
    var imported = 0;
    var skipped = input.skippedRows;
    var duplicates = 0;
    var lists = 0;

    for (final candidate in input.candidates) {
      final title = candidate.title;
      final notes = candidate.content ?? '';
      final listName = (candidate.listName ?? '').trim();
      final listKey = _listKey(listName);
      final tags = candidate.tags.toList(growable: false);
      final fields = <String, String>{
        for (final entry in candidate.original.entries)
          _header(entry.key): entry.value,
      };
      _collectWarnings(fields, warnings);

      if (title.trim().isEmpty ||
          title.length > _maxText ||
          notes.length > _maxText ||
          (candidate.listName ?? '').length > _maxText ||
          tags.length > _maxTags ||
          tags.any((tag) => tag.length > _maxText) ||
          !_validStatus(
            fields['status'] ?? '',
            candidate.status ?? TickStatus.active,
          )) {
        skipped++;
        continue;
      }

      final due = candidate.due;
      final dueDate = due == null ? null : _date(due);
      final dueMinutes = due == null || candidate.dateOnly
          ? null
          : due.hour * 60 + due.minute;
      final priority = _priority(candidate.priority ?? TickPriority.none);
      final completed = candidate.status == TickStatus.completed;
      final sourceId = (candidate.sourceId ?? '').trim();
      final normalizedTags = tags.map(_normalize).toList()..sort();
      final id = _uuid(
        sourceId.isNotEmpty
            ? jsonEncode(<Object?>['task', 'source', sourceId])
            : jsonEncode(<Object?>[
                'task',
                'content',
                _normalize(title),
                _normalize(notes),
                listKey,
                priority,
                (candidate.status ?? TickStatus.active).name,
                due?.toIso8601String(),
                candidate.dateOnly,
                (candidate.timezone ?? '').trim(),
                normalizedTags,
              ]),
      );

      if (!seen.add(id) || await _exists(txn, 'tasks', id)) {
        duplicates++;
        continue;
      }

      String? listId;
      if (listKey.isNotEmpty) {
        listId = listIds[listKey];
        if (listId == null) {
          var suffix = 0;
          String newId;
          do {
            newId = _uuid(jsonEncode(<Object?>['list', listKey, suffix++]));
          } while (occupiedListIds.contains(newId));
          occupiedListIds.add(newId);
          listIds[listKey] = newId;
          listId = newId;
          if (apply) {
            await txn.insert('task_lists', <String, Object?>{
              'id': newId,
              'name': listName,
              if (listColumns.contains('created_at')) 'created_at': now,
              if (listColumns.contains('updated_at')) 'updated_at': now,
              if (listColumns.contains('sort_order'))
                'sort_order': existingLists.length + lists,
            }, conflictAlgorithm: ConflictAlgorithm.abort);
          }
          lists++;
        }
      }

      if (apply) {
        final hasCompletion =
            taskColumns.contains('completed') ||
            taskColumns.contains('is_completed') ||
            taskColumns.contains('completed_at');
        if (completed &&
            !hasCompletion &&
            !taskColumns.contains('board_stage')) {
          throw StateError('The task schema cannot store completion.');
        }
        await txn.insert('tasks', <String, Object?>{
          'id': id,
          'title': title,
          'notes': notes,
          'due_date': dueDate,
          'due_minutes': dueMinutes,
          'priority': priority,
          'tags': jsonEncode(tags),
          'list_id': listId,
          'deleted': 0,
          'recurrence': 'none',
          'created_at': now,
          if (taskColumns.contains('updated_at')) 'updated_at': now,
          if (taskColumns.contains('subtasks')) 'subtasks': '[]',
          if (taskColumns.contains('board_stage')) 'board_stage': 'todo',
          if (taskColumns.contains('completed')) 'completed': completed ? 1 : 0,
          if (taskColumns.contains('is_completed'))
            'is_completed': completed ? 1 : 0,
          if (taskColumns.contains('completed_at'))
            'completed_at': completed ? now : null,
          if (taskColumns.contains('occurrence_root')) 'occurrence_root': null,
        }, conflictAlgorithm: ConflictAlgorithm.abort);
      }
      imported++;
    }

    return TickImportResult(
      imported: imported,
      skipped: skipped,
      duplicates: duplicates,
      lists: lists,
      warnings: List<String>.unmodifiable(warnings),
    );
  });
}
