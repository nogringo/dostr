import 'dart:async';
import 'dart:collection';

import 'package:dostr_core/dostr_core.dart' show RelayUrl;

import 'attempt.dart';
import 'backoff.dart';
import 'deletion.dart';
import 'publish_queue_store.dart';
import 'queued_publish.dart';
import 'record_summary.dart';
import 'replaceable.dart';

/// What the newer versions of a replaceable or addressable event do with the
/// relays an older version still owes.
enum Coverage {
  /// At least one relay gets no newer version.
  none,

  /// Newer versions hold, or are still headed to, every relay.
  headedTo,

  /// Newer versions hold every relay.
  held,
}

/// The records of a [PublishQueueStore], read once. The records still to
/// send stay in memory whole, the others as a [RecordSummary], and are read
/// again from the backend when needed.
///
/// Writes run one at a time. Each is computed from the records as stored and
/// applied in memory only once the backend stored it, so a failed write
/// changes nothing.
class QueueStore {
  final PublishQueueStore _backend;
  final void Function(Object error, StackTrace stackTrace) _onUnreadable;

  /// The summary of every stored record that could be read.
  final Map<String, RecordSummary> _summaries = {};

  /// The records still to send, whole, in the order they were queued:
  /// pending, or with a push queued by `republish`.
  final SplayTreeMap<RecordSummary, QueuedPublish> _active = SplayTreeMap(
    RecordSummary.inQueueOrder,
  );

  /// Grows each time a record that was or becomes pending is written.
  int _pendingRevision = 0;

  int _nextSequence = 0;

  /// Keys of the stored records that could not be read, left in the backend.
  final Set<String> _unreadable = {};

  /// Keys of the records still to send by event id.
  final Map<String, Set<String>> _byId = {};

  /// Keys of the records by replaceable or addressable address.
  final Map<String, Set<String>> _byAddress = {};

  /// Keys of the deletion requests, not cancelled, by the ids and addresses
  /// they name.
  final Map<String, Set<String>> _deletions = {};

  /// Keys of the pending or failed records that cut each relay off as
  /// unreachable.
  final Map<RelayUrl, Set<String>> _cutOff = {};

  /// Keys of the pending or failed records that cut relays off for asking an
  /// identity.
  final Set<String> _identityCutOff = {};

  /// The records each write stored, or null for those it deleted.
  final StreamController<Map<String, QueuedPublish?>> _changes =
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

  Future<QueuedPublish?> get(String key) async {
    await _ensureLoaded();
    return _read(key);
  }

  /// The record at [key] if it is still to send: pending, or with a push
  /// queued by `republish`. Reads the records in memory: call it once they are
  /// loaded.
  QueuedPublish? toSend(String key) => switch (_summaries[key]) {
    final summary? => _active[summary],
    null => null,
  };

  /// Writes the record [build] makes of the one stored at [key], or of null,
  /// atomic with the other writes. At [now], a pending record that a
  /// deletion request in the store deletes is stored cancelled, one whose
  /// relays all hold a newer version superseded, and a deletion request
  /// cancels the pending records it deletes. Returns the record as stored.
  Future<QueuedPublish> put(
    String key,
    Future<QueuedPublish> Function(QueuedPublish? existing) build, {
    required int now,
  }) => _serialized(() async {
    final record = await build(await _read(key));
    final stored =
        _cancelledIfDeleted(record, now) ??
        _supersededIfHeld(record, now) ??
        record;
    await _store([stored, ..._cancelledBy(stored, now)]);
    return stored;
  });

  /// Read-modify-write of the record at [key], atomic with the other writes.
  /// Returning null from [mutate] leaves the record unchanged.
  Future<QueuedPublish?> update(
    String key,
    QueuedPublish? Function(QueuedPublish current) mutate,
  ) => _serialized(() async {
    final current = await _read(key);
    if (current == null) return null;
    final next = mutate(current);
    if (next == null) return current;
    await _store([next]);
    return next;
  });

  /// What the newer versions of [record] do with the relays it owes, those
  /// its relay set still to resolve gives left out if [knownRelaysOnly].
  /// Always [Coverage.none] for a record that is not pending or has a push
  /// queued by `republish`. Reads the summaries in memory: call it once they
  /// are loaded.
  Coverage coverage(QueuedPublish record, {bool knownRelaysOnly = false}) =>
      _coverage(
        record,
        _newerVersions(record),
        knownRelaysOnly: knownRelaysOnly,
      );

  /// Marks the record at [key] superseded at [now] if newer versions hold
  /// every relay it owes.
  Future<void> supersede(String key, int now) =>
      update(key, (record) => _supersededIfHeld(record, now));

  QueuedPublish? _supersededIfHeld(QueuedPublish record, int now) {
    final newer = _newerVersions(record);
    if (_coverage(record, newer) != Coverage.held) return null;
    final newest = newer
        .map((summary) => summary.version!)
        .reduce((a, b) => replaces(b, a) ? b : a);
    return record.copyWith(supersededBy: newest.id, supersededAt: now);
  }

  List<RecordSummary> _newerVersions(QueuedPublish record) {
    final address = replaceableAddress(record.event);
    if (address == null) return const [];
    final version = versionOf(record.event);
    return [
      for (final key in _byAddress[address] ?? const <String>{})
        if (_summaries[key]! case final other
            when replaces(other.version!, version))
          other,
    ];
  }

  /// A relay set still to resolve is only covered by a pending newer version
  /// that has the same set to resolve.
  Coverage _coverage(
    QueuedPublish record,
    List<RecordSummary> newer, {
    bool knownRelaysOnly = false,
  }) {
    final set = knownRelaysOnly ? null : record.pendingRelaySet;
    final owed = record.remainingRelays;
    if (newer.isEmpty ||
        record.status != QueuedPublishStatus.pending ||
        record.forcedRelays != null ||
        (set == null && owed.isEmpty)) {
      return Coverage.none;
    }
    final held = {for (final other in newer) ...other.acked};
    if (set == null && owed.every(held.contains)) return Coverage.held;
    final pending = [
      for (final other in newer)
        if (_active[other] case final version?
            when version.status == QueuedPublishStatus.pending)
          version,
    ];
    final headedTo = {
      ...held,
      for (final other in pending) ...other.remainingRelays,
    };
    final setCovered =
        set == null || pending.any((other) => other.pendingRelaySet == set);
    return setCovered && owed.every(headedTo.contains)
        ? Coverage.headedTo
        : Coverage.none;
  }

  /// [record] cancelled at [now] by a deletion request in the store that
  /// deletes it, or null when it is not pending or none does.
  QueuedPublish? _cancelledIfDeleted(QueuedPublish record, int now) {
    if (record.status != QueuedPublishStatus.pending) return null;
    for (final target in deletableAs(record.event)) {
      for (final key in _deletions[target] ?? const <String>{}) {
        final deletion = _summaries[key]!.deletion!;
        if (deletes(deletion, record.event)) {
          return cancelled(record, now, deletedBy: deletion.id);
        }
      }
    }
    return null;
  }

  /// The records [deletion] cancels at [now] when it is a deletion request
  /// not cancelled: the pending records of the events it deletes, and the
  /// pushes `republish` queued on the others. Both are still to send, so in
  /// memory.
  List<QueuedPublish> _cancelledBy(QueuedPublish deletion, int now) {
    if (deletion.status == QueuedPublishStatus.cancelled) return const [];
    final targets = <String, QueuedPublish>{};
    for (final target in deletionTargets(deletion.event)) {
      for (final key in {...?_byId[target], ...?_byAddress[target]}) {
        final record = toSend(key);
        if (record == null || !deletes(deletion.event, record.event)) continue;
        if (cancelled(record, now, deletedBy: deletion.id) case final next?) {
          targets[key] = next;
        }
      }
    }
    return targets.values.toList();
  }

  /// Retries [relays] at [now] on the records that cut them off as
  /// unreachable. Returns the keys of the records reopened.
  Future<List<String>> reopenCutOff(
    Iterable<RelayUrl> relays, {
    required int now,
  }) => _serialized(() async {
    final reopened = <String, QueuedPublish>{};
    for (final relay in relays) {
      for (final key in [...?_cutOff[relay]]) {
        final record = reopened[key] ?? await _read(key);
        if (record != null) reopened[key] = reopen(record, [relay], now);
      }
    }
    if (reopened.isEmpty) return const [];
    await _store(reopened.values.toList());
    return reopened.keys.toList();
  });

  /// The keys of the records that cut each relay off as unreachable, oldest
  /// first. Reads the summaries in memory: call it once they are loaded.
  Map<RelayUrl, List<String>> cutOff() => {
    for (final MapEntry(key: relay, value: keys) in _cutOff.entries)
      relay: [for (final summary in _inQueueOrder(keys)) summary.key],
  };

  /// The summaries of the records that cut relays off for asking an
  /// identity, oldest first. Reads the summaries in memory: call it once
  /// they are loaded.
  List<RecordSummary> identityCutOff() => _inQueueOrder(_identityCutOff);

  /// Deletes the record at [key] and returns it, or null if there is none or
  /// it could not be read.
  Future<QueuedPublish?> delete(String key) => _serialized(() async {
    final record = await _read(key);
    if (_summaries.containsKey(key) || _unreadable.contains(key)) {
      await _remove([key]);
    }
    return record;
  });

  /// Deletes the records that settled before [settledBefore], with no push
  /// queued by `republish`.
  Future<void> deleteSettled({required int settledBefore}) => _serialized(
    () => _remove([
      for (final summary in _summaries.values)
        if (summary.settledAt case final settledAt?
            when settledAt < settledBefore && !_active.containsKey(summary))
          summary.key,
    ]),
  );

  /// Deletes every record queued under [account]. Records with no account
  /// never match.
  Future<void> deleteByAccount(String account) => _serialized(() {
    final prefix = QueuedPublish.keyFor(eventId: '', account: account);
    return _remove([
      for (final summary in _summaries.values)
        if (summary.account == account) summary.key,
      for (final key in _unreadable)
        if (key.startsWith(prefix)) key,
    ]);
  });

  Future<void> deleteAll() =>
      _serialized(() => _remove([..._summaries.keys, ..._unreadable]));

  /// The records due right now, in the order they were queued: those to
  /// attempt, pending or terminal but carrying a [QueuedPublish.forcedRelays]
  /// override that hasn't been consumed yet, and those whose relay set is to
  /// resolve. A record due further ahead than [longestWait] is due now, see
  /// [waitOver].
  ///
  /// So is one with a relay never tried yet that [inFlight] does not give for
  /// its key: the app closed before its turn came, while the backoff of the
  /// record is that of the relays tried.
  Future<({List<QueuedPublish> toAttempt, List<QueuedPublish> toResolve})>
  findDue({
    required int now,
    required Duration longestWait,
    required Set<RelayUrl> Function(String key) inFlight,
  }) async {
    await _ensureLoaded();
    bool isDue(QueuedPublish record) =>
        waitOver(record.nextAttemptAt, now, longestWait) ||
        !inFlight(record.key).containsAll(record.untriedRelays);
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

  /// Every record, those not to send read again from the backend.
  Future<List<QueuedPublish>> findAll() => _serialized(() async {
    final records = SplayTreeMap<RecordSummary, QueuedPublish>(
      RecordSummary.inQueueOrder,
    );
    await for (final MapEntry(:key, :value) in _backend.readAll()) {
      if (_summaries[key] case final summary?) {
        records[summary] = _active[summary] ?? queuedPublishFromMap(value);
      }
    }
    return records.values.toList();
  });

  /// A live snapshot of the record at [key], null while there is none.
  Stream<QueuedPublish?> watch(String key) {
    StreamSubscription<Map<String, QueuedPublish?>>? changes;
    late final StreamController<QueuedPublish?> controller;
    controller = StreamController<QueuedPublish?>(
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
  Stream<List<QueuedPublish>> watchPending() {
    int? shown;
    StreamSubscription<Map<String, QueuedPublish?>>? changes;
    late final StreamController<List<QueuedPublish>> controller;
    void show() {
      if (controller.isClosed || shown == _pendingRevision) return;
      shown = _pendingRevision;
      controller.add([
        for (final record in _active.values)
          if (record.status == QueuedPublishStatus.pending) record,
      ]);
    }

    controller = StreamController<List<QueuedPublish>>(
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
  Future<QueuedPublish?> _read(String key) async {
    if (toSend(key) case final record?) return record;
    if (!_summaries.containsKey(key)) return null;
    return _decoded(await _backend.read(key));
  }

  static QueuedPublish? _decoded(Map<String, Object?>? map) =>
      map == null ? null : queuedPublishFromMap(map);

  Future<void> _ensureLoaded() => _loading ??= _load();

  /// Summarizes the stored records one at a time. A read that fails leaves
  /// nothing loaded, and the next call starts over.
  Future<void> _load() async {
    try {
      await for (final MapEntry(:key, :value) in _backend.readAll()) {
        final QueuedPublish record;
        try {
          record = queuedPublishFromMap(value);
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
      _forgetAll();
      rethrow;
    }
  }

  void _forgetAll() {
    _summaries.clear();
    _active.clear();
    _unreadable.clear();
    _byId.clear();
    _byAddress.clear();
    _deletions.clear();
    _cutOff.clear();
    _identityCutOff.clear();
    _nextSequence = 0;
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

  Future<void> _store(List<QueuedPublish> records) async {
    await _backend.put({
      for (final record in records) record.key: record.toMap(),
    });
    for (final record in records) {
      _unreadable.remove(record.key);
      _set(record);
    }
    _changed({for (final record in records) record.key: record});
  }

  Future<void> _remove(List<String> keys) async {
    if (keys.isEmpty) return;
    await _backend.delete(keys);
    for (final key in keys) {
      if (_summaries.remove(key) case final summary?) {
        _unindex(summary);
        _forget(summary);
      }
      _unreadable.remove(key);
    }
    _changed({for (final key in keys) key: null});
  }

  void _set(QueuedPublish record) {
    final key = record.key;
    final previous = _summaries[key];
    if (previous != null) _unindex(previous);
    final summary = RecordSummary.of(
      record,
      sequence: previous?.sequence ?? _nextSequence++,
    );
    _summaries[key] = summary;
    _index(summary);
    if (record.status == QueuedPublishStatus.pending ||
        record.forcedRelays != null) {
      _notePending(_active[summary], record);
      _active[summary] = record;
      (_byId[record.id] ??= {}).add(key);
    } else {
      _forget(summary);
    }
  }

  void _forget(RecordSummary summary) {
    final record = _active.remove(summary);
    if (record == null) return;
    _notePending(record);
    _drop(_byId, record.id, summary.key);
  }

  void _notePending(QueuedPublish? before, [QueuedPublish? after]) {
    if (before?.status == QueuedPublishStatus.pending ||
        after?.status == QueuedPublishStatus.pending) {
      _pendingRevision++;
    }
  }

  void _changed(Map<String, QueuedPublish?> written) {
    if (!_changes.isClosed) _changes.add(written);
  }

  void _index(RecordSummary summary) {
    final key = summary.key;
    if (summary.address case final address?) {
      (_byAddress[address] ??= {}).add(key);
    }
    for (final relay in summary.unreachableCutOff) {
      (_cutOff[relay] ??= {}).add(key);
    }
    if (summary.identityCutOff.isNotEmpty) _identityCutOff.add(key);
    for (final target in _namedForDeletion(summary)) {
      (_deletions[target] ??= {}).add(key);
    }
  }

  void _unindex(RecordSummary summary) {
    final key = summary.key;
    if (summary.address case final address?) _drop(_byAddress, address, key);
    for (final relay in summary.unreachableCutOff) {
      _drop(_cutOff, relay, key);
    }
    _identityCutOff.remove(key);
    for (final target in _namedForDeletion(summary)) {
      _drop(_deletions, target, key);
    }
  }

  static void _drop<K>(Map<K, Set<String>> index, K at, String key) {
    final keys = index[at];
    if (keys == null) return;
    keys.remove(key);
    if (keys.isEmpty) index.remove(at);
  }

  static List<String> _namedForDeletion(RecordSummary summary) =>
      switch (summary.deletion) {
        final deletion? => deletionTargets(deletion),
        null => const [],
      };

  List<RecordSummary> _inQueueOrder(Iterable<String> keys) =>
      [for (final key in keys) _summaries[key]!]
        ..sort(RecordSummary.inQueueOrder);
}
