enum _Unchanged { value }

T? _nullable<T extends Object>(Object? value, T? current) =>
    identical(value, _Unchanged.value) ? current : value as T?;

/// An immutable task. Dates are calendar dates without a time zone.
class TaskEntry {
  final String id;
  final String title;
  final String notes;
  final String? dueDate;
  final int? dueMinutes;
  final int? priority;
  final List<String> tags;
  final String? listId;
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
    this.priority,
    List<String> tags = const <String>[],
    this.listId,
    this.recurrence = 'none',
    this.completed = false,
    this.deleted = false,
    this.occurrenceRoot,
    required this.createdAt,
  }) : tags = List<String>.unmodifiable(tags);

  /// Omitted fields retain their values. Pass null explicitly to clear
  /// dueDate (String?), dueMinutes (int?), priority (int?), or listId
  /// (String?). Clearing listId moves the task to the inbox.
  /// Pass an empty list to clear tags. Identity and provenance are preserved.
  TaskEntry copyWith({
    String? title,
    String? notes,
    Object? dueDate = _Unchanged.value,
    Object? dueMinutes = _Unchanged.value,
    Object? priority = _Unchanged.value,
    List<String>? tags,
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
      priority: _nullable<int>(priority, this.priority),
      tags: tags ?? this.tags,
      listId: _nullable<String>(listId, this.listId),
      recurrence: recurrence ?? this.recurrence,
      completed: completed ?? this.completed,
      deleted: deleted ?? this.deleted,
      occurrenceRoot: occurrenceRoot,
      createdAt: createdAt,
    );
  }
}

class TaskListEntry {
  final String id;
  final String name;

  const TaskListEntry({required this.id, required this.name});
}
