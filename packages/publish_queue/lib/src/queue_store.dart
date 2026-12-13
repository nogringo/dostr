import 'dart:async';

import 'package:dostr_core/dostr_core.dart' show RelayUrl;

import 'attempt.dart';
import 'deletion.dart';
import 'publish_queue_store.dart';
import 'queued_publish.dart';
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

/// The records of a [PublishQueueStore], read once and kept in memory.
///
/// Writes run one at a time. Each is computed from the records in memory and
/// applied there only once the backend stored it, so a failed write changes
/// nothing.
class QueueStore {
  final PublishQueueStore _backend;
  final void Function(Object error, StackTrace stackTrace) _onUnreadable;
  final Map<String, QueuedPublish> _records = {};

  /// When each record was first read or stored, to keep the queue order
  /// between records queued in the same millisecond.
  final Map<String, int> _sequence = {};
  int _nextSequence = 0;

  /// Keys of the stored records that could not be read, left in the backend.
  final Set<String> _unreadable = {};

  /// Keys of the records still to send: pending, or with a push queued by
  /// `republish`.
  final Set<String> _active = {};

  /// Keys of the records by event id.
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

  final StreamController<Set<String>> _changes = StreamController.broadcast(
    sync: true,
  );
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
    return _records[key];
  }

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
    final record = await build(_records[key]);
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
    final current = _records[key];
    if (current == null) return null;
    final next = mutate(current);
    if (next == null) return current;
    await _store([next]);
    return next;
  });

  /// What the newer versions of [record] do with the relays it owes. Always
  /// [Coverage.none] for a record that is not pending or has a push queued by
  /// `republish`. Reads the records in memory: call it once they are loaded.
  Coverage coverage(QueuedPublish record) =>
      _coverage(record, _newerVersions(record));

  /// Marks the record at [key] superseded at [now] if newer versions hold
  /// every relay it owes.
  Future<void> supersede(String key, int now) =>
      update(key, (record) => _supersededIfHeld(record, now));

  QueuedPublish? _supersededIfHeld(QueuedPublish record, int now) {
    final newer = _newerVersions(record);
    if (_coverage(record, newer) != Coverage.held) return null;
    final newest = newer
        .map((r) => r.event)
        .reduce((a, b) => replaces(b, a) ? b : a);
    return record.copyWith(supersededBy: newest.id, supersededAt: now);
  }

  List<QueuedPublish> _newerVersions(QueuedPublish record) {
    final address = replaceableAddress(record.event);
    if (address == null) return const [];
    return [
      for (final key in _byAddress[address] ?? const <String>{})
        if (_records[key] case final other?
            when replaces(other.event, record.event))
          other,
    ];
  }

  /// [record] cancelled at [now] by a deletion request in the store that
  /// deletes it, or null when it is not pending or none does.
  QueuedPublish? _cancelledIfDeleted(QueuedPublish record, int now) {
    if (record.status != QueuedPublishStatus.pending) return null;
    for (final target in deletableAs(record.event)) {
      for (final key in _deletions[target] ?? const <String>{}) {
        final deletion = _records[key]!;
        if (deletes(deletion.event, record.event)) {
          return cancelled(record, now, deletedBy: deletion.id);
        }
      }
    }
    return null;
  }

  /// The records [deletion] cancels at [now] when it is a deletion request
  /// not cancelled: the pending records of the events it deletes, and the
  /// pushes `republish` queued on the others.
  List<QueuedPublish> _cancelledBy(QueuedPublish deletion, int now) {
    if (deletion.status == QueuedPublishStatus.cancelled) return const [];
    final targets = <String, QueuedPublish>{};
    for (final target in deletionTargets(deletion.event)) {
      for (final key in {...?_byId[target], ...?_byAddress[target]}) {
        final record = _records[key]!;
        if (!deletes(deletion.event, record.event)) continue;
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
      for (final key in _cutOff[relay] ?? const <String>{}) {
        reopened[key] = reopen(reopened[key] ?? _records[key]!, [relay], now);
      }
    }
    if (reopened.isEmpty) return const [];
    await _store(reopened.values.toList());
    return reopened.keys.toList();
  });

  /// The keys of the records that cut each relay off as unreachable, oldest
  /// first. Reads the records in memory: call it once they are loaded.
  Map<RelayUrl, List<String>> cutOff() => {
    for (final MapEntry(key: relay, value: keys) in _cutOff.entries)
      relay: [for (final record in _recordsAt(keys)) record.key],
  };

  /// The records that cut relays off for asking an identity, oldest first.
  /// Reads the records in memory: call it once they are loaded.
  List<QueuedPublish> identityCutOff() => _recordsAt(_identityCutOff);

  /// A relay set still to resolve is only covered by a pending newer version
  /// that has the same set to resolve.
  static Coverage _coverage(QueuedPublish record, List<QueuedPublish> newer) {
    final set = record.pendingRelaySet;
    final owed = record.remainingRelays;
    if (newer.isEmpty ||
        record.status != QueuedPublishStatus.pending ||
        record.forcedRelays != null ||
        (set == null && owed.isEmpty)) {
      return Coverage.none;
    }
    final held = {for (final other in newer) ...other.ackedRelays};
    if (set == null && owed.every(held.contains)) return Coverage.held;
    final pending = [
      for (final other in newer)
        if (other.status == QueuedPublishStatus.pending) other,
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

  /// Deletes the record at [key] and returns it, or null if there is none or
  /// it could not be read.
  Future<QueuedPublish?> delete(String key) => _serialized(() async {
    final record = _records[key];
    if (record != null || _unreadable.contains(key)) await _remove([key]);
    return record;
  });

  /// Deletes the records that settled before [settledBefore], with no push
  /// queued by `republish`.
  Future<void> deleteSettled({required int settledBefore}) => _serialized(
    () => _remove([
      for (final record in _records.values)
        if (record.settledAt case final settledAt?
            when settledAt < settledBefore && record.forcedRelays == null)
          record.key,
    ]),
  );

  /// Deletes every record queued under [account]. Records with no account
  /// never match.
  Future<void> deleteByAccount(String account) => _serialized(() {
    final prefix = QueuedPublish.keyFor(eventId: '', account: account);
    return _remove([
      for (final record in _records.values)
        if (record.account == account) record.key,
      for (final key in _unreadable)
        if (key.startsWith(prefix)) key,
    ]);
  });

  Future<void> deleteAll() =>
      _serialized(() => _remove([..._records.keys, ..._unreadable]));

  /// Records eligible for an attempt right now: either still pending (relay
  /// set unresolved included), or terminal but carrying a
  /// [QueuedPublish.forcedRelays] override that hasn't been consumed yet.
  /// Sorted in the order they were queued.
  Future<List<QueuedPublish>> findDue({required int now}) async {
    await _ensureLoaded();
    return _inQueueOrder([
      for (final key in _active)
        if (_records[key]! case final record when record.nextAttemptAt <= now)
          record,
    ]);
  }

  Future<List<QueuedPublish>> findAll() async {
    await _ensureLoaded();
    return _inQueueOrder(_records.values);
  }

  Stream<QueuedPublish?> watch(String key) =>
      _watch((written) => written.contains(key), () => _records[key]);

  Stream<List<QueuedPublish>> watchPending() {
    var shown = <String>{};
    return _watch(
      (written) => written.any(
        (key) =>
            shown.contains(key) ||
            _records[key]?.status == QueuedPublishStatus.pending,
      ),
      () {
        final pending = _inQueueOrder([
          for (final key in _active)
            if (_records[key]! case final record
                when record.status == QueuedPublishStatus.pending)
              record,
        ]);
        shown = {for (final r in pending) r.key};
        return pending;
      },
    );
  }

  /// Ends the streams of [watch] and [watchPending].
  Future<void> close() => _changes.close();

  /// [read] once listened to, then after every write whose keys [concerns],
  /// until [close].
  Stream<T> _watch<T>(
    bool Function(Set<String> written) concerns,
    T Function() read,
  ) {
    StreamSubscription<Set<String>>? changes;
    late final StreamController<T> controller;
    controller = StreamController<T>(
      onListen: () {
        changes = _changes.stream.listen((written) {
          if (concerns(written)) controller.add(read());
        }, onDone: controller.close);
        _ensureLoaded().then(
          (_) {
            if (!controller.isClosed) controller.add(read());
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

  Future<void> _ensureLoaded() => _loading ??= _backend.readAll().then(
    (stored) {
      for (final MapEntry(:key, :value) in stored.entries) {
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
    },
    onError: (Object error, StackTrace stackTrace) {
      _loading = null;
      Error.throwWithStackTrace(error, stackTrace);
    },
  );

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
    _changed({for (final record in records) record.key});
  }

  Future<void> _remove(List<String> keys) async {
    if (keys.isEmpty) return;
    await _backend.delete(keys);
    for (final key in keys) {
      if (_records.remove(key) case final record?) _unindex(record);
      _sequence.remove(key);
      _unreadable.remove(key);
    }
    _changed(keys.toSet());
  }

  void _set(QueuedPublish record) {
    final key = record.key;
    if (_records[key] case final previous?) _unindex(previous);
    _records[key] = record;
    _sequence[key] ??= _nextSequence++;
    _index(record);
  }

  void _changed(Set<String> keys) {
    if (!_changes.isClosed) _changes.add(keys);
  }

  void _index(QueuedPublish record) {
    final key = record.key;
    (_byId[record.id] ??= {}).add(key);
    if (replaceableAddress(record.event) case final address?) {
      (_byAddress[address] ??= {}).add(key);
    }
    if (_isActive(record)) _active.add(key);
    for (final relay in _cutOffRelays(record, CutOff.unreachable)) {
      (_cutOff[relay] ??= {}).add(key);
    }
    if (_cutOffRelays(record, CutOff.identity).isNotEmpty) {
      _identityCutOff.add(key);
    }
    for (final target in _namedForDeletion(record)) {
      (_deletions[target] ??= {}).add(key);
    }
  }

  void _unindex(QueuedPublish record) {
    final key = record.key;
    _drop(_byId, record.id, key);
    if (replaceableAddress(record.event) case final address?) {
      _drop(_byAddress, address, key);
    }
    _active.remove(key);
    for (final relay in _cutOffRelays(record, CutOff.unreachable)) {
      _drop(_cutOff, relay, key);
    }
    _identityCutOff.remove(key);
    for (final target in _namedForDeletion(record)) {
      _drop(_deletions, target, key);
    }
  }

  static void _drop<K>(Map<K, Set<String>> index, K at, String key) {
    final keys = index[at];
    if (keys == null) return;
    keys.remove(key);
    if (keys.isEmpty) index.remove(at);
  }

  static bool _isActive(QueuedPublish record) =>
      record.status == QueuedPublishStatus.pending ||
      record.forcedRelays != null;

  static List<RelayUrl> _cutOffRelays(QueuedPublish record, CutOff why) =>
      switch (record.status) {
        QueuedPublishStatus.pending ||
        QueuedPublishStatus.failed => cutOffRelays(record, why),
        _ => const [],
      };

  static List<String> _namedForDeletion(QueuedPublish record) =>
      record.status == QueuedPublishStatus.cancelled
      ? const []
      : deletionTargets(record.event);

  List<QueuedPublish> _recordsAt(Iterable<String> keys) =>
      _inQueueOrder([for (final key in keys) _records[key]!]);

  /// [records] by [QueuedPublish.createdAt], and at the same time in the order
  /// they were first read or stored.
  List<QueuedPublish> _inQueueOrder(Iterable<QueuedPublish> records) =>
      records.toList()..sort((a, b) {
        final byCreation = a.createdAt.compareTo(b.createdAt);
        return byCreation != 0
            ? byCreation
            : _sequence[a.key]!.compareTo(_sequence[b.key]!);
      });
}
