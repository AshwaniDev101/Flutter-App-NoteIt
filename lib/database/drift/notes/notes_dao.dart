import 'dart:convert';
import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../core/crypto/crypto_engine.dart';
import '../../../core/helpers/time_helper.dart';
import '../../../core/util/hlc.dart';
import '../../../core/util/logger.dart';
import '../../../features/lock/crypto/reencryption_isolate.dart';
import '../../shared_preference/shared_preference_manager.dart';
import '../folders/folders_table.dart';
import '../local_database.dart';
import '../sync_meta/sync_meta_table.dart';
import 'notes_table.dart';

part 'notes_dao.g.dart';

final notesDaoProvider = Provider((ref) => ref.watch(localDatabaseProvider).notesDao);

/// Database sorting options for active notes query
enum NoteSortPreference { name, createdAt, updatedAt, folder, reminderAt }

class NoteWithFolder {
  final Note note;
  final Folder? folder;

  NoteWithFolder({required this.note, this.folder});
}

extension NoteSyncJson on Note {
  /// Wire-safe JSON representation with local-only sequence metadata stripped.
  Map<String, dynamic> toSyncJson() => toJson()..remove('localSeq');
}

@DriftAccessor(tables: [Notes, Folders])
class NotesDao extends DatabaseAccessor<LocalDatabase> with _$NotesDaoMixin {
  NotesDao(super.db);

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

  Future<int> _nextNoteSeq() => attachedDatabase.nextSeq(SyncMetaKeys.notesSeq);

  // =========================================================================
  // STANDARD LOCAL CRUD OPERATIONS
  // =========================================================================

  Future<String> addNote({
    required String title,
    required String content,
    String? folderId,
    String? creationPlatform,
    String? creationDevice,
    required int contentVersion,
  }) async {
    final newUuid = const Uuid().v4();
    final now = DateTime.now().toUtc();

    await transaction(() async {
      final initialHlc = await _generateHlc(counter: 1, lastKnownTime: now);
      final seq = await _nextNoteSeq();

      await into(notes).insert(
        NotesCompanion.insert(
          uuid: Value(newUuid),
          title: title,
          content: content,
          folderId: Value(folderId),
          creationPlatform: Value(creationPlatform),
          creationDevice: Value(creationDevice),
          createdAt: Value(now),
          updatedAt: Value(now),
          updateCounter: const Value(1),
          hlc: Value(initialHlc),
          cloudSyncStatus: const Value(0),
          localSyncStatus: const Value(0),
          contentVersion: Value(contentVersion),
          localSeq: Value(seq),
        ),
      );
    });
    AppLogger.d("NotesDao: Added new note '$title' (uuid: $newUuid)");
    return newUuid;
  }

  Future<bool> updateNote({
    required String uuid,
    required String title,
    required String content,
    required int contentVersion,
    List<int>? masterKeyBytes,
  }) async {
    return await transaction(() async {
      final existing = await (select(notes)..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
      final newCounter = (existing?.updateCounter ?? 0) + 1;
      final now = DateTime.now().toUtc();
      final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
      final seq = await _nextNoteSeq();

      String finalContent = content;
      String? encryptedPayload;
      String? encryptionIv;

      // EXPLICIT PLAIN TEXT CONTENT NULLIFICATION FOR LOCKED NOTES:
      // If note is locked, encrypt content and clear plain text content column to empty string
      if (existing != null && existing.lockedAt != null) {
        if (masterKeyBytes == null) {
          AppLogger.e('NotesDao: Cannot update locked note $uuid without masterKeyBytes.');
          return false;
        }
        final encrypted = await CryptoEngine.encryptPayload(content, masterKeyBytes);
        encryptedPayload = jsonEncode({
          'ciphertext': encrypted['ciphertext'],
          'authTag': encrypted['authTag'],
        });
        encryptionIv = encrypted['iv'];
        finalContent = ''; // Explicitly nullify plain text content column
      }

      final success = await (update(notes)..where((t) => t.uuid.equals(uuid))).write(
            NotesCompanion.custom(
              title: Variable(title),
              content: Variable(finalContent),
              encryptedPayload: Variable(encryptedPayload),
              encryptionIv: Variable(encryptionIv),
              cloudSyncStatus: const Variable(0),
              localSyncStatus: const Variable(0),
              updatedAt: Variable(now),
              updateCounter: Variable(newCounter),
              hlc: Variable(newHlc),
              contentVersion: Variable(contentVersion),
              localSeq: Variable(seq),
            ),
          ) >
          0;
      if (success) {
        AppLogger.d("NotesDao: Updated note '$title' (uuid: $uuid)");
      }
      return success;
    });
  }

  Stream<List<Note>> watchAllNotes() {
    return select(notes).watch();
  }

  /// Stream the total count of active (non-deleted, non-archived, non-tombstone) notes across all folders.
  Stream<int> watchActiveNotesCount() {
    final countExpression = notes.uuid.count();
    final query = selectOnly(notes)
      ..addColumns([countExpression])
      ..where(notes.deletedAt.isNull() & notes.archivedAt.isNull() & notes.isHardDeleted.equals(false));

    return query.watchSingle().map((row) => row.read(countExpression) ?? 0);
  }

  /// Watches active (non-deleted, non-archived) notes sorted directly by SQLite:
  /// 1. Pinned notes first (pinnedAt IS NOT NULL), sorted by pinnedAt timestamp descending.
  /// 2. Unpinned notes sorted according to [sortOption] (name, createdAt, or updatedAt).

  Stream<List<NoteWithFolder>> watchSortedNotes(NoteSortPreference sortOption) {
    final query = select(notes).join([
      leftOuterJoin(folders, folders.uuid.equalsExp(notes.folderId)),
    ]);

    query.where(notes.deletedAt.isNull() & notes.archivedAt.isNull() & notes.isHardDeleted.equals(false));

    query.orderBy([
      // Pinned notes first, newest pinned first
      OrderingTerm(expression: notes.pinnedAt, mode: OrderingMode.desc, nulls: NullsOrder.last),
      // Secondary sort choice
      if (sortOption == NoteSortPreference.name)
        OrderingTerm(expression: notes.title.collate(Collate.noCase), mode: OrderingMode.asc)
      else if (sortOption == NoteSortPreference.createdAt)
        OrderingTerm(expression: notes.createdAt, mode: OrderingMode.desc)
      else if (sortOption == NoteSortPreference.updatedAt)
        OrderingTerm(expression: notes.updatedAt, mode: OrderingMode.desc)
      else if (sortOption == NoteSortPreference.folder) ...[
        OrderingTerm(expression: folders.name.collate(Collate.noCase), mode: OrderingMode.asc, nulls: NullsOrder.last),
        OrderingTerm(expression: notes.updatedAt, mode: OrderingMode.desc),
      ]
      else if (sortOption == NoteSortPreference.reminderAt) ...[
        OrderingTerm(expression: notes.reminderAt, mode: OrderingMode.asc, nulls: NullsOrder.last),
        OrderingTerm(expression: notes.updatedAt, mode: OrderingMode.desc),
      ],
    ]);

    return query.watch().map((rows) {
      return rows.map((row) {
        return NoteWithFolder(
          note: row.readTable(notes),
          // readTableOrNull handles the LEFT JOIN where a folder might not exist
          folder: row.readTableOrNull(folders),
        );
      }).toList();
    });
  }

  /// Fetches a single note and its folder, or null if not found.
  Future<NoteWithFolder?> getNoteById(String uuid) async {
    final query = select(notes).join([
      leftOuterJoin(folders, folders.uuid.equalsExp(notes.folderId)),
    ])..where(notes.uuid.equals(uuid));

    return await query.map((row) => NoteWithFolder(
      note: row.readTable(notes),
      folder: row.readTableOrNull(folders),
    )).getSingleOrNull();
  }

  /// Decrypts the content of a locked note using [masterKeyBytes].
  /// Returns the decrypted plain text content, or [note.content] if not locked or decryption fails.
  Future<String> getDecryptedNoteContent(Note note, List<int>? masterKeyBytes) async {
    if (note.lockedAt == null || note.encryptedPayload == null || note.encryptionIv == null) {
      return note.content;
    }
    if (masterKeyBytes == null) {
      return note.content;
    }
    try {
      String ciphertextBase64 = note.encryptedPayload!;
      String authTagBase64 = note.encryptedPayload!;
      if (note.encryptedPayload!.startsWith('{')) {
        final map = jsonDecode(note.encryptedPayload!) as Map<String, dynamic>;
        ciphertextBase64 = map['ciphertext'] as String? ?? ciphertextBase64;
        authTagBase64 = map['authTag'] as String? ?? authTagBase64;
      }

      return await CryptoEngine.decryptPayload(
        ciphertextBase64: ciphertextBase64,
        ivBase64: note.encryptionIv!,
        authTagBase64: authTagBase64,
        masterKey: masterKeyBytes,
      );
    } catch (e) {
      AppLogger.w('NotesDao: Failed to decrypt content for note ${note.uuid}: $e');
      return note.content;
    }
  }

  Future<int> deleteNote(String uuid) async {
    // Hard Delete
    final count = await (delete(notes)..where((t) => t.uuid.equals(uuid))).go();
    AppLogger.d("NotesDao: Hard-deleted note (uuid: $uuid)");
    return count;
  }

  Future<void> softDeleteNotes(Iterable<String> uuids, {required String platform}) async {
    await transaction(() async {
      final targetNotes = await (select(notes)..where((t) => t.uuid.isIn(uuids))).get();
      final now = DateTime.now().toUtc();

      for (final note in targetNotes) {
        final newCounter = note.updateCounter + 1;
        final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
        final seq = await _nextNoteSeq();

        await (update(notes)..where((t) => t.uuid.equals(note.uuid))).write(
          NotesCompanion.custom(
            deletedAt: Variable(now),
            cloudSyncStatus: const Variable(0),
            localSyncStatus: const Variable(0),
            updatedAt: Variable(now),
            deletedPlatform: Variable(platform),
            updateCounter: Variable(newCounter),
            hlc: Variable(newHlc),
            localSeq: Variable(seq),
          ),
        );
      }
      AppLogger.d("NotesDao: Soft-deleted ${targetNotes.length} notes (uuids: $uuids)");
    });
  }

  /// Updates only the folder assignment of a note and triggers sync workers
  Future<bool> updateNoteFolder(String uuid, String? folderId) async {
    return await transaction(() async {
      final existing = await (select(notes)..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
      final newCounter = (existing?.updateCounter ?? 0) + 1;
      final now = DateTime.now().toUtc();
      final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
      final seq = await _nextNoteSeq();

      final success = await (update(notes)..where((t) => t.uuid.equals(uuid))).write(
        NotesCompanion.custom(
          folderId: Variable(folderId),
          cloudSyncStatus: const Variable(0),
          localSyncStatus: const Variable(0),
          updatedAt: Variable(now),
          updateCounter: Variable(newCounter),
          hlc: Variable(newHlc),
          localSeq: Variable(seq),
        ),
      ) > 0;
      if (success) {
        AppLogger.d("NotesDao: Updated folder assignment for note $uuid to folder $folderId");
      }
      return success;
    });
  }

  Future<bool> lockNote(
    String uuid, {
    required bool isLocked,
    List<int>? masterKeyBytes,
  }) async {
    return await transaction(() async {
      final existing = await (select(notes)..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
      if (existing == null) return false;

      final newCounter = existing.updateCounter + 1;
      final now = DateTime.now().toUtc();
      final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
      final seq = await _nextNoteSeq();

      String finalContent = existing.content;
      String? encryptedPayload = existing.encryptedPayload;
      String? encryptionIv = existing.encryptionIv;

      if (isLocked) {
        if (masterKeyBytes == null) {
          AppLogger.e('NotesDao: Cannot lock note $uuid without masterKeyBytes.');
          return false;
        }
        if (existing.content.isNotEmpty) {
          final encrypted = await CryptoEngine.encryptPayload(existing.content, masterKeyBytes);
          encryptedPayload = jsonEncode({
            'ciphertext': encrypted['ciphertext'],
            'authTag': encrypted['authTag'],
          });
          encryptionIv = encrypted['iv'];
        }
        finalContent = ''; // Clear plain text content column
      } else {
        // UNLOCK & RESTORE DECRYPTED CONTENT IF AVAILABLE
        if (masterKeyBytes == null) {
          AppLogger.e('NotesDao: Cannot unlock note $uuid without masterKeyBytes.');
          return false;
        }
        if (existing.encryptedPayload != null && existing.encryptionIv != null) {
          try {
            String ciphertextBase64 = existing.encryptedPayload!;
            String authTagBase64 = existing.encryptedPayload!;
            if (existing.encryptedPayload!.startsWith('{')) {
              final map = jsonDecode(existing.encryptedPayload!) as Map<String, dynamic>;
              ciphertextBase64 = map['ciphertext'] as String? ?? ciphertextBase64;
              authTagBase64 = map['authTag'] as String? ?? authTagBase64;
            }

            final decrypted = await CryptoEngine.decryptPayload(
              ciphertextBase64: ciphertextBase64,
              ivBase64: existing.encryptionIv!,
              authTagBase64: authTagBase64,
              masterKey: masterKeyBytes,
            );
            finalContent = decrypted;
          } catch (e) {
            AppLogger.e('NotesDao: Failed to decrypt note $uuid during unlock: $e');
            return false;
          }
        }
        encryptedPayload = null;
        encryptionIv = null;
      }

      return await (update(notes)..where((t) => t.uuid.equals(uuid))).write(
            NotesCompanion.custom(
              title: Variable(existing.title),
              content: Variable(finalContent),
              encryptedPayload: Variable(encryptedPayload),
              encryptionIv: Variable(encryptionIv),
              lockedAt: Variable(isLocked ? now : null),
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

  Future<bool> updateNoteReminder(
    String uuid,
    DateTime? reminderAt, {
    String? repeatMode,
    String? customDays,
  }) async {
    return await transaction(() async {
      final existing = await (select(notes)..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
      final newCounter = (existing?.updateCounter ?? 0) + 1;
      final now = DateTime.now().toUtc();
      final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
      final seq = await _nextNoteSeq();

      return await (update(notes)..where((t) => t.uuid.equals(uuid))).write(
            NotesCompanion.custom(
              reminderAt: Variable(reminderAt),
              reminderRepeatMode: Variable(repeatMode),
              reminderCustomDays: Variable(customDays),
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

  /// Retrieves all active (non-deleted, non-archived) notes that have a scheduled reminder.
  Future<List<NoteWithFolder>> getNotesWithPendingReminders() async {
    final query = select(notes).join([
      leftOuterJoin(folders, folders.uuid.equalsExp(notes.folderId)),
    ])..where(notes.reminderAt.isNotNull() & notes.deletedAt.isNull() & notes.archivedAt.isNull());

    final rows = await query.get();
    return rows.map((row) {
      return NoteWithFolder(
        note: row.readTable(notes),
        folder: row.readTableOrNull(folders),
      );
    }).toList();
  }

  Future<int> unlockAllNotes({List<int>? masterKeyBytes}) async {
    if (masterKeyBytes == null) {
      AppLogger.e('NotesDao: Cannot unlock all notes without masterKeyBytes.');
      throw StateError('Cannot unlock notes without master key');
    }
    return await transaction(() async {
      final lockedNotes = await (select(notes)..where((t) => t.lockedAt.isNotNull())).get();
      final now = DateTime.now().toUtc();
      int updatedCount = 0;

      for (final note in lockedNotes) {
        final newCounter = note.updateCounter + 1;
        final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
        final seq = await _nextNoteSeq();

        String restoredContent = note.content;
        if (note.encryptedPayload != null && note.encryptionIv != null) {
          try {
            String ciphertextBase64 = note.encryptedPayload!;
            String authTagBase64 = note.encryptedPayload!;
            if (note.encryptedPayload!.startsWith('{')) {
              final map = jsonDecode(note.encryptedPayload!) as Map<String, dynamic>;
              ciphertextBase64 = map['ciphertext'] as String? ?? ciphertextBase64;
              authTagBase64 = map['authTag'] as String? ?? authTagBase64;
            }

            restoredContent = await CryptoEngine.decryptPayload(
              ciphertextBase64: ciphertextBase64,
              ivBase64: note.encryptionIv!,
              authTagBase64: authTagBase64,
              masterKey: masterKeyBytes,
            );
          } catch (e) {
            AppLogger.e('NotesDao: Failed to decrypt note ${note.uuid} during unlockAll: $e.');
            throw StateError('Failed to decrypt note ${note.uuid} during unlockAll');
          }
        }

        final res = await (update(notes)..where((t) => t.uuid.equals(note.uuid))).write(
          NotesCompanion.custom(
            content: Variable(restoredContent),
            encryptedPayload: const Variable(null),
            encryptionIv: const Variable(null),
            lockedAt: const Variable(null),
            cloudSyncStatus: const Variable(0),
            localSyncStatus: const Variable(0),
            updatedAt: Variable(now),
            updateCounter: Variable(newCounter),
            hlc: Variable(newHlc),
            localSeq: Variable(seq),
          ),
        );
        updatedCount += res;
      }
      return updatedCount;
    });
  }

  /// Re-encrypts all locked notes in database from [oldMasterKey] to [newMasterKey]
  /// offloading decryption and re-encryption to a background Isolate worker.
  Future<int> reencryptAllLockedNotes({
    required List<int> oldMasterKey,
    required List<int> newMasterKey,
  }) async {
    final lockedNotes = await (select(notes)..where((t) => t.lockedAt.isNotNull())).get();
    if (lockedNotes.isEmpty) return 0;

    final itemsToReencrypt = <ReencryptionItem>[];
    for (final note in lockedNotes) {
      if (note.encryptedPayload != null && note.encryptionIv != null) {
        itemsToReencrypt.add(ReencryptionItem(
          uuid: note.uuid,
          encryptedPayload: note.encryptedPayload!,
          encryptionIv: note.encryptionIv!,
        ));
      }
    }
    if (itemsToReencrypt.isEmpty) return 0;

    // 1. Offload 100% of CPU-heavy decryption and re-encryption to background Isolate
    final reencryptedResults = await ReencryptionIsolateWorker.batchReencrypt(
      notes: itemsToReencrypt,
      oldMasterKey: oldMasterKey,
      newMasterKey: newMasterKey,
    );

    // 2. Perform atomic batch update in SQLite on main thread
    return await transaction(() async {
      final now = DateTime.now().toUtc();
      int updatedCount = 0;

      for (final result in reencryptedResults) {
        final existingNote = lockedNotes.firstWhere((n) => n.uuid == result.uuid);
        final newPayload = jsonEncode({
          'ciphertext': result.ciphertext,
          'authTag': result.authTag,
        });

        final newCounter = existingNote.updateCounter + 1;
        final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
        final seq = await _nextNoteSeq();

        final res = await (update(notes)..where((t) => t.uuid.equals(result.uuid))).write(
          NotesCompanion.custom(
            encryptedPayload: Variable(newPayload),
            encryptionIv: Variable(result.iv),
            cloudSyncStatus: const Variable(0),
            localSyncStatus: const Variable(0),
            updatedAt: Variable(now),
            updateCounter: Variable(newCounter),
            hlc: Variable(newHlc),
            localSeq: Variable(seq),
          ),
        );
        if (res > 0) updatedCount++;
      }
      return updatedCount;
    });
  }

  // =========================================================================
  // SYNC MANAGER HELPER METHODS
  // =========================================================================

  /// CLOUD PUSH: Get local notes waiting for Firebase (legacy flag fallback)
  Future<List<Note>> getPendingCloudNotes() {
    return (select(notes)..where((t) => t.cloudSyncStatus.equals(0))).get();
  }

  /// LOCAL PUSH: Get local notes waiting for Wi-Fi P2P (legacy flag fallback)
  Future<List<Note>> getPendingLocalNotes() {
    return (select(notes)..where((t) => t.localSyncStatus.equals(0))).get();
  }

  /// SEQUENCE DELTA SYNC: Get notes with `localSeq > lastSentSeq` ordered monotonically.
  Future<List<Note>> getNotesAfterSeq(int lastSentSeq, {int limit = 200}) {
    return (select(notes)
          ..where((t) => t.localSeq.isBiggerThanValue(lastSentSeq))
          ..orderBy([(t) => OrderingTerm.asc(t.localSeq)])
          ..limit(limit))
        .get();
  }

  /// HLC DELTA SYNC: Get all active or tombstoned notes modified since [lastSyncedHlc].
  /// If [lastSyncedHlc] is null (e.g. brand new device), returns all notes for initial sync.
  Future<List<Note>> getNotesModifiedSince(String? lastSyncedHlc) {
    if (lastSyncedHlc == null || lastSyncedHlc.isEmpty) {
      return select(notes).get();
    }
    return (select(notes)..where((t) => t.hlc.isBiggerThan(Variable(lastSyncedHlc)))).get();
  }

  /// Helper to safely parse incoming network timestamps
  DateTime? _parseNetworkTimestamp(dynamic timestamp) => TimeHelper.parseToUtcDateTime(timestamp);

  /// MERGE: Upsert notes pulled down from Firebase Cloud Sync
  Future<void> upsertNoteFromCloud(Map<String, dynamic> incomingData) {
    return _upsertNoteFromNetwork(incomingData, isCloud: true);
  }

  /// MERGE: Upsert notes pulled down from Local Wi-Fi P2P Sync
  Future<void> upsertNoteFromLocal(Map<String, dynamic> incomingData) {
    return _upsertNoteFromNetwork(incomingData, isCloud: false);
  }

  Value<String?> _nullableStringField(Map<String, dynamic> data, String key) {
    if (!data.containsKey(key)) return const Value.absent();
    final value = data[key];
    if (value == null || value is String) return Value(value as String?);
    return const Value.absent();
  }

  Value<DateTime?> _nullableDateField(Map<String, dynamic> data, String key) {
    if (!data.containsKey(key)) return const Value.absent();
    final value = data[key];
    if (value == null) return const Value(null);
    final parsed = _parseNetworkTimestamp(value);
    return parsed != null ? Value(parsed) : const Value.absent();
  }

  /// Shared network merge path for Cloud and Local Wi-Fi sync so both channels
  /// persist the exact same columns (including encryption and reminder metadata).
  Future<void> _upsertNoteFromNetwork(
    Map<String, dynamic> incomingData, {
    required bool isCloud,
  }) async {
    final sourceLabel = isCloud ? 'cloud' : 'local Wi-Fi';
    final incomingUuid = incomingData['uuid'] as String;
    final isHardDeleted = incomingData['isHardDeleted'] as bool? ?? false;

    if (isHardDeleted) {
      await transaction(() async {
        final existingNote = await (select(notes)..where((t) => t.uuid.equals(incomingUuid))).getSingleOrNull();
        final incomingUpdateCounter = incomingData['updateCounter'] as int? ?? 1;
        final incomingUpdatedAt = _parseNetworkTimestamp(incomingData['updatedAt']) ?? DateTime.now().toUtc();
        final incomingHlc = incomingData['hlc'] as String?;
        await attachedDatabase.observeHlc(incomingHlc);

        if (existingNote != null) {
          if (_shouldOverwriteLocalNote(
            incomingUpdateCounter: incomingUpdateCounter,
            incomingUpdatedAt: incomingUpdatedAt,
            incomingHlc: incomingHlc,
            existingNote: existingNote,
          )) {
            final seq = await _nextNoteSeq();
            await (update(notes)..where((t) => t.uuid.equals(incomingUuid))).write(
              NotesCompanion.custom(
                title: const Variable(''),
                content: const Variable(''),
                encryptedPayload: const Variable(null),
                encryptionIv: const Variable(null),
                lockedAt: const Variable(null),
                isHardDeleted: const Variable(true),
                updatedAt: Variable(incomingUpdatedAt),
                updateCounter: Variable(incomingUpdateCounter),
                hlc: Variable(incomingHlc),
                cloudSyncStatus: Variable(isCloud ? 1 : 0),
                localSyncStatus: Variable(isCloud ? 0 : 1),
                localSeq: Variable(seq),
              ),
            );
            AppLogger.d("NotesDao: Persisted tombstone for note $incomingUuid from $sourceLabel (seq: $seq).");
          } else {
            AppLogger.d("NotesDao: Ignored incoming $sourceLabel tombstone for note $incomingUuid. Local edits are newer.");
          }
        } else {
          // Persist unseen tombstone so older offline peers cannot resurrect the note.
          final seq = await _nextNoteSeq();
          await into(notes).insert(
            NotesCompanion.insert(
              uuid: Value(incomingUuid),
              title: '',
              content: '',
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
          AppLogger.d("NotesDao: Stored new tombstone $incomingUuid from $sourceLabel (seq: $seq).");
        }
      });
      return;
    }

    final incomingUpdatedAt = _parseNetworkTimestamp(incomingData['updatedAt']) ?? DateTime.now().toUtc();
    final incomingLockedAt = _parseNetworkTimestamp(incomingData['lockedAt']);

    final hasEncryptedPayload =
        incomingData['encryptedPayload'] is String && (incomingData['encryptedPayload'] as String).isNotEmpty;
    final hasEncryptionIv =
        incomingData['encryptionIv'] is String && (incomingData['encryptionIv'] as String).isNotEmpty;
    if (incomingLockedAt != null && (!hasEncryptedPayload || !hasEncryptionIv)) {
      AppLogger.w(
        "NotesDao: Incoming locked note $incomingUuid from $sourceLabel is missing encryptedPayload or encryptionIv.",
      );
    }

    final noteCompanion = NotesCompanion(
      uuid: Value(incomingUuid),
      title: Value(incomingData['title'] as String),
      content: Value(incomingData['content'] as String),
      color: Value(incomingData['color'] as int? ?? 0xFFFFFFFF),
      schemaVersion: incomingData['schemaVersion'] is int
          ? Value(incomingData['schemaVersion'] as int)
          : const Value.absent(),
      contentVersion: incomingData['contentVersion'] is int
          ? Value(incomingData['contentVersion'] as int)
          : const Value.absent(),

      // UX Timestamps parsed from network payload
      pinnedAt: Value(_parseNetworkTimestamp(incomingData['pinnedAt'])),
      archivedAt: Value(_parseNetworkTimestamp(incomingData['archivedAt'])),
      lockedAt: _nullableDateField(incomingData, 'lockedAt'),

      // Encryption fields for locked notes (Value(null) clears on remote unlock;
      // Value.absent() preserves local ciphertext if a legacy payload omits keys)
      encryptedPayload: _nullableStringField(incomingData, 'encryptedPayload'),
      encryptionIv: _nullableStringField(incomingData, 'encryptionIv'),

      cloudAttachmentUrl: _nullableStringField(incomingData, 'cloudAttachmentUrl'),

      folderId: Value(incomingData['folderId'] as String?),
      tags: Value(incomingData['tags'] as String?),
      creationPlatform: Value(incomingData['creationPlatform'] as String?),
      creationDevice: Value(incomingData['creationDevice'] as String?),
      lastEditedPlatform: _nullableStringField(incomingData, 'lastEditedPlatform'),
      lastEditedDevice: _nullableStringField(incomingData, 'lastEditedDevice'),
      deletedPlatform: _nullableStringField(incomingData, 'deletedPlatform'),
      deletedDevice: _nullableStringField(incomingData, 'deletedDevice'),
      ownerUid: _nullableStringField(incomingData, 'ownerUid'),

      deletedAt: Value(_parseNetworkTimestamp(incomingData['deletedAt'])),
      reminderAt: _nullableDateField(incomingData, 'reminderAt'),
      reminderRepeatMode: _nullableStringField(incomingData, 'reminderRepeatMode'),
      reminderCustomDays: _nullableStringField(incomingData, 'reminderCustomDays'),

      updatedAt: Value(incomingUpdatedAt),
      createdAt: Value(_parseNetworkTimestamp(incomingData['createdAt']) ?? DateTime.now().toUtc()),

      // Apply the network's conflict resolver counter & HLC
      updateCounter: Value(incomingData['updateCounter'] as int? ?? 1),
      hlc: Value(incomingData['hlc'] as String?),

      // Mark synced for the source channel, keep pending for the opposite channel
      cloudSyncStatus: Value(isCloud ? 1 : 0),
      localSyncStatus: Value(isCloud ? 0 : 1),
    );

    await _executeUpsert(incomingUuid, incomingData, noteCompanion);
  }

  /// Determines if an incoming note payload should overwrite the local note using HLC-First LWW precedence.
  bool _shouldOverwriteLocalNote({
    required int incomingUpdateCounter,
    required DateTime incomingUpdatedAt,
    required String? incomingHlc,
    required Note existingNote,
  }) {
    // 1. Primary rule: HLC string comparison if both records have valid HLCs
    if (incomingHlc != null && incomingHlc.isNotEmpty && existingNote.hlc != null && existingNote.hlc!.isNotEmpty) {
      final hlcComparison = Hlc.compareStrings(incomingHlc, existingNote.hlc);
      if (hlcComparison != 0) {
        return hlcComparison > 0;
      }
    }

    // 2. Secondary rule: Compare updateCounters
    if (incomingUpdateCounter != existingNote.updateCounter) {
      return incomingUpdateCounter > existingNote.updateCounter;
    }

    // 3. Fallback rule: Compare UTC timestamps
    if (incomingUpdatedAt.millisecondsSinceEpoch != existingNote.updatedAt.millisecondsSinceEpoch) {
      return incomingUpdatedAt.isAfter(existingNote.updatedAt);
    }

    // 4. Tie-breaker: If counter, HLC, and timestamp are identical, preserve local version
    return false;
  }

  /// Private helper to handle the actual write logic for upserts using HLC-First LWW evaluation.
  /// Assigns a new [localSeq] ONLY on insert or winning update so ignored/echoed payloads
  /// do not bump cursors or cause ping-pong loops.
  Future<void> _executeUpsert(String uuid, Map<String, dynamic> incomingData, NotesCompanion companion) async {
    await transaction(() async {
      await attachedDatabase.observeHlc(companion.hlc.value);
      final existingNote = await (select(notes)..where((t) => t.uuid.equals(uuid))).getSingleOrNull();

      if (existingNote != null) {
        final incomingUpdateCounter = incomingData['updateCounter'] as int? ?? companion.updateCounter.value;
        final incomingUpdatedAt = companion.updatedAt.value;
        final incomingHlc = companion.hlc.value;

        if (_shouldOverwriteLocalNote(
          incomingUpdateCounter: incomingUpdateCounter,
          incomingUpdatedAt: incomingUpdatedAt,
          incomingHlc: incomingHlc,
          existingNote: existingNote,
        )) {
          final seq = await _nextNoteSeq();
          await (update(notes)..where((t) => t.uuid.equals(uuid))).write(
            companion.copyWith(localSeq: Value(seq)),
          );
          AppLogger.d("NotesDao: Overwrote local note $uuid with newer incoming network data (seq: $seq).");
        } else {
          AppLogger.d("NotesDao: Ignored older/equal incoming data for note $uuid. Local is newer.");
        }
      } else {
        final seq = await _nextNoteSeq();
        await into(notes).insert(companion.copyWith(localSeq: Value(seq)));
        AppLogger.d("NotesDao: Inserted new note $uuid ('${incomingData['title']}') from network (seq: $seq).");
      }
    });
  }

  /// CONFIRM CLOUD: Mark notes as successfully pushed to Firebase.
  /// Tombstones are intentionally retained and cleaned up by [pruneOldTombstones].
  Future<void> markAsCloudSynced(Iterable<String> uuids) async {
    if (uuids.isEmpty) return;
    await (update(notes)..where((t) => t.uuid.isIn(uuids))).write(
      const NotesCompanion(cloudSyncStatus: Value(1)),
    );
  }

  /// CONFIRM LOCAL: Mark notes as successfully pushed over Wi-Fi.
  /// Tombstones are intentionally retained and cleaned up by [pruneOldTombstones].
  Future<void> markAsLocalSynced(Iterable<String> uuids) async {
    if (uuids.isEmpty) return;
    await (update(notes)..where((t) => t.uuid.isIn(uuids))).write(
      const NotesCompanion(localSyncStatus: Value(1)),
    );
  }

  /// MARKS NOTES AS HARD-DELETED TOMBSTONES FOR SYNC
  Future<void> markAsPendingTombstone(Iterable<String> uuids) async {
    if (uuids.isEmpty) return;
    await transaction(() async {
      final targetNotes = await (select(notes)..where((t) => t.uuid.isIn(uuids))).get();
      final now = DateTime.now().toUtc();

      for (final note in targetNotes) {
        final newCounter = note.updateCounter + 1;
        final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
        final seq = await _nextNoteSeq();

        await (update(notes)..where((t) => t.uuid.equals(note.uuid))).write(
          NotesCompanion.custom(
            title: const Variable(''),
            content: const Variable(''),
            encryptedPayload: const Variable(null),
            encryptionIv: const Variable(null),
            lockedAt: const Variable(null),
            isHardDeleted: const Variable(true),
            cloudSyncStatus: const Variable(0),
            localSyncStatus: const Variable(0),
            updatedAt: Variable(now),
            updateCounter: Variable(newCounter),
            hlc: Variable(newHlc),
            localSeq: Variable(seq),
          ),
        );
      }
      AppLogger.d("NotesDao: Marked ${targetNotes.length} notes as pending tombstones (uuids: $uuids)");
    });
  }

  /// Garbage-collects tombstones that have either expired past [retention] OR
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
      final tombstones = await (select(notes)..where((t) => t.isHardDeleted.equals(true))).get();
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
      return await (delete(notes)..where((t) => t.uuid.isIn(toDelete))).go();
    });
  }

  // =========================================================================
  // TRASH PAGE METHODS
  // =========================================================================

  /// VIEW TRASH: Watch only notes that have a deletedAt timestamp and are not hard-deleted

  Stream<List<NoteWithFolder>> watchTrashNotes() {
    final query = select(notes).join([
      leftOuterJoin(folders, folders.uuid.equalsExp(notes.folderId)),
    ]);

    query
      ..where(notes.deletedAt.isNotNull() & notes.isHardDeleted.equals(false))
      ..orderBy([OrderingTerm(expression: notes.deletedAt, mode: OrderingMode.desc)]);

    return query.watch().map((rows) => rows.map((row) => NoteWithFolder(
      note: row.readTable(notes),
      folder: row.readTableOrNull(folders),
    )).toList());
  }

  Future<bool> restoreNote(String uuid) async {
    return await transaction(() async {
      final existing = await (select(notes)..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
      final newCounter = (existing?.updateCounter ?? 0) + 1;
      final now = DateTime.now().toUtc();
      final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
      final seq = await _nextNoteSeq();

      final success = await (update(notes)..where((t) => t.uuid.equals(uuid))).write(
            NotesCompanion.custom(
              deletedAt: const Variable(null),
              cloudSyncStatus: const Variable(0),
              localSyncStatus: const Variable(0),
              updatedAt: Variable(now),
              updateCounter: Variable(newCounter),
              hlc: Variable(newHlc),
              localSeq: Variable(seq),
            ),
          ) > 0;
      if (success) {
        AppLogger.d("NotesDao: Restored note $uuid from trash.");
      }
      return success;
    });
  }

  /// EMPTY TRASH: Hard delete all trashed notes and return their UUIDs
  Future<List<String>> emptyLocalTrash() async {
    final trashedNotes = await (select(notes)..where((t) => t.deletedAt.isNotNull())).get();
    final uuidsToDelete = trashedNotes.map((note) => note.uuid).toList();

    final deletedCount = await (delete(notes)..where((t) => t.deletedAt.isNotNull())).go();
    AppLogger.d("NotesDao: Emptied $deletedCount notes from local trash.");

    return uuidsToDelete;
  }

  Future<void> importNotes(List<Note> importedNotes) async {
    if (importedNotes.isEmpty) return;
    await transaction(() async {
      final prepared = <Note>[];
      for (final note in importedNotes) {
        final seq = await _nextNoteSeq();
        await attachedDatabase.observeHlc(note.hlc);
        prepared.add(note.copyWith(localSeq: seq));
      }
      await batch((batch) {
        batch.insertAllOnConflictUpdate(notes, prepared);
      });
    });
  }

  // =========================================================================
  // BATCH ACTIONS (PIN, ARCHIVE, FETCH, DUPLICATE)
  // =========================================================================

  /// Sets the pin status for multiple notes
  Future<void> setNotesPinStatus(Iterable<String> uuids, {required bool isPinned}) async {
    await transaction(() async {
      final targetNotes = await (select(notes)..where((t) => t.uuid.isIn(uuids))).get();
      final now = DateTime.now().toUtc();

      for (final note in targetNotes) {
        final newCounter = note.updateCounter + 1;
        final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
        final seq = await _nextNoteSeq();

        await (update(notes)..where((t) => t.uuid.equals(note.uuid))).write(
          NotesCompanion.custom(
            pinnedAt: Variable(isPinned ? now : null),
            cloudSyncStatus: const Variable(0),
            localSyncStatus: const Variable(0),
            updatedAt: Variable(now),
            updateCounter: Variable(newCounter),
            hlc: Variable(newHlc),
            localSeq: Variable(seq),
          ),
        );
      }
    });
  }

  /// Toggles the pin status for multiple notes (Resolved TODO)
  Future<void> togglePinStatus(Iterable<String> uuids) async {
    await transaction(() async {
      final targetNotes = await (select(notes)..where((t) => t.uuid.isIn(uuids))).get();
      final now = DateTime.now().toUtc();

      for (final note in targetNotes) {
        final newPinnedState = note.pinnedAt == null ? now : null;
        final newCounter = note.updateCounter + 1;
        final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
        final seq = await _nextNoteSeq();

        await (update(notes)..where((t) => t.uuid.equals(note.uuid))).write(
          NotesCompanion.custom(
            pinnedAt: Variable(newPinnedState),
            cloudSyncStatus: const Variable(0),
            localSyncStatus: const Variable(0),
            updatedAt: Variable(now),
            updateCounter: Variable(newCounter),
            hlc: Variable(newHlc),
            localSeq: Variable(seq),
          ),
        );
      }
    });
  }

  /// Archives multiple notes
  Future<void> archiveNotes(Iterable<String> uuids) async {
    await transaction(() async {
      final targetNotes = await (select(notes)..where((t) => t.uuid.isIn(uuids))).get();
      final now = DateTime.now().toUtc();

      for (final note in targetNotes) {
        final newCounter = note.updateCounter + 1;
        final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
        final seq = await _nextNoteSeq();

        await (update(notes)..where((t) => t.uuid.equals(note.uuid))).write(
          NotesCompanion.custom(
            archivedAt: Variable(now),
            cloudSyncStatus: const Variable(0),
            localSyncStatus: const Variable(0),
            updatedAt: Variable(now),
            updateCounter: Variable(newCounter),
            hlc: Variable(newHlc),
            localSeq: Variable(seq),
          ),
        );
      }
    });
  }

  /// UNARCHIVE: Helper to restore notes back to the main home screen
  Future<void> unarchiveNotes(Iterable<String> uuids) async {
    await transaction(() async {
      final targetNotes = await (select(notes)..where((t) => t.uuid.isIn(uuids))).get();
      final now = DateTime.now().toUtc();

      for (final note in targetNotes) {
        final newCounter = note.updateCounter + 1;
        final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
        final seq = await _nextNoteSeq();

        await (update(notes)..where((t) => t.uuid.equals(note.uuid))).write(
          NotesCompanion.custom(
            archivedAt: const Variable(null),
            cloudSyncStatus: const Variable(0),
            localSyncStatus: const Variable(0),
            updatedAt: Variable(now),
            updateCounter: Variable(newCounter),
            hlc: Variable(newHlc),
            localSeq: Variable(seq),
          ),
        );
      }
    });
  }

  /// VIEW ARCHIVE: Watch only notes that are archived and not in the trash or hard-deleted

  Stream<List<NoteWithFolder>> watchArchivedNotes() {
    final query = select(notes).join([
      leftOuterJoin(folders, folders.uuid.equalsExp(notes.folderId)),
    ]);

    query
      ..where(notes.archivedAt.isNotNull() & notes.deletedAt.isNull() & notes.isHardDeleted.equals(false))
      ..orderBy([OrderingTerm(expression: notes.updatedAt, mode: OrderingMode.desc)]);

    return query.watch().map((rows) => rows.map((row) => NoteWithFolder(
      note: row.readTable(notes),
      folder: row.readTableOrNull(folders),
    )).toList());
  }

  /// Fetches specific notes (Used for duplication)
  Future<List<Note>> getNotesByUuids(Iterable<String> uuids) {
    return (select(notes)..where((t) => t.uuid.isIn(uuids))).get();
  }

  /// Inserts multiple notes at once (Used for duplication)
  Future<void> insertMultipleNotes(List<NotesCompanion> newNotes) async {
    if (newNotes.isEmpty) return;
    await transaction(() async {
      final preparedNotes = <NotesCompanion>[];
      for (final companion in newNotes) {
        final now = companion.updatedAt.present ? companion.updatedAt.value : DateTime.now().toUtc();
        final counter = companion.updateCounter.present ? companion.updateCounter.value : 1;
        final hlcStr = companion.hlc.present && companion.hlc.value != null
            ? companion.hlc.value!
            : await _generateHlc(counter: counter, lastKnownTime: now);
        await attachedDatabase.observeHlc(hlcStr);
        final seq = await _nextNoteSeq();

        preparedNotes.add(
          companion.copyWith(
            updateCounter: Value(counter),
            hlc: Value(hlcStr),
            localSeq: Value(seq),
          ),
        );
      }

      await batch((batch) {
        batch.insertAll(notes, preparedNotes);
      });
    });
  }

  /// RESTORE BATCH: Restores multiple notes from the trash
  Future<void> restoreNotesBatch(Iterable<String> uuids) async {
    await transaction(() async {
      final targetNotes = await (select(notes)..where((t) => t.uuid.isIn(uuids))).get();
      final now = DateTime.now().toUtc();

      for (final note in targetNotes) {
        final newCounter = note.updateCounter + 1;
        final newHlc = await _generateHlc(counter: newCounter, lastKnownTime: now);
        final seq = await _nextNoteSeq();

        await (update(notes)..where((t) => t.uuid.equals(note.uuid))).write(
          NotesCompanion.custom(
            deletedAt: const Variable(null),
            cloudSyncStatus: const Variable(0),
            localSyncStatus: const Variable(0),
            updatedAt: Variable(now),
            updateCounter: Variable(newCounter),
            hlc: Variable(newHlc),
            localSeq: Variable(seq),
          ),
        );
      }
    });
  }

  /// HARD DELETE BATCH: Permanently deletes specific notes (Returns UUIDs for Firebase sync)
  Future<List<String>> hardDeleteNotesBatch(Iterable<String> uuids) async {
    await (delete(notes)..where((t) => t.uuid.isIn(uuids))).go();
    return uuids.toList();
  }

  Future<List<Note>> getAllNotes() async {
    return await select(notes).get();
  }
}
