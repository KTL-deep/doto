import 'dart:convert';
import 'dart:math';

import 'package:sqflite_common/sqlite_api.dart';

import '../domain/tasks.dart';

class TaskStore {
  static const int _schemaVersion = 1;
  static final Random _random = Random.secure();
  static final RegExp _datePattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');
  static const Set<String> _recurrences = <String>{
    'none',
    'daily',
    'weekly',
    'monthly',
  };

  final Database _db;

  TaskStore._(this._db);

  /// The caller supplies the platform's SQLite factory and database path.
  static Future<TaskStore> open(DatabaseFactory factory, String path) async {
    final db = await factory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: _schemaVersion,
        onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON'),
        onCreate: (db, version) async {
          await db.execute('''
            CREATE TABLE task_lists (
              id TEXT PRIMARY KEY NOT NULL,
              name TEXT NOT NULL CHECK (length(trim(name)) > 0)
            )
          ''');
          await db.execute('''
            CREATE TABLE tasks (
              id TEXT PRIMARY KEY NOT NULL,
              title TEXT NOT NULL CHECK (length(trim(title)) > 0),
              notes TEXT NOT NULL,
              due_date TEXT,
              due_minutes INTEGER CHECK (due_minutes BETWEEN 0 AND 1439),
              priority INTEGER CHECK (priority BETWEEN 1 AND 3),
              tags TEXT NOT NULL,
              list_id TEXT REFERENCES task_lists(id) ON DELETE SET NULL,
              recurrence TEXT NOT NULL CHECK (
                recurrence IN ('none', 'daily', 'weekly', 'monthly')
              ),
              completed INTEGER NOT NULL CHECK (completed IN (0, 1)),
              deleted INTEGER NOT NULL CHECK (deleted IN (0, 1)),
              occurrence_root TEXT REFERENCES tasks(id),
              predecessor_id TEXT UNIQUE REFERENCES tasks(id),
              monthly_day INTEGER CHECK (monthly_day BETWEEN 1 AND 31),
              created_at INTEGER NOT NULL
            )
          ''');
          await db.execute('CREATE INDEX tasks_list_idx ON tasks(list_id)');
          await db.execute(
            'CREATE INDEX tasks_created_idx ON tasks(created_at)',
          );
        },
      ),
    );
    return TaskStore._(db);
  }

  Future<void> close() => _db.close();

  /// Includes completed and soft-deleted tasks so callers can restore them.
  Future<List<TaskEntry>> tasks() async {
    final rows = await _db.query('tasks', orderBy: 'created_at, rowid');
    return rows.map(_fromRow).toList(growable: false);
  }

  Future<List<TaskListEntry>> lists() async {
    final rows = await _db.query('task_lists', orderBy: 'rowid');
    return rows
        .map(
          (row) => TaskListEntry(
            id: row['id'] as String,
            name: row['name'] as String,
          ),
        )
        .toList(growable: false);
  }

  Future<TaskEntry> createTask({
    required String title,
    String notes = '',
    String? dueDate,
    int? dueMinutes,
    int? priority,
    List<String> tags = const <String>[],
    String? listId,
    String recurrence = 'none',
  }) async {
    final task = TaskEntry(
      id: _newId(),
      title: title,
      notes: notes,
      dueDate: dueDate,
      dueMinutes: dueMinutes,
      priority: priority,
      tags: tags,
      listId: listId,
      recurrence: recurrence,
      createdAt: DateTime.now().toUtc().millisecondsSinceEpoch,
    );
    _validate(task);
    await _db.insert('tasks', _insertValues(task));
    return task;
  }

  /// Saves editable fields of an existing task. The database retains its
  /// original creation time, recurrence lineage, and successor relationship.
  Future<void> saveTask(TaskEntry task) => _modify(task.id, (_) => task);

  Future<void> setCompleted(String id, bool value) => _modify(
    id,
    (task) => task.completed == value ? task : task.copyWith(completed: value),
  );

  Future<void> setDeleted(String id, bool value) => _modify(
    id,
    (task) => task.deleted == value ? task : task.copyWith(deleted: value),
  );

  Future<void> addList(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', 'List name must not be blank');
    }
    await _db.insert('task_lists', <String, Object?>{
      'id': _newId(),
      'name': trimmed,
    });
  }

  /// ON DELETE SET NULL moves only this list's tasks to the inbox atomically.
  Future<void> removeList(String id) async {
    await _db.delete('task_lists', where: 'id = ?', whereArgs: <Object?>[id]);
  }

  Future<void> _modify(
    String id,
    TaskEntry Function(TaskEntry current) change,
  ) async {
    await _db.transaction<void>((txn) async {
      final rows = await txn.query(
        'tasks',
        where: 'id = ?',
        whereArgs: <Object?>[id],
        limit: 1,
      );
      if (rows.isEmpty) throw StateError('Task does not exist: $id');

      final row = rows.single;
      final current = _fromRow(row);
      final updated = change(current);
      if (identical(current, updated)) return;
      _validate(updated);

      // An explicit schedule change starts a new monthly day preference.
      final keepAnchor =
          updated.recurrence == 'monthly' &&
          current.recurrence == 'monthly' &&
          current.dueDate == updated.dueDate;
      final monthlyDay = keepAnchor ? row['monthly_day'] as int? : null;

      await txn.update(
        'tasks',
        <String, Object?>{
          ..._editableValues(updated),
          'monthly_day': monthlyDay,
        },
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );

      if (!current.completed &&
          updated.completed &&
          !updated.deleted &&
          updated.recurrence != 'none') {
        await _createSuccessor(
          txn,
          updated,
          current.occurrenceRoot ?? current.id,
          monthlyDay,
        );
      }
    });
  }

  static Future<void> _createSuccessor(
    Transaction txn,
    TaskEntry source,
    String rootId,
    int? monthlyDay,
  ) async {
    // The unique predecessor_id also protects the invariant in SQLite.
    // A soft-deleted successor still counts as an existing occurrence.
    final existing = await txn.query(
      'tasks',
      columns: <String>['id'],
      where: 'predecessor_id = ?',
      whereArgs: <Object?>[source.id],
      limit: 1,
    );
    if (existing.isNotEmpty) return;

    final now = DateTime.now();
    final date = source.dueDate;
    // Undated recurring tasks use the local completion date as their base.
    // UTC calendar arithmetic avoids daylight-saving transitions.
    final base = date == null
        ? DateTime.utc(now.year, now.month, now.day)
        : _parseDate(date);
    final anchor = source.recurrence == 'monthly'
        ? (monthlyDay ?? base.day)
        : null;
    final DateTime next;
    switch (source.recurrence) {
      case 'daily':
        next = base.add(const Duration(days: 1));
        break;
      case 'weekly':
        next = base.add(const Duration(days: 7));
        break;
      case 'monthly':
        final lastDay = DateTime.utc(base.year, base.month + 2, 0).day;
        next = DateTime.utc(base.year, base.month + 1, min(anchor!, lastDay));
        break;
      default:
        throw StateError('Invalid recurrence');
    }
    if (next.year > 9999) {
      throw StateError('Next occurrence exceeds the supported date range');
    }

    final successor = TaskEntry(
      id: _newId(),
      title: source.title,
      notes: source.notes,
      dueDate: next.toIso8601String().substring(0, 10),
      dueMinutes: source.dueMinutes,
      priority: source.priority,
      tags: source.tags,
      listId: source.listId,
      recurrence: source.recurrence,
      occurrenceRoot: rootId,
      createdAt: now.toUtc().millisecondsSinceEpoch,
    );
    await txn.insert('tasks', <String, Object?>{
      ..._insertValues(successor),
      'predecessor_id': source.id,
      'monthly_day': anchor,
    });
  }

  static Map<String, Object?> _editableValues(TaskEntry task) =>
      <String, Object?>{
        'title': task.title,
        'notes': task.notes,
        'due_date': task.dueDate,
        'due_minutes': task.dueMinutes,
        'priority': task.priority,
        'tags': jsonEncode(task.tags),
        'list_id': task.listId,
        'recurrence': task.recurrence,
        'completed': task.completed ? 1 : 0,
        'deleted': task.deleted ? 1 : 0,
      };

  static Map<String, Object?> _insertValues(TaskEntry task) =>
      <String, Object?>{
        'id': task.id,
        ..._editableValues(task),
        'occurrence_root': task.occurrenceRoot,
        'created_at': task.createdAt,
      };

  static TaskEntry _fromRow(Map<String, Object?> row) {
    final tags = jsonDecode(row['tags'] as String) as List<Object?>;
    return TaskEntry(
      id: row['id'] as String,
      title: row['title'] as String,
      notes: row['notes'] as String,
      dueDate: row['due_date'] as String?,
      dueMinutes: row['due_minutes'] as int?,
      priority: row['priority'] as int?,
      tags: tags.cast<String>(),
      listId: row['list_id'] as String?,
      recurrence: row['recurrence'] as String,
      completed: row['completed'] == 1,
      deleted: row['deleted'] == 1,
      occurrenceRoot: row['occurrence_root'] as String?,
      createdAt: row['created_at'] as int,
    );
  }

  static void _validate(TaskEntry task) {
    if (task.title.trim().isEmpty) {
      throw ArgumentError.value(task.title, 'title', 'Title must not be blank');
    }
    final date = task.dueDate;
    if (date != null) _parseDate(date);
    final minutes = task.dueMinutes;
    if (minutes != null && (minutes < 0 || minutes > 1439)) {
      throw RangeError.range(minutes, 0, 1439, 'dueMinutes');
    }
    final priority = task.priority;
    if (priority != null && (priority < 1 || priority > 3)) {
      throw RangeError.range(priority, 1, 3, 'priority');
    }
    if (!_recurrences.contains(task.recurrence)) {
      throw ArgumentError.value(task.recurrence, 'recurrence');
    }
  }

  static DateTime _parseDate(String value) {
    if (value.length != 10 || !_datePattern.hasMatch(value)) {
      throw ArgumentError.value(value, 'dueDate', 'Expected YYYY-MM-DD');
    }
    final year = int.parse(value.substring(0, 4));
    final month = int.parse(value.substring(5, 7));
    final day = int.parse(value.substring(8, 10));
    final date = DateTime.utc(year, month, day);
    if (year < 1 ||
        date.year != year ||
        date.month != month ||
        date.day != day) {
      throw ArgumentError.value(value, 'dueDate', 'Invalid calendar date');
    }
    return date;
  }

  static String _newId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }
}
