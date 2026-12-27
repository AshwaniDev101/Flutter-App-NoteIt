import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:noteit/core/network/network_reachability_service.dart';
import 'package:noteit/core/sync/sync_orchestrator.dart';
import 'package:noteit/core/util/logger.dart';
import 'package:noteit/database/firebase/auth/firebase_provider.dart';
import 'package:noteit/database/firebase/firebase_database.dart';
import 'package:noteit/database/shared_preference/shared_preference_manager.dart';
import 'package:noteit/features/lock/lock_manger/lock_manager.dart';
import 'package:noteit/features/workspace/models/workspace_model.dart';
import 'package:noteit/features/workspace/providers/active_workspace_provider.dart';

import 'processors/cloud_entity_processor.dart';
import 'processors/cloud_folder_processor.dart';
import 'processors/cloud_note_processor.dart';
import 'processors/cloud_workspace_processor.dart';

final cloudSyncServiceProvider = Provider<CloudSyncService>((ref) {
  return CloudSyncService(ref);
});

class _SyncPipelineOutcome {
  final bool hasAnyFailure;
  final bool hasConnectivityFailure;

  const _SyncPipelineOutcome({
    required this.hasAnyFailure,
    required this.hasConnectivityFailure,
  });
}

class CloudSyncService {
  final Ref ref;
  bool _isRunning = false;
  bool _isExecutingFullSync = false;
  StreamSubscription<List<DocumentSnapshot<Map<String, dynamic>>>>? _manifestSubscription;
  StreamSubscription<List<DocumentSnapshot<Map<String, dynamic>>>>? _folderSubscription;
  StreamSubscription<List<DocumentSnapshot<Map<String, dynamic>>>>? _noteSubscription;

  bool get isRunning => _isRunning;

  List<CloudEntityProcessor> get _processors => [
        ref.read(cloudWorkspaceProcessorProvider),
        ref.read(cloudFolderProcessorProvider),
        ref.read(cloudNoteProcessorProvider),
      ];

  CloudSyncService(this.ref);

  /// Computes the next safe server-timestamp watermark for a workspace from its Stage 2 pulls.
  /// Returns `null` if any pull failed, had document merge errors, or contained no newer
  /// server-confirmed `cloudUpdatedAt` timestamp.
  @visibleForTesting
  static int? computeNextWatermark({
    required int currentWatermarkMs,
    required List<CloudPullResult> stage2PullResults,
  }) {
    if (stage2PullResults.isEmpty) return null;

    int? maxServerMs;
    for (final result in stage2PullResults) {
      if (!result.isClean) return null;
      final ts = result.maxServerTimestampMs;
      if (ts != null && (maxServerMs == null || ts > maxServerMs)) {
        maxServerMs = ts;
      }
    }

    if (maxServerMs == null || maxServerMs <= currentWatermarkMs) return null;
    return maxServerMs;
  }

  static bool _isConnectivityError(Object? error) {
    if (error is TimeoutException) return true;
    if (error is FirebaseException) {
      return error.code == 'unavailable' || error.code == 'deadline-exceeded';
    }
    return false;
  }

  void start() {
    final user = ref.read(authStateProvider).value;
    if (user == null) {
      AppLogger.w("CloudSyncService: Cannot start engine. User is not authenticated.");
      return;
    }

    final activeWorkspace = ref.read(activeWorkspaceProvider);

    if (_isRunning) {
      _cancelSubscriptions();
    }

    _isRunning = true;
    // Seed realtime listeners from the last server-confirmed watermark instead of
    // DateTime.now() so a device whose clock is ahead of Firestore never silently
    // misses live updates.
    final lastServerWatermark = ref.read(sharedPreferenceProvider).getLastCloudSyncTimeForWorkspace(activeWorkspace.id);
    AppLogger.d("CloudSyncService: Starting Firebase sync engine for user ${user.uid} (Active Workspace: ${activeWorkspace.name}, ID: ${activeWorkspace.id}, watermark: $lastServerWatermark)...");

    _subscribeToRemoteChanges(lastServerWatermark);
    executeFullSync();
  }

  void stop() {
    _cancelSubscriptions();
    if (!_isRunning) return;
    _isRunning = false;
    AppLogger.d("CloudSyncService: Stopping Firebase sync engine...");
  }

  void restart() {
    stop();
    start();
  }

  void _cancelSubscriptions() {
    _manifestSubscription?.cancel();
    _manifestSubscription = null;
    _folderSubscription?.cancel();
    _folderSubscription = null;
    _noteSubscription?.cancel();
    _noteSubscription = null;
  }

  void _subscribeToRemoteChanges(int sessionStartTime) {
    _cancelSubscriptions();

    final firebaseDb = ref.read(noteFirebaseDatabaseProvider);
    if (firebaseDb == null) return;

    final workspaceProcessor = ref.read(cloudWorkspaceProcessorProvider);
    final folderProcessor = ref.read(cloudFolderProcessorProvider);
    final noteProcessor = ref.read(cloudNoteProcessorProvider);

    final activeWorkspace = ref.read(activeWorkspaceProvider);

    _manifestSubscription = firebaseDb.watchForManifestChanges(sessionStartTime).listen(
      (docSnapshots) async {
        if (docSnapshots.isEmpty) return;
        ref.read(isSyncingProvider.notifier).setSyncing(true);
        try {
          for (final doc in docSnapshots) {
            final data = doc.data();
            if (data != null) {
              await workspaceProcessor.processIncomingCloudItem(data);
            }
          }
        } finally {
          ref.read(isSyncingProvider.notifier).setSyncing(false);
        }
      },
      onError: (e, st) {
        AppLogger.e("CloudSyncService: Error in workspace manifest realtime stream", error: e, stack: st);
        ref.read(networkReachabilityProvider.notifier).setConnected(false);
      },
    );

    _folderSubscription = firebaseDb.watchForRemoteChanges('folders', sessionStartTime, targetWorkspaceId: activeWorkspace.id).listen(
      (docSnapshots) async {
        if (docSnapshots.isEmpty) return;
        ref.read(isSyncingProvider.notifier).setSyncing(true);
        try {
          for (final doc in docSnapshots) {
            final data = doc.data();
            if (data != null) {
              await folderProcessor.processIncomingCloudItem(data, targetWorkspaceId: activeWorkspace.id);
            }
          }
        } finally {
          ref.read(isSyncingProvider.notifier).setSyncing(false);
        }
      },
      onError: (e, st) {
        AppLogger.e("CloudSyncService: Error in folder realtime stream", error: e, stack: st);
        ref.read(networkReachabilityProvider.notifier).setConnected(false);
      },
    );

    _noteSubscription = firebaseDb.watchForRemoteChanges('notes', sessionStartTime, targetWorkspaceId: activeWorkspace.id).listen(
      (docSnapshots) async {
        if (docSnapshots.isEmpty) return;
        ref.read(isSyncingProvider.notifier).setSyncing(true);
        try {
          for (final doc in docSnapshots) {
            final data = doc.data();
            if (data != null) {
              await noteProcessor.processIncomingCloudItem(data, targetWorkspaceId: activeWorkspace.id);
            }
          }
        } finally {
          ref.read(isSyncingProvider.notifier).setSyncing(false);
        }
      },
      onError: (e, st) {
        AppLogger.e("CloudSyncService: Error in note realtime stream", error: e, stack: st);
        ref.read(networkReachabilityProvider.notifier).setConnected(false);
      },
    );
  }

  /// Master sync coordinator executing entity processors in strict dependency order:
  /// Stage 1: Workspace Manifest Sync (Level 0)
  /// Stage 2: Active Workspace Content Sync (Level 1 Folders -> Level 2 Notes)
  Future<void> executeFullSync({bool isUserInitiated = false}) async {
    if (!_isRunning || _isExecutingFullSync || ref.read(activeWorkspaceProvider.notifier).isSwitching) return;

    final firebaseDb = ref.read(noteFirebaseDatabaseProvider);
    if (firebaseDb == null) {
      AppLogger.w("CloudSyncService: Cannot sync. NoteFirestoreDatabase is null.");
      return;
    }

    _isExecutingFullSync = true;
    final activeWorkspace = ref.read(activeWorkspaceProvider);
    AppLogger.d("CloudSyncService: Executing prioritized sync for active workspace ${activeWorkspace.name} (${activeWorkspace.id}) [isUserInitiated: $isUserInitiated]...");

    if (isUserInitiated) {
      ref.read(isSyncingProvider.notifier).setSyncing(true);
    }

    try {
      final outcome = await _performSyncPipeline(firebaseDb, activeWorkspace, isUserInitiated).timeout(
        const Duration(seconds: 30),
        onTimeout: () {
          throw TimeoutException("Cloud sync pipeline timed out after 30 seconds due to network unreachability.");
        },
      );
      if (outcome.hasConnectivityFailure) {
        ref.read(networkReachabilityProvider.notifier).setConnected(false);
      } else if (!outcome.hasAnyFailure) {
        ref.read(networkReachabilityProvider.notifier).setConnected(true);
      }
    } on TimeoutException catch (_) {
      AppLogger.w("CloudSyncService: Sync pipeline timed out! Marking No Internet state.");
      ref.read(networkReachabilityProvider.notifier).setConnected(false);
    } catch (e, st) {
      AppLogger.e("CloudSyncService: Error executing full sync", error: e, stack: st);
      if (_isConnectivityError(e)) {
        ref.read(networkReachabilityProvider.notifier).setConnected(false);
      }
    } finally {
      _isExecutingFullSync = false;
      ref.read(isSyncingProvider.notifier).setSyncing(false);
    }
  }

  Future<_SyncPipelineOutcome> _performSyncPipeline(
    NoteFirestoreDatabase firebaseDb,
    Workspace activeWorkspace,
    bool isUserInitiated,
  ) async {
    final prefs = ref.read(sharedPreferenceProvider);
    final lastSyncTime = prefs.getLastCloudSyncTimeForWorkspace(activeWorkspace.id);
    int totalItemsTransferred = 0;
    bool hasAnyFailure = false;
    bool hasConnectivityFailure = false;

    // STAGE 1: WORKSPACE MANIFEST SYNC (Level 0)
    final workspaceProcessor = ref.read(cloudWorkspaceProcessorProvider);
    try {
      final pushedWorkspaces = await workspaceProcessor.pushPendingChanges(firebaseDb);
      totalItemsTransferred += pushedWorkspaces;
    } catch (e) {
      hasAnyFailure = true;
      if (_isConnectivityError(e)) hasConnectivityFailure = true;
    }

    final wsPullResult = await workspaceProcessor.pullRemoteChanges(firebaseDb, lastSyncTime);
    totalItemsTransferred += wsPullResult.mergedCount;
    if (!wsPullResult.isClean) {
      hasAnyFailure = true;
      if (_isConnectivityError(wsPullResult.error)) hasConnectivityFailure = true;
    }

    // Validate remote password marker trapdoor
    final masterKeyBytes = ref.read(lockManagerProvider).masterKeyBytes;
    if (masterKeyBytes != null) {
      final noteProcessor = ref.read(cloudNoteProcessorProvider);
      final isValidRemoteKey = await noteProcessor.validateRemotePasswordMarker(firebaseDb, masterKeyBytes);
      if (!isValidRemoteKey) {
        AppLogger.w("CloudSyncService: Remote password marker mismatch! Clearing local session keys.");
        ref.read(lockManagerProvider.notifier).clearAllSessions();
      }
    }

    if (totalItemsTransferred > 0 && !isUserInitiated) {
      ref.read(isSyncingProvider.notifier).setSyncing(true);
    }

    // STAGE 2: ACTIVE WORKSPACE CONTENT SYNC (Level 1 Folders -> Level 2 Notes)
    final activeWorkspaceProcessors = _processors.where((p) => p.dependencyLevel > 0).toList()
      ..sort((a, b) => a.dependencyLevel.compareTo(b.dependencyLevel));

    final stage2PullResults = <CloudPullResult>[];

    for (final processor in activeWorkspaceProcessors) {
      int pushed = 0;
      try {
        pushed = await processor.pushPendingChanges(firebaseDb, targetWorkspaceId: activeWorkspace.id);
      } catch (e) {
        hasAnyFailure = true;
        if (_isConnectivityError(e)) hasConnectivityFailure = true;
      }

      final pullResult = await processor.pullRemoteChanges(
        firebaseDb,
        lastSyncTime,
        targetWorkspaceId: activeWorkspace.id,
      );
      stage2PullResults.add(pullResult);
      if (!pullResult.isClean) {
        hasAnyFailure = true;
        if (_isConnectivityError(pullResult.error)) hasConnectivityFailure = true;
      }

      final stageTransferred = pushed + pullResult.mergedCount;
      if (stageTransferred > 0 && totalItemsTransferred == 0 && !isUserInitiated) {
        ref.read(isSyncingProvider.notifier).setSyncing(true);
      }
      totalItemsTransferred += stageTransferred;
    }

    // UPDATE PER-WORKSPACE WATERMARK ONLY ON CLEAN STAGE 2 PULLS USING SERVER TIMESTAMP
    final nextWatermarkMs = computeNextWatermark(
      currentWatermarkMs: lastSyncTime,
      stage2PullResults: stage2PullResults,
    );
    final isSameWorkspace = ref.read(activeWorkspaceProvider).id == activeWorkspace.id;
    if (isSameWorkspace && nextWatermarkMs != null) {
      await prefs.setLastCloudSyncTimeForWorkspace(activeWorkspace.id, nextWatermarkMs);
      AppLogger.d("CloudSyncService: Advanced sync watermark for workspace ${activeWorkspace.id} to server timestamp $nextWatermarkMs.");
    } else if (hasAnyFailure) {
      AppLogger.w("CloudSyncService: Keeping watermark at $lastSyncTime for workspace ${activeWorkspace.id} due to sync failures.");
    }

    AppLogger.d("CloudSyncService: Prioritized sync completed for active workspace ${activeWorkspace.name} (Total items transferred: $totalItemsTransferred, hasAnyFailure: $hasAnyFailure).");
    return _SyncPipelineOutcome(
      hasAnyFailure: hasAnyFailure,
      hasConnectivityFailure: hasConnectivityFailure,
    );
  }
}
