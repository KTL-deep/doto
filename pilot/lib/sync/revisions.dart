import 'dart:convert';

const int _maxBytes = 8 * 1024 * 1024;
const int _maxRevisions = 40000;
const int _maxDepth = 64;

final _uuidPattern = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);
final _utcPattern = RegExp(
  r'^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:[.][0-9]{1,6})?Z$',
);

Never _invalid(String message) => throw FormatException(message);

String _uuid(Object? value, String field) {
  if (value is! String || !_uuidPattern.hasMatch(value)) {
    _invalid('Invalid UUID in $field');
  }
  return value.toLowerCase();
}

String _entityType(Object? value) {
  if (value != 'task' && value != 'list') {
    _invalid('Invalid entityType');
  }
  return value as String;
}

DateTime _timestamp(Object? value) {
  if (value is! String || !_utcPattern.hasMatch(value)) {
    _invalid('Expected a UTC ISO timestamp');
  }
  final date = DateTime.tryParse(value);
  if (date == null ||
      !date.isUtc ||
      date.toIso8601String().substring(0, 19) != value.substring(0, 19)) {
    _invalid('Invalid calendar timestamp');
  }
  return date;
}

Map<String, dynamic> _object(Object? value, Set<String> fields) {
  if (value is! Map<String, dynamic> ||
      value.length != fields.length ||
      !fields.every(value.containsKey)) {
    _invalid('Unexpected or missing JSON fields');
  }
  return value;
}

// Bound nesting before decoding so hostile JSON cannot exhaust the stack.
void _checkInput(String source) {
  if (source.length > _maxBytes || utf8.encode(source).length > _maxBytes) {
    _invalid('Document exceeds 8 MiB');
  }
  var depth = 0;
  var quoted = false;
  var escaped = false;
  for (final c in source.codeUnits) {
    if (quoted) {
      if (escaped) {
        escaped = false;
      } else if (c == 92) {
        escaped = true;
      } else if (c == 34) {
        quoted = false;
      }
    } else if (c == 34) {
      quoted = true;
    } else if (c == 123 || c == 91) {
      if (++depth > _maxDepth) _invalid('JSON nesting exceeds 64 levels');
    } else if (c == 125 || c == 93) {
      if (--depth < 0) _invalid('Unbalanced JSON');
    }
  }
}

Object? _freeze(Object? value) {
  if (value is Map<String, dynamic>) {
    final keys = value.keys.toList()..sort();
    return Map<String, Object?>.unmodifiable({
      for (final key in keys) key: _freeze(value[key]),
    });
  }
  if (value is List) {
    return List<Object?>.unmodifiable(value.map(_freeze));
  }
  if (value is num && !value.isFinite) _invalid('Non-finite JSON number');
  if (value == null || value is String || value is bool || value is num) {
    return value;
  }
  _invalid('Unsupported JSON value');
}

/// An immutable, complete entity snapshot. Timestamps are metadata only.
final class Revision {
  final String id;
  final String entityType;
  final String entityId;
  final List<String> parents;
  final String deviceId;
  final DateTime createdAt;
  final bool deleted;
  final Map<String, Object?> payload;

  Revision._(
    this.id,
    this.entityType,
    this.entityId,
    this.parents,
    this.deviceId,
    this.createdAt,
    this.deleted,
    this.payload,
  );

  factory Revision._read(Object? raw) {
    final data = _object(raw, const {
      'id',
      'entityType',
      'entityId',
      'parents',
      'deviceId',
      'createdAt',
      'deleted',
      'payload',
    });
    final id = _uuid(data['id'], 'id');
    final rawParents = data['parents'];
    if (rawParents is! List || rawParents.length >= _maxRevisions) {
      _invalid('Invalid parents for $id');
    }
    final parents = <String>{};
    for (final item in rawParents) {
      final parent = _uuid(item, 'parents');
      if (parent == id) _invalid('Self edge at $id');
      if (!parents.add(parent)) _invalid('Duplicate parent at $id');
    }
    final deleted = data['deleted'];
    final payload = data['payload'];
    if (deleted is! bool || payload is! Map<String, dynamic>) {
      _invalid('Invalid snapshot at $id');
    }
    return Revision._(
      id,
      _entityType(data['entityType']),
      _uuid(data['entityId'], 'entityId'),
      List<String>.unmodifiable(parents.toList()..sort()),
      _uuid(data['deviceId'], 'deviceId'),
      _timestamp(data['createdAt']),
      deleted,
      _freeze(payload) as Map<String, Object?>,
    );
  }

  String get _key => '$entityType/$entityId';

  Map<String, Object?> toJson() => {
    'createdAt': createdAt.toIso8601String(),
    'deleted': deleted,
    'deviceId': deviceId,
    'entityId': entityId,
    'entityType': entityType,
    'id': id,
    'parents': parents,
    'payload': payload,
  };
}

/// All causal heads remain available, including visually equivalent ones.
final class RevisionProjection {
  final List<Revision> heads;
  final Revision provisional;
  final bool hasConflict;

  RevisionProjection._(this.heads, this.provisional, this.hasConflict);

  bool get deleted => provisional.deleted;

  /// Null when all heads are tombstones.
  Revision? get visible => deleted ? null : provisional;

  /// Use all of these as parents when recording a resolution.
  List<String> get parentIds =>
      List<String>.unmodifiable(heads.map((r) => r.id));
}

void _insert(Map<String, Revision> index, Revision revision) {
  final existing = index[revision.id];
  if (existing != null) {
    if (!identical(existing, revision) &&
        jsonEncode(existing.toJson()) != jsonEncode(revision.toJson())) {
      _invalid('Conflicting contents for revision ${revision.id}');
    }
    return;
  }
  if (index.length >= _maxRevisions) _invalid('Too many revisions');
  index[revision.id] = revision;
}

/// A validated, immutable schema-1 revision DAG for one dataset.
final class RevisionGraph {
  final String datasetId;
  final Map<String, Revision> revisions;
  final Map<String, List<Revision>> _heads;
  final String _canonical;

  RevisionGraph._(this.datasetId, this.revisions, this._heads, this._canonical);

  factory RevisionGraph.read(String source) {
    _checkInput(source);
    final root = _object(jsonDecode(source), const {
      'schema',
      'datasetId',
      'revisions',
    });
    if (root['schema'] is! int || root['schema'] != 1) {
      _invalid('Unsupported schema');
    }
    final datasetId = _uuid(root['datasetId'], 'datasetId');
    final rows = root['revisions'];
    if (rows is! List || rows.length > _maxRevisions) {
      _invalid('Invalid revision list or too many revisions');
    }
    final index = <String, Revision>{};
    for (final row in rows) {
      _insert(index, Revision._read(row));
    }
    return RevisionGraph._build(datasetId, index);
  }

  factory RevisionGraph._build(String datasetId, Map<String, Revision> index) {
    final ids = index.keys.toList()..sort();
    final childCounts = <String, int>{for (final id in ids) id: 0};
    for (final revision in index.values) {
      for (final parentId in revision.parents) {
        final parent = index[parentId];
        if (parent == null) _invalid('Missing parent $parentId');
        if (parent._key != revision._key) {
          _invalid('Cross-entity parent $parentId');
        }
        childCounts[parentId] = childCounts[parentId]! + 1;
      }
    }

    // Reverse Kahn traversal starts at every head, across all components.
    final pending = <String>[];
    final heads = <String, List<Revision>>{};
    for (final id in ids) {
      if (childCounts[id] == 0) {
        pending.add(id);
        final revision = index[id]!;
        (heads[revision._key] ??= <Revision>[]).add(revision);
      }
    }
    var visited = 0;
    while (pending.isNotEmpty) {
      final revision = index[pending.removeLast()]!;
      visited++;
      for (final parent in revision.parents) {
        final remaining = childCounts[parent]! - 1;
        childCounts[parent] = remaining;
        if (remaining == 0) pending.add(parent);
      }
    }
    if (visited != index.length) _invalid('Revision cycle');

    final canonical = jsonEncode({
      'datasetId': datasetId,
      'revisions': [for (final id in ids) index[id]!.toJson()],
      'schema': 1,
    });
    // A merged graph must itself be readable under the same wire limits.
    _checkInput(canonical);
    return RevisionGraph._(
      datasetId,
      Map<String, Revision>.unmodifiable({
        for (final id in ids) id: index[id]!,
      }),
      Map<String, List<Revision>>.unmodifiable({
        for (final entry in heads.entries)
          entry.key: List<Revision>.unmodifiable(entry.value),
      }),
      canonical,
    );
  }

  RevisionGraph merge(RevisionGraph other) {
    if (datasetId != other.datasetId) _invalid('Incompatible dataset');
    if (identical(this, other)) return this;
    final union = Map<String, Revision>.of(revisions);
    for (final revision in other.revisions.values) {
      _insert(union, revision);
    }
    return RevisionGraph._build(datasetId, union);
  }

  String exportCanonical() => _canonical;

  /// Sorted by revision UUID, independent of input order and wall clocks.
  List<Revision> heads(String entityType, String entityId) {
    final type = _entityType(entityType);
    final id = _uuid(entityId, 'entityId');
    return _heads['$type/$id'] ?? const <Revision>[];
  }

  RevisionProjection? projection(String entityType, String entityId) {
    final current = heads(entityType, entityId);
    if (current.isEmpty) return null;
    final provisional = current.firstWhere(
      (revision) => !revision.deleted,
      orElse: () => current.first,
    );
    // Tombstone payloads do not affect visibility. Live payloads include
    // completion and every other persisted field, with sorted object keys.
    final snapshot = provisional.deleted
        ? null
        : jsonEncode(provisional.payload);
    final conflict = current.any(
      (revision) =>
          revision.deleted != provisional.deleted ||
          (!revision.deleted && jsonEncode(revision.payload) != snapshot),
    );
    return RevisionProjection._(current, provisional, conflict);
  }
}
