import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/config/config.dart';
import '../../../../core/util/logger.dart';
import '../../../../database/drift/folders/folders_dao.dart';
import '../../../../database/drift/local_database.dart';
import '../../../../database/drift/sync_meta/sync_meta_table.dart';
import '../../../../database/firebase/firebase_database.dart';
import '../../../workspace/providers/active_workspace_provider.dart';
import 'cloud_entity_processor.dart';

final cloudFolderProcessorProvider = Provider<CloudFolderProcessor>((ref) {
  return CloudFolderProcessor(ref);
});

class CloudFolderProcessor extends CloudEntityProcessor {
  CloudFolderProcessor(super.ref);

  @override
  String get entityName => 'folder';

  @override
  String get collectionName => 'folders';

  @override
  int get dependencyLevel => 1;

  @override
  Future<int> pushPendingChanges(NoteFirestoreDatabase firebaseDb, {String? targetWorkspaceId}) async {
    final wsId = targetWorkspaceId ?? firebaseDb.workspaceId;
    try {
      final db = ref.read(localDatabaseProvider);
      final foldersDao = ref.read(foldersDaoProvider);
      var lastPushedSeq = await db.getSeq(SyncMetaKeys.cloudLastPushedFoldersSeq);
      var totalPushed = 0;

      while (true) {
        final pendingFolders = await foldersDao.getFoldersAfterSeq(
          lastPushedSeq,
          limit: AppConfig.syncBatchSize,
        );
        if (pendingFolders.isEmpty) {
          if (totalPushed == 0) {
            AppLogger.d('CloudFolderProcessor: No pending folders to push for workspace $wsId.');
          }
          break;
        }

        final activePending = pendingFolders.where((f) => !f.isHardDeleted).map((f) => f.toSyncJson()).toList();
        final tombstonePending = pendingFolders.where((f) => f.isHardDeleted).map((f) => f.toSyncJson()).toList();

        if (activePending.isNotEmpty) {
          await firebaseDb.pushBatch('folders', activePending, targetWorkspaceId: targetWorkspaceId);
        }
        if (tombstonePending.isNotEmpty) {
          await firebaseDb.pushTombstones('folders', tombstonePending, targetWorkspaceId: targetWorkspaceId);
        }

        final maxSeq = pendingFolders.last.localSeq;
        await db.setSeq(SyncMetaKeys.cloudLastPushedFoldersSeq, maxSeq);
        await foldersDao.markAsCloudSynced(pendingFolders.map((f) => f.uuid));

        lastPushedSeq = maxSeq;
        totalPushed += pendingFolders.length;

        if (pendingFolders.length < AppConfig.syncBatchSize) break;
      }

      if (totalPushed > 0) {
        AppLogger.d('CloudFolderProcessor: Pushed $totalPushed pending folders for workspace $wsId (cursor -> $lastPushedSeq).');
      }
      return totalPushed;
    } catch (e, st) {
      AppLogger.e('CloudFolderProcessor: Failed to push pending folders for workspace $wsId', error: e, stack: st);
      rethrow;
    }
  }

  @override
  Future<CloudPullResult> pullRemoteChanges(
    NoteFirestoreDatabase firebaseDb,
    int lastSyncTime, {
    String? targetWorkspaceId,
  }) async {
    final wsId = targetWorkspaceId ?? firebaseDb.workspaceId;
    try {
      final remoteDocs = await firebaseDb.pullChanges('folders', lastSyncTime, targetWorkspaceId: targetWorkspaceId);
      if (remoteDocs.isEmpty) {
        AppLogger.d('CloudFolderProcessor: No remote folders found since lastSyncTime: $lastSyncTime for workspace $wsId.');
        return const CloudPullResult();
      }

      int mergedCount = 0;
      int failedCount = 0;
      int? maxServerTimestampMs;

      for (final doc in remoteDocs) {
        final ts = CloudEntityProcessor.extractServerTimestampMs(doc);
        if (ts != null && (maxServerTimestampMs == null || ts > maxServerTimestampMs)) {
          maxServerTimestampMs = ts;
        }
        final data = doc.data();
        try {
          await _mergeIncomingFolder(data, targetWorkspaceId: targetWorkspaceId);
          mergedCount++;
        } catch (e, st) {
          failedCount++;
          AppLogger.e('CloudFolderProcessor: Failed to process incoming cloud folder ${data['uuid']}', error: e, stack: st);
        }
      }

      AppLogger.d('CloudFolderProcessor: Pulled $mergedCount folders (failed: $failedCount) from cloud for workspace $wsId.');
      return CloudPullResult(
        mergedCount: mergedCount,
        failedCount: failedCount,
        maxServerTimestampMs: maxServerTimestampMs,
        succeeded: true,
      );
    } catch (e, st) {
      AppLogger.e('CloudFolderProcessor: Failed to pull remote folders for workspace $wsId', error: e, stack: st);
      return CloudPullResult(succeeded: false, error: e);
    }
  }

  @override
  Future<void> processIncomingCloudItem(Map<String, dynamic> data, {String? targetWorkspaceId}) async {
    try {
      final activeWorkspace = ref.read(activeWorkspaceProvider);
      final itemWorkspaceId = targetWorkspaceId ?? activeWorkspace.id;

      if (itemWorkspaceId != activeWorkspace.id) {
        AppLogger.w('CloudFolderProcessor: Skipped incoming folder ${data['uuid']} (${data['name']}) because item workspace ($itemWorkspaceId) != active workspace (${activeWorkspace.id})');
        return;
      }

      await _mergeIncomingFolder(data, targetWorkspaceId: targetWorkspaceId);
    } catch (e, st) {
      AppLogger.e('CloudFolderProcessor: Failed to process incoming cloud folder ${data['uuid']}', error: e, stack: st);
    }
  }

  Future<void> _mergeIncomingFolder(Map<String, dynamic> data, {String? targetWorkspaceId}) async {
    final activeWorkspace = ref.read(activeWorkspaceProvider);
    final itemWorkspaceId = targetWorkspaceId ?? activeWorkspace.id;

    if (itemWorkspaceId != activeWorkspace.id) {
      throw StateError(
        'Skipped incoming folder ${data['uuid']} because item workspace ($itemWorkspaceId) != active workspace (${activeWorkspace.id})',
      );
    }

    final foldersDao = ref.read(foldersDaoProvider);
    await foldersDao.upsertFolderFromCloud(data);
    AppLogger.d('CloudFolderProcessor: Merged folder ${data['uuid']} (${data['name']})');
  }
}
