import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' show sha1;
import 'package:sqflite_common/sqlite_api.dart';

import '../domain/tasks.dart';
import '../io/ticktick_import.dart';
import '../sync/revisions.dart';

part 'task_store_sync.dart';
part 'task_store_bulk.dart';
part 'task_store_import.dart';

class BackupSummary {
  final int tasks;
  final int lists;

  const BackupSummary({required this.tasks, required this.lists});
}

class TaskStore {
  static const int _schemaVersion = 4;
  static const _durationColumn =
      'duration_minutes INTEGER CHECK (duration_minutes BETWEEN 1 AND 1439)';
  static const Set<String> _boardStages = {'todo', 'doing'};
  static const Set<String> _quadrants = {
    'urgentImportant',
    'important',
    'urgent',
    'neither',
  };
  static const String _subtasksColumn =
      "subtasks TEXT NOT NULL DEFAULT '[]' "
      "CHECK (length(subtasks) >= 2)";
  static const String _boardColumn =
      "board_stage TEXT NOT NULL DEFAULT 'todo' "
      "CHECK (board_stage IN ('todo', 'doing'))";
  static const String _matrixColumn =
      'matrix_quadrant TEXT DEFAULT NULL CHECK ('
      "matrix_quadrant IN ('urgentImportant', 'important', 'urgent', 'neither'))";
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
$_durationColumn,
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
              created_at INTEGER NOT NULL,
              $_subtasksColumn,
              $_boardColumn,
              $_matrixColumn
            )
          ''');
          await db.execute('CREATE INDEX tasks_list_idx ON tasks(list_id)');
          await db.execute(
            'CREATE INDEX tasks_created_idx ON tasks(created_at)',
          );
          await _SyncMetadata.create(db);
        },
        onUpgrade: (db, oldVersion, newVersion) async {
          if (oldVersion < 4) {
            await db.execute('ALTER TABLE tasks ADD COLUMN $_durationColumn');
          }
          if (oldVersion < 2) await _SyncMetadata.create(db);
          if (oldVersion < 3) {
            await db.execute('ALTER TABLE tasks ADD COLUMN $_subtasksColumn');
            await db.execute('ALTER TABLE tasks ADD COLUMN $_boardColumn');
            await db.execute('ALTER TABLE tasks ADD COLUMN $_matrixColumn');
          }
        },
      ),
    );
    return TaskStore._(db);
  }

  Future<void> close() => _db.close();

  /// Previews or atomically applies an additive TickTick import.
  /// Existing tasks and lists are never updated or replaced.
  Future<TickImportResult> importTickTick(
    TickPreview input, {
    required bool apply,
  }) => _TickImport.run(_db, input, apply: apply);

  /// Captures the projection and sync metadata in one SQLite snapshot.
  Future<TaskSyncState> captureSyncState() =>
      _db.transaction<TaskSyncState>(_SyncMetadata.capture);

  /// Returns false without writing when the captured state is stale.
  /// Recovery must finish verification before returning and must not re-enter
  /// this database while the transaction is active.
  Future<bool> applySyncState({
    required TaskSyncState expected,
    required String newHistory,
    required Set<String> confirmedIds,
    required String replacementBackup,
    required Future<void> Function(String currentBackup) saveVerifiedRecovery,
  }) {
    final ids = Set<String>.unmodifiable(confirmedIds);
    return _db.transaction<bool>(
      (txn) => _SyncMetadata.apply(
        txn,
        expected: expected,
        newHistory: newHistory,
        confirmedIds: ids,
        replacementBackup: replacementBackup,
        saveVerifiedRecovery: saveVerifiedRecovery,
      ),
    );
  }

  /// Reads both tables from one SQLite snapshot, including trash and history.
  /// Version 3 adds duration. Keep v2 when no task has a duration.
  /// Restore also accepts exact version 1 records with metadata defaults.
  Future<String> exportBackup() => _db.transaction<String>(_exportBackup);

  static Future<String> _exportBackup(Transaction txn) async {
    final snapshot = await _backupSnapshot(txn);
    final output = jsonEncode(snapshot);
    // Never return a snapshot that this version cannot restore.
    _Backup.decode(output);
    return output;
  }

  static Future<Map<String, Object?>> _backupSnapshot(Transaction txn) async {
    final lists = await txn.query(
      'task_lists',
      orderBy: 'rowid',
      limit: _Backup.maxLists + 1,
    );
    final tasks = await txn.query(
      'tasks',
      orderBy: 'rowid',
      limit: _Backup.maxTasks + 1,
    );
    if (lists.length > _Backup.maxLists || tasks.length > _Backup.maxTasks) {
      throw const FormatException('Too many records for a backup');
    }
    final durations = tasks.any((row) => row['duration_minutes'] != null);
    return <String, Object?>{
      'magic': _Backup.magic,
      'version': durations ? 3 : _Backup.version,
      'lists': lists,
      'tasks': <Map<String, Object?>>[
        for (final row in tasks)
          <String, Object?>{
            for (final e in row.entries)
              if (durations || e.key != 'duration_minutes') e.key: e.value,
            'tags': jsonDecode(row['tags'] as String),
            'subtasks': jsonDecode(row['subtasks'] as String),
          },
      ],
    };
  }

  /// Validates the entire snapshot on every call. Preview never writes.
  /// Applying replaces all lists and tasks in a single transaction.
  Future<BackupSummary> restoreBackup(
    String input, {
    required bool apply,
  }) async {
    final backup = _Backup.decode(input);
    final summary = BackupSummary(
      tasks: backup.tasks.length,
      lists: backup.lists.length,
    );
    if (!apply) return summary;

    await _db.transaction<void>((txn) => _replaceBackup(txn, backup));
    return summary;
  }

  static Future<void> _replaceBackup(Transaction txn, _Backup backup) async {
    // Delete all self-referencing rows in one statement. Foreign keys stay on.
    await txn.delete('tasks');
    await txn.delete('task_lists');

    final inserts = txn.batch();
    for (final row in backup.lists) {
      inserts.insert('task_lists', row);
    }
    // Preserve row ordering even when a successor precedes its parent in JSON.
    for (final row in backup.tasks) {
      inserts.insert('tasks', <String, Object?>{
        ...row,
        'occurrence_root': null,
        'predecessor_id': null,
      });
    }
    await inserts.commit(noResult: true);

    final links = txn.batch();
    for (final row in backup.tasks) {
      if (row['predecessor_id'] == null) continue;
      links.update(
        'tasks',
        <String, Object?>{
          'occurrence_root': row['occurrence_root'],
          'predecessor_id': row['predecessor_id'],
        },
        where: 'id = ?',
        whereArgs: <Object?>[row['id']],
      );
    }
    await links.commit(noResult: true);

    if ((await txn.rawQuery('PRAGMA foreign_key_check')).isNotEmpty) {
      throw StateError('Restored foreign keys are inconsistent');
    }
    await _verifyRows(txn, 'task_lists', backup.lists);
    await _verifyRows(txn, 'tasks', backup.tasks);
  }

  static Future<void> _verifyRows(
    Transaction txn,
    String table,
    List<Map<String, Object?>> expected,
  ) async {
    final actual = await txn.query(table, orderBy: 'rowid');
    if (actual.length != expected.length) {
      throw StateError('Restored record count differs in $table');
    }
    for (var i = 0; i < expected.length; i++) {
      final row = actual[i];
      final original = expected[i];
      if (row.length != original.length ||
          original.entries.any(
            (entry) =>
                !row.containsKey(entry.key) || row[entry.key] != entry.value,
          )) {
        throw StateError('Restored record differs in $table');
      }
    }
  }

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
    int? durationMinutes,
    int? priority,
    List<String> tags = const <String>[],
    List<Subtask> subtasks = const <Subtask>[],
    String boardStage = 'todo',
    String? matrixQuadrant,
    String? listId,
    String recurrence = 'none',
  }) async {
    final task = TaskEntry(
      id: _newId(),
      title: title,
      notes: notes,
      dueDate: dueDate,
      dueMinutes: dueMinutes,
      durationMinutes: durationMinutes,
      priority: priority,
      tags: tags,
      subtasks: subtasks,
      boardStage: boardStage,
      matrixQuadrant: matrixQuadrant,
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

  Future<String> addList(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', 'List name must not be blank');
    }
    final id = _newId();
    await _db.insert('task_lists', <String, Object?>{
      'id': id,
      'name': trimmed,
    });
    return id;
  }

  /// ON DELETE SET NULL moves only this list's tasks to the inbox atomically.
  Future<void> removeList(String id) async {
    await _db.delete('task_lists', where: 'id = ?', whereArgs: <Object?>[id]);
  }

  /// Returns the number of distinct selected tasks whose state changed.
  Future<int> applyBulk(
    Iterable<String> ids,
    TaskBulkAction action, {
    String? listId,
    int? priority,
  }) {
    return _applyBulk(
      this,
      _fromRow,
      ids,
      action,
      listId: listId,
      priority: priority,
    );
  }

  Future<void> _modify(
    String id,
    TaskEntry Function(TaskEntry current) change,
  ) {
    return _db.transaction<void>((txn) => _modifyIn(txn, id, change));
  }

  Future<void> _modifyIn(
    Transaction txn,
    String id,
    TaskEntry Function(TaskEntry current) change, {
    Map<String, Object?>? selectedRow,
  }) async {
    final Map<String, Object?> row;
    if (selectedRow != null) {
      row = selectedRow;
    } else {
      final rows = await txn.query(
        'tasks',
        where: 'id = ?',
        whereArgs: <Object?>[id],
        limit: 1,
      );
      if (rows.isEmpty) throw StateError('Task does not exist: $id');
      row = rows.single;
    }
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
      <String, Object?>{..._editableValues(updated), 'monthly_day': monthlyDay},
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
        current.createdAt,
      );
    }
  }

  static Future<void> _createSuccessor(
    Transaction txn,
    TaskEntry source,
    String rootId,
    int? monthlyDay,
    int sourceCreatedAt,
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
      id: _successorId(source.id),
      title: source.title,
      notes: source.notes,
      dueDate: next.toIso8601String().substring(0, 10),
      dueMinutes: source.dueMinutes,
      durationMinutes: source.durationMinutes,
      priority: source.priority,
      tags: source.tags,
      subtasks: [
        for (final item in source.subtasks) item.copyWith(done: false),
      ],
      boardStage: 'todo',
      matrixQuadrant: source.matrixQuadrant,
      listId: source.listId,
      recurrence: source.recurrence,
      occurrenceRoot: rootId,
      // Use persisted provenance even when saveTask supplies a different time.
      createdAt: sourceCreatedAt,
    );
    await txn.insert('tasks', <String, Object?>{
      ..._insertValues(successor),
      'predecessor_id': source.id,
      'monthly_day': anchor,
    });
  }

  static Map<String, Object?> _editableValues(
    TaskEntry task,
  ) => <String, Object?>{
    'title': task.title,
    'notes': task.notes,
    'due_date': task.dueDate,
    'due_minutes': task.dueMinutes,
    'duration_minutes': task.durationMinutes,
    'priority': task.priority,
    'tags': jsonEncode(task.tags),
    'subtasks': jsonEncode([for (final item in task.subtasks) item.toJson()]),
    'board_stage': task.boardStage,
    'matrix_quadrant': task.matrixQuadrant,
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
      durationMinutes: row['duration_minutes'] as int?,
      priority: row['priority'] as int?,
      tags: tags.cast<String>(),
      subtasks: _Backup._decodeSubtasks(jsonDecode(row['subtasks'] as String)),
      boardStage: row['board_stage'] as String,
      matrixQuadrant: row['matrix_quadrant'] as String?,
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
    final duration = task.durationMinutes;
    if (duration != null && (duration < 1 || duration > 1439)) {
      throw RangeError.range(duration, 1, 1439, 'durationMinutes');
    }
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
    if (!_boardStages.contains(task.boardStage)) {
      throw ArgumentError.value(task.boardStage, 'boardStage');
    }
    if (task.matrixQuadrant != null &&
        !_quadrants.contains(task.matrixQuadrant)) {
      throw ArgumentError.value(task.matrixQuadrant, 'matrixQuadrant');
    }
    try {
      _Backup._validateSubtasks(task.subtasks);
    } on FormatException catch (error) {
      throw ArgumentError.value(task.subtasks, 'subtasks', error.message);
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

  // RFC 4122 UUIDv5, using the standard URL namespace in network byte order.
  // The application prefix separates recurrence IDs from other URL names.
  static String _successorId(String parentId) {
    const namespace = <int>[
      0x6b,
      0xa7,
      0xb8,
      0x11,
      0x9d,
      0xad,
      0x11,
      0xd1,
      0x80,
      0xb4,
      0x00,
      0xc0,
      0x4f,
      0xd4,
      0x30,
      0xc8,
    ];
    final bytes = sha1
        .convert(<int>[
          ...namespace,
          ...utf8.encode('urn:doto:recurrence:successor:$parentId'),
        ])
        .bytes
        .sublist(0, 16);
    bytes[6] = (bytes[6] & 0x0f) | 0x50;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    return _formatId(bytes);
  }

  static String _newId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    return _formatId(bytes);
  }

  static String _formatId(List<int> bytes) {
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }
}

/// Validated records normalized to the current SQLite schema.
class _Backup {
  static const String magic = 'doto-backup';
  static const int version = 2;
  static const int maxTasks = 10000;
  static const int maxLists = 1000;
  static const int _maxBytes = 8 * 1024 * 1024;
  static const int _maxStringLength = 65536;
  static const int _maxIdLength = 128;
  static const int _maxTags = 256;
  static const int _maxSubtasks = 256;
  static const Set<String> _subtaskKeys = {'id', 'title', 'done'};

  static const Set<String> _headerKeys = <String>{
    'magic',
    'version',
    'lists',
    'tasks',
  };
  static const Set<String> _listKeys = <String>{'id', 'name'};
  static const Set<String> _legacyTaskKeys = <String>{
    'id',
    'title',
    'notes',
    'due_date',
    'due_minutes',
    'priority',
    'tags',
    'list_id',
    'recurrence',
    'completed',
    'deleted',
    'occurrence_root',
    'predecessor_id',
    'monthly_day',
    'created_at',
  };
  static const Set<String> _taskKeys = <String>{
    ..._legacyTaskKeys,
    'subtasks',
    'board_stage',
    'matrix_quadrant',
  };

  final List<Map<String, Object?>> lists;
  final List<Map<String, Object?>> tasks;

  const _Backup(this.lists, this.tasks);

  static _Backup decode(String input) {
    if (input.length > _maxBytes || utf8.encode(input).length > _maxBytes) {
      throw const FormatException('Backup exceeds 8 MiB');
    }
    final memberCount = _inspectStructure(input);
    final header = _record(jsonDecode(input), _headerKeys);
    if (header['magic'] != magic ||
        header['version'] is! int ||
        (!const {1, version, 3}.contains(header['version']))) {
      throw const FormatException('Unrecognized backup format or version');
    }
    final rawLists = _array(header['lists'], maxLists, 'lists');
    final rawTasks = _array(header['tasks'], maxTasks, 'tasks');
    final legacy = header['version'] == 1;
    final taskKeys = legacy
        ? _legacyTaskKeys
        : header['version'] == 3
        ? {..._taskKeys, 'duration_minutes'}
        : _taskKeys;
    // Include nested checklist objects when detecting repeated JSON keys.
    var expectedMembers =
        _headerKeys.length +
        rawLists.length * _listKeys.length +
        rawTasks.length * taskKeys.length;

    final lists = <Map<String, Object?>>[];
    final listIds = <String>{};
    for (final value in rawLists) {
      final row = _record(value, _listKeys);
      final id = _id(row['id']);
      if (!listIds.add(id)) {
        throw const FormatException('Duplicate list ID');
      }
      if (_text(row['name'], 'name').trim().isEmpty) {
        throw const FormatException('List name must not be blank');
      }
      lists.add(row);
    }

    final tasks = <Map<String, Object?>>[];
    final byId = <String, Map<String, Object?>>{};
    final successors = <String, String>{};
    for (final value in rawTasks) {
      final raw = _record(value, taskKeys);
      final row = <String, Object?>{
        ...raw,
        if (legacy) ...<String, Object?>{
          'subtasks': const <Object?>[],
          'board_stage': 'todo',
          'matrix_quadrant': null,
        },
      };
      final subtasks = _decodeSubtasks(row['subtasks']);
      expectedMembers += subtasks.length * _subtaskKeys.length;
      _text(row['board_stage'], 'board_stage');
      if (row['matrix_quadrant'] != null) {
        _text(row['matrix_quadrant'], 'matrix_quadrant');
      }
      final id = _id(row['id']);
      if (byId.containsKey(id) || listIds.contains(id)) {
        throw const FormatException('Duplicate task ID');
      }
      _text(row['title'], 'title');
      _text(row['notes'], 'notes');
      _text(row['recurrence'], 'recurrence');
      if (row['due_date'] != null) _text(row['due_date'], 'due_date');
      _optionalInteger(row['due_minutes'], 0, 1439, 'due_minutes');
      _optionalInteger(row['duration_minutes'], 1, 1439, 'duration_minutes');
      _optionalInteger(row['priority'], 1, 3, 'priority');
      _integer(row['completed'], 0, 1, 'completed');
      _integer(row['deleted'], 0, 1, 'deleted');
      _integer(row['created_at'], 0, 8640000000000000, 'created_at');
      final anchor = _optionalInteger(row['monthly_day'], 1, 31, 'monthly_day');
      final tags = _array(row['tags'], _maxTags, 'tags');
      for (final tag in tags) {
        _text(tag, 'tag');
      }
      final listId = _optionalId(row['list_id']);
      if (listId != null && !listIds.contains(listId)) {
        throw const FormatException('Unknown task list');
      }
      final root = _optionalId(row['occurrence_root']);
      final predecessor = _optionalId(row['predecessor_id']);
      if ((root == null) != (predecessor == null) ||
          root == id ||
          predecessor == id) {
        throw const FormatException('Invalid occurrence references');
      }
      if (predecessor != null) {
        if (successors.containsKey(predecessor)) {
          throw const FormatException('Duplicate predecessor');
        }
        successors[predecessor] = id;
      }

      final stored = <String, Object?>{
        ...row,
        'duration_minutes': row['duration_minutes'],
        'tags': jsonEncode(tags),
        'subtasks': jsonEncode([for (final item in subtasks) item.toJson()]),
      };
      try {
        TaskStore._validate(TaskStore._fromRow(stored));
      } on ArgumentError {
        throw const FormatException('Invalid task fields or calendar date');
      }
      if (anchor != null) {
        if (row['recurrence'] != 'monthly' ||
            predecessor == null ||
            row['due_date'] == null) {
          throw const FormatException('Unexpected monthly anchor');
        }
        final date = TaskStore._parseDate(row['due_date'] as String);
        final lastDay = DateTime.utc(date.year, date.month + 1, 0).day;
        if (date.day != min(anchor, lastDay)) {
          throw const FormatException('Monthly anchor does not match due date');
        }
      }
      byId[id] = stored;
      tasks.add(stored);
    }

    if (memberCount != expectedMembers) {
      throw const FormatException('Unexpected or duplicate backup fields');
    }
    _validateLineage(byId, successors);
    return _Backup(lists, tasks);
  }

  static List<Subtask> _decodeSubtasks(Object? value) {
    final raw = _array(value, _maxSubtasks, 'subtasks');
    final items = <Subtask>[];
    for (final entry in raw) {
      final row = _record(entry, _subtaskKeys);
      final done = row['done'];
      if (done is! bool) {
        throw const FormatException('Invalid subtask completion flag');
      }
      items.add(
        Subtask(
          id: _id(row['id']),
          title: _text(row['title'], 'subtask title'),
          done: done,
        ),
      );
    }
    _validateSubtasks(items);
    return items;
  }

  static void _validateSubtasks(List<Subtask> items) {
    if (items.length > _maxSubtasks) {
      throw const FormatException('Too many subtasks');
    }
    final ids = <String>{};
    for (final item in items) {
      if (!ids.add(_id(item.id))) {
        throw const FormatException('Duplicate subtask ID');
      }
      if (_text(item.title, 'subtask title').trim().isEmpty) {
        throw const FormatException('Subtask title must not be blank');
      }
    }
  }

  static void _validateLineage(
    Map<String, Map<String, Object?>> byId,
    Map<String, String> successors,
  ) {
    for (final row in byId.values) {
      final predecessor = row['predecessor_id'] as String?;
      final root = row['occurrence_root'] as String?;
      if (predecessor != null &&
          (!byId.containsKey(predecessor) || !byId.containsKey(root))) {
        throw const FormatException('Missing occurrence dependency');
      }
    }

    // Each task has at most one predecessor and one successor. Walk from
    // every root without recursion so long chains cannot exhaust the stack.
    final visited = <String>{};
    for (final entry in byId.entries) {
      if (entry.value['predecessor_id'] != null) continue;
      final root = entry.key;
      String? current = root;
      while (current != null) {
        if (!visited.add(current)) {
          throw const FormatException('Cyclic occurrence chain');
        }
        if (current != root && byId[current]!['occurrence_root'] != root) {
          throw const FormatException('Inconsistent occurrence root');
        }
        current = successors[current];
      }
    }
    if (visited.length != byId.length) {
      throw const FormatException('Cyclic occurrence chain');
    }
  }

  static Map<String, Object?> _record(Object? value, Set<String> keys) {
    if (value is! Map<String, Object?> ||
        value.length != keys.length ||
        !keys.every(value.containsKey)) {
      throw const FormatException('Invalid backup record fields');
    }
    return value;
  }

  static List<Object?> _array(Object? value, int limit, String field) {
    if (value is! List<Object?> || value.length > limit) {
      throw FormatException('Invalid or oversized $field array');
    }
    return value;
  }

  static String _text(Object? value, String field) {
    if (value is! String ||
        value.length > _maxStringLength ||
        value.contains('\u0000') ||
        value.runes.any((rune) => rune >= 0xd800 && rune <= 0xdfff)) {
      throw FormatException('Invalid or oversized $field string');
    }
    return value;
  }

  static String _id(Object? value) {
    final id = _text(value, 'id');
    if (id.isEmpty || id.length > _maxIdLength || id.trim() != id) {
      throw const FormatException('Invalid ID');
    }
    return id;
  }

  static String? _optionalId(Object? value) =>
      value == null ? null : _id(value);

  static int _integer(Object? value, int low, int high, String field) {
    if (value is! int || value < low || value > high) {
      throw FormatException('Invalid $field integer');
    }
    return value;
  }

  static int? _optionalInteger(
    Object? value,
    int low,
    int high,
    String field,
  ) => value == null ? null : _integer(value, low, high, field);

  /// Bound nesting and collection sizes before allocating decoded objects.
  /// JSON syntax and escape validity are checked by jsonDecode afterwards.
  static int _inspectStructure(String input) {
    final limits = <int>[
      0,
      _headerKeys.length,
      maxTasks,
      _taskKeys.length + 1,
      max(_maxTags, _maxSubtasks),
      _subtaskKeys.length,
    ];
    final separators = List<int>.filled(limits.length, 0);
    var depth = 0;
    var members = 0;
    var quoted = false;
    for (var i = 0; i < input.length; i++) {
      final code = input.codeUnitAt(i);
      if (quoted) {
        if (code == 0x5c) {
          i++;
        } else if (code == 0x22) {
          quoted = false;
        }
        continue;
      }
      if (code == 0x22) {
        quoted = true;
      } else if (code == 0x7b || code == 0x5b) {
        depth++;
        if (depth >= limits.length) {
          throw const FormatException('Backup is nested too deeply');
        }
        separators[depth] = 0;
      } else if (code == 0x7d || code == 0x5d) {
        depth--;
        if (depth < 0) throw const FormatException('Invalid JSON structure');
      } else if (code == 0x3a) {
        members++;
      } else if (code == 0x2c) {
        if (depth == 0 || ++separators[depth] >= limits[depth]) {
          throw const FormatException('Oversized or invalid JSON collection');
        }
      }
    }
    if (quoted || depth != 0) {
      throw const FormatException('Incomplete JSON structure');
    }
    return members;
  }
}
