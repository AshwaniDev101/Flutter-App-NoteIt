import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../core/helpers/time_helper.dart';
import '../../../core/util/hlc.dart';
import '../../../core/util/logger.dart';
import '../../shared_preference/shared_preference_manager.dart';
import '../local_database.dart';
import '../sync_meta/sync_meta_table.dart';
import 'folders_table.dart';
import '../notes/notes_table.dart';

part 'folders_dao.g.dart';

final foldersDaoProvider = Provider((ref) => ref.watch(localDatabaseProvider).foldersDao);

class FolderWithCount {
  final Folder folder;
  final int noteCount;

  FolderWithCount({required this.folder, required this.noteCount});
}

extension FolderSyncJson on Folder {
  /// Wire-safe JSON representation with local-only sequence metadata stripped.
  Map<String, dynamic> toSyncJson() => toJson()..remove('localSeq');
}

@DriftAccessor(tables: [Folders, Notes])
class FoldersDao extends DatabaseAccessor<LocalDatabase> with _$FoldersDaoMixin {
  FoldersDao(super.db);

  Future<String> _generateHlc({int counter = 1, DateTime? lastKnownTime}) async {
    final deviceId = SharedPreferenceManager.instance.hostUuid;
    final lastObserved = await attachedDatabase.getMaxSeenHlc();
    final nextHlc = Hlc.receive(
      deviceId: deviceId,
      lastObservedHlc: lastObserved,
      now: lastKnownTime,
      minCounter: counter,
    );
    await attachedDatabase.observeHlc(nextHlc);
    return nextHlc;
  }

  Future<int> _nextFolderSeq() => attachedDatabase.nextSeq(SyncMetaKeys.foldersSeq);

  Future<int> _nextNoteSeq() => attachedDatabase.nextSeq(SyncMetaKeys.notesSeq);

  Future<void> _unassignNotesFromFolder(String folderUuid, DateTime now) async {
    final affectedNotes = await (select(notes)..where((t) => t.folderId.equals(folderUuid))).get();
    for (final note in affectedNotes) {
      final newNoteCounter = note.updateCounter + 1;
      final newNoteHlc = await _generateHlc(counter: newNoteCounter, lastKnownTime: now);
      final noteSeq = await _nextNoteSeq();

      await (update(notes)..where((t) => t.uuid.equals(note.uuid))).write(
        NotesCompanion.custom(
          folderId: const Variable(null),
          cloudSyncStatus: const Variable(0),
          localSyncStatus: const Variable(0),
          updatedAt: Variable(now),
          updateCounter: Variable(newNoteCounter),
          hlc: Variable(newNoteHlc),
          localSeq: Variable(noteSeq),
        ),
      );
    }
  }

  Future<String> addFolder({
    required String name,
    int colorIndex = 0,
    String? creationPlatform,
    String? creationDevice,
  }) async {
    final newUuid = const Uuid().v4();
    final now = DateTime.now().toUtc();

    await transaction(() async {
      final initialHlc = await _generateHlc(counter: 1, lastKnownTime: now);
      final seq = await _nextFolderSeq();

      await into(folders).insert(
        FoldersCompanion.insert(
          uuid: Value(newUuid),
          name: name,
          colorIndex: Value(colorIndex),
          creationPlatform: Value(creationPlatform),
          creationDevice: Value(creationDevice),
          createdAt: Value(now),
          updatedAt: Value(now),
          updateCounter: const Value(1),
          hlc: Value(initialHlc),
          cloudSyncStatus: const Value(0),
          localSyncStatus: const Value(0),
          localSeq: Value(seq),
        ),
      );
    });
    AppLogger.d("FoldersDao: Added new folder '$name' (uuid: $newUuid)");
    return newUuid;
  }

  Future<bool> updateFolder({
    required String uuid,
    required String name,
    int? colorIndex,
  }) async {
    return await transaction(() async {
      final existing = await (select(folders)..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
      final newCounter = (existing?.updateCounter ?? 0) + 1;
      final now = DateTime.now().toUtc();
      final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
      final seq = await _nextFolderSeq();

      final success = await (update(folders)..where((t) => t.uuid.equals(uuid))).write(
        FoldersCompanion.custom(
          name: Variable(name),
          colorIndex: colorIndex != null ? Variable<int>(colorIndex) : null,
          cloudSyncStatus: const Variable(0),
          localSyncStatus: const Variable(0),
          updatedAt: Variable(now),
          updateCounter: Variable(newCounter),
          hlc: Variable(newHlc),
          localSeq: Variable(seq),
        ),
      ) > 0;
      if (success) {
        AppLogger.d("FoldersDao: Updated folder '$name' (uuid: $uuid)");
      }
      return success;
    });
  }

  Future<void> toggleFolderPinStatus(String uuid) async {
    await transaction(() async {
      final targetFolder = await (select(folders)..where((t) => t.uuid.equals(uuid))).getSingle();
      final newPinnedState = targetFolder.pinnedAt == null ? DateTime.now().toUtc() : null;
      final newCounter = targetFolder.updateCounter + 1;
      final now = DateTime.now().toUtc();
      final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
      final seq = await _nextFolderSeq();

      await (update(folders)..where((t) => t.uuid.equals(uuid))).write(
        FoldersCompanion.custom(
          pinnedAt: Variable(newPinnedState),
          cloudSyncStatus: const Variable(0),
          localSyncStatus: const Variable(0),
          updatedAt: Variable(now),
          updateCounter: Variable(newCounter),
          hlc: Variable(newHlc),
          localSeq: Variable(seq),
        ),
      );
      AppLogger.d("FoldersDao: Toggled pin status for folder '$uuid' (pinned: ${newPinnedState != null})");
    });
  }

  Stream<List<FolderWithCount>> watchActiveFoldersWithCounts() {
    final amountOfNotes = notes.uuid.count();

    final query = select(folders).join([
      leftOuterJoin(
        notes,
        notes.folderId.equalsExp(folders.uuid) & notes.deletedAt.isNull() & notes.archivedAt.isNull(),
      ),
    ]);

    query
      ..where(folders.deletedAt.isNull() & folders.isHardDeleted.equals(false))
      ..addColumns([amountOfNotes])
      ..groupBy([folders.uuid])
      ..orderBy([
        OrderingTerm(expression: folders.pinnedAt, mode: OrderingMode.desc, nulls: NullsOrder.last),
        OrderingTerm(expression: folders.name.collate(Collate.noCase), mode: OrderingMode.asc)
      ]);

    return query.watch().map((rows) {
      return rows.map((row) {
        return FolderWithCount(
          folder: row.readTable(folders),
          noteCount: row.read(amountOfNotes) ?? 0,
        );
      }).toList();
    });
  }

  Future<void> softDeleteFolder(String uuid, {required String platform}) async {
    await transaction(() async {
      final targetFolder = await (select(folders)..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
      final now = DateTime.now().toUtc();
      final newFolderCounter = (targetFolder?.updateCounter ?? 0) + 1;
      final newFolderHlc = await _generateHlc(counter: newFolderCounter, lastKnownTime: now);
      final folderSeq = await _nextFolderSeq();

      await (update(folders)..where((t) => t.uuid.equals(uuid))).write(
        FoldersCompanion.custom(
          deletedAt: Variable(now),
          cloudSyncStatus: const Variable(0),
          localSyncStatus: const Variable(0),
          updatedAt: Variable(now),
          deletedPlatform: Variable(platform),
          updateCounter: Variable(newFolderCounter),
          hlc: Variable(newFolderHlc),
          localSeq: Variable(folderSeq),
        ),
      );

      await _unassignNotesFromFolder(uuid, now);
      AppLogger.d("FoldersDao: Soft-deleted folder '$uuid' and unassigned its notes.");
    });
  }

  DateTime? _parseNetworkTimestamp(dynamic timestamp) => TimeHelper.parseToUtcDateTime(timestamp);

  // =========================================================================
  // SYNC HELPER METHODS
  // =========================================================================

  Future<List<Folder>> getPendingCloudFolders() {
    return (select(folders)..where((t) => t.cloudSyncStatus.equals(0))).get();
  }

  Future<List<Folder>> getPendingLocalFolders() {
    return (select(folders)..where((t) => t.localSyncStatus.equals(0))).get();
  }

  /// SEQUENCE DELTA SYNC: Get folders with `localSeq > lastSentSeq` ordered monotonically.
  Future<List<Folder>> getFoldersAfterSeq(int lastSentSeq, {int limit = 200}) {
    return (select(folders)
          ..where((t) => t.localSeq.isBiggerThanValue(lastSentSeq))
          ..orderBy([(t) => OrderingTerm.asc(t.localSeq)])
          ..limit(limit))
        .get();
  }

  /// HLC DELTA SYNC: Get all active or tombstoned folders modified since [lastSyncedHlc].
  /// If [lastSyncedHlc] is null (e.g. brand new device), returns all folders for initial sync.
  Future<List<Folder>> getFoldersModifiedSince(String? lastSyncedHlc) {
    if (lastSyncedHlc == null || lastSyncedHlc.isEmpty) {
      return select(folders).get();
    }
    return (select(folders)..where((t) => t.hlc.isBiggerThan(Variable(lastSyncedHlc)))).get();
  }

  /// CONFIRM CLOUD: Mark folders synced without deleting tombstones.
  Future<void> markAsCloudSynced(Iterable<String> uuids) async {
    if (uuids.isEmpty) return;
    await (update(folders)..where((t) => t.uuid.isIn(uuids)))
        .write(const FoldersCompanion(cloudSyncStatus: Value(1)));
  }

  /// CONFIRM LOCAL: Mark folders synced without deleting tombstones.
  Future<void> markAsLocalSynced(Iterable<String> uuids) async {
    if (uuids.isEmpty) return;
    await (update(folders)..where((t) => t.uuid.isIn(uuids)))
        .write(const FoldersCompanion(localSyncStatus: Value(1)));
  }

  /// MARKS FOLDERS AS HARD-DELETED TOMBSTONES FOR SYNC
  Future<void> markFolderAsPendingTombstone(Iterable<String> uuids) async {
    if (uuids.isEmpty) return;
    await transaction(() async {
      final targetFolders = await (select(folders)..where((t) => t.uuid.isIn(uuids))).get();
      final now = DateTime.now().toUtc();

      for (final folder in targetFolders) {
        final newCounter = folder.updateCounter + 1;
        final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
        final folderSeq = await _nextFolderSeq();

        await (update(folders)..where((t) => t.uuid.equals(folder.uuid))).write(
          FoldersCompanion.custom(
            name: const Variable(''),
            isHardDeleted: const Variable(true),
            cloudSyncStatus: const Variable(0),
            localSyncStatus: const Variable(0),
            updatedAt: Variable(now),
            updateCounter: Variable(newCounter),
            hlc: Variable(newHlc),
            localSeq: Variable(folderSeq),
          ),
        );

        await _unassignNotesFromFolder(folder.uuid, now);
      }
      AppLogger.d("FoldersDao: Marked ${targetFolders.length} folders as pending tombstones (uuids: $uuids)");
    });
  }

  /// Garbage-collects folder tombstones that have expired past [retention] OR
  /// been safely delivered past [safetyBuffer] to Cloud and every active peer.
  Future<int> pruneOldTombstones({
    required Duration retention,
    int? minActivePeerSeq,
    int? cloudLastPushedSeq,
    Duration safetyBuffer = const Duration(hours: 24),
    DateTime? now,
  }) async {
    final currentTime = (now ?? DateTime.now()).toUtc();
    final ttlCutoff = currentTime.subtract(retention);
    final bufferCutoff = currentTime.subtract(safetyBuffer);

    return await transaction(() async {
      final tombstones = await (select(folders)..where((t) => t.isHardDeleted.equals(true))).get();
      final toDelete = <String>[];

      for (final t in tombstones) {
        final isExpired = t.updatedAt.toUtc().isBefore(ttlCutoff);
        final pastBuffer = t.updatedAt.toUtc().isBefore(bufferCutoff);
        final peersCaughtUp = minActivePeerSeq == null || t.localSeq <= minActivePeerSeq;
        final cloudCaughtUp = cloudLastPushedSeq == null || t.localSeq <= cloudLastPushedSeq;

        if (isExpired || (pastBuffer && peersCaughtUp && cloudCaughtUp)) {
          toDelete.add(t.uuid);
        }
      }

      if (toDelete.isEmpty) return 0;
      return await (delete(folders)..where((t) => t.uuid.isIn(toDelete))).go();
    });
  }

  Future<void> upsertFolderFromLocal(Map<String, dynamic> incomingData) async {
    await _upsertFolder(incomingData, isCloud: false);
  }

  Future<void> upsertFolderFromCloud(Map<String, dynamic> incomingData) async {
    await _upsertFolder(incomingData, isCloud: true);
  }

  /// Determines if an incoming folder payload should overwrite the local folder using HLC-First LWW precedence.
  bool _shouldOverwriteLocalFolder({
    required int incomingUpdateCounter,
    required DateTime incomingUpdatedAt,
    required String? incomingHlc,
    required Folder existingFolder,
  }) {
    // 1. Primary rule: HLC string comparison if both records have valid HLCs
    if (incomingHlc != null && incomingHlc.isNotEmpty && existingFolder.hlc != null && existingFolder.hlc!.isNotEmpty) {
      final hlcComparison = Hlc.compareStrings(incomingHlc, existingFolder.hlc);
      if (hlcComparison != 0) {
        return hlcComparison > 0;
      }
    }

    // 2. Secondary rule: Compare updateCounters
    if (incomingUpdateCounter != existingFolder.updateCounter) {
      return incomingUpdateCounter > existingFolder.updateCounter;
    }

    // 3. Fallback rule: Compare UTC timestamps
    if (incomingUpdatedAt.millisecondsSinceEpoch != existingFolder.updatedAt.millisecondsSinceEpoch) {
      return incomingUpdatedAt.isAfter(existingFolder.updatedAt);
    }

    // 4. Tie-breaker: If counter, HLC, and timestamp are identical, preserve local version
    return false;
  }

  Future<void> _upsertFolder(Map<String, dynamic> incomingData, {required bool isCloud}) async {
    final incomingUuid = incomingData['uuid'] as String;
    final isHardDeleted = incomingData['isHardDeleted'] as bool? ?? false;
    final sourceLabel = isCloud ? 'cloud' : 'local';

    if (isHardDeleted) {
      await transaction(() async {
        final existingFolder = await (select(folders)..where((t) => t.uuid.equals(incomingUuid))).getSingleOrNull();
        final incomingUpdateCounter = incomingData['updateCounter'] as int? ?? 1;
        final incomingUpdatedAt = _parseNetworkTimestamp(incomingData['updatedAt']) ?? DateTime.now().toUtc();
        final incomingHlc = incomingData['hlc'] as String?;
        await attachedDatabase.observeHlc(incomingHlc);

        if (existingFolder != null) {
          if (_shouldOverwriteLocalFolder(
            incomingUpdateCounter: incomingUpdateCounter,
            incomingUpdatedAt: incomingUpdatedAt,
            incomingHlc: incomingHlc,
            existingFolder: existingFolder,
          )) {
            final seq = await _nextFolderSeq();
            await (update(folders)..where((t) => t.uuid.equals(incomingUuid))).write(
              FoldersCompanion.custom(
                name: const Variable(''),
                isHardDeleted: const Variable(true),
                updatedAt: Variable(incomingUpdatedAt),
                updateCounter: Variable(incomingUpdateCounter),
                hlc: Variable(incomingHlc),
                cloudSyncStatus: Variable(isCloud ? 1 : 0),
                localSyncStatus: Variable(isCloud ? 0 : 1),
                localSeq: Variable(seq),
              ),
            );
            await (update(notes)..where((t) => t.folderId.equals(incomingUuid))).write(
              const NotesCompanion(folderId: Value(null)),
            );
            AppLogger.d("FoldersDao: Persisted tombstone for folder $incomingUuid from $sourceLabel (seq: $seq).");
          } else {
            AppLogger.d("FoldersDao: Ignored incoming $sourceLabel tombstone for folder $incomingUuid. Local edits are newer.");
          }
        } else {
          final seq = await _nextFolderSeq();
          await into(folders).insert(
            FoldersCompanion.insert(
              uuid: Value(incomingUuid),
              name: '',
              isHardDeleted: const Value(true),
              createdAt: Value(incomingUpdatedAt),
              updatedAt: Value(incomingUpdatedAt),
              updateCounter: Value(incomingUpdateCounter),
              hlc: Value(incomingHlc),
              cloudSyncStatus: Value(isCloud ? 1 : 0),
              localSyncStatus: Value(isCloud ? 0 : 1),
              localSeq: Value(seq),
            ),
          );
          AppLogger.d("FoldersDao: Stored new folder tombstone $incomingUuid from $sourceLabel (seq: $seq).");
        }
      });
      return;
    }

    final incomingUpdatedAt = _parseNetworkTimestamp(incomingData['updatedAt']) ?? DateTime.now().toUtc();

    final companion = FoldersCompanion(
      uuid: Value(incomingUuid),
      name: Value(incomingData['name'] as String),
      colorIndex: Value(incomingData['colorIndex'] as int? ?? 0),
      ownerUid: Value(incomingData['ownerUid'] as String?),
      creationPlatform: Value(incomingData['creationPlatform'] as String?),
      creationDevice: Value(incomingData['creationDevice'] as String?),
      lastEditedPlatform: Value(incomingData['lastEditedPlatform'] as String?),
      lastEditedDevice: Value(incomingData['lastEditedDevice'] as String?),
      deletedPlatform: Value(incomingData['deletedPlatform'] as String?),
      deletedDevice: Value(incomingData['deletedDevice'] as String?),
      deletedAt: Value(_parseNetworkTimestamp(incomingData['deletedAt'])),
      pinnedAt: Value(_parseNetworkTimestamp(incomingData['pinnedAt'])),
      updatedAt: Value(incomingUpdatedAt),
      createdAt: Value(_parseNetworkTimestamp(incomingData['createdAt']) ?? DateTime.now().toUtc()),
      updateCounter: Value(incomingData['updateCounter'] as int? ?? 1),
      hlc: Value(incomingData['hlc'] as String?),
      cloudSyncStatus: Value(isCloud ? 1 : 0),
      localSyncStatus: Value(isCloud ? 0 : 1),
    );

    await transaction(() async {
      await attachedDatabase.observeHlc(companion.hlc.value);
      final existingFolder = await (select(folders)..where((t) => t.uuid.equals(incomingUuid))).getSingleOrNull();

      if (existingFolder != null) {
        final incomingUpdateCounter = incomingData['updateCounter'] as int? ?? companion.updateCounter.value;
        final incomingHlc = companion.hlc.value;

        if (_shouldOverwriteLocalFolder(
          incomingUpdateCounter: incomingUpdateCounter,
          incomingUpdatedAt: incomingUpdatedAt,
          incomingHlc: incomingHlc,
          existingFolder: existingFolder,
        )) {
          final seq = await _nextFolderSeq();
          await (update(folders)..where((t) => t.uuid.equals(incomingUuid))).write(
            companion.copyWith(localSeq: Value(seq)),
          );
          AppLogger.d("FoldersDao: Overwrote local folder $incomingUuid ('${incomingData['name']}') with newer incoming $sourceLabel network data (seq: $seq).");
        } else {
          AppLogger.d("FoldersDao: Ignored older/equal incoming $sourceLabel data for folder $incomingUuid ('${incomingData['name']}'). Local is newer.");
        }
      } else {
        final seq = await _nextFolderSeq();
        await into(folders).insert(companion.copyWith(localSeq: Value(seq)));
        AppLogger.d("FoldersDao: Inserted new folder $incomingUuid ('${incomingData['name']}') from $sourceLabel network (seq: $seq).");
      }

      // If folder is soft-deleted, unassign any local notes referencing this folder
      if (companion.deletedAt.present && companion.deletedAt.value != null) {
        await (update(notes)..where((t) => t.folderId.equals(incomingUuid))).write(
          const NotesCompanion(folderId: Value(null)),
        );
      }
    });
  }

  Future<List<Folder>> getAllFolders() async {
    return await select(folders).get();
  }

  Future<Folder?> getFolderById(String uuid) async {
    return await (select(folders)..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
  }

  Future<void> importFolders(List<Folder> importedFolders) async {
    if (importedFolders.isEmpty) return;
    await transaction(() async {
      final prepared = <Folder>[];
      for (final folder in importedFolders) {
        final seq = await _nextFolderSeq();
        await attachedDatabase.observeHlc(folder.hlc);
        prepared.add(folder.copyWith(localSeq: seq));
      }
      await batch((batch) {
        batch.insertAllOnConflictUpdate(folders, prepared);
      });
    });
  }

  Stream<List<Folder>> watchTrashFolders() {
    return (select(folders)
          ..where((t) => t.deletedAt.isNotNull() & t.isHardDeleted.equals(false))
          ..orderBy([(t) => OrderingTerm(expression: t.deletedAt, mode: OrderingMode.desc)]))
        .watch();
  }

  Future<bool> restoreFolder(String uuid) async {
    return await transaction(() async {
      final existing = await (select(folders)..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
      final newCounter = (existing?.updateCounter ?? 0) + 1;
      final now = DateTime.now().toUtc();
      final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
      final seq = await _nextFolderSeq();

      return await (update(folders)..where((t) => t.uuid.equals(uuid))).write(
            FoldersCompanion.custom(
              deletedAt: const Variable(null),
              cloudSyncStatus: const Variable(0),
              localSyncStatus: const Variable(0),
              updatedAt: Variable(now),
              updateCounter: Variable(newCounter),
              hlc: Variable(newHlc),
              localSeq: Variable(seq),
            ),
          ) >
          0;
    });
  }

  Future<int> hardDeleteFolder(String uuid) async {
    return await transaction(() async {
      await (update(notes)..where((t) => t.folderId.equals(uuid))).write(
        const NotesCompanion(folderId: Value(null)),
      );
      return await (delete(folders)..where((t) => t.uuid.equals(uuid))).go();
    });
  }

  Future<List<String>> emptyLocalFolderTrash() async {
    final trashedFolders = await (select(folders)..where((t) => t.deletedAt.isNotNull())).get();
    final uuidsToDelete = trashedFolders.map((f) => f.uuid).toList();
    await (delete(folders)..where((t) => t.deletedAt.isNotNull())).go();
    return uuidsToDelete;
  }
}
