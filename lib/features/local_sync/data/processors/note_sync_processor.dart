import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:noteit/core/util/logger.dart';
import 'package:noteit/database/drift/notes/notes_dao.dart';
import 'package:noteit/database/drift/synced_devices/synced_devices_dao.dart';
import 'sync_entity_processor.dart';

final noteSyncProcessorProvider = Provider<NoteSyncProcessor>((ref) {
  return NoteSyncProcessor(ref);
});

class NoteSyncProcessor extends SyncEntityProcessor {
  NoteSyncProcessor(super.ref);

  @override
  String get entityName => 'note';

  @override
  String get batchType => 'sync_batch';

  @override
  String get ackType => 'ack_batch';

  @override
  Future<int> getPeerLastSentSeq(String peerUuid) {
    return ref.read(syncedDevicesDaoProvider).getLastSentNotesSeq(peerUuid);
  }

  @override
  Future<SyncBatch?> getChangesAfterSeq(int lastSentSeq, {int limit = 200}) async {
    final notesDao = ref.read(notesDaoProvider);
    // Fetch limit + 1 so we know accurately whether another chunk remains.
    final rows = await notesDao.getNotesAfterSeq(lastSentSeq, limit: limit + 1);
    if (rows.isEmpty) return null;

    final hasMore = rows.length > limit;
    final chunk = hasMore ? rows.sublist(0, limit) : rows;
    final batchMaxSeq = chunk.last.localSeq;

    final items = chunk.map((note) {
      if (note.isHardDeleted) {
        return {
          'uuid': note.uuid,
          'isHardDeleted': true,
          'title': '',
          'content': '',
          'hlc': note.hlc,
          'updateCounter': note.updateCounter,
          'updatedAt': note.updatedAt.toIso8601String(),
        };
      }
      return note.toSyncJson();
    }).toList();

    return SyncBatch(
      items: items,
      batchMaxSeq: batchMaxSeq,
      hasMore: hasMore,
    );
  }

  @override
  Future<SyncAckResult> processIncomingLocalBatch(List<dynamic> incomingList) async {
    final notesDao = ref.read(notesDaoProvider);
    final uuidsToAck = <String>[];
    var failedCount = 0;

    for (final item in incomingList) {
      if (item is! Map<String, dynamic>) {
        failedCount++;
        continue;
      }

      try {
        final noteUuid = item['uuid'] as String?;
        if (noteUuid == null) {
          failedCount++;
          continue;
        }

        await notesDao.upsertNoteFromLocal(item);
        uuidsToAck.add(noteUuid);
      } catch (e, st) {
        failedCount++;
        AppLogger.e('NoteSyncProcessor: Failed to process incoming note', error: e, stack: st);
      }
    }

    return SyncAckResult(syncedUuids: uuidsToAck, failedCount: failedCount);
  }

  @override
  Future<void> advancePeerSeq(String peerUuid, int ackedSeq) async {
    await ref.read(syncedDevicesDaoProvider).advanceLastSentNotesSeq(peerUuid, ackedSeq);
  }
}
