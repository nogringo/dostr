import 'dart:async';
import 'dart:collection';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';

import 'backoff.dart';
import 'queued_upload.dart';
import 'upload_queue_store.dart';

/// Runs once a write stored a record, before the next write starts.
typedef AfterStored = Future<void> Function(QueuedUpload stored);

/// What the queue keeps in memory of a stored record, whatever its status.
final class _Summary {
  final String sha256;
  final String? account;
  final int createdAt;

  /// When the record was first read or stored, to keep the queue order
  /// between records queued in the same millisecond.
  final int sequence;

  /// [QueuedUpload.deliveredAt] once the record is no longer to send, null
  /// before.
  final int? settledAt;

  const _Summary(
    this.sha256,
    this.account,
    this.createdAt,
    this.sequence,
    this.settledAt,
  );

  /// By [createdAt], then [sequence]: the order the records were queued in.
  static int inQueueOrder(_Summary a, _Summary b) {
    final byCreation = a.createdAt.compareTo(b.createdAt);
    return byCreation != 0 ? byCreation : a.sequence.compareTo(b.sequence);
  }
}

/// The records of an [UploadQueueStore], read once. The records still to
/// send stay in memory whole, the others as a summary, and are read again
/// from the backend when needed.
///
/// Writes run one at a time. Each is computed from the records as stored and
/// applied in memory only once the backend stored it, so a failed write
/// changes nothing.
class QueueStore {
  final UploadQueueStore _backend;
  final void Function(Object error, StackTrace stackTrace) _onUnreadable;

  /// The summary of every stored record that could be read.
  final Map<String, _Summary> _summaries = {};

  /// The records still to send, whole, in the order they were queued:
  /// pending, or with a push queued by `reupload`.
  final SplayTreeMap<_Summary, QueuedUpload> _active = SplayTreeMap(
    _Summary.inQueueOrder,
  );

  /// Grows each time a record that was or becomes pending is written.
  int _pendingRevision = 0;

  int _nextSequence = 0;

  /// Keys of the stored records that could not be read, left in the backend.
  final Set<String> _unreadable = {};

  /// The records each write stored, or null for those it deleted.
  final StreamController<Map<String, QueuedUpload?>> _changes =
      StreamController.broadcast(sync: true);
  Future<void>? _loading;
  Future<void> _writing = Future.value();

  /// [onUnreadable] gets a [FormatException] for each stored record that
  /// cannot be read. The record is skipped, but still deleted by the deletes
  /// that match its key.
  QueueStore(
    this._backend, {
    required void Function(Object error, StackTrace stackTrace) onUnreadable,
  }) : _onUnreadable = onUnreadable;

  /// Completes once the writes started so far are done.
  Future<void> get idle => _writing;

  Future<QueuedUpload?> get(String key) async {
    await _ensureLoaded();
    return _read(key);
  }

  /// The record at [key] if it is still to send: pending, or with a push
  /// queued by `reupload`. Reads the records in memory: call it once they are
  /// loaded.
  QueuedUpload? toSend(String key) => switch (_summaries[key]) {
    final summary? => _active[summary],
    null => null,
  };

  /// Writes the record [build] makes of the one stored at [key], or of null,
  /// atomic with the other writes, then runs [afterStored]. Returns the
  /// record as stored.
  Future<QueuedUpload> put(
    String key,
    Future<QueuedUpload> Function(QueuedUpload? existing) build, {
    AfterStored? afterStored,
  }) => _serialized(() async {
    final record = await build(await _read(key));
    await _store(record);
    await afterStored?.call(record);
    return record;
  });

  /// Read-modify-write of the record at [key], atomic with the other writes,
  /// then runs [afterStored] on the record written. Returning null from
  /// [mutate] leaves the record unchanged.
  Future<QueuedUpload?> update(
    String key,
    FutureOr<QueuedUpload?> Function(QueuedUpload current) mutate, {
    AfterStored? afterStored,
  }) => _serialized(() async {
    final current = await _read(key);
    if (current == null) return null;
    final next = await mutate(current);
    if (next == null) return current;
    await _store(next);
    await afterStored?.call(next);
    return next;
  });

  /// Deletes the record at [key] and returns it, or null if there is none or
  /// it could not be read. Runs [afterDeleted] before the next write starts,
  /// whether or not there was a record.
  Future<QueuedUpload?> delete(
    String key, {
    Future<void> Function()? afterDeleted,
  }) => _serialized(() async {
    final record = await _read(key);
    if (_summaries.containsKey(key) || _unreadable.contains(key)) {
      await _remove([key]);
    }
    await afterDeleted?.call();
    return record;
  });

  /// Deletes every record queued under [account], then runs [afterDeleted]
  /// with their keys before the next write starts. Records with no account
  /// never match.
  Future<void> deleteByAccount(
    String account, {
    Future<void> Function(List<String> keys)? afterDeleted,
  }) => _serialized(() async {
    final prefix = QueuedUpload.keyFor(sha256: '', account: account);
    final keys = [
      for (final MapEntry(:key, :value) in _summaries.entries)
        if (value.account == account) key,
      for (final key in _unreadable)
        if (key.startsWith(prefix)) key,
    ];
    await _remove(keys);
    await afterDeleted?.call(keys);
  });

  /// Deletes the records settled before [settledBefore], those a `reupload`
  /// push still owes excepted, then runs [afterDeleted] with them before the
  /// next write starts.
  Future<void> deleteSettled({
    required int settledBefore,
    Future<void> Function(List<({String sha256, String? account})> deleted)?
    afterDeleted,
  }) => _serialized(() async {
    final deleted = {
      for (final MapEntry(:key, :value) in _summaries.entries)
        if (value.settledAt case final settledAt?
            when settledAt < settledBefore && !_active.containsKey(value))
          key: (sha256: value.sha256, account: value.account),
    };
    await _remove(deleted.keys.toList());
    if (deleted.isNotEmpty) await afterDeleted?.call([...deleted.values]);
  });

  /// Deletes every record, then runs [afterDeleted] before the next write
  /// starts, with the accounts they were queued under: null for those queued
  /// under none, and as far as their keys tell for those that could not be
  /// read.
  Future<void> deleteAll({
    Future<void> Function(Set<String?> accounts)? afterDeleted,
  }) => _serialized(() async {
    final accounts = {
      for (final summary in _summaries.values) summary.account,
      for (final key in _unreadable)
        key.contains('|') ? key.substring(0, key.indexOf('|')) : null,
    };
    await _remove([..._summaries.keys, ..._unreadable]);
    await afterDeleted?.call(accounts);
  });

  /// The records due right now, in the order they were queued: those to
  /// attempt, pending or settled with [QueuedUpload.forcedServers] a
  /// `reupload` push still owes, and those whose server set is to resolve. A
  /// record due further ahead than [longestWait] is due now, see [waitOver].
  ///
  /// So is one with a server never tried yet that [inFlight] does not give for
  /// its key: the app closed before its turn came, while the backoff of the
  /// record is that of the servers tried.
  Future<({List<QueuedUpload> toAttempt, List<QueuedUpload> toResolve})>
  findDue({
    required int now,
    required Duration longestWait,
    required Duration longestDeniedWait,
    required Set<BlossomServerUrl> Function(String key) inFlight,
  }) async {
    await _ensureLoaded();
    bool isDue(QueuedUpload record) =>
        record.isDue(
          now,
          longestWait: longestWait,
          longestDeniedWait: longestDeniedWait,
        ) ||
        !inFlight(record.key).containsAll(record.untriedServers);
    return (
      toAttempt: [
        for (final record in _active.values)
          if (record.toAttempt && isDue(record)) record,
      ],
      toResolve: [
        for (final record in _active.values)
          if (record.nextResolutionAt case final end?
              when waitOver(end, now, longestWait))
            record,
      ],
    );
  }

  /// Every record still to send, whenever it is due, in the order they were
  /// queued. Only those queued under [account] when it is given.
  Future<List<QueuedUpload>> findActive({String? account}) async {
    await _ensureLoaded();
    return [
      for (final record in _active.values)
        if (account == null || record.account == account) record,
    ];
  }

  /// Every record, those not to send read again from the backend.
  Future<List<QueuedUpload>> findAll() => _serialized(() async {
    final records = SplayTreeMap<_Summary, QueuedUpload>(_Summary.inQueueOrder);
    await for (final MapEntry(:key, :value) in _backend.readAll()) {
      if (_summaries[key] case final summary?) {
        records[summary] = _active[summary] ?? queuedUploadFromMap(value);
      }
    }
    return records.values.toList();
  });

  /// A live snapshot of the record at [key], null while there is none.
  Stream<QueuedUpload?> watch(String key) {
    StreamSubscription<Map<String, QueuedUpload?>>? changes;
    late final StreamController<QueuedUpload?> controller;
    controller = StreamController<QueuedUpload?>(
      onListen: () {
        var changed = false;
        changes = _changes.stream.listen((written) {
          if (!written.containsKey(key)) return;
          changed = true;
          controller.add(written[key]);
        }, onDone: controller.close);
        get(key).then(
          (record) {
            if (!changed && !controller.isClosed) controller.add(record);
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!controller.isClosed) controller.addError(error, stackTrace);
          },
        );
      },
      onCancel: () => changes?.cancel(),
    );
    return controller.stream;
  }

  /// A live snapshot of the pending records, in the order they were queued.
  Stream<List<QueuedUpload>> watchPending() {
    int? shown;
    StreamSubscription<Map<String, QueuedUpload?>>? changes;
    late final StreamController<List<QueuedUpload>> controller;
    void show() {
      if (controller.isClosed || shown == _pendingRevision) return;
      shown = _pendingRevision;
      controller.add([
        for (final record in _active.values)
          if (record.status == QueuedUploadStatus.pending) record,
      ]);
    }

    controller = StreamController<List<QueuedUpload>>(
      onListen: () {
        changes = _changes.stream.listen(
          (_) => show(),
          onDone: controller.close,
        );
        _ensureLoaded().then(
          (_) => show(),
          onError: (Object error, StackTrace stackTrace) {
            if (!controller.isClosed) controller.addError(error, stackTrace);
          },
        );
      },
      onCancel: () => changes?.cancel(),
    );
    return controller.stream;
  }

  /// Ends the streams of [watch] and [watchPending].
  Future<void> close() => _changes.close();

  /// The record at [key]: in memory while still to send, read from the
  /// backend otherwise.
  Future<QueuedUpload?> _read(String key) async {
    if (toSend(key) case final record?) return record;
    if (!_summaries.containsKey(key)) return null;
    final map = await _backend.read(key);
    return map == null ? null : queuedUploadFromMap(map);
  }

  Future<void> _ensureLoaded() => _loading ??= _load();

  /// Summarizes the stored records one at a time. A read that fails leaves
  /// nothing loaded, and the next call starts over.
  Future<void> _load() async {
    try {
      await for (final MapEntry(:key, :value) in _backend.readAll()) {
        final QueuedUpload record;
        try {
          record = queuedUploadFromMap(value);
        } catch (error, stackTrace) {
          _unreadable.add(key);
          _onUnreadable(
            FormatException('cannot read the stored record $key: $error'),
            stackTrace,
          );
          continue;
        }
        _set(record);
      }
    } catch (_) {
      _loading = null;
      _summaries.clear();
      _active.clear();
      _unreadable.clear();
      _nextSequence = 0;
      rethrow;
    }
  }

  /// Runs [write] once the records are loaded and the writes before it are
  /// done.
  Future<T> _serialized<T>(Future<T> Function() write) {
    final result = _writing.then((_) async {
      await _ensureLoaded();
      return write();
    });
    _writing = result.then((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _store(QueuedUpload record) async {
    await _backend.put({record.key: record.toMap()});
    _unreadable.remove(record.key);
    _set(record);
    _changed({record.key: record});
  }

  Future<void> _remove(List<String> keys) async {
    if (keys.isEmpty) return;
    await _backend.delete(keys);
    for (final key in keys) {
      if (_summaries.remove(key) case final summary?) {
        _notePending(_active.remove(summary));
      }
      _unreadable.remove(key);
    }
    _changed({for (final key in keys) key: null});
  }

  void _set(QueuedUpload record) {
    final key = record.key;
    final summary = _summaries[key] = _Summary(
      record.sha256,
      record.account,
      record.createdAt,
      _summaries[key]?.sequence ?? _nextSequence++,
      record.toSend ? null : record.deliveredAt,
    );
    if (record.toSend) {
      _notePending(_active[summary], record);
      _active[summary] = record;
    } else {
      _notePending(_active.remove(summary));
    }
  }

  void _notePending(QueuedUpload? before, [QueuedUpload? after]) {
    if (before?.status == QueuedUploadStatus.pending ||
        after?.status == QueuedUploadStatus.pending) {
      _pendingRevision++;
    }
  }

  void _changed(Map<String, QueuedUpload?> written) {
    if (!_changes.isClosed) _changes.add(written);
  }
}
