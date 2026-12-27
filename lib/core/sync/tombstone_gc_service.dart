import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:noteit/core/config/config.dart';
import 'package:noteit/core/sync/sync_engine.dart';
import 'package:noteit/core/util/logger.dart';
import 'package:noteit/database/drift/folders/folders_dao.dart';
import 'package:noteit/database/drift/local_database.dart';
import 'package:noteit/database/drift/notes/notes_dao.dart';
import 'package:noteit/database/drift/sync_meta/sync_meta_table.dart';
import 'package:noteit/database/drift/synced_devices/synced_devices_dao.dart';

final tombstoneGcServiceProvider = Provider<TombstoneGcService>((ref) {
  return TombstoneGcService(ref);
});

/// Garbage-collects permanently-deleted tombstone rows after they have either
/// expired past [AppConfig.tombstoneRetention] OR been safely delivered past
/// the safety buffer to Cloud and every active paired peer.
class TombstoneGcService {
  final Ref ref;

  TombstoneGcService(this.ref);

  Future<({int notesPruned, int foldersPruned})> prune({
    Duration retention = AppConfig.tombstoneRetention,
    Duration safetyBuffer = const Duration(hours: 24),
    DateTime? now,
  }) async {
    try {
      final currentTime = (now ?? DateTime.now()).toUtc();
      final activeCutoff = currentTime.subtract(retention);

      final db = ref.read(localDatabaseProvider);
      final syncedDevicesDao = ref.read(syncedDevicesDaoProvider);
      final notesDao = ref.read(notesDaoProvider);
      final foldersDao = ref.read(foldersDaoProvider);

      final activePeers = await syncedDevicesDao.getActiveDevicesSince(activeCutoff);

      int? minPeerNotesSeq;
      int? minPeerFoldersSeq;
      for (final peer in activePeers) {
        minPeerNotesSeq = minPeerNotesSeq == null
            ? peer.lastSentNotesSeq
            : math.min(minPeerNotesSeq, peer.lastSentNotesSeq);
        minPeerFoldersSeq = minPeerFoldersSeq == null
            ? peer.lastSentFoldersSeq
            : math.min(minPeerFoldersSeq, peer.lastSentFoldersSeq);
      }

      final isCloudMode = ref.read(syncModeProvider).isCloud;
      final cloudNotesSeq = isCloudMode ? await db.getSeq(SyncMetaKeys.cloudLastPushedNotesSeq) : null;
      final cloudFoldersSeq = isCloudMode ? await db.getSeq(SyncMetaKeys.cloudLastPushedFoldersSeq) : null;

      final notesPruned = await notesDao.pruneOldTombstones(
        retention: retention,
        minActivePeerSeq: minPeerNotesSeq,
        cloudLastPushedSeq: cloudNotesSeq,
        safetyBuffer: safetyBuffer,
        now: currentTime,
      );
      final foldersPruned = await foldersDao.pruneOldTombstones(
        retention: retention,
        minActivePeerSeq: minPeerFoldersSeq,
        cloudLastPushedSeq: cloudFoldersSeq,
        safetyBuffer: safetyBuffer,
        now: currentTime,
      );

      if (notesPruned > 0 || foldersPruned > 0) {
        AppLogger.d('TombstoneGcService: Pruned $notesPruned note and $foldersPruned folder tombstone(s).');
      }
      return (notesPruned: notesPruned, foldersPruned: foldersPruned);
    } catch (e, st) {
      AppLogger.w('TombstoneGcService: Failed to prune tombstones', e, st);
      return (notesPruned: 0, foldersPruned: 0);
    }
  }
}
