import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/util/logger.dart';
import '../models/workspace_model.dart';
import 'workspace_secure_storage.dart';

/// Centralized repository for creating, reading, updating, and deleting
/// user workspaces stored in `workspace_manifest.json`.
class WorkspaceRepository {
  static const String _manifestFileName = 'workspace_manifest.json';
  static final WorkspaceRepository instance = WorkspaceRepository._internal();

  WorkspaceRepository._internal();

  File? _manifestFile;
  final List<Workspace> _workspaces = [];

  /// Default initial workspace generated on first app launch (points to existing 'note_it_db').
  static final Workspace defaultWorkspace = Workspace(
    id: 'profile_default',
    name: 'NoteIt',
    dbFileName: 'note_it_db',
    createdAt: DateTime.now().toUtc(),
    lastUsedAt: DateTime.now().toUtc(),
  );

  /// Synchronously initializes the workspace manifest file at app startup.
  static Future<void> init() async {
    try {
      if (kIsWeb) {
        await instance._loadManifestWeb();
      } else {
        final dir = await getApplicationSupportDirectory();
        instance._manifestFile = File('${dir.path}/$_manifestFileName');
        await instance._loadManifest();
      }
    } catch (e, st) {
      AppLogger.e('WorkspaceRepository: Failed to initialize workspace manifest', error: e, stack: st);
    }
  }

  Future<void> _loadManifestWeb() async {
    _workspaces.clear();
    try {
      final prefs = await SharedPreferences.getInstance();
      final content = prefs.getString('workspace_manifest_json');
      if (content != null && content.isNotEmpty) {
        final List<dynamic> jsonList = jsonDecode(content);
        for (final item in jsonList) {
          if (item is Map<String, dynamic>) {
            _workspaces.add(Workspace.fromJson(item));
          }
        }
        AppLogger.d('WorkspaceRepository: Loaded ${_workspaces.length} workspaces from web prefs.');
      } else {
        AppLogger.d('WorkspaceRepository: Web manifest not found. Generating default workspace...');
        await _createDefaultManifest();
      }
    } catch (e, st) {
      AppLogger.e('WorkspaceRepository: Corrupt web manifest. Regenerating default workspace.', error: e, stack: st);
      await _createDefaultManifest();
    }

    if (_workspaces.isEmpty) {
      _workspaces.add(defaultWorkspace);
      await _saveManifest();
    }
  }

  /// Loads workspaces from disk or generates default workspace on first launch.
  Future<void> _loadManifest() async {
    _workspaces.clear();
    final file = _manifestFile;

    if (file != null && await file.exists()) {
      try {
        final content = await file.readAsString();
        final List<dynamic> jsonList = jsonDecode(content);
        for (final item in jsonList) {
          if (item is Map<String, dynamic>) {
            _workspaces.add(Workspace.fromJson(item));
          }
        }
        AppLogger.d('WorkspaceRepository: Loaded ${_workspaces.length} workspaces from manifest.');
      } catch (e, st) {
        AppLogger.e('WorkspaceRepository: Corrupt manifest file. Regenerating default workspace.', error: e, stack: st);
        await _createDefaultManifest();
      }
    } else {
      AppLogger.d('WorkspaceRepository: Manifest file not found. Generating default workspace...');
      await _createDefaultManifest();
    }

    // Ensure default workspace exists if list is somehow empty
    if (_workspaces.isEmpty) {
      _workspaces.add(defaultWorkspace);
      await _saveManifest();
    }
  }

  Future<void> _createDefaultManifest() async {
    _workspaces.clear();
    _workspaces.add(defaultWorkspace);
    await _saveManifest();
  }

  Future<void> _saveManifest() async {
    if (kIsWeb) {
      try {
        final jsonList = _workspaces.map((p) => p.toJson()).toList();
        final jsonString = const JsonEncoder.withIndent('  ').convert(jsonList);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('workspace_manifest_json', jsonString);
        AppLogger.d('WorkspaceRepository: Saved ${_workspaces.length} workspaces to web prefs.');
      } catch (e, st) {
        AppLogger.e('WorkspaceRepository: Failed to save web manifest', error: e, stack: st);
      }
      return;
    }

    final file = _manifestFile;
    if (file == null) return;

    try {
      final jsonList = _workspaces.map((p) => p.toJson()).toList();
      final jsonString = const JsonEncoder.withIndent('  ').convert(jsonList);
      await file.writeAsString(jsonString);
      AppLogger.d('WorkspaceRepository: Saved ${_workspaces.length} workspaces to manifest.');
    } catch (e, st) {
      AppLogger.e('WorkspaceRepository: Failed to save manifest', error: e, stack: st);
    }
  }

  // =========================================================================
  // CRUD OPERATIONS
  // =========================================================================

  /// Returns an unmodifiable list of all active (non-deleted) workspaces sorted by [lastUsedAt] descending.
  List<Workspace> getWorkspaces() {
    final list = _workspaces.where((p) => p.deletedAt == null).toList();
    list.sort((a, b) => b.lastUsedAt.compareTo(a.lastUsedAt));
    return List.unmodifiable(list);
  }

  /// Returns an unmodifiable list of ALL workspaces including soft-deleted tombstones (used for cloud sync).
  List<Workspace> getAllWorkspaces() {
    return List.unmodifiable(_workspaces);
  }

  /// Retrieves a specific workspace by its [id].
  Workspace? getWorkspaceById(String id) {
    try {
      return _workspaces.firstWhere((p) => p.id == id);
    } catch (_) {
      return null;
    }
  }

  /// Creates and persists a brand new user workspace with a unique database file.
  Future<Workspace> createWorkspace({
    required String name,
  }) async {
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final id = 'workspace_$timestamp';
    final dbFileName = 'workspace_$timestamp';

    final newWorkspace = Workspace(
      id: id,
      name: name,
      dbFileName: dbFileName,
      createdAt: DateTime.now().toUtc(),
      lastUsedAt: DateTime.now().toUtc(),
      isCloudSynced: false,
    );

    _workspaces.add(newWorkspace);
    await _saveManifest();

    AppLogger.d('WorkspaceRepository: Created new workspace ${newWorkspace.name} (DB: $dbFileName)');
    return newWorkspace;
  }

  /// Updates or inserts a workspace in the manifest and persists changes to disk.
  Future<bool> upsertWorkspace(Workspace workspace) async {
    final index = _workspaces.indexWhere((p) => p.id == workspace.id);
    if (index != -1) {
      _workspaces[index] = workspace;
    } else {
      _workspaces.add(workspace);
    }
    await _saveManifest();
    AppLogger.d('WorkspaceRepository: Upserted workspace ${workspace.name} (${workspace.id})');
    return true;
  }

  /// Updates an existing workspace's metadata and persists changes to disk.
  Future<bool> updateWorkspace(Workspace updatedWorkspace) async {
    final updated = updatedWorkspace.copyWith(isCloudSynced: false);
    return await upsertWorkspace(updated);
  }

  /// Marks workspace IDs as synced to Firebase Cloud.
  Future<void> markAsCloudSynced(List<String> ids) async {
    bool changed = false;
    for (int i = 0; i < _workspaces.length; i++) {
      if (ids.contains(_workspaces[i].id) && !_workspaces[i].isCloudSynced) {
        _workspaces[i] = _workspaces[i].copyWith(isCloudSynced: true);
        changed = true;
      }
    }
    if (changed) {
      await _saveManifest();
    }
  }

  /// Updates the [lastUsedAt] timestamp for [workspaceId].
  Future<void> touchWorkspaceLastUsed(String workspaceId) async {
    final workspace = getWorkspaceById(workspaceId);
    if (workspace != null) {
      // Preserve existing isCloudSynced state when touching lastUsedAt
      final updated = workspace.copyWith(lastUsedAt: DateTime.now().toUtc());
      final index = _workspaces.indexWhere((p) => p.id == updated.id);
      if (index != -1) {
        _workspaces[index] = updated;
        await _saveManifest();
      }
    }
  }

  /// Soft deletes a workspace (sets deletedAt) and persists changes to disk so tombstones sync across devices.
  Future<bool> deleteWorkspace(String workspaceId) async {
    final workspace = getWorkspaceById(workspaceId);
    if (workspace == null) {
      AppLogger.w('WorkspaceRepository: Cannot delete non-existent workspace $workspaceId');
      return false;
    }

    final now = DateTime.now().toUtc();
    final updated = workspace.copyWith(
      deletedAt: now,
      updateCounter: workspace.updateCounter + 1,
      isCloudSynced: false,
    );

    await upsertWorkspace(updated);
    await WorkspaceSecureStorage.instance.deleteWorkspaceToken(workspaceId);

    // Physically delete SQLite file and auxiliary WAL/SHM files asynchronously
    if (!kIsWeb) {
      try {
        final dir = await getApplicationSupportDirectory();
        if (await dir.exists()) {
          final entities = dir.listSync();
          final baseName = workspace.dbFileName;
          for (final entity in entities) {
            if (entity is File) {
              final fileName = entity.path.split(RegExp(r'[/\\]')).last;
              if (fileName == baseName ||
                  fileName == '$baseName.sqlite' ||
                  fileName.startsWith('$baseName.') ||
                  fileName.startsWith('$baseName-')) {
                try {
                  await entity.delete();
                  AppLogger.d('WorkspaceRepository: Deleted database file ${entity.path}');
                } catch (_) {}
              }
            }
          }
        }
      } catch (e) {
        AppLogger.w('WorkspaceRepository: Failed to delete database files for workspace $workspaceId: $e');
      }
    }

    return true;
  }
}
