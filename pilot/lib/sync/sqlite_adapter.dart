import 'dart:convert';
import 'package:crypto/crypto.dart';

import '../data/task_store.dart';
import 'coordinator.dart';
import 'revisions.dart';

enum ConflictChoiceResult { resolved, stale, unavailable, busy, failed }

/// Immutable review of the actual local candidate, including pending edits.
final class SyncConflict {
  final String datasetId;
  final String entityType;
  final String entityId;
  final List<Revision> heads;
  final List<String> headIds;
  final Map<String, String> listNames;

  SyncConflict._(
    this.datasetId,
    this.entityType,
    this.entityId,
    List<Revision> revisions,
    Map<String, String> names,
  ) : heads = List<Revision>.unmodifiable(revisions),
      headIds = List<String>.unmodifiable(
        revisions.map((revision) => revision.id).toList()..sort(),
      ),
      listNames = Map<String, String>.unmodifiable(names);
}

/// One adapter per local store and sync session.
///
/// The caller supplies persistent dataset and device identities. Revision
/// identities are generated locally and retained across unchanged retries.
final class SqliteAdapter implements LocalAdapter<RevisionGraph> {
  final TaskStore store;
  final String datasetId;
  final String deviceId;
  final Future<void> Function(String) saveVerifiedRecovery;
  _Candidate? _candidate;
  bool _busy = false;

  SqliteAdapter({
    required this.store,
    required this.datasetId,
    required this.deviceId,
    required this.saveVerifiedRecovery,
  }) {
    _uuid(datasetId, 'datasetId');
    _uuid(deviceId, 'deviceId');
  }

  Future<T> _exclusive<T>(Future<T> Function() action) async {
    if (_busy) throw StateError('Concurrent SQLite sync operation');
    _busy = true;
    try {
      return await action();
    } finally {
      _busy = false;
    }
  }

  @override
  Future<LocalBundle<RevisionGraph>> load() => _exclusive(() async {
    return (await _capture()).bundle;
  });

  Future<_Candidate> _capture({bool requireBinding = false}) async {
    final state = await store.captureSyncState();
    if (requireBinding && state.history == null) {
      throw StateError('Missing local dataset binding');
    }
    final cached = _candidate;
    if (cached != null && cached.matches(state)) return cached;
    _candidate = null;

    final local = _Backup.read(state.backup);
    final history = state.history;
    if (history == null && state.confirmedIds.isNotEmpty) {
      throw const FormatException('Missing confirmed revision history');
    }
    final committed = history == null
        ? _readGraph(datasetId, const [])
        : RevisionGraph.read(history);
    _validateGraph(committed);
    _checkConfirmed(committed, state.confirmedIds);

    final previous = _project(committed);
    final additions = <Map<String, Object?>>[];
    final used = committed.revisions.keys.toSet();
    // A logical timestamp keeps immutable revision content stable across
    // restarts. Deduplication requires the same device, observed parents and
    // complete payload. Uncommitted intermediate edits cannot be recovered.

    void record(
      String type,
      String id,
      Map<String, Object?> payload,
      bool deleted,
    ) {
      final heads = committed.heads(type, id);
      final visible = _visible(heads);
      final conflict =
          visible != null &&
          heads.any(
            (head) =>
                head.deleted != visible.deleted ||
                (!head.deleted && !_equal(head.payload, visible.payload)),
          );
      final parents = conflict
          ? <String>[visible.id]
          : (heads.map((head) => head.id).toList()..sort());
      var createdAt = DateTime.utc(1970);
      for (final parentId in parents) {
        final parentTime = committed.revisions[parentId]!.createdAt.toUtc();
        if (!parentTime.isBefore(createdAt)) {
          createdAt = parentTime.add(const Duration(microseconds: 1));
        }
      }
      final timestamp = createdAt.toIso8601String();
      final revisionId = _revisionUuid({
        'datasetId': datasetId,
        'deviceId': deviceId,
        'entityType': type,
        'entityId': id,
        'parents': parents,
        'createdAt': timestamp,
        'deleted': deleted,
        'payload': payload,
      });
      if (!used.add(revisionId)) {
        throw const FormatException('Duplicate local revision identity');
      }
      additions.add({
        'id': revisionId,
        'entityType': type,
        'entityId': id,
        'parents': parents,
        'deviceId': deviceId,
        'createdAt': timestamp,
        'deleted': deleted,
        'payload': payload,
      });
    }

    final listIds = {...previous.lists.keys, ...local.lists.keys}.toList()
      ..sort();
    for (final id in listIds) {
      final before = previous.lists[id];
      final after = local.lists[id];
      if (_equal(before, after)) continue;
      record('list', id, after ?? before!, after == null);
    }

    final taskIds = {...previous.tasks.keys, ...local.tasks.keys}.toList()
      ..sort();
    for (final id in taskIds) {
      final before = previous.tasks[id];
      final after = local.tasks[id];
      if (after == null) {
        if (before == null || before['deleted'] == 1) continue;
        final head = _visible(committed.heads('task', id))!;
        record('task', id, {...head.payload, 'deleted': 1}, true);
        continue;
      }
      // A local list deletion can clear its foreign keys in the same SQL
      // transaction. Compare against that recovered view as well.
      final expected = before == null ? null : _recover(before, local.lists);
      if (_equal(expected, after)) continue;
      record('task', id, after, after['deleted'] == 1);
    }

    final graph = additions.isEmpty
        ? committed
        : _readGraph(datasetId, [
            for (final revision in committed.revisions.values)
              revision.toJson(),
            ...additions,
          ]);
    _validateGraph(graph);
    final candidate = _Candidate(state, graph, local.version);
    _candidate = candidate;
    return candidate;
  }

  bool _isConflict(List<Revision> heads) {
    final visible = _visible(heads);
    return visible != null &&
        heads.any(
          (head) =>
              head.deleted != visible.deleted ||
              (!head.deleted && !_equal(head.payload, visible.payload)),
        );
  }

  Future<List<SyncConflict>> inspectConflicts() => _exclusive(() async {
    final candidate = await _capture(requireBinding: true);
    final graph = candidate.graph;
    final projected = _project(graph);
    final names = <String, String>{
      for (final entry in projected.lists.entries)
        entry.key: entry.value['name'] as String,
    };
    final conflicts = <SyncConflict>[];
    for (final type in const ['list', 'task']) {
      final ids =
          graph.revisions.values
              .where((revision) => revision.entityType == type)
              .map((revision) => revision.entityId)
              .toSet()
              .toList()
            ..sort();
      for (final id in ids) {
        final heads = graph.heads(type, id);
        if (!_isConflict(heads)) continue;
        conflicts.add(SyncConflict._(datasetId, type, id, heads, names));
      }
    }
    return List<SyncConflict>.unmodifiable(conflicts);
  });

  Future<ConflictChoiceResult> chooseConflict({
    required String entityType,
    required String entityId,
    required String selectedRevisionId,
    required List<String> expectedHeadIds,
  }) {
    final expected = List<String>.unmodifiable(expectedHeadIds);
    return _exclusive(() async {
      // Reconstruct pending edits from this exact capture. Never resolve
      // against persisted history alone or a previously displayed graph.
      final candidate = await _capture(requireBinding: true);
      final graph = candidate.graph;
      if (entityType != 'task' && entityType != 'list') {
        return ConflictChoiceResult.stale;
      }
      final heads = graph.heads(entityType, entityId);
      final parents = heads.map((head) => head.id).toList()..sort();
      if (!_isConflict(heads) ||
          !_equal(expected, parents) ||
          !parents.contains(selectedRevisionId)) {
        return ConflictChoiceResult.stale;
      }
      final chosen = graph.revisions[selectedRevisionId]!;
      var createdAt = DateTime.utc(1970);
      for (final head in heads) {
        final time = head.createdAt.toUtc();
        if (!time.isBefore(createdAt)) {
          createdAt = time.add(const Duration(microseconds: 1));
        }
      }
      final content = <String, Object?>{
        'entityType': entityType,
        'entityId': entityId,
        'parents': parents,
        'deviceId': deviceId,
        'createdAt': createdAt.toIso8601String(),
        'deleted': chosen.deleted,
        'payload': chosen.payload,
      };
      final id = _revisionUuid({'datasetId': datasetId, ...content});
      if (graph.revisions.containsKey(id)) {
        throw const FormatException('Duplicate resolution identity');
      }
      final resolved = _readGraph(datasetId, [
        for (final revision in graph.revisions.values) revision.toJson(),
        {'id': id, ...content},
      ]);
      _validateGraph(resolved);
      final remaining = resolved.heads(entityType, entityId);
      if (remaining.length != 1 ||
          remaining.single.id != id ||
          !_equal(remaining.single.parents, parents)) {
        throw StateError('Resolution did not consume every head');
      }
      // A pending edit on another conflicted entity may be a non-visible
      // head. Refuse a projection that would overwrite that local edit.
      final local = _Backup.read(candidate.state.backup);
      final replacement = _project(resolved);
      for (final key in {...local.lists.keys, ...replacement.lists.keys}) {
        if (entityType == 'list' && key == entityId) continue;
        if (!_equal(local.lists[key], replacement.lists[key])) {
          return ConflictChoiceResult.stale;
        }
      }
      for (final key in {...local.tasks.keys, ...replacement.tasks.keys}) {
        if (entityType == 'task' && key == entityId) continue;
        final before = local.tasks[key];
        final after = replacement.tasks[key];
        // A physically removed task can be represented by its tombstone.
        if (before == null && after?['deleted'] == 1) continue;
        final expectedRow = before == null
            ? null
            : _recover(before, replacement.lists);
        if (!_equal(expectedRow, after)) {
          return ConflictChoiceResult.stale;
        }
      }
      final applied = await _applyCandidate(
        candidate.state.generation,
        resolved,
        candidate.state.confirmedIds,
      );
      return applied
          ? ConflictChoiceResult.resolved
          : ConflictChoiceResult.stale;
    });
  }

  /// Commit only a union containing every revision returned by load().
  /// TaskStore owns recovery verification and the transactional CAS.
  @override
  Future<bool> apply(
    int expectedGeneration,
    RevisionGraph graph,
    Set<String> confirmedIds,
  ) => _exclusive(
    () => _applyCandidate(expectedGeneration, graph, confirmedIds),
  );

  Future<bool> _applyCandidate(
    int expectedGeneration,
    RevisionGraph graph,
    Set<String> confirmedIds,
  ) async {
    final candidate = _candidate;
    if (candidate == null || candidate.state.generation != expectedGeneration) {
      return false;
    }
    final confirmed = Set<String>.unmodifiable(confirmedIds);
    if (!candidate.matches(await store.captureSyncState())) {
      _candidate = null;
      return false;
    }
    _validateGraph(graph);
    final union = candidate.graph.merge(graph);
    if (union.exportCanonical() != graph.exportCanonical()) {
      throw const FormatException('Incoming history omits local revisions');
    }
    _checkConfirmed(graph, confirmed);
    final replacement = _project(graph).encode(version: candidate.version);
    // The preflight check cannot replace the store's transactional CAS.
    // Pass the original capture, including its exact backup string.
    try {
      final commit = store.applySyncState(
        expected: candidate.state,
        newHistory: graph.exportCanonical(),
        confirmedIds: confirmed,
        replacementBackup: replacement,
        saveVerifiedRecovery: saveVerifiedRecovery,
      );
      final result = await commit;
      _candidate = null;
      return result;
    } on StateError {
      if (!candidate.matches(await store.captureSyncState())) {
        _candidate = null;
        return false;
      }
      rethrow;
    }
  }

  void _validateGraph(RevisionGraph graph) {
    if (graph.datasetId != datasetId) {
      throw const FormatException('Unexpected sync dataset');
    }
    for (final revision in graph.revisions.values) {
      final row = revision.payload;
      if (row['id'] != revision.entityId) {
        throw const FormatException('Revision payload identity mismatch');
      }
      switch (revision.entityType) {
        case 'list':
          _validateList(row);
          break;
        case 'task':
          _validateTask(row);
          if (!revision.deleted && row['deleted'] != 0) {
            throw const FormatException('Live task has a deleted payload');
          }
          break;
        default:
          throw const FormatException('Unsupported revision entity');
      }
      for (final parentId in revision.parents) {
        final parent = graph.revisions[parentId];
        if (parent == null ||
            parent.entityId != revision.entityId ||
            parent.entityType != revision.entityType) {
          throw const FormatException('Unknown or invalid revision lineage');
        }
      }
    }
  }

  String _revisionUuid(Map<String, Object?> content) {
    final bytes = sha256
        .convert(utf8.encode(jsonEncode(_canonical(content))))
        .bytes
        .take(16)
        .toList();
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }
}

final class _Candidate {
  final TaskSyncState state;
  final RevisionGraph graph;
  final int version;
  _Candidate(this.state, this.graph, this.version);

  LocalBundle<RevisionGraph> get bundle =>
      LocalBundle(graph, state.generation, state.confirmedIds);

  bool matches(TaskSyncState other) =>
      state.generation == other.generation &&
      state.backup == other.backup &&
      state.history == other.history &&
      state.confirmedIds.length == other.confirmedIds.length &&
      state.confirmedIds.containsAll(other.confirmedIds);
}

RevisionGraph _readGraph(String datasetId, List<Object?> revisions) =>
    RevisionGraph.read(
      jsonEncode({'schema': 1, 'datasetId': datasetId, 'revisions': revisions}),
    );

void _checkConfirmed(RevisionGraph graph, Set<String> ids) {
  for (final id in ids) {
    _uuid(id, 'confirmed revision');
    if (!graph.revisions.containsKey(id)) {
      throw const FormatException('Unknown confirmed revision');
    }
  }
}

Revision? _visible(List<Revision> heads) => heads.isEmpty
    ? null
    : heads.firstWhere((head) => !head.deleted, orElse: () => heads.first);

typedef _Row = Map<String, Object?>;
typedef _Rows = Map<String, _Row>;

_Backup _project(RevisionGraph graph) {
  final lists = <String, _Row>{};
  final tasks = <String, _Row>{};
  final listIds = <String>{};
  final taskIds = <String>{};
  for (final revision in graph.revisions.values) {
    (revision.entityType == 'list' ? listIds : taskIds).add(revision.entityId);
  }
  for (final id in listIds.toList()..sort()) {
    final head = _visible(graph.heads('list', id))!;
    if (!head.deleted) lists[id] = {...head.payload};
  }
  for (final id in taskIds.toList()..sort()) {
    final head = _visible(graph.heads('task', id))!;
    tasks[id] = _recover({
      ...head.payload,
      'deleted': head.deleted ? 1 : 0,
    }, lists);
  }
  return _Backup(lists, tasks);
}

_Row _recover(_Row row, _Rows lists) {
  final listId = row['list_id'];
  if (listId == null || lists.containsKey(listId)) return row;
  return {...row, 'list_id': null};
}

final class _Backup {
  final _Rows lists;
  final _Rows tasks;
  final int version;
  _Backup(this.lists, this.tasks, {this.version = 1});

  factory _Backup.read(String source) {
    final root = jsonDecode(source);
    if (root is! Map<String, dynamic> ||
        root['magic'] != 'doto-backup' ||
        root['version'] is! int ||
        (!const {1, 2, 3}.contains(root['version'])) ||
        root.length != 4) {
      throw const FormatException('Unsupported SQLite backup');
    }
    _Rows rows(String key, void Function(_Row) validate) {
      final raw = root[key];
      if (raw is! List) throw FormatException('Invalid $key');
      final result = <String, _Row>{};
      for (final item in raw) {
        if (item is! Map<String, dynamic>) {
          throw FormatException('Invalid $key row');
        }
        validate(item);
        final id = item['id'] as String;
        if (result.containsKey(id)) throw FormatException('Duplicate $key id');
        result[id] = item;
      }
      return result;
    }

    final lists = rows('lists', _validateList);
    final tasks = rows('tasks', _validateTask);
    for (final task in tasks.values) {
      // Avoid a new revision for untouched tasks when a peer adds a duration.
      if (task['duration_minutes'] == null) task.remove('duration_minutes');
      final list = task['list_id'];
      if (list != null && !lists.containsKey(list)) {
        throw const FormatException('Dangling local list reference');
      }
    }
    return _Backup(lists, tasks, version: root['version'] as int);
  }

  String encode({required int version}) {
    final hasDuration = tasks.values.any(
      (row) => row['duration_minutes'] != null,
    );
    return jsonEncode({
      'magic': 'doto-backup',
      'version': hasDuration
          ? 3
          : version == 3
          ? 2
          : version,
      'lists': [
        for (final id in lists.keys.toList()..sort()) _canonical(lists[id]),
      ],
      'tasks': [
        for (final id in tasks.keys.toList()..sort())
          _canonical({
            if (hasDuration) 'duration_minutes': null,
            ...tasks[id]!,
          }),
      ],
    });
  }
}

void _validateList(_Row row) {
  _uuid(row['id'], 'list id');
  if (row['name'] is! String) {
    throw const FormatException('Invalid list snapshot');
  }
  _validateColumns(row);
}

void _validateTask(_Row row) {
  final duration = row['duration_minutes'];
  if (duration != null &&
      (duration is! int || duration < 1 || duration > 1439)) {
    throw const FormatException('Invalid task duration');
  }
  _uuid(row['id'], 'task id');
  if (!row.containsKey('list_id') ||
      row['deleted'] is! int ||
      (row['deleted'] != 0 && row['deleted'] != 1) ||
      row['tags'] is! List ||
      (row['tags'] as List).any((tag) => tag is! String)) {
    throw const FormatException('Invalid task snapshot');
  }
  if (row['list_id'] != null) _uuid(row['list_id'], 'task list id');
  _validateColumns(row, task: true);
}

// Keep every SQLite column in the snapshot, including newer scalar fields.
void _validateColumns(_Row row, {bool task = false}) {
  for (final entry in row.entries) {
    final value = entry.value;
    if (task && const {'tags', 'subtasks'}.contains(entry.key)) continue;
    if (value != null && value is! String && value is! num) {
      throw FormatException('Invalid SQLite column ${entry.key}');
    }
    if (value is num && !value.isFinite) {
      throw FormatException('Non-finite SQLite column ${entry.key}');
    }
  }
}

final _uuidPattern = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);

void _uuid(Object? value, String field) {
  if (value is! String || value.length != 36 || !_uuidPattern.hasMatch(value)) {
    throw FormatException('Unsupported $field');
  }
}

Object? _canonical(Object? value) {
  if (value is Map<String, Object?>) {
    return <String, Object?>{
      for (final key in value.keys.toList()..sort())
        key: _canonical(value[key]),
    };
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}

bool _equal(Object? a, Object? b) =>
    jsonEncode(_canonical(a)) == jsonEncode(_canonical(b));
