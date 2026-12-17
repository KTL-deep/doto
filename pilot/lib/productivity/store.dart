import 'package:sqflite_common/sqlite_api.dart';

typedef ProductivityClock = DateTime Function();

enum FocusPhase { focus, rest }

enum FocusStatus { idle, running, paused }

/// UTC midnight is used only as a civil-date key, avoiding DST arithmetic.
DateTime calendarDay(DateTime instant) {
  final local = instant.toLocal();
  return DateTime.utc(local.year, local.month, local.day);
}

int _dayKey(DateTime instant) =>
    calendarDay(instant).millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;

DateTime _fromDayKey(int key) => DateTime.fromMillisecondsSinceEpoch(
  key * Duration.millisecondsPerDay,
  isUtc: true,
);

class Habit {
  const Habit({
    required this.id,
    required this.name,
    required this.streak,
    required this.days,
  });

  final int id;
  final String name;
  final int streak;

  /// Oldest first, ending with today.
  final List<bool> days;
  bool get doneToday => days.last;
}

class HabitCalendar {
  const HabitCalendar(this.today, this.habits);
  final DateTime today;
  final List<Habit> habits;

  List<DateTime> get dates => List.generate(
    7,
    (i) => today.subtract(Duration(days: 6 - i)),
    growable: false,
  );
}

class FocusDay {
  const FocusDay(this.date, this.count, this.minutes);
  final DateTime date;
  final int count;
  final int minutes;
}

class FocusState {
  const FocusState({
    required this.phase,
    required this.status,
    required this.focusMinutes,
    required this.breakMinutes,
    required this.remaining,
    required this.deadline,
    required this.history,
  });

  final FocusPhase phase;
  final FocusStatus status;
  final int focusMinutes;
  final int breakMinutes;
  final Duration remaining;
  final DateTime? deadline;

  /// Seven local calendar days, newest first, including empty days.
  final List<FocusDay> history;

  int get phaseMinutes =>
      phase == FocusPhase.focus ? focusMinutes : breakMinutes;

  Duration remainingAt(DateTime now) {
    if (status != FocusStatus.running) return remaining;
    final left = deadline!.difference(now);
    return left.isNegative ? Duration.zero : left;
  }
}

class ProductivityException implements Exception {
  const ProductivityException(this.message);
  final String message;
  @override
  String toString() => message;
}

class ProductivityStore {
  ProductivityStore._(this._db, this._clock);

  final Database _db;
  final ProductivityClock _clock;
  DateTime get now => _clock();

  /// Supply a dedicated productivity database path, separate from tasks.
  static Future<ProductivityStore> open(
    DatabaseFactory factory,
    String path, {
    ProductivityClock? clock,
  }) async {
    final db = await factory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 1,
        singleInstance: false,
        onConfigure: (db) async {
          await db.execute('PRAGMA foreign_keys = ON');
        },
        onCreate: (db, version) async {
          await db.execute('''
            CREATE TABLE habits (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              name TEXT NOT NULL,
              name_key TEXT NOT NULL,
              archived INTEGER NOT NULL DEFAULT 0 CHECK(archived IN (0,1))
            )
          ''');
          await db.execute('''
            CREATE UNIQUE INDEX active_habit_names ON habits(name_key)
            WHERE archived = 0
          ''');
          await db.execute('''
            CREATE TABLE habit_checks (
              habit_id INTEGER NOT NULL REFERENCES habits(id),
              day INTEGER NOT NULL,
              PRIMARY KEY(habit_id, day)
            )
          ''');
          await db.execute('''
            CREATE TABLE focus_state (
              id INTEGER PRIMARY KEY CHECK(id = 1),
              phase TEXT NOT NULL CHECK(phase IN ('focus','rest')),
              status TEXT NOT NULL CHECK(status IN ('idle','running','paused')),
              focus_minutes INTEGER NOT NULL CHECK(focus_minutes BETWEEN 1 AND 120),
              break_minutes INTEGER NOT NULL CHECK(break_minutes BETWEEN 1 AND 60),
              remaining_us INTEGER NOT NULL CHECK(remaining_us >= 0),
              deadline_us INTEGER,
              session INTEGER NOT NULL DEFAULT 0,
              CHECK((status = 'running') = (deadline_us IS NOT NULL))
            )
          ''');
          await db.execute('''
            INSERT INTO focus_state
              (id, phase, status, focus_minutes, break_minutes, remaining_us)
            VALUES (1, 'focus', 'idle', 25, 5, 1500000000)
          ''');
          await db.execute('''
            CREATE TABLE focus_history (
              session INTEGER PRIMARY KEY,
              completed_us INTEGER NOT NULL,
              day INTEGER NOT NULL,
              minutes INTEGER NOT NULL CHECK(minutes > 0)
            )
          ''');
          await db.execute(
            'CREATE INDEX focus_history_day ON focus_history(day)',
          );
        },
      ),
    );
    final store = ProductivityStore._(db, clock ?? DateTime.now);
    try {
      await store.reconcile();
      return store;
    } catch (_) {
      await db.close();
      rethrow;
    }
  }

  Future<void> close() => _db.close();

  Future<int> addHabit(String input) async {
    final name = input.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (name.isEmpty) {
      throw const ProductivityException('Введите название привычки');
    }
    if (name.runes.length > 100) {
      throw const ProductivityException('Название длиннее 100 символов');
    }
    final key = name.toLowerCase();
    return _db.transaction((tx) async {
      final existing = await tx.query(
        'habits',
        columns: ['id'],
        where: 'name_key = ? AND archived = 0',
        whereArgs: [key],
        limit: 1,
      );
      if (existing.isNotEmpty) {
        throw const ProductivityException('Такая привычка уже есть');
      }
      return tx.insert('habits', {'name': name, 'name_key': key});
    });
  }

  Future<void> archiveHabit(int id) async {
    final changed = await _db.update(
      'habits',
      {'archived': 1},
      where: 'id = ? AND archived = 0',
      whereArgs: [id],
    );
    if (changed != 1) {
      throw const ProductivityException('Активная привычка не найдена');
    }
  }

  /// Omitting date marks the current local day. Explicit dates are local
  /// instants and may be used to correct the preceding six days.
  Future<void> setHabitDone(int id, bool done, {DateTime? date}) async {
    await _db.transaction((tx) async {
      final today = _dayKey(now);
      final day = date == null ? today : _dayKey(date);
      if (day > today || day < today - 6) {
        throw const ProductivityException(
          'Выберите один из последних семи дней',
        );
      }
      final rows = await tx.query(
        'habits',
        columns: ['id'],
        where: 'id = ? AND archived = 0',
        whereArgs: [id],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw const ProductivityException('Активная привычка не найдена');
      }
      if (done) {
        await tx.insert('habit_checks', {
          'habit_id': id,
          'day': day,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      } else {
        await tx.delete(
          'habit_checks',
          where: 'habit_id = ? AND day = ?',
          whereArgs: [id, day],
        );
      }
    });
  }

  Future<HabitCalendar> habits() => _db.transaction((tx) async {
    final today = _dayKey(now);
    final rows = await tx.query(
      'habits',
      columns: ['id', 'name'],
      where: 'archived = 0',
      orderBy: 'id ASC',
    );
    final checks = await tx.rawQuery(
      '''
          SELECT c.habit_id, c.day FROM habit_checks c
          JOIN habits h ON h.id = c.habit_id
          WHERE h.archived = 0 AND c.day <= ?
          ORDER BY c.habit_id, c.day DESC
        ''',
      [today],
    );
    final completed = <int, Set<int>>{};
    for (final row in checks) {
      (completed[row['habit_id'] as int] ??= <int>{}).add(row['day'] as int);
    }
    final result = <Habit>[];
    for (final row in rows) {
      final id = row['id'] as int;
      final days = completed[id] ?? const <int>{};
      // An unfinished today does not break yesterday's streak.
      var cursor = days.contains(today) ? today : today - 1;
      var streak = 0;
      while (days.contains(cursor)) {
        streak++;
        cursor--;
      }
      result.add(
        Habit(
          id: id,
          name: row['name'] as String,
          streak: streak,
          days: List<bool>.unmodifiable(
            List.generate(7, (i) => days.contains(today - 6 + i)),
          ),
        ),
      );
    }
    return HabitCalendar(_fromDayKey(today), List.unmodifiable(result));
  });

  Future<Map<String, Object?>> _read(Transaction tx) async =>
      (await tx.query('focus_state', where: 'id = 1')).single;

  int _minutes(Map<String, Object?> row, String phase) =>
      row[phase == 'focus' ? 'focus_minutes' : 'break_minutes'] as int;

  Future<void> _idle(
    Transaction tx,
    Map<String, Object?> row,
    String phase,
  ) async {
    await tx.update('focus_state', {
      'phase': phase,
      'status': 'idle',
      'deadline_us': null,
      'remaining_us': Duration(minutes: _minutes(row, phase)).inMicroseconds,
    }, where: 'id = 1');
  }

  /// Completion and transition share a transaction. The next phase waits
  /// for explicit start, even after a long absence.
  Future<Map<String, Object?>> _reconcile(Transaction tx, DateTime at) async {
    final row = await _read(tx);
    final deadline = row['deadline_us'] as int?;
    if (deadline == null || deadline > at.microsecondsSinceEpoch) return row;
    final wasFocus = row['phase'] == 'focus';
    if (wasFocus) {
      await tx.insert('focus_history', {
        'session': row['session'],
        'completed_us': deadline,
        'day': _dayKey(DateTime.fromMicrosecondsSinceEpoch(deadline)),
        'minutes': row['focus_minutes'],
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await _idle(tx, row, wasFocus ? 'rest' : 'focus');
    return _read(tx);
  }

  Future<void> reconcile() async {
    await _db.transaction((tx) async {
      await _reconcile(tx, now);
    });
  }

  Future<FocusState> focus() => _db.transaction((tx) async {
    final at = now;
    final row = await _reconcile(tx, at);
    final today = _dayKey(at);
    final totals = await tx.rawQuery(
      '''
          SELECT day, COUNT(*) AS sessions, SUM(minutes) AS minutes
          FROM focus_history WHERE day BETWEEN ? AND ? GROUP BY day
        ''',
      [today - 6, today],
    );
    final byDay = {for (final item in totals) item['day'] as int: item};
    final history = List<FocusDay>.generate(7, (i) {
      final entry = byDay[today - i];
      return FocusDay(
        _fromDayKey(today - i),
        (entry?['sessions'] as int?) ?? 0,
        (entry?['minutes'] as int?) ?? 0,
      );
    });
    final deadlineUs = row['deadline_us'] as int?;
    final deadline = deadlineUs == null
        ? null
        : DateTime.fromMicrosecondsSinceEpoch(deadlineUs);
    return FocusState(
      phase: FocusPhase.values.byName(row['phase'] as String),
      status: FocusStatus.values.byName(row['status'] as String),
      focusMinutes: row['focus_minutes'] as int,
      breakMinutes: row['break_minutes'] as int,
      remaining:
          deadline?.difference(at) ??
          Duration(microseconds: row['remaining_us'] as int),
      deadline: deadline,
      history: List.unmodifiable(history),
    );
  });

  Future<void> configureFocus({
    required int focusMinutes,
    required int breakMinutes,
  }) async {
    if (focusMinutes < 1 ||
        focusMinutes > 120 ||
        breakMinutes < 1 ||
        breakMinutes > 60) {
      throw const ProductivityException(
        'Фокус от 1 до 120 минут, перерыв от 1 до 60',
      );
    }
    final updated = await _db.transaction((tx) async {
      final row = await _reconcile(tx, now);
      if (row['status'] != 'idle') return false;
      await tx.update('focus_state', {
        'focus_minutes': focusMinutes,
        'break_minutes': breakMinutes,
        'remaining_us': Duration(
          minutes: row['phase'] == 'focus' ? focusMinutes : breakMinutes,
        ).inMicroseconds,
      }, where: 'id = 1');
      return true;
    });
    if (!updated) {
      throw const ProductivityException('Сначала сбросьте текущий таймер');
    }
  }

  Future<void> start() => _run(resuming: false);
  Future<void> resume() => _run(resuming: true);

  Future<void> _run({required bool resuming}) async {
    await _db.transaction((tx) async {
      final at = now;
      final before = await _read(tx);
      final row = await _reconcile(tx, at);
      if (before['status'] == 'running') return;
      if (row['status'] != (resuming ? 'paused' : 'idle')) return;
      await tx.update('focus_state', {
        'status': 'running',
        'deadline_us': at.microsecondsSinceEpoch + (row['remaining_us'] as int),
        if (!resuming) 'session': (row['session'] as int) + 1,
      }, where: 'id = 1');
    });
  }

  Future<void> pause() async {
    await _db.transaction((tx) async {
      final at = now;
      final row = await _reconcile(tx, at);
      if (row['status'] != 'running') return;
      await tx.update('focus_state', {
        'status': 'paused',
        'remaining_us': (row['deadline_us'] as int) - at.microsecondsSinceEpoch,
        'deadline_us': null,
      }, where: 'id = 1');
    });
  }

  /// Reset the current phase without recording an unfinished session.
  Future<void> reset() async {
    await _db.transaction((tx) async {
      final row = await _reconcile(tx, now);
      await _idle(tx, row, row['phase'] as String);
    });
  }
}
