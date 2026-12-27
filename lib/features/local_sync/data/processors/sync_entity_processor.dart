import 'package:flutter_riverpod/flutter_riverpod.dart';

/// A contiguous chunk of outgoing changes ordered by `localSeq ASC`.
class SyncBatch {
  final List<Map<String, dynamic>> items;
  final int batchMaxSeq;
  final bool hasMore;

  const SyncBatch({
    required this.items,
    required this.batchMaxSeq,
    required this.hasMore,
  });
}

/// Result of applying an incoming P2P sync batch locally.
class SyncAckResult {
  final List<String> syncedUuids;
  final int failedCount;

  const SyncAckResult({
    required this.syncedUuids,
    this.failedCount = 0,
  });
}

/// Base contract for processing different database entities over P2P local Wi-Fi sync.
abstract class SyncEntityProcessor {
  final Ref ref;

  SyncEntityProcessor(this.ref);

  /// Human readable entity name (e.g., 'note', 'folder')
  String get entityName;

  /// JSON message type for batch payload (e.g., 'sync_batch', 'folder_sync_batch')
  String get batchType;

  /// JSON message type for ACK response (e.g., 'ack_batch', 'folder_ack_batch')
  String get ackType;

  /// Returns the highest local sequence cursor already acknowledged by [peerUuid].
  Future<int> getPeerLastSentSeq(String peerUuid);

  /// Fetches up to [limit] local changes with `localSeq > lastSentSeq` ordered ascending.
  /// Returns `null` when there are no new changes to send.
  Future<SyncBatch?> getChangesAfterSeq(int lastSentSeq, {int limit = 200});

  /// Merges incoming peer payload list into local database and returns synced UUIDs + failure count.
  Future<SyncAckResult> processIncomingLocalBatch(List<dynamic> incomingList);

  /// Monotonically advances the stored sequence cursor for [peerUuid] after a clean ACK.
  Future<void> advancePeerSeq(String peerUuid, int ackedSeq);
}
