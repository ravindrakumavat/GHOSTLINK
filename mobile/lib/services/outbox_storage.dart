import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/sos_request.dart';

/// Persistent local storage for the SOS outbox.
/// Uses SharedPreferences so queued distress messages survive restarts.
///
/// All read-modify-write operations are serialized through [_lock] so
/// the provider sync loop and the BLE receiver cannot clobber each
/// other's queue updates. One corrupt entry no longer wipes the queue:
/// undecodable entries are skipped, the rest are kept.
class OutboxStorage {
  static const String _outboxKey = 'resqmesh_sos_outbox_queue';
  static const String _deadLetterKey = 'resqmesh_sos_dead_letter_queue';

  // Static: SosProvider and MeshService each hold their own
  // OutboxStorage instance, and their writes must still serialize.
  static Future<void> _lock = Future<void>.value();

  Future<T> _serialized<T>(Future<T> Function() operation) {
    final result = _lock.then((_) => operation());
    _lock = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<List<QueuedSos>> _load(String key) async {
    final prefs = await SharedPreferences.getInstance();
    final rawList = prefs.getStringList(key) ?? [];
    final items = <QueuedSos>[];
    for (final rawJson in rawList) {
      try {
        final decoded = jsonDecode(rawJson) as Map<String, dynamic>;
        items.add(QueuedSos.fromJson(decoded));
      } catch (_) {
        // Skip the corrupt entry; keep every other queued SOS.
      }
    }
    return items;
  }

  Future<void> _save(String key, List<QueuedSos> queue) async {
    final prefs = await SharedPreferences.getInstance();
    final stringList = queue.map((item) => jsonEncode(item.toJson())).toList();
    final ok = await prefs.setStringList(key, stringList);
    if (!ok) {
      throw StateError('Failed to persist SOS outbox');
    }
  }

  /// Loads all locally queued SOS requests from disk.
  Future<List<QueuedSos>> loadQueue() => _serialized(() => _load(_outboxKey));

  /// Saves the full queue of SOS requests to disk.
  Future<void> saveQueue(List<QueuedSos> queue) =>
      _serialized(() => _save(_outboxKey, queue));

  /// Enqueues a new SOS request. No-op if the same localId is already
  /// queued, so BLE re-reception cannot duplicate an outbox entry.
  Future<void> enqueue(QueuedSos item) => _serialized(() async {
        final current = await _load(_outboxKey);
        if (current.any((q) => q.localId == item.localId)) return;
        current.add(item);
        await _save(_outboxKey, current);
      });

  /// Records that a peer ACKed this SOS. The local copy stays until
  /// the backend confirms receipt — BLE ACK alone never deletes it.
  Future<void> markRelayed(String localId, String peerId) =>
      _serialized(() async {
        final current = await _load(_outboxKey);
        final updated = current.map((q) {
          if (q.localId != localId || q.relayedPeerIds.contains(peerId)) {
            return q;
          }
          return q.copyWith(relayedPeerIds: [...q.relayedPeerIds, peerId]);
        }).toList();
        await _save(_outboxKey, updated);
      });

  /// Removes an SOS request ONLY after verified backend receipt.
  Future<void> remove(String localId) => _serialized(() async {
        final current = await _load(_outboxKey);
        current.removeWhere((item) => item.localId == localId);
        await _save(_outboxKey, current);
      });

  /// Moves a permanently rejected SOS out of the retry queue. It is kept
  /// in a dead-letter list for inspection instead of blocking every
  /// later queued SOS forever, and instead of being silently deleted.
  Future<void> moveToDeadLetter(QueuedSos item) => _serialized(() async {
        final current = await _load(_outboxKey);
        current.removeWhere((q) => q.localId == item.localId);
        await _save(_outboxKey, current);
        final dead = await _load(_deadLetterKey);
        if (!dead.any((q) => q.localId == item.localId)) {
          dead.add(item);
          await _save(_deadLetterKey, dead);
        }
      });

  Future<List<QueuedSos>> loadDeadLetter() =>
      _serialized(() => _load(_deadLetterKey));

  /// Clears the entire outbox queue.
  Future<void> clear() => _serialized(() async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(_outboxKey);
      });
}
