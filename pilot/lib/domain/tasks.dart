enum _Unchanged { value }

T? _nullable<T extends Object>(Object? value, T? current) =>
    identical(value, _Unchanged.value) ? current : value as T?;

class Subtask {
  final String id;
  final String title;
  final bool done;

  const Subtask({required this.id, required this.title, this.done = false});

  Subtask copyWith({String? title, bool? done}) =>
      Subtask(id: id, title: title ?? this.title, done: done ?? this.done);

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'title': title,
    'done': done,
  };
}

/// An immutable task. Dates are calendar dates without a time zone.
class TaskEntry {
  final String id;
  final String title;
  final String notes;
  final String? dueDate;
  final int? dueMinutes;
  final int? durationMinutes;
  final int? priority;
  final List<String> tags;
  final List<Subtask> subtasks;
  final String boardStage;
  final String? matrixQuadrant;
  final String? listId;

  String get effectiveBoardStage => completed ? 'done' : boardStage;
  final String recurrence;
  final bool completed;
  final bool deleted;

  /// The first occurrence's ID, or null for an original task.
  final String? occurrenceRoot;

  /// Milliseconds since the Unix epoch, UTC.
  final int createdAt;

  TaskEntry({
    required this.id,
    required this.title,
    this.notes = '',
    this.dueDate,
    this.dueMinutes,
    this.durationMinutes,
    this.priority,
    List<String> tags = const <String>[],
    List<Subtask> subtasks = const <Subtask>[],
    this.boardStage = 'todo',
    this.matrixQuadrant,
    this.listId,
    this.recurrence = 'none',
    this.completed = false,
    this.deleted = false,
    this.occurrenceRoot,
    required this.createdAt,
  }) : tags = List<String>.unmodifiable(tags),
       subtasks = List<Subtask>.unmodifiable(subtasks);

  /// Omitted fields retain their values. Pass null explicitly to clear
  /// dueDate (String?), dueMinutes (int?), priority (int?), or listId
  /// (String?). Clearing listId moves the task to the inbox.
  /// Pass null to clear matrixQuadrant or an empty list to clear tags or
  /// subtasks. Identity and provenance are preserved.
  TaskEntry copyWith({
    String? title,
    String? notes,
    Object? dueDate = _Unchanged.value,
    Object? dueMinutes = _Unchanged.value,
    Object? durationMinutes = _Unchanged.value,
    Object? priority = _Unchanged.value,
    List<String>? tags,
    List<Subtask>? subtasks,
    String? boardStage,
    Object? matrixQuadrant = _Unchanged.value,
    Object? listId = _Unchanged.value,
    String? recurrence,
    bool? completed,
    bool? deleted,
  }) {
    return TaskEntry(
      id: id,
      title: title ?? this.title,
      notes: notes ?? this.notes,
      dueDate: _nullable<String>(dueDate, this.dueDate),
      dueMinutes: _nullable<int>(dueMinutes, this.dueMinutes),
      durationMinutes: _nullable<int>(durationMinutes, this.durationMinutes),
      priority: _nullable<int>(priority, this.priority),
      tags: tags ?? this.tags,
      subtasks: subtasks ?? this.subtasks,
      boardStage: boardStage ?? this.boardStage,
      matrixQuadrant: _nullable<String>(matrixQuadrant, this.matrixQuadrant),
      listId: _nullable<String>(listId, this.listId),
      recurrence: recurrence ?? this.recurrence,
      completed: completed ?? this.completed,
      deleted: deleted ?? this.deleted,
      occurrenceRoot: occurrenceRoot,
      createdAt: createdAt,
    );
  }
}

extension TaskSchedule on TaskEntry {
  // A midnight end is exclusive. Day arithmetic is calendar-based, even on DST changes.
  String? get continuationDate {
    final day = dueDate;
    if (day == null || (dueMinutes ?? 0) + (durationMinutes ?? 0) <= 1440) {
      return null;
    }
    final date = DateTime.tryParse(day);
    if (date == null) return null;
    return DateTime.utc(
      date.year,
      date.month,
      date.day + 1,
    ).toIso8601String().split('T').first;
  }

  String scheduleLabel({bool continuation = false}) {
    String clock(int n) =>
        '${(n ~/ 60).toString().padLeft(2, '0')}:${(n % 60).toString().padLeft(2, '0')}';
    final start = dueMinutes;
    final duration = durationMinutes;
    if (start == null) {
      return duration == null ? '' : 'Длит. ${clock(duration)}';
    }
    if (duration == null) return clock(start);
    final end = start + duration;
    if (continuation) return '00:00–${clock(end % 1440)}';
    return '${clock(start)}–${clock(end % 1440)}${end >= 1440 ? ' (+1)' : ''}';
  }
}

class TaskListEntry {
  final String id;
  final String name;

  const TaskListEntry({required this.id, required this.name});
}
