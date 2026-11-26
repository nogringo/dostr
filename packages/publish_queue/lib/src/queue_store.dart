import 'dart:async';

import 'package:dostr_core/dostr_core.dart' show RelayUrl;

import 'attempt.dart';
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

  /// Keys of the stored records that could not be read, left in the backend.
  final Set<String> _unreadable = {};

  /// Keys of the records by replaceable or addressable address.
  final Map<String, Set<String>> _byAddress = {};

  /// Keys of the pending or failed records that cut each relay off.
  final Map<RelayUrl, Set<String>> _cutOff = {};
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
  /// atomic with the other writes. A pending record whose relays all hold a
  /// newer version is stored superseded. Returns the record as stored.
  Future<QueuedPublish> put(
    String key,
    Future<QueuedPublish> Function(QueuedPublish? existing) build,
  ) => _serialized(() async {
    final record = await build(_records[key]);
    final stored = _supersededIfHeld(record) ?? record;
    await _store([stored]);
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

  /// Marks the record at [key] superseded if newer versions hold every relay
  /// it owes.
  Future<void> supersede(String key) => update(key, _supersededIfHeld);

  QueuedPublish? _supersededIfHeld(QueuedPublish record) {
    final newer = _newerVersions(record);
    if (_coverage(record, newer) != Coverage.held) return null;
    final newest = newer
        .map((r) => r.event)
        .reduce((a, b) => replaces(b, a) ? b : a);
    return record.copyWith(supersededBy: newest.id);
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

  /// The keys of the records that cut each relay off, oldest first. Reads the
  /// records in memory: call it once they are loaded.
  Map<RelayUrl, List<String>> cutOff() => {
    for (final MapEntry(key: relay, value: keys) in _cutOff.entries)
      relay: [
        for (final record in _inQueueOrder([
          for (final key in keys) _records[key]!,
        ]))
          record.key,
      ],
  };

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

  /// Deletes the records that are settled, with no push queued by
  /// `republish`, and were created before [createdBefore].
  Future<void> deleteSettled({required int createdBefore}) => _serialized(
    () => _remove([
      for (final record in _records.values)
        if (record.createdAt < createdBefore &&
            record.status != QueuedPublishStatus.pending &&
            record.forcedRelays == null)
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
    return _inQueueOrder(
      _records.values.where(
        (r) =>
            r.nextAttemptAt <= now &&
            (r.status == QueuedPublishStatus.pending || r.forcedRelays != null),
      ),
    );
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
        final pending = _inQueueOrder(
          _records.values.where((r) => r.status == QueuedPublishStatus.pending),
        );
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
        _records[record.key] = record;
        _index(record);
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
      if (_records[record.key] case final previous?) _unindex(previous);
      _records[record.key] = record;
      _unreadable.remove(record.key);
      _index(record);
    }
    _changed({for (final record in records) record.key});
  }

  Future<void> _remove(List<String> keys) async {
    if (keys.isEmpty) return;
    await _backend.delete(keys);
    for (final key in keys) {
      if (_records.remove(key) case final record?) _unindex(record);
      _unreadable.remove(key);
    }
    _changed(keys.toSet());
  }

  void _changed(Set<String> keys) {
    if (!_changes.isClosed) _changes.add(keys);
  }

  void _index(QueuedPublish record) {
    if (replaceableAddress(record.event) case final address?) {
      (_byAddress[address] ??= {}).add(record.key);
    }
    for (final relay in _cutOffRelays(record)) {
      (_cutOff[relay] ??= {}).add(record.key);
    }
  }

  void _unindex(QueuedPublish record) {
    if (replaceableAddress(record.event) case final address?) {
      _drop(_byAddress, address, record.key);
    }
    for (final relay in _cutOffRelays(record)) {
      _drop(_cutOff, relay, record.key);
    }
  }

  static void _drop<K>(Map<K, Set<String>> index, K at, String key) {
    final keys = index[at];
    if (keys == null) return;
    keys.remove(key);
    if (keys.isEmpty) index.remove(at);
  }

  static List<RelayUrl> _cutOffRelays(QueuedPublish record) =>
      switch (record.status) {
        QueuedPublishStatus.pending ||
        QueuedPublishStatus.failed => cutOffRelays(record),
        _ => const [],
      };

  /// [records] by [QueuedPublish.createdAt], and at the same time in the order
  /// they were read or first stored.
  static List<QueuedPublish> _inQueueOrder(Iterable<QueuedPublish> records) {
    final indexed = records.indexed.toList()
      ..sort((a, b) {
        final byCreation = a.$2.createdAt.compareTo(b.$2.createdAt);
        return byCreation != 0 ? byCreation : a.$1.compareTo(b.$1);
      });
    return [for (final (_, record) in indexed) record];
  }
}
