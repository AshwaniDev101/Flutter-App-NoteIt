import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/config/config.dart';
import '../../../../core/crypto/crypto_engine.dart';
import '../../../../core/util/logger.dart';
import '../../../../database/drift/local_database.dart';
import '../../../../database/drift/notes/notes_dao.dart';
import '../../../../database/drift/sync_meta/sync_meta_table.dart';
import '../../../../database/firebase/firebase_database.dart';
import '../../../workspace/providers/active_workspace_provider.dart';
import 'cloud_entity_processor.dart';

final cloudNoteProcessorProvider = Provider<CloudNoteProcessor>((ref) {
  return CloudNoteProcessor(ref);
});

class CloudNoteProcessor extends CloudEntityProcessor {
  CloudNoteProcessor(super.ref);

  @override
  String get entityName => 'note';

  @override
  String get collectionName => 'notes';

  @override
  int get dependencyLevel => 2;

  @override
  Future<int> pushPendingChanges(NoteFirestoreDatabase firebaseDb, {String? targetWorkspaceId}) async {
    final wsId = targetWorkspaceId ?? firebaseDb.workspaceId;
    try {
      final db = ref.read(localDatabaseProvider);
      final notesDao = ref.read(notesDaoProvider);
      var lastPushedSeq = await db.getSeq(SyncMetaKeys.cloudLastPushedNotesSeq);
      var totalPushed = 0;

      while (true) {
        final pendingNotes = await notesDao.getNotesAfterSeq(
          lastPushedSeq,
          limit: AppConfig.syncBatchSize,
        );
        if (pendingNotes.isEmpty) {
          if (totalPushed == 0) {
            AppLogger.d('CloudNoteProcessor: No pending notes to push for workspace $wsId.');
          }
          break;
        }

        final activePending = pendingNotes.where((n) => !n.isHardDeleted).map((n) => n.toSyncJson()).toList();
        final tombstonePending = pendingNotes.where((n) => n.isHardDeleted).map((n) => n.toSyncJson()).toList();

        if (activePending.isNotEmpty) {
          await firebaseDb.pushBatch('notes', activePending, targetWorkspaceId: targetWorkspaceId);
        }
        if (tombstonePending.isNotEmpty) {
          await firebaseDb.pushTombstones('notes', tombstonePending, targetWorkspaceId: targetWorkspaceId);
        }

        final maxSeq = pendingNotes.last.localSeq;
        await db.setSeq(SyncMetaKeys.cloudLastPushedNotesSeq, maxSeq);
        await notesDao.markAsCloudSynced(pendingNotes.map((n) => n.uuid));

        lastPushedSeq = maxSeq;
        totalPushed += pendingNotes.length;

        if (pendingNotes.length < AppConfig.syncBatchSize) break;
      }

      if (totalPushed > 0) {
        AppLogger.d('CloudNoteProcessor: Pushed $totalPushed pending notes for workspace $wsId (cursor -> $lastPushedSeq).');
      }
      return totalPushed;
    } catch (e, st) {
      AppLogger.e('CloudNoteProcessor: Failed to push pending notes for workspace $wsId', error: e, stack: st);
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
      final remoteDocs = await firebaseDb.pullChanges('notes', lastSyncTime, targetWorkspaceId: targetWorkspaceId);
      if (remoteDocs.isEmpty) {
        AppLogger.d('CloudNoteProcessor: No remote notes found since lastSyncTime: $lastSyncTime for workspace $wsId.');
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
          await _mergeIncomingNote(data, targetWorkspaceId: targetWorkspaceId);
          mergedCount++;
        } catch (e, st) {
          failedCount++;
          AppLogger.e('CloudNoteProcessor: Failed to process incoming cloud note ${data['uuid']}', error: e, stack: st);
        }
      }

      AppLogger.d('CloudNoteProcessor: Pulled $mergedCount notes (failed: $failedCount) from cloud for workspace $wsId.');
      return CloudPullResult(
        mergedCount: mergedCount,
        failedCount: failedCount,
        maxServerTimestampMs: maxServerTimestampMs,
        succeeded: true,
      );
    } catch (e, st) {
      AppLogger.e('CloudNoteProcessor: Failed to pull remote notes for workspace $wsId', error: e, stack: st);
      return CloudPullResult(succeeded: false, error: e);
    }
  }

  @override
  Future<void> processIncomingCloudItem(Map<String, dynamic> data, {String? targetWorkspaceId}) async {
    try {
      final activeWorkspace = ref.read(activeWorkspaceProvider);
      final itemWorkspaceId = targetWorkspaceId ?? activeWorkspace.id;

      if (itemWorkspaceId != activeWorkspace.id) {
        AppLogger.w('CloudNoteProcessor: Skipped incoming note ${data['uuid']} (${data['title']}) because item workspace ($itemWorkspaceId) != active workspace (${activeWorkspace.id})');
        return;
      }

      await _mergeIncomingNote(data, targetWorkspaceId: targetWorkspaceId);
    } catch (e, st) {
      AppLogger.e('CloudNoteProcessor: Failed to process incoming cloud note ${data['uuid']}', error: e, stack: st);
    }
  }

  Future<void> _mergeIncomingNote(Map<String, dynamic> data, {String? targetWorkspaceId}) async {
    final activeWorkspace = ref.read(activeWorkspaceProvider);
    final itemWorkspaceId = targetWorkspaceId ?? activeWorkspace.id;

    if (itemWorkspaceId != activeWorkspace.id) {
      throw StateError(
        'Skipped incoming note ${data['uuid']} because item workspace ($itemWorkspaceId) != active workspace (${activeWorkspace.id})',
      );
    }

    final notesDao = ref.read(notesDaoProvider);
    await notesDao.upsertNoteFromCloud(data);
    AppLogger.d('CloudNoteProcessor: Merged note ${data['uuid']} (${data['title']})');
  }

  /// Device B Password Trapdoor: Validates password against remote validation marker
  Future<bool> validateRemotePasswordMarker(NoteFirestoreDatabase firebaseDb, List<int> masterKeyBytes) async {
    try {
      final remoteMarker = await firebaseDb.pullValidationMarker();
      if (remoteMarker == null) return true;

      final isValid = await CryptoEngine.verifyValidationMarker(remoteMarker, masterKeyBytes);
      if (!isValid) {
        AppLogger.e('CloudNoteProcessor: Device B Trapdoor check failed! Master password mismatch.');
      }
      return isValid;
    } catch (e) {
      AppLogger.w('CloudNoteProcessor: Could not read remote password marker (network or permission error). Skipping remote check.');
      return true; // Return true on exception so local session key is NOT wiped on network/permission error
    }
  }
}
