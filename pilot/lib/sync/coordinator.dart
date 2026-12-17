import 'dart:convert';
import 'dart:typed_data';

import 'revisions.dart';
import 'webdav_transport.dart';

enum SyncOutcome {
  synced,
  busy,
  missing,
  rollback,
  invalidRemote,
  wrongDataset,
  unsafeEtag,
  authDenied,
  unavailable,
  unverified,
  exhausted,
  localFailure,
}

final class LocalBundle<G> {
  LocalBundle(this.graph, this.generation, Set<String> confirmedIds)
    : confirmedIds = Set.unmodifiable(confirmedIds);

  final G graph;
  final int generation;
  final Set<String> confirmedIds;
}

abstract interface class LocalAdapter<G> {
  Future<LocalBundle<G>> load();

  /// Atomically checks generation, makes and checks a recovery copy before
  /// projection changes, then commits graph, confirmations and generation.
  /// A generation mismatch returns false without changing anything.
  Future<bool> apply(
    int expectedGeneration,
    G merged,
    Set<String> confirmedIds,
  );
}

typedef RemoteSnapshot = ({List<int> bytes, String? etag});
typedef CreateRemote = Future<void> Function(Uint8List bytes);
typedef UpdateRemote = Future<void> Function(Uint8List bytes, String etag);

enum RemoteFailure {
  conflict,
  retryable,
  network,
  timeout,
  authDenied,
  missing,
  other,
}

/// The transport must implement create with If-None-Match: * and update
/// with If-Match using the supplied strong ETag. Reads must be fresh.
final class DoToCoordinator extends SyncCoordinator<RevisionGraph> {
  DoToCoordinator({
    required super.local,
    required Future<WebDavDocument?> Function() readRemote,
    required super.createRemote,
    required super.updateRemote,
    super.maxAttempts,
  }) : super(
         readRemote: () async {
           final document = await readRemote();
           if (document == null) return null;
           return (bytes: document.bytes, etag: document.etag);
         },
         parse: RevisionGraph.read,
         dataset: (graph) => graph.datasetId,
         ids: (graph) => graph.revisions.keys.toSet(),
         merge: (left, right) => left.merge(right),
         encode: (graph) => graph.exportCanonical(),
         classify: (error) {
           if (error is WebDavException) {
             for (final failure in RemoteFailure.values) {
               if (failure.name == error.kind.name) return failure;
             }
           }
           return RemoteFailure.other;
         },
       );
}

/// Generic graph operations allow testing the protocol with synthetic data.
/// Graphs must be immutable and merge must reject conflicting revision IDs.
base class SyncCoordinator<G extends Object> {
  SyncCoordinator({
    required this._local,
    required Future<RemoteSnapshot?> Function() readRemote,
    required CreateRemote createRemote,
    required UpdateRemote updateRemote,
    required this._parse,
    required this._dataset,
    required this._ids,
    required this._merge,
    required this._encode,
    required this._classify,
    int maxAttempts = 4,
  }) : _read = readRemote,
       _create = createRemote,
       _update = updateRemote,
       _limit = RangeError.checkValueInInterval(
         maxAttempts,
         1,
         32,
         'maxAttempts',
       );

  final LocalAdapter<G> _local;
  final Future<RemoteSnapshot?> Function() _read;
  final CreateRemote _create;
  final UpdateRemote _update;
  final G Function(String) _parse;
  final String Function(G) _dataset;
  final Set<String> Function(G) _ids;
  final G Function(G, G) _merge;
  final String Function(G) _encode;
  final RemoteFailure Function(Object) _classify;
  final int _limit;
  bool _running = false;

  Future<SyncOutcome> run() => _start(false);
  Future<SyncOutcome> initialize() => _start(true);

  Future<SyncOutcome> _start(bool initialize) async {
    if (_running) return SyncOutcome.busy;
    _running = true;
    try {
      return await _sync(initialize);
    } catch (_) {
      return SyncOutcome.localFailure;
    } finally {
      _running = false;
    }
  }

  static bool _strong(String? etag) =>
      etag != null &&
      RegExp(r'^"[\x21\x23-\x7e\x80-\xff]*"$').hasMatch(etag) &&
      !etag.endsWith('\n');

  Future<RemoteSnapshot?> _fetch() async {
    try {
      return await _read();
    } catch (error) {
      if (_classify(error) == RemoteFailure.missing) return null;
      rethrow;
    }
  }

  SyncOutcome _readError(Object error) =>
      _classify(error) == RemoteFailure.authDenied
      ? SyncOutcome.authDenied
      : SyncOutcome.unavailable;

  G _decode(RemoteSnapshot snapshot) =>
      _parse(utf8.decode(snapshot.bytes, allowMalformed: false));

  Future<SyncOutcome> _sync(bool initialize) async {
    final observed = <String>{};
    var seenRemote = false;
    var uncertain = false;
    String? datasetId;
    G? previousRemote;

    for (var attempt = 0; attempt < _limit; attempt++) {
      final local = await _local.load();
      final graph = local.graph;
      datasetId ??= _dataset(graph);
      if (_dataset(graph) != datasetId ||
          !_ids(graph).containsAll(local.confirmedIds)) {
        return SyncOutcome.localFailure;
      }
      observed.addAll(local.confirmedIds);

      RemoteSnapshot? snapshot;
      try {
        snapshot = await _fetch();
      } catch (error) {
        return uncertain ? SyncOutcome.unverified : _readError(error);
      }

      var merged = graph;
      var remoteIds = <String>{};
      if (snapshot == null) {
        if (uncertain) return SyncOutcome.unverified;
        if (seenRemote || observed.isNotEmpty) return SyncOutcome.rollback;
        if (!initialize) return SyncOutcome.missing;
      } else {
        seenRemote = true;
        try {
          final remote = _decode(snapshot);
          if (_dataset(remote) != datasetId) return SyncOutcome.wrongDataset;
          remoteIds = _ids(remote);
          if (!remoteIds.containsAll(observed)) return SyncOutcome.rollback;
          if (previousRemote != null) _merge(previousRemote, remote);
          merged = _merge(graph, remote);
          previousRemote = remote;
          observed.addAll(remoteIds);
        } catch (_) {
          return SyncOutcome.invalidRemote;
        }
      }

      final wanted = _ids(merged);
      if (snapshot == null || !remoteIds.containsAll(wanted)) {
        if (snapshot != null && !_strong(snapshot.etag)) {
          return SyncOutcome.unsafeEtag;
        }
        final bytes = Uint8List.fromList(utf8.encode(_encode(merged)));
        var ambiguous = false;
        try {
          if (snapshot == null) {
            await _create(bytes);
          } else {
            await _update(bytes, snapshot.etag!);
          }
        } catch (error) {
          switch (_classify(error)) {
            case RemoteFailure.conflict:
              // A failed create also establishes that a document existed.
              seenRemote = true;
              continue;
            case RemoteFailure.network:
            case RemoteFailure.timeout:
            case RemoteFailure.retryable:
              ambiguous = true;
            case RemoteFailure.authDenied:
              return SyncOutcome.authDenied;
            case RemoteFailure.missing:
              return seenRemote ? SyncOutcome.rollback : SyncOutcome.missing;
            case RemoteFailure.other:
              return SyncOutcome.unverified;
          }
        }

        uncertain = true;
        RemoteSnapshot? check;
        try {
          check = await _fetch();
        } catch (_) {
          return SyncOutcome.unverified;
        }
        if (check == null) return SyncOutcome.unverified;
        seenRemote = true;
        try {
          final verified = _decode(check);
          if (_dataset(verified) != datasetId) return SyncOutcome.wrongDataset;
          final verifiedIds = _ids(verified);
          if (!verifiedIds.containsAll(observed)) return SyncOutcome.rollback;
          // Merge checks content equality as well as shared IDs.
          merged = _merge(merged, verified);
          previousRemote = verified;
          observed.addAll(verifiedIds);
          if (!verifiedIds.containsAll(wanted)) {
            if (ambiguous) continue;
            return SyncOutcome.unverified;
          }
          remoteIds = verifiedIds;
        } catch (_) {
          return SyncOutcome.invalidRemote;
        }
      }

      uncertain = false;
      if (await _local.apply(
        local.generation,
        merged,
        Set.unmodifiable(remoteIds),
      )) {
        return SyncOutcome.synced;
      }
      // A concurrent local edit requires fresh snapshots on both sides.
    }
    return uncertain ? SyncOutcome.unverified : SyncOutcome.exhausted;
  }
}
