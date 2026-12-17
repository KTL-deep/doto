import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../data/task_store.dart';
import 'dav_packs.dart';
import 'pack_coordinator.dart';
import 'sqlite_adapter.dart';
import 'revisions.dart';

export 'sqlite_adapter.dart' show SyncConflict, ConflictChoiceResult;

const _uuidPattern =
    r'[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}';
final _uuid = RegExp('^$_uuidPattern\$');
final _packName = RegExp('^pack-($_uuidPattern)-[0-9a-f]{64}\\.json\$');

bool _validUuid(String value) => value.length == 36 && _uuid.hasMatch(value);

String _newUuid() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 15) | 64;
  bytes[8] = (bytes[8] & 63) | 128;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
      '${hex.substring(20)}';
}

String _child(Directory parent, String name) =>
    '${parent.path}${Platform.pathSeparator}$name';

final class SyncEndpoint {
  final String baseUrl;
  final String username;
  final Uri collection;

  const SyncEndpoint._(this.baseUrl, this.username, this.collection);

  static SyncEndpoint? parse(String baseUrl, String username) {
    try {
      if (baseUrl.isEmpty ||
          baseUrl.length > 4096 ||
          username.isEmpty ||
          username.length > 512 ||
          username.trim() != username ||
          username == '.' ||
          username == '..' ||
          RegExp(r'[\x00-\x1f\x7f:/\\]').hasMatch(username) ||
          RegExp(r'[\x00-\x20\x7f\\?#]').hasMatch(baseUrl) ||
          !RegExp(r'^https://', caseSensitive: false).hasMatch(baseUrl)) {
        return null;
      }
      final raw = baseUrl.substring(8);
      final slash = raw.indexOf('/');
      final authority = slash < 0 ? raw : raw.substring(0, slash);
      if (authority.isEmpty ||
          authority.contains('@') ||
          authority.contains('%') ||
          authority.endsWith(':')) {
        return null;
      }
      final uri = Uri.parse(baseUrl);
      if (uri.scheme != 'https' ||
          !uri.hasAuthority ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery ||
          uri.hasFragment ||
          uri.port < 1 ||
          uri.port > 65535) {
        return null;
      }
      if (!uri.host.contains(':') &&
          !RegExp(r'^[a-zA-Z0-9.-]+$').hasMatch(uri.host)) {
        return null;
      }
      final prefix = <String>[];
      if (slash >= 0) {
        final parts = raw.substring(slash + 1).split('/');
        if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
        for (final part in parts) {
          final decoded = Uri.decodeComponent(part);
          if (decoded.isEmpty ||
              decoded == '.' ||
              decoded == '..' ||
              RegExp(r'[\x00-\x1f\x7f/\\%]').hasMatch(decoded)) {
            return null;
          }
          prefix.add(decoded);
        }
      }
      final base = uri.replace(pathSegments: [...prefix, '']);
      final segments = [
        ...prefix,
        'remote.php',
        'dav',
        'files',
        username,
        'DoTo',
        '',
      ];
      final collection = base.replace(pathSegments: segments);
      final actual = collection.pathSegments;
      if (collection.origin != base.origin ||
          collection.hasQuery ||
          collection.hasFragment ||
          collection.userInfo.isNotEmpty ||
          actual.length != segments.length) {
        return null;
      }
      for (var i = 0; i < segments.length; i++) {
        if (actual[i] != segments[i]) return null;
      }
      final normalized = base.toString();
      return SyncEndpoint._(
        normalized.endsWith('/')
            ? normalized.substring(0, normalized.length - 1)
            : normalized,
        username,
        collection,
      );
    } catch (_) {
      return null;
    }
  }
}

final class SyncConfig {
  final String baseUrl;
  final String username;
  final String? datasetId;
  final String deviceId;

  const SyncConfig({
    required this.baseUrl,
    required this.username,
    required this.datasetId,
    required this.deviceId,
  });

  Map<String, Object?> toJson() => {
    'baseUrl': baseUrl,
    'username': username,
    'datasetId': datasetId,
    'deviceId': deviceId,
  };

  static SyncConfig _decode(String source) {
    final data = jsonDecode(source);
    if (data is! Map<String, dynamic> ||
        data.length != 4 ||
        !data.containsKey('datasetId') ||
        data['baseUrl'] is! String ||
        data['username'] is! String ||
        data['deviceId'] is! String) {
      throw const FormatException('Invalid sync configuration');
    }
    final endpoint = SyncEndpoint.parse(
      data['baseUrl'] as String,
      data['username'] as String,
    );
    final device = data['deviceId'] as String;
    final dataset = data['datasetId'];
    if (endpoint == null ||
        !_validUuid(device) ||
        (dataset != null && (dataset is! String || !_validUuid(dataset)))) {
      throw const FormatException('Invalid sync configuration');
    }
    return SyncConfig(
      baseUrl: endpoint.baseUrl,
      username: endpoint.username,
      datasetId: dataset as String?,
      deviceId: device,
    );
  }
}

enum SyncSessionStatus {
  synced,
  discovered,
  cancelled,
  invalidConfiguration,
  notConfigured,
  selectionRequired,
  alreadyBound,
  existingDataset,
  missingCollection,
  missingDataset,
  unauthorized,
  forbidden,
  redirect,
  invalidRemote,
  limitExceeded,
  rollback,
  invalidHistory,
  unconfirmed,
  contention,
  retryable,
  transportFailure,
  localFailure,
}

final class SyncSessionResult {
  final SyncSessionStatus status;
  final List<String> datasets;
  final String? datasetId;

  const SyncSessionResult(
    this.status, {
    this.datasets = const [],
    this.datasetId,
  });

  bool get succeeded => status == SyncSessionStatus.synced;
}

/// One request owns one remote. Implementations must not retain credentials
/// after close, and must never create a collection while listing it.
abstract interface class SessionRemote {
  Future<Iterable<String>> listNames();
  Future<void> mkdir();
  PackTransport get transport;
  void close();
}

typedef SessionRemoteFactory =
    SessionRemote Function(Uri collection, String username, String appPassword);

typedef ReadBoundDataset = Future<String?> Function();

final class _DavRemote implements SessionRemote {
  final DavPacks _dav;

  _DavRemote(Uri collection, String username, String password)
    : _dav = DavPacks(collection, username, password);

  @override
  Future<Iterable<String>> listNames() => _dav.list();

  @override
  Future<void> mkdir() => _dav.mkdir();

  @override
  PackTransport get transport => PackTransport(
    listNames: _dav.list,
    getValidated: _dav.get,
    putVerified: _dav.put,
  );

  @override
  void close() {
    _dav.close();
  }
}

final class _ConfigFiles {
  final Directory directory;
  const _ConfigFiles(this.directory);

  File get current => File(_child(directory, 'sync-config.json'));
  File get previous => File(_child(directory, 'sync-config.previous.json'));

  Future<SyncConfig?> read() async {
    var found = false;
    for (final file in [current, previous]) {
      if (!await file.exists()) continue;
      found = true;
      try {
        if (await file.length() > 32768) continue;
        return SyncConfig._decode(await file.readAsString());
      } on FormatException {
        continue;
      }
    }
    if (found) throw const FormatException('Invalid sync configuration');
    return null;
  }

  Future<void> write(SyncConfig config) async {
    await directory.create(recursive: true);
    final temporary = File(_child(directory, '.sync-${_newUuid()}.tmp'));
    final content = jsonEncode(config.toJson());
    try {
      await temporary.create(exclusive: true);
      await temporary.writeAsString(content, flush: true);
      if (await temporary.readAsString() != content) {
        throw const FileSystemException('Configuration verification failed');
      }
      if (await current.exists()) {
        var valid = false;
        try {
          if (await current.length() <= 32768) {
            SyncConfig._decode(await current.readAsString());
            valid = true;
          }
        } on FormatException {
          valid = false;
        }
        if (valid) {
          if (await previous.exists()) await previous.delete();
          await current.rename(previous.path);
        } else {
          await current.delete();
        }
      }
      await temporary.rename(current.path);
    } finally {
      try {
        if (await temporary.exists()) await temporary.delete();
      } on FileSystemException {
        // A temporary file contains only the four nonsecret fields.
      }
    }
  }
}

/// Saves an exact, private recovery copy before SqliteAdapter commits.
Future<void> saveSyncRecovery(Directory privateDirectory, String source) async {
  final parent = Directory(_child(privateDirectory, 'sync-recovery'));
  await parent.create(recursive: true);
  final unique = await parent.createTemp('snapshot-');
  final file = File(_child(unique, 'backup.json'));
  final bytes = utf8.encode(source);
  await file.create(exclusive: true);
  await file.writeAsBytes(bytes, flush: true);
  final actual = await file.readAsBytes();
  if (actual.length != bytes.length) {
    throw const FileSystemException('Recovery verification failed');
  }
  for (var i = 0; i < bytes.length; i++) {
    if (actual[i] != bytes[i]) {
      throw const FileSystemException('Recovery verification failed');
    }
  }
  if (utf8.decode(actual) != source) {
    throw const FileSystemException('Recovery verification failed');
  }
}

enum ConflictInspectionStatus { ready, unavailable, busy, failed }

final class ConflictInspection {
  final ConflictInspectionStatus status;
  final List<SyncConflict> conflicts;

  const ConflictInspection(this.status, {this.conflicts = const []});
}

enum _Operation { discover, create, join, sync }

final class SyncSession {
  final TaskStore _store;
  final Directory privateDirectory;
  final SessionRemoteFactory _open;
  final ReadBoundDataset? _readBinding;
  final _ConfigFiles _files;
  static final Set<String> _active = <String>{};

  SyncSession({
    required this._store,
    required this.privateDirectory,
    SessionRemoteFactory? openRemote,
    ReadBoundDataset? readBoundDataset,
  }) : _open = openRemote ?? _DavRemote.new,
       _readBinding = readBoundDataset,
       _files = _ConfigFiles(privateDirectory);

  Future<SyncConfig?> readConfig() async {
    try {
      return await _files.read();
    } catch (_) {
      throw const FormatException('Unable to read sync configuration');
    }
  }

  Future<String?> _bound() async {
    final reader = _readBinding;
    Object? id;
    if (reader != null) {
      id = await reader();
    } else {
      final history = (await _store.captureSyncState()).history;
      id = history == null ? null : RevisionGraph.read(history).datasetId;
    }
    if (id != null && (id is! String || !_validUuid(id))) {
      throw const FormatException('Invalid local dataset');
    }
    return id as String?;
  }

  Future<SqliteAdapter?> _conflictAdapter({String? expectedDatasetId}) async {
    final config = await _files.read();
    final dataset = config?.datasetId;
    if (config == null ||
        dataset == null ||
        (expectedDatasetId != null && expectedDatasetId != dataset) ||
        await _bound() != dataset) {
      return null;
    }
    // The adapter independently validates its captured history binding.
    return SqliteAdapter(
      store: _store,
      datasetId: dataset,
      deviceId: config.deviceId,
      saveVerifiedRecovery: (source) async {
        await saveSyncRecovery(privateDirectory, source);
        final current = await _files.read();
        if (current == null ||
            current.datasetId != dataset ||
            current.deviceId != config.deviceId ||
            current.baseUrl != config.baseUrl ||
            current.username != config.username) {
          throw StateError('Sync binding changed during recovery');
        }
      },
    );
  }

  /// Local inspection only. No credentials, transport or database writes.
  Future<ConflictInspection> inspectConflicts() async {
    final key = privateDirectory.absolute.uri.normalizePath().toString();
    if (!_active.add(key)) {
      return const ConflictInspection(ConflictInspectionStatus.busy);
    }
    try {
      final adapter = await _conflictAdapter();
      if (adapter == null) {
        return const ConflictInspection(ConflictInspectionStatus.unavailable);
      }
      final conflicts = await adapter.inspectConflicts();
      return ConflictInspection(
        ConflictInspectionStatus.ready,
        conflicts: conflicts,
      );
    } catch (_) {
      return const ConflictInspection(ConflictInspectionStatus.failed);
    } finally {
      _active.remove(key);
    }
  }

  /// Commit a local merge revision. Upload requires a later explicit sync.
  Future<ConflictChoiceResult> chooseConflict({
    required String datasetId,
    required String entityType,
    required String entityId,
    required String selectedRevisionId,
    required List<String> expectedHeadIds,
  }) async {
    final key = privateDirectory.absolute.uri.normalizePath().toString();
    if (!_active.add(key)) return ConflictChoiceResult.busy;
    try {
      final expected = List<String>.unmodifiable(expectedHeadIds);
      final adapter = await _conflictAdapter(expectedDatasetId: datasetId);
      if (adapter == null) return ConflictChoiceResult.unavailable;
      return await adapter.chooseConflict(
        entityType: entityType,
        entityId: entityId,
        selectedRevisionId: selectedRevisionId,
        expectedHeadIds: expected,
      );
    } catch (_) {
      return ConflictChoiceResult.failed;
    } finally {
      _active.remove(key);
    }
  }

  Future<SyncSessionResult> discover({
    required String baseUrl,
    required String username,
    required String? appPassword,
  }) => _run(_Operation.discover, baseUrl, username, appPassword);

  Future<SyncSessionResult> create({
    required String baseUrl,
    required String username,
    required String? appPassword,
    bool createMissingCollection = false,
  }) => _run(
    _Operation.create,
    baseUrl,
    username,
    appPassword,
    createMissingCollection: createMissingCollection,
  );

  Future<SyncSessionResult> join({
    required String baseUrl,
    required String username,
    required String? appPassword,
    required String? datasetId,
  }) => _run(
    _Operation.join,
    baseUrl,
    username,
    appPassword,
    selected: datasetId,
  );

  Future<SyncSessionResult> syncNow({required String? appPassword}) =>
      _run(_Operation.sync, null, null, appPassword);

  Future<SyncSessionResult> _run(
    _Operation operation,
    String? baseUrl,
    String? username,
    String? password, {
    String? selected,
    bool createMissingCollection = false,
  }) async {
    if (password == null) {
      return const SyncSessionResult(SyncSessionStatus.cancelled);
    }
    if (password.isEmpty || RegExp(r'[\x00\r\n]').hasMatch(password)) {
      return const SyncSessionResult(SyncSessionStatus.invalidConfiguration);
    }
    if (operation == _Operation.join && selected == null) {
      return const SyncSessionResult(SyncSessionStatus.selectionRequired);
    }
    if (selected != null && !_validUuid(selected)) {
      return const SyncSessionResult(SyncSessionStatus.invalidConfiguration);
    }
    SyncEndpoint? endpoint;
    if (operation != _Operation.sync) {
      endpoint = SyncEndpoint.parse(baseUrl!, username!);
      if (endpoint == null) {
        return const SyncSessionResult(SyncSessionStatus.invalidConfiguration);
      }
    }
    final key = privateDirectory.absolute.uri.normalizePath().toString();
    if (!_active.add(key)) {
      return const SyncSessionResult(SyncSessionStatus.contention);
    }
    SessionRemote? remote;
    var remotePhase = false;
    try {
      final old = await _files.read();
      if (operation == _Operation.sync) {
        if (old == null || old.datasetId == null) {
          return const SyncSessionResult(SyncSessionStatus.notConfigured);
        }
        endpoint = SyncEndpoint.parse(old.baseUrl, old.username);
        selected = old.datasetId;
      }
      if (endpoint == null) {
        return const SyncSessionResult(SyncSessionStatus.invalidConfiguration);
      }
      final target = endpoint;
      final bound = await _bound();
      final configured = old?.datasetId;
      if (bound != null && configured != null && bound != configured) {
        return const SyncSessionResult(SyncSessionStatus.alreadyBound);
      }
      final existing = bound ?? configured;
      if (operation == _Operation.create && existing != null) {
        return SyncSessionResult(
          SyncSessionStatus.alreadyBound,
          datasetId: existing,
        );
      }
      if (selected != null && existing != null && existing != selected) {
        return SyncSessionResult(
          SyncSessionStatus.alreadyBound,
          datasetId: existing,
        );
      }
      remotePhase = true;
      final connection = _open(target.collection, target.username, password);
      remote = connection;
      Iterable<String> listing;
      try {
        listing = await connection.listNames();
      } on DavPackException catch (error) {
        if (error.kind != DavPackError.missing ||
            operation != _Operation.create ||
            !createMissingCollection) {
          rethrow;
        }
        try {
          await connection.mkdir();
        } on DavPackException catch (mkdirError) {
          if (mkdirError.kind != DavPackError.alreadyExists ||
              mkdirError.statusCode != 405) {
            rethrow;
          }
        }
        listing = await connection.listNames();
      }
      final ids = <String>{};
      var count = 0;
      for (final name in listing) {
        if (++count > DavPacks.maxNames) {
          return const SyncSessionResult(SyncSessionStatus.limitExceeded);
        }
        final match = _packName.firstMatch(name);
        if (match != null && match.end == name.length) {
          ids.add(match.group(1)!);
        }
      }
      final candidates = List<String>.unmodifiable(ids.toList()..sort());
      if (operation == _Operation.discover) {
        return SyncSessionResult(
          SyncSessionStatus.discovered,
          datasets: candidates,
          datasetId: existing,
        );
      }
      if (operation == _Operation.create && ids.isNotEmpty) {
        return SyncSessionResult(
          SyncSessionStatus.existingDataset,
          datasets: candidates,
        );
      }
      if (operation != _Operation.create && !ids.contains(selected)) {
        return SyncSessionResult(
          SyncSessionStatus.missingDataset,
          datasets: candidates,
          datasetId: selected,
        );
      }
      remotePhase = false;
      final dataset = selected ?? _newUuid();
      final device = old?.deviceId ?? _newUuid();
      if (old == null) {
        await _files.write(
          SyncConfig(
            baseUrl: target.baseUrl,
            username: target.username,
            datasetId: null,
            deviceId: device,
          ),
        );
      }
      final latest = await _bound();
      if ((latest != null && latest != dataset) ||
          (operation == _Operation.create && latest != null)) {
        return SyncSessionResult(
          SyncSessionStatus.alreadyBound,
          datasetId: latest,
        );
      }
      final local = SqliteAdapter(
        store: _store,
        datasetId: dataset,
        deviceId: device,
        saveVerifiedRecovery: (source) =>
            saveSyncRecovery(privateDirectory, source),
      );
      final coordinator = PackCoordinator(
        datasetId: dataset,
        local: local,
        transport: connection.transport,
        isConfigured: () => latest != null || configured != null,
      );
      final outcome = operation == _Operation.create
          ? await coordinator.initialize()
          : await coordinator.sync();
      final after = await _bound();
      if (after != null && after != dataset) {
        return SyncSessionResult(
          SyncSessionStatus.alreadyBound,
          datasetId: after,
        );
      }
      if (outcome == PackSyncOutcome.synced && after != dataset) {
        return SyncSessionResult(
          SyncSessionStatus.localFailure,
          datasetId: dataset,
        );
      }
      if (outcome == PackSyncOutcome.synced ||
          (after == dataset && configured == null)) {
        if (old?.baseUrl != target.baseUrl ||
            old?.username != target.username ||
            configured != dataset) {
          await _files.write(
            SyncConfig(
              baseUrl: target.baseUrl,
              username: target.username,
              datasetId: dataset,
              deviceId: device,
            ),
          );
        }
      }
      return SyncSessionResult(_outcome(outcome), datasetId: dataset);
    } on DavPackException catch (error) {
      return SyncSessionResult(_davStatus(error));
    } catch (_) {
      return SyncSessionResult(
        remotePhase
            ? SyncSessionStatus.transportFailure
            : SyncSessionStatus.localFailure,
      );
    } finally {
      try {
        remote?.close();
      } catch (_) {
        // Cleanup failures must never expose transport exception contents.
      }
      _active.remove(key);
    }
  }

  static SyncSessionStatus _outcome(PackSyncOutcome outcome) =>
      switch (outcome) {
        PackSyncOutcome.synced => SyncSessionStatus.synced,
        PackSyncOutcome.missingDataset => SyncSessionStatus.missingDataset,
        PackSyncOutcome.alreadyInitialized => SyncSessionStatus.existingDataset,
        PackSyncOutcome.rollback => SyncSessionStatus.rollback,
        PackSyncOutcome.invalidHistory => SyncSessionStatus.invalidHistory,
        PackSyncOutcome.limitExceeded => SyncSessionStatus.limitExceeded,
        PackSyncOutcome.unconfirmed => SyncSessionStatus.unconfirmed,
        PackSyncOutcome.contention => SyncSessionStatus.contention,
        PackSyncOutcome.transportFailure => SyncSessionStatus.transportFailure,
        PackSyncOutcome.localFailure => SyncSessionStatus.localFailure,
      };

  static SyncSessionStatus _davStatus(DavPackException error) {
    if (error.retryable) return SyncSessionStatus.retryable;
    return switch (error.kind) {
      DavPackError.invalidConfiguration =>
        SyncSessionStatus.invalidConfiguration,
      DavPackError.missing => SyncSessionStatus.missingCollection,
      DavPackError.unauthorized => SyncSessionStatus.unauthorized,
      DavPackError.forbidden => SyncSessionStatus.forbidden,
      DavPackError.redirect => SyncSessionStatus.redirect,
      DavPackError.tooLarge => SyncSessionStatus.limitExceeded,
      DavPackError.invalidDataset ||
      DavPackError.invalidName ||
      DavPackError.invalidBytes ||
      DavPackError.invalidListing => SyncSessionStatus.invalidRemote,
      _ => SyncSessionStatus.transportFailure,
    };
  }
}
