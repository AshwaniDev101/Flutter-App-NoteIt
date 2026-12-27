import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../core/util/hlc.dart';
import '../../features/workspace/providers/active_workspace_provider.dart';
import 'keybindings/keybindings_dao.dart';
import 'keybindings/keybindings_table.dart';
import 'sync_meta/sync_meta_table.dart';
import 'synced_devices/synced_devices_dao.dart';
import 'synced_devices/synced_devices_table.dart';
import 'notes/notes_dao.dart';
import 'notes/notes_table.dart';
import 'folders/folders_dao.dart';
import 'folders/folders_table.dart';

part 'local_database.g.dart';

/// Riverpod provider exposing a single, shared instance of [LocalDatabase].
///
/// Automatically binds database lifecycle disposal to Riverpod's [Ref.onDispose],
/// guaranteeing underlying SQLite file locks are cleanly released during app teardown or testing.

final localDatabaseProvider = Provider((ref) {
  final dbFileName = ref.watch(activeWorkspaceProvider.select((p) => p.dbFileName));
  final db = LocalDatabase(dbFileName);
  ref.onDispose(() async {
    await db.close();
  });
  return db;
});

/// Physically deletes all local database and manifest files from the
/// application support directory.
Future<void> deleteDatabaseFiles() async {
  if (kIsWeb) return;
  try {
    final dir = await getApplicationSupportDirectory();
    final dbDir = Directory(dir.path);
    if (await dbDir.exists()) {
      final entities = dbDir.listSync();
      for (final entity in entities) {
        if (entity is File &&
            (entity.path.contains('note_it_db') ||
                entity.path.contains('workspace_') ||
                entity.path.contains('profile_') ||
                entity.path.endsWith('manifest.json'))) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    }
  } catch (_) {}
}

// 2. Add Folders and FoldersDao to the annotation
@DriftDatabase(
    tables: [Notes, Folders, SyncedDevices, AppKeybindings, SyncMeta],
    daos: [NotesDao, FoldersDao, SyncedDevicesDao, KeybindingsDao]
)
class LocalDatabase extends _$LocalDatabase {
  LocalDatabase([String dbName = 'note_it_db'])
      : super(
    driftDatabase(
      name: dbName,
      // Routes native persistent storage to the application's sandboxed support directory (`AppData` on Windows)
      // to comply with MSIX packaging and avoid OneDrive locking collisions.
      // Without this the 'my_notes_db' will be created in Windows Document folder
      native: const DriftNativeOptions(databaseDirectory: getApplicationSupportDirectory),
      web: DriftWebOptions(
        sqlite3Wasm: Uri.parse('sqlite3.wasm'),
        driftWorker: Uri.parse('drift_worker.js'),
      ),
    ),
  ) {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  }

  @visibleForTesting
  LocalDatabase.forTesting(super.executor) {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  }

  @override
  int get schemaVersion => 1;

  // =========================================================================
  // LOCAL SEQUENCE & SYNC META HELPERS
  // =========================================================================

  /// Atomically increments the monotonic counter for [metaKey] and returns the
  /// newly allocated sequence number. Must be called inside the caller's
  /// transaction so the sequence increment commits atomically with the row write.
  Future<int> nextSeq(String metaKey) async {
    final row = await (select(syncMeta)..where((t) => t.key.equals(metaKey))).getSingleOrNull();
    final nextValue = (row?.intValue ?? 0) + 1;
    await into(syncMeta).insertOnConflictUpdate(
      SyncMetaCompanion(
        key: Value(metaKey),
        intValue: Value(nextValue),
      ),
    );
    return nextValue;
  }

  /// Reads an integer cursor/counter value from [syncMeta] (defaults to 0).
  Future<int> getSeq(String metaKey) async {
    final row = await (select(syncMeta)..where((t) => t.key.equals(metaKey))).getSingleOrNull();
    return row?.intValue ?? 0;
  }

  /// Writes an integer cursor/counter value to [syncMeta].
  /// Only advances monotonically when [monotonic] is true (default).
  Future<void> setSeq(String metaKey, int value, {bool monotonic = true}) async {
    if (monotonic) {
      final current = await getSeq(metaKey);
      if (value <= current) return;
    }
    await into(syncMeta).insertOnConflictUpdate(
      SyncMetaCompanion(
        key: Value(metaKey),
        intValue: Value(value),
      ),
    );
  }

  /// Reads the highest HLC string observed locally or remotely.
  Future<String?> getMaxSeenHlc() async {
    final row = await (select(syncMeta)..where((t) => t.key.equals(SyncMetaKeys.maxSeenHlc))).getSingleOrNull();
    return row?.textValue;
  }

  /// Advances `max_seen_hlc` if [candidateHlc] is strictly newer than the stored value.
  Future<void> observeHlc(String? candidateHlc) async {
    if (candidateHlc == null || candidateHlc.isEmpty) return;
    final current = await getMaxSeenHlc();
    if (current == null || Hlc.compareStrings(candidateHlc, current) > 0) {
      await into(syncMeta).insertOnConflictUpdate(
        SyncMetaCompanion(
          key: const Value(SyncMetaKeys.maxSeenHlc),
          textValue: Value(candidateHlc),
        ),
      );
    }
  }
}