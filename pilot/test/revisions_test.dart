import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:doto/sync/revisions.dart';

String uuid(int n) =>
    '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';

Map<String, Object?> revision(
  int id, {
  List<int> parents = const [],
  String title = 'Buy tea',
  bool completed = false,
  bool deleted = false,
  int entity = 100,
  String type = 'task',
  int device = 200,
  String time = '2025-01-01T00:00:00Z',
  Map<String, Object?>? payload,
}) => {
  'id': uuid(id),
  'entityType': type,
  'entityId': uuid(entity),
  'parents': parents.map(uuid).toList(),
  'deviceId': uuid(device),
  'createdAt': time,
  'deleted': deleted,
  'payload': payload ?? {'title': title, 'completed': completed},
};

String document(List<Map<String, Object?>> rows, {int dataset = 300}) =>
    jsonEncode({'schema': 1, 'datasetId': uuid(dataset), 'revisions': rows});

RevisionGraph graph(List<Map<String, Object?>> rows, {int dataset = 300}) =>
    RevisionGraph.read(document(rows, dataset: dataset));

RevisionProjection view(RevisionGraph graph) =>
    graph.projection('task', uuid(100))!;

void main() {
  final root = revision(1);
  final left = revision(2, parents: [1], title: 'Green tea', device: 201);
  final right = revision(
    3,
    parents: [1],
    title: 'Black tea',
    device: 202,
    time: '2035-01-01T00:00:00Z',
  );

  test('merge is commutative, idempotent and keeps both edits', () {
    final a = graph([left, root]);
    final b = graph([root, right]);
    final merged = a.merge(b);
    expect(merged.exportCanonical(), b.merge(a).exportCanonical());
    expect(merged.merge(a).exportCanonical(), merged.exportCanonical());
    expect(a.merge(a).exportCanonical(), a.exportCanonical());
    expect(merged.revisions.length, 3);
    expect(view(merged).parentIds, [uuid(2), uuid(3)]);
    expect(view(merged).hasConflict, isTrue);
    expect(view(merged).provisional.id, uuid(2));
    expect(view(a).parentIds, [uuid(2)]);
  });

  test('canonical output sorts nested keys, revisions and parents', () {
    final a = revision(
      4,
      parents: [3, 2],
      payload: {
        'z': [
          {'b': 2, 'a': 1},
        ],
        'a': null,
      },
    );
    final b = revision(
      4,
      parents: [2, 3],
      payload: {
        'a': null,
        'z': [
          {'a': 1, 'b': 2},
        ],
      },
    );
    final first = graph([a, right, root, left]);
    final second = graph([root, left, right, b]);
    final canonical = first.exportCanonical();
    expect(canonical, second.exportCanonical());
    expect(first.merge(second).exportCanonical(), canonical);
    expect(RevisionGraph.read(canonical).exportCanonical(), canonical);
    expect(canonical, contains('"payload":{"a":null,"z":[{"a":1,"b":2}]}'));
    expect(first.revisions.keys, [uuid(1), uuid(2), uuid(3), uuid(4)]);
    expect(view(first).provisional.parents, [uuid(2), uuid(3)]);
  });

  test('identical snapshots coalesce without losing concurrent heads', () {
    final a = revision(2, parents: [1], payload: {'a': 1, 'b': true});
    final b = revision(
      3,
      parents: [1],
      device: 202,
      payload: {'b': true, 'a': 1},
    );
    final result = view(graph([root, a, b]));
    expect(result.hasConflict, isFalse);
    expect(result.parentIds, [uuid(2), uuid(3)]);
    expect(result.visible!.id, uuid(2));
  });

  test('independent roots and completion differences remain visible', () {
    final result = view(graph([root, revision(2, completed: true)]));
    expect(result.hasConflict, isTrue);
    expect(result.parentIds, [uuid(1), uuid(2)]);
  });

  test('resolution covers observed heads and a late branch reopens it', () {
    final resolved = graph([
      root,
      left,
      right,
      revision(4, parents: [2, 3], title: 'Both teas'),
    ]);
    expect(view(resolved).hasConflict, isFalse);
    expect(view(resolved).parentIds, [uuid(4)]);
    final late = graph([
      root,
      revision(5, parents: [1], title: 'Coffee'),
    ]);
    final reopened = view(resolved.merge(late));
    expect(reopened.hasConflict, isTrue);
    expect(reopened.parentIds, [uuid(4), uuid(5)]);
  });

  test('delete versus edit prefers live head, then deletion can resolve', () {
    final tombstone = revision(2, parents: [1], deleted: true, payload: {});
    final deleted = graph([root, tombstone]);
    expect(view(deleted).deleted, isTrue);
    expect(view(deleted).visible, isNull);
    expect(view(deleted.merge(graph([root]))).visible, isNull);
    final mixed = deleted.merge(graph([root, right]));
    expect(view(mixed).hasConflict, isTrue);
    expect(view(mixed).visible!.id, uuid(3));
    expect(view(mixed).parentIds, [uuid(2), uuid(3)]);
    final resolved = graph([
      root,
      tombstone,
      right,
      revision(4, parents: [2, 3], deleted: true),
    ]);
    expect(view(resolved).hasConflict, isFalse);
    expect(view(resolved).visible, isNull);
    expect(view(resolved).parentIds, [uuid(4)]);
  });

  test('concurrent tombstones stay deleted and retain their ancestry', () {
    final result = view(
      graph([
        root,
        revision(2, parents: [1], deleted: true),
        revision(3, parents: [1], deleted: true, payload: {}),
      ]),
    );
    expect(result.hasConflict, isFalse);
    expect(result.visible, isNull);
    expect(result.parentIds, [uuid(2), uuid(3)]);
  });

  test('same ID cannot diverge locally or remotely', () {
    final remote = revision(1, title: 'Different');
    expect(() => graph([root]).merge(graph([remote])), throwsFormatException);
    expect(() => graph([root, remote]), throwsFormatException);
    expect(
      () => graph([root]).merge(graph([revision(1, device: 201)])),
      throwsFormatException,
    );
    expect(graph([root, root]).revisions.length, 1);
    expect(
      () => graph([root]).merge(graph([root], dataset: 301)),
      throwsFormatException,
    );
  });

  test('rejects missing, duplicate, self and foreign parents', () {
    expect(() => graph([left]), throwsFormatException);
    expect(
      () => graph([
        root,
        revision(2, parents: [1, 1]),
      ]),
      throwsFormatException,
    );
    expect(
      () => graph([
        revision(1, parents: [1]),
      ]),
      throwsFormatException,
    );
    expect(
      () => graph([
        root,
        revision(2, parents: [1], entity: 101),
      ]),
      throwsFormatException,
    );
    expect(
      () => graph([
        root,
        revision(2, parents: [1], type: 'list'),
      ]),
      throwsFormatException,
    );
  });

  test('rejects cycles even in disconnected components', () {
    final cycle = [
      revision(2, parents: [3]),
      revision(3, parents: [2]),
    ];
    expect(() => graph(cycle), throwsFormatException);
    expect(() => graph([root, ...cycle]), throwsFormatException);
    expect(
      () => graph([
        root,
        ...cycle,
        revision(4, parents: [3]),
      ]),
      throwsFormatException,
    );
  });

  test('validates wire types, UUIDs, schema and UTC calendar dates', () {
    for (final change in <Map<String, Object?>>[
      {'id': 'bad'},
      {'deviceId': null},
      {'entityId': 42},
      {'entityType': 'note'},
      {'parents': false},
      {'deleted': 0},
      {'payload': []},
      {'createdAt': '2025-02-30T00:00:00Z'},
      {'createdAt': '2025-01-01T00:00:00'},
      {'unknown': true},
    ]) {
      expect(
        () => graph([
          {...root, ...change},
        ]),
        throwsFormatException,
      );
    }
    for (final schema in [2, 1.0, '1']) {
      expect(
        () => RevisionGraph.read(
          jsonEncode({
            'schema': schema,
            'datasetId': uuid(300),
            'revisions': [],
          }),
        ),
        throwsFormatException,
      );
    }
    expect(() => RevisionGraph.read('{'), throwsFormatException);
  });

  test('empty graphs and entity types are isolated', () {
    expect(graph([]).projection('task', uuid(100)), isNull);
    final mixed = graph([root, revision(2, type: 'list')]);
    expect(mixed.heads('list', uuid(100)).single.id, uuid(2));
    expect(mixed.heads('task', uuid(100)).single.id, uuid(1));
  });

  test('snapshots and indexes are deeply immutable', () {
    final data = graph([
      revision(
        1,
        payload: {
          'items': [
            {'name': 'tea'},
          ],
        },
      ),
    ]);
    final snapshot = view(data).provisional;
    expect(() => data.revisions.clear(), throwsUnsupportedError);
    expect(() => view(data).heads.clear(), throwsUnsupportedError);
    expect(() => snapshot.parents.add(uuid(2)), throwsUnsupportedError);
    expect(() => snapshot.payload.clear(), throwsUnsupportedError);
    final items = snapshot.payload['items'] as List;
    expect(() => items.clear(), throwsUnsupportedError);
    expect(() => (items.first as Map).clear(), throwsUnsupportedError);
  });

  test('bounds bytes, nesting and raw revision count', () {
    expect(
      () => RevisionGraph.read(' ' * (8 * 1024 * 1024 + 1)),
      throwsFormatException,
    );
    expect(
      () => RevisionGraph.read('[' * 65 + ']' * 65),
      throwsFormatException,
    );
    expect(
      () => RevisionGraph.read(
        jsonEncode({
          'schema': 1,
          'datasetId': uuid(300),
          'revisions': List.filled(40001, null),
        }),
      ),
      throwsFormatException,
    );
  });

  test('long ancestry is validated iteratively', () {
    final data = graph([
      for (var i = 1; i <= 10000; i++)
        revision(i, parents: i == 1 ? [] : [i - 1], payload: {}),
    ]);
    expect(view(data).parentIds, [uuid(10000)]);
  });
}
