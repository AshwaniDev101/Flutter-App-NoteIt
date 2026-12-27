import 'dart:convert';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import 'package:noteit/core/sync/sync_orchestrator.dart';
import 'package:noteit/core/util/logger.dart';
import 'package:noteit/database/drift/folders/folders_dao.dart';
import 'package:noteit/database/drift/local_database.dart';
import 'package:noteit/database/drift/notes/notes_dao.dart';
import 'backup_utils.dart';
import 'export_page.dart';

final backupServiceProvider = Provider<BackupService>((ref) {
  return BackupService(ref);
});

class BackupService {
  final Ref ref;
  static const _uuidGen = Uuid();

  BackupService(this.ref);

  FoldersDao get foldersDao => ref.read(foldersDaoProvider);
  NotesDao get notesDao => ref.read(notesDaoProvider);

  /// Generates backup file content string and file extension based on scope and format.
  Future<({String content, String extension, int notesCount, int foldersCount})> generateBackup({
    required ExportFormat format,
    required ExportScope scope,
    required bool includeLockedNotes,
  }) async {
    final allNotes = await notesDao.getAllNotes();
    final allFolders = await foldersDao.getAllFolders();

    final activeFolders = scope == ExportScope.notesOnly
        ? <Folder>[]
        : allFolders.where((f) => f.deletedAt == null).toList();

    final notesToExport = scope == ExportScope.foldersOnly
        ? <Note>[]
        : allNotes.where((note) {
            if (note.deletedAt != null) return false;
            if (note.lockedAt != null && !includeLockedNotes) return false;
            return true;
          }).toList();

    if (notesToExport.isEmpty && activeFolders.isEmpty) {
      return (content: '', extension: '', notesCount: 0, foldersCount: 0);
    }

    final folderNameMap = <String, String>{
      for (var f in allFolders) f.uuid: f.name,
    };

    String fileContent = '';
    String extension = '';

    if (format == ExportFormat.json) {
      final Map<String, dynamic> exportPayload = {
        'version': 1,
        'appName': 'NoteIt',
        'exportedAt': DateTime.now().toUtc().toIso8601String(),
        'folders': activeFolders.map((f) => f.toSyncJson()).toList(),
        'notes': notesToExport.map((n) => n.toSyncJson()).toList(),
      };

      fileContent = const JsonEncoder.withIndent('  ').convert(exportPayload);
      extension = 'json';
    } else if (format == ExportFormat.csv) {
      if (scope == ExportScope.foldersOnly) {
        final List<String> folderHeaders = [
          'uuid',
          'name',
          'colorIndex',
          'pinnedAt',
          'createdAt',
          'updatedAt',
        ];

        final List<Map<String, dynamic>> folderRows =
            activeFolders.map((f) => f.toSyncJson()).toList();
        fileContent = BackupUtils.encodeCsv(folderHeaders, folderRows);
      } else {
        final List<String> csvHeaders = [
          'uuid',
          'title',
          'content',
          'folderName',
          'folderId',
          'color',
          'tags',
          'contentVersion',
          'pinnedAt',
          'archivedAt',
          'lockedAt',
          'createdAt',
          'updatedAt',
        ];

        final List<Map<String, dynamic>> noteRows = notesToExport.map((note) {
          final map = note.toSyncJson();
          map['folderName'] = folderNameMap[note.folderId] ?? '';
          return map;
        }).toList();

        fileContent = BackupUtils.encodeCsv(csvHeaders, noteRows);
      }
      extension = 'csv';
    }

    final resultPayload = (
      content: fileContent,
      extension: extension,
      notesCount: notesToExport.length,
      foldersCount: activeFolders.length,
    );

    AppLogger.d(
      "BackupService: Generated $extension backup (scope: ${scope.name}) containing ${notesToExport.length} notes and ${activeFolders.length} folders.",
    );
    return resultPayload;
  }

  /// Executes database insertion/upsert for loosely structured imported maps and triggers sync.
  Future<({int importedNotes, int importedFolders})> executeImport({
    required List<Map<String, dynamic>> rawFolderMaps,
    required List<Map<String, dynamic>> rawNoteMaps,
    required bool useFreshTimestamp,
    required bool importAsDuplicates,
  }) async {
    final result = await importIntoDaos(
      foldersDao: foldersDao,
      notesDao: notesDao,
      rawFolderMaps: rawFolderMaps,
      rawNoteMaps: rawNoteMaps,
      useFreshTimestamp: useFreshTimestamp,
      importAsDuplicates: importAsDuplicates,
    );

    AppLogger.d(
      "BackupService: Successfully imported ${result.importedNotes} notes and ${result.importedFolders} folders (duplicates: $importAsDuplicates). Triggering sync...",
    );

    ref.read(syncOrchestratorProvider).triggerSync();

    return result;
  }

  /// Normalizes and inserts imported folders and notes into [foldersDao] and [notesDao].
  ///
  /// Handles missing UUIDs, alias/case-insensitive keys, folder auto-creation or
  /// name matching against existing folders, duplicate remapping, and fresh 1ms-spaced
  /// timestamps preserving relative creation order.
  static Future<({int importedNotes, int importedFolders})> importIntoDaos({
    required FoldersDao foldersDao,
    required NotesDao notesDao,
    required List<Map<String, dynamic>> rawFolderMaps,
    required List<Map<String, dynamic>> rawNoteMaps,
    required bool useFreshTimestamp,
    required bool importAsDuplicates,
  }) async {
    final baseNow = DateTime.now().toUtc();

    final folderMaps = rawFolderMaps.map((m) => Map<String, dynamic>.from(m)).toList();
    final noteMaps = rawNoteMaps
        .where((m) => !BackupUtils.isBlankNoteMap(m))
        .map((m) => Map<String, dynamic>.from(m))
        .toList();

    if (useFreshTimestamp) {
      folderMaps.sort((a, b) => _compareNullableDates(
            BackupUtils.extractCreatedAt(a),
            BackupUtils.extractCreatedAt(b),
          ));
      noteMaps.sort((a, b) => _compareNullableDates(
            BackupUtils.extractCreatedAt(a),
            BackupUtils.extractCreatedAt(b),
          ));
    }

    final totalFreshItems = folderMaps.length + noteMaps.length;
    final freshStart = totalFreshItems > 0
        ? baseNow.subtract(Duration(seconds: totalFreshItems - 1))
        : baseNow;

    final existingFolders = await foldersDao.getAllFolders();
    final existingFolderUuids = existingFolders.map((f) => f.uuid).toSet();
    final existingFolderNameToUuid = <String, String>{};
    for (final folder in existingFolders) {
      if (folder.deletedAt == null && !folder.isHardDeleted) {
        existingFolderNameToUuid.putIfAbsent(folder.name.toLowerCase(), () => folder.uuid);
      }
    }

    final remappedFolderIds = <String, String>{};
    final importedFolderUuids = <String>{};
    final importedFolderNameToUuid = <String, String>{};
    final foldersToInsert = <Folder>[];

    // 1. Prepare explicit folders from the backup file.
    for (var i = 0; i < folderMaps.length; i++) {
      final raw = folderMaps[i];
      final sanitized = BackupUtils.sanitizeFolder(
        raw,
        overrideTimestamp: useFreshTimestamp ? freshStart.add(Duration(seconds: i)) : null,
      );
      final targetUuid = importAsDuplicates ? _uuidGen.v4() : sanitized.uuid;

      if (importAsDuplicates) {
        remappedFolderIds[sanitized.uuid] = targetUuid;
      }

      final finalFolder = targetUuid == sanitized.uuid
          ? sanitized
          : sanitized.copyWith(uuid: targetUuid);

      foldersToInsert.add(finalFolder);
      importedFolderUuids.add(finalFolder.uuid);
      importedFolderNameToUuid.putIfAbsent(finalFolder.name.toLowerCase(), () => finalFolder.uuid);
    }

    // 2. Prepare notes and auto-create/resolve any referenced folders.
    final notesToInsert = <Note>[];
    final noteFreshStart = freshStart.add(Duration(seconds: folderMaps.length));

    for (var i = 0; i < noteMaps.length; i++) {
      final raw = noteMaps[i];
      final folderRef = BackupUtils.extractNoteFolderRef(raw);
      String? resolvedFolderId = folderRef.folderId;

      if (resolvedFolderId != null) {
        if (remappedFolderIds.containsKey(resolvedFolderId)) {
          resolvedFolderId = remappedFolderIds[resolvedFolderId];
        } else if (importAsDuplicates) {
          // Create a new copy of an external folderId referenced only by notes.
          final newFolderUuid = _uuidGen.v4();
          remappedFolderIds[resolvedFolderId] = newFolderUuid;
          final folderName = folderRef.folderName ?? 'Imported Folder';
          foldersToInsert.add(BackupUtils.sanitizeFolder(
            {'uuid': newFolderUuid, 'name': folderName},
            overrideUuid: newFolderUuid,
            overrideTimestamp: useFreshTimestamp
                ? freshStart.add(Duration(seconds: foldersToInsert.length))
                : BackupUtils.extractCreatedAt(raw),
          ));
          importedFolderUuids.add(newFolderUuid);
          importedFolderNameToUuid.putIfAbsent(folderName.toLowerCase(), () => newFolderUuid);
          resolvedFolderId = newFolderUuid;
        } else if (!existingFolderUuids.contains(resolvedFolderId) &&
            !importedFolderUuids.contains(resolvedFolderId)) {
          final folderName = folderRef.folderName ?? 'Imported Folder';
          foldersToInsert.add(BackupUtils.sanitizeFolder(
            {'uuid': resolvedFolderId, 'name': folderName},
            overrideUuid: resolvedFolderId,
            overrideTimestamp: useFreshTimestamp
                ? freshStart.add(Duration(seconds: foldersToInsert.length))
                : BackupUtils.extractCreatedAt(raw),
          ));
          importedFolderUuids.add(resolvedFolderId);
          importedFolderNameToUuid.putIfAbsent(folderName.toLowerCase(), () => resolvedFolderId!);
        }
      } else if (folderRef.folderName != null) {
        final key = folderRef.folderName!.toLowerCase();
        if (importedFolderNameToUuid.containsKey(key)) {
          resolvedFolderId = importedFolderNameToUuid[key];
        } else if (!importAsDuplicates && existingFolderNameToUuid.containsKey(key)) {
          resolvedFolderId = existingFolderNameToUuid[key];
        } else {
          final generatedUuid = _uuidGen.v4();
          foldersToInsert.add(BackupUtils.sanitizeFolder(
            {'uuid': generatedUuid, 'name': folderRef.folderName!},
            overrideUuid: generatedUuid,
            overrideTimestamp: useFreshTimestamp
                ? freshStart.add(Duration(seconds: foldersToInsert.length))
                : BackupUtils.extractCreatedAt(raw),
          ));
          importedFolderUuids.add(generatedUuid);
          importedFolderNameToUuid[key] = generatedUuid;
          resolvedFolderId = generatedUuid;
        }
      }

      notesToInsert.add(BackupUtils.sanitizeNote(
        raw,
        overrideUuid: importAsDuplicates ? _uuidGen.v4() : null,
        overrideFolderId: resolvedFolderId,
        overrideTimestamp: useFreshTimestamp ? noteFreshStart.add(Duration(seconds: i)) : null,
      ));
    }

    if (foldersToInsert.isNotEmpty) {
      await foldersDao.importFolders(foldersToInsert);
    }

    if (notesToInsert.isNotEmpty) {
      await notesDao.importNotes(notesToInsert);
    }

    return (
      importedNotes: notesToInsert.length,
      importedFolders: foldersToInsert.length,
    );
  }

  static int _compareNullableDates(DateTime? a, DateTime? b) {
    if (a == null && b == null) return 0;
    if (a == null) return -1;
    if (b == null) return 1;
    return a.compareTo(b);
  }
}
