import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:noteit/core/helpers/platform_helper.dart';
import 'package:noteit/core/sync/sync_engine.dart';
import 'package:noteit/core/sync/tombstone_gc_service.dart';
import 'package:noteit/core/util/device_info.dart';
import 'package:noteit/core/util/logger.dart';
import 'package:noteit/database/drift/synced_devices/synced_devices_dao.dart';
import 'package:noteit/features/local_sync/data/network/local_sync_service.dart';
import 'package:noteit/features/local_sync/data/network/mdns_broadcast.dart';
import 'package:noteit/features/local_sync/data/network/mdns_searcher.dart';
import 'package:noteit/features/local_sync/data/providers/local_sync_session_manager.dart';
import 'package:noteit/features/local_sync/data/providers/sync_client_provider.dart';
import 'package:noteit/features/local_sync/data/providers/sync_server_provider.dart';
import 'package:noteit/features/local_sync/data/providers/sync_session_provider.dart';
import 'package:noteit/features/reminder/reminder_manager.dart';

final appLifecycleManagerProvider = NotifierProvider<AppLifecycleManager, void>(() {
  return AppLifecycleManager();
});

class AppLifecycleManager extends Notifier<void> {
  late final AppLifecycleListener _lifecycleListener;
  bool _isEvaluating = false;

  @override
  void build() {
    // Start listening as soon as the service is created
    _lifecycleListener = AppLifecycleListener(onPause: () => onAppPaused(), onResume: () => onAppResumed());

    ref.onDispose(() {
      _lifecycleListener.dispose();
    });

    Future.microtask(() => _evaluateSyncState());
  }

  void _evaluateSyncState() async {
    if (_isEvaluating) {
      AppLogger.d('AppLifecycleManager: Sync state evaluation already in progress. Skipping duplicate.');
      return;
    }
    _isEvaluating = true;

    try {
      AppLogger.d('AppLifecycleManager: Evaluating Sync State & Rearming Reminders...');

      ReminderManager().rearmPendingReminders();
      await ref.read(tombstoneGcServiceProvider).prune();

      final mode = ref.read(syncModeProvider);

      if (!mode.isLocal) {
        AppLogger.d('AppLifecycleManager: SyncMode is $mode (not local). Skipping local sync startup.');
        return;
      }

      switch (mode) {
        case SyncMode.localUndefined:
        case SyncMode.offline:
        case SyncMode.cloud:
          AppLogger.d('AppLifecycleManager: SyncMode is $mode. No auto local initialization required.');
          break;
        case SyncMode.localHost: // Last time this user was host
          AppLogger.d('AppLifecycleManager: Sync Role: Host');
          final hasPaired = await ref.read(syncedDevicesDaoProvider).hasPairedDevices();
          if (!hasPaired) {
            AppLogger.d('AppLifecycleManager: AutoSync [HOST]: No paired devices in DB yet.');
          }
          AppLogger.d('AppLifecycleManager: AutoSync [HOST]: Starting/verifying background engine...');
          try {
            await ref.read(serverHostingProvider.future);
          } catch (e) {
            AppLogger.d('AppLifecycleManager: AutoSync [HOST]: Failed to start engine - $e');
          }
          break;
        case SyncMode.localClient:
          AppLogger.d('AppLifecycleManager: AutoSync [CLIENT]: Initializing connection protocol...');
          final connected = await ref.read(syncClientProvider.notifier).autoConnectToPairedHost();
          if (!connected) {
            AppLogger.d('AppLifecycleManager: AutoSync [CLIENT]: Could not auto-connect to paired host.');
          }
          break;
      }
    } finally {
      _isEvaluating = false;
    }
  }

  void onAppPaused() {
    AppLogger.d('AppLifecycleManager: App went to the background');

    final mode = ref.read(syncModeProvider);
    if (!mode.isLocal) {
      return;
    }

    if (mode.isHost) {
      // On desktop, do not stop hosting on window blur/pause.
      // On mobile, only stop if there is no active connected session.
      if (!PlatformHelper.isNativeDesktop) {
        final session = ref.read(localSyncSessionProvider);
        if (!session.isConnected) {
          ref.read(syncServerProvider.notifier).stopHosting();
          ref.read(mdnsBroadcastProvider.notifier).stopBroadcasting();
        }
      }
    } else {
      ref.read(mdnsSearcherProvider.notifier).stopScan();
    }
  }

  void onAppResumed() {
    AppLogger.d('AppLifecycleManager: App came back to the foreground');

    ReminderManager().rearmPendingReminders();

    final mode = ref.read(syncModeProvider);
    if (!mode.isLocal) {
      return;
    }

    if (mode.isHost) {
      // HOST LOGIC
      // The user might have connected to a different Wi-Fi network while the app was paused.
      // By invalidating the IP provider, Riverpod fetches the fresh IP.
      // This automatically causes `serverHostingProvider` to rebuild and run your
      // safe IP-checking logic inside `startHosting`!
      AppLogger.d('AppLifecycleManager: AutoSync [HOST]: Re-checking Wi-Fi IP...');

      ref.invalidate(localIPProvide); // Forces the IP to refresh

      // Re-trigger the state evaluation to ensure everything is running smoothly
      _evaluateSyncState();
    } else if (mode.isClient) {
      // CLIENT LOGIC
      // Perform active ping probe only if we have an established connection
      final localSyncState = ref.read(localSyncServiceProvider);
      if (localSyncState != SyncConnectionState.connected) {
        _evaluateSyncState();
        return;
      }

      final localSync = ref.read(localSyncServiceProvider.notifier);

      localSync.probeConnection(timeout: const Duration(seconds: 2)).then((isAlive) {
        if (!isAlive) {
          AppLogger.w('AppLifecycleManager: AutoSync [CLIENT]: Ghost connection or dropped socket detected on resume. Reconnecting...');
          ref.read(syncClientProvider.notifier).disconnect();
          _evaluateSyncState();
        } else {
          AppLogger.d('AppLifecycleManager: AutoSync [CLIENT]: WebSocket connection verified active via ping probe!');
        }
      });
    }
  }
}