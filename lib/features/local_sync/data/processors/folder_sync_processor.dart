import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:noteit/core/util/logger.dart';
import 'package:noteit/database/drift/folders/folders_dao.dart';
import 'package:noteit/database/drift/synced_devices/synced_devices_dao.dart';
import 'sync_entity_processor.dart';

final folderSyncProcessorProvider = Provider<FolderSyncProcessor>((ref) {
  return FolderSyncProcessor(ref);
});

class FolderSyncProcessor extends SyncEntityProcessor {
  FolderSyncProcessor(super.ref);

  @override
  String get entityName => 'folder';

  @override
  String get batchType => 'folder_sync_batch';

  @override
  String get ackType => 'folder_ack_batch';

  @override
  Future<int> getPeerLastSentSeq(String peerUuid) {
    return ref.read(syncedDevicesDaoProvider).getLastSentFoldersSeq(peerUuid);
  }

  @override
  Future<SyncBatch?> getChangesAfterSeq(int lastSentSeq, {int limit = 200}) async {
    final foldersDao = ref.read(foldersDaoProvider);
    final rows = await foldersDao.getFoldersAfterSeq(lastSentSeq, limit: limit + 1);
    if (rows.isEmpty) return null;

    final hasMore = rows.length > limit;
    final chunk = hasMore ? rows.sublist(0, limit) : rows;
    final batchMaxSeq = chunk.last.localSeq;

    final items = chunk.map((folder) {
      if (folder.isHardDeleted) {
        return {
          'uuid': folder.uuid,
          'isHardDeleted': true,
          'name': '',
          'hlc': folder.hlc,
          'updateCounter': folder.updateCounter,
          'updatedAt': folder.updatedAt.toIso8601String(),
        };
      }
      return folder.toSyncJson();
    }).toList();

    return SyncBatch(
      items: items,
      batchMaxSeq: batchMaxSeq,
      hasMore: hasMore,
    );
  }

  @override
  Future<SyncAckResult> processIncomingLocalBatch(List<dynamic> incomingList) async {
    final foldersDao = ref.read(foldersDaoProvider);
    final uuidsToAck = <String>[];
    var failedCount = 0;

    for (final item in incomingList) {
      if (item is! Map<String, dynamic>) {
        failedCount++;
        continue;
      }

      try {
        final folderUuid = item['uuid'] as String?;
        if (folderUuid == null) {
          failedCount++;
          continue;
        }

        await foldersDao.upsertFolderFromLocal(item);
        uuidsToAck.add(folderUuid);
      } catch (e, st) {
        failedCount++;
        AppLogger.e('FolderSyncProcessor: Failed to process incoming folder', error: e, stack: st);
      }
    }

    return SyncAckResult(syncedUuids: uuidsToAck, failedCount: failedCount);
  }

  @override
  Future<void> advancePeerSeq(String peerUuid, int ackedSeq) async {
    await ref.read(syncedDevicesDaoProvider).advanceLastSentFoldersSeq(peerUuid, ackedSeq);
  }
}
