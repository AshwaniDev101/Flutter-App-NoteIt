import 'dart:async';
import 'dart:convert';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:noteit/core/config/config.dart';
import 'package:noteit/core/crypto/crypto_engine.dart';
import 'package:noteit/core/crypto/secure_storage_manager.dart';
import 'package:noteit/core/sync/sync_engine.dart';
import 'package:noteit/core/sync/sync_orchestrator.dart';
import 'package:noteit/features/lock/lock_manger/lock_manager.dart';
import 'package:noteit/features/local_sync/data/processors/folder_sync_processor.dart';
import 'package:noteit/features/local_sync/data/processors/note_sync_processor.dart';
import 'package:noteit/features/local_sync/data/processors/sync_entity_processor.dart';
import 'package:noteit/features/local_sync/data/providers/local_sync_session_manager.dart';
import 'package:noteit/features/local_sync/data/providers/sync_client_provider.dart';
import 'package:noteit/features/workspace/providers/active_workspace_provider.dart';
import 'package:uuid/uuid.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'package:noteit/core/util/logger.dart';

class _InFlightBatch {
  final String entityName;
  final String peerUuid;
  final int batchMaxSeq;
  final bool hasMore;

  const _InFlightBatch({
    required this.entityName,
    required this.peerUuid,
    required this.batchMaxSeq,
    required this.hasMore,
  });
}

enum SyncConnectionState {
  disconnected,
  connecting,
  connected,
  reconnecting,
  ghostDetected,
  error,
}

final localSyncServiceProvider =
    NotifierProvider<LocalSyncNotifier, SyncConnectionState>(() {
      return LocalSyncNotifier();
    });

class LocalSyncNotifier extends Notifier<SyncConnectionState> {
  WebSocketChannel? _activeChannel;
  StreamSubscription? _streamSubscription;

  Timer? _heartbeatTimer;
  DateTime? _lastPingSentTime;
  DateTime? _lastActivityTime;
  Completer<bool>? _probeCompleter;
  int _latencyMs = 0;
  bool _isPeerVerified = false;
  bool _isStopping = false;

  final Map<String, _InFlightBatch> _inFlightBatches = {};
  final Set<String> _inFlightEntities = {};
  bool _needsFollowupBroadcast = false;
  static const _uuid = Uuid();

  int get latencyMs => _latencyMs;

  List<SyncEntityProcessor> get _processors => [
        ref.read(folderSyncProcessorProvider),
        ref.read(noteSyncProcessorProvider),
      ];

  @override
  SyncConnectionState build() {
    ref.onDispose(() => _closeActiveResources());
    return SyncConnectionState.disconnected;
  }

  void setStatus(SyncConnectionState status) {
    state = status;
  }

  void _closeActiveResources() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _lastPingSentTime = null;
    _lastActivityTime = null;
    _latencyMs = 0;
    _isPeerVerified = false;
    _inFlightBatches.clear();
    _inFlightEntities.clear();
    _needsFollowupBroadcast = false;

    if (_probeCompleter != null && !_probeCompleter!.isCompleted) {
      _probeCompleter!.complete(false);
      _probeCompleter = null;
    }

    _streamSubscription?.cancel();
    _streamSubscription = null;

    if (_activeChannel != null) {
      try {
        _activeChannel?.sink.add(jsonEncode({'type': 'disconnect'}));
      } catch (_) {}
      try {
        _activeChannel?.sink.close();
      } catch (_) {}
      _activeChannel = null;
    }
  }

  void stop({SyncConnectionState reason = SyncConnectionState.disconnected}) {
    if (_isStopping) return;
    _isStopping = true;
    try {
      AppLogger.d("LocalSyncService: Shutting down Local Wi-Fi Sync ($reason).");
      _closeActiveResources();

      if (state != reason) {
        state = reason;
      }

      // Propagate connection state to single source of truth (LocalSyncSessionManager)
      ref.read(localSyncSessionProvider.notifier).updateConnectionState(reason);
    } finally {
      _isStopping = false;
    }
  }

  void setActiveConnection(WebSocketChannel channel) {
    // Clean up previous channel resources cleanly without triggering session teardown
    _closeActiveResources();

    _activeChannel = channel;
    _lastActivityTime = DateTime.now();
    state = SyncConnectionState.connected;

    final hasMasterPassword = ref.read(lockManagerProvider).hasMasterPassword;
    _isPeerVerified = !hasMasterPassword;

    AppLogger.d("LocalSyncService: Active connection established!");

    final currentChannel = channel;
    _streamSubscription = _activeChannel!.stream.listen(
      (message) => _handleIncomingSyncPayload(message),
      onDone: () {
        if (_activeChannel != null && _activeChannel != currentChannel) return;
        AppLogger.d("LocalSyncService: Disconnected from peer (stream closed).");
        stop();
      },
      onError: (e) {
        if (_activeChannel != null && _activeChannel != currentChannel) return;
        AppLogger.e("LocalSyncService: WebSocket Error", error: e);
        stop();
      },
    );

    _startHeartbeatTimer();
    _sendValidationHandshake();

    // Broadcast local changes immediately upon connecting ONLY if no master password is set
    if (!hasMasterPassword) {
      broadcastLocalChanges();
    }
  }

  Future<void> _sendValidationHandshake() async {
    if (_activeChannel == null) return;
    try {
      final marker = await SecureStorageManager.instance.getLocalValidationMarker();
      final payload = jsonEncode({
        'type': 'validation_handshake',
        'marker': marker,
      });
      _activeChannel?.sink.add(payload);
      AppLogger.d("LocalSyncService: Sent validation handshake marker to peer.");
    } catch (e) {
      AppLogger.w("LocalSyncService: Failed to send validation handshake to peer: $e");
    }
  }

  /// Starts a periodic 5-second timer checking for idle time and ghost sockets
  void _startHeartbeatTimer() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (_activeChannel == null || state != SyncConnectionState.connected) {
        _heartbeatTimer?.cancel();
        return;
      }

      final now = DateTime.now();
      final lastActivity = _lastActivityTime ?? now;
      final idleDuration = now.difference(lastActivity);

      // 1. GHOST SOCKET DETECTION: No activity or pong for 15+ seconds
      if (idleDuration >= const Duration(seconds: 15)) {
        AppLogger.w("LocalSyncService: Ghost connection detected (no ping/pong response in 15s). Shutting down.");
        stop(reason: SyncConnectionState.ghostDetected);
        return;
      }

      // 2. IDLE PING: If idle for 10+ seconds and no pending ping, send ping
      if (idleDuration >= const Duration(seconds: 10) && _lastPingSentTime == null) {
        _sendPing();
      }
    });
  }

  void _sendPing() {
    if (_activeChannel == null) return;
    try {
      final now = DateTime.now();
      _lastPingSentTime = now;
      final pingPayload = jsonEncode({
        'type': 'ping',
        'ts': now.millisecondsSinceEpoch,
      });
      _activeChannel!.sink.add(pingPayload);
    } catch (e) {
      AppLogger.w("LocalSyncService: Failed to send ping: $e");
      stop();
    }
  }

  /// Probe socket health actively (e.g. on app resume). Returns true if peer responds within timeout.
  Future<bool> probeConnection({Duration timeout = const Duration(seconds: 2)}) async {
    if (_activeChannel == null || state != SyncConnectionState.connected) {
      return false;
    }

    if (_probeCompleter != null && !_probeCompleter!.isCompleted) {
      _probeCompleter!.complete(false);
    }

    final completer = Completer<bool>();
    _probeCompleter = completer;

    _sendPing();

    try {
      final result = await completer.future.timeout(timeout, onTimeout: () {
        AppLogger.w("LocalSyncService: Active connection probe timed out after ${timeout.inSeconds}s.");
        return false;
      });
      return result;
    } catch (_) {
      return false;
    } finally {
      if (_probeCompleter == completer) {
        _probeCompleter = null;
      }
    }
  }

  /// Broadcast pending local changes across all entity processors in dependency order
  /// (Folders -> Notes) using each peer's monotonic `localSeq` cursor.
  Future<void> broadcastLocalChanges() async {
    if (ref.read(activeWorkspaceProvider.notifier).isSwitching) return;

    if (_activeChannel == null) {
      final isClientMode = ref.read(syncModeProvider).isClient;
      if (isClientMode) {
        AppLogger.d("LocalSyncService: Save detected while disconnected. Running auto-connect protocol...");
        final reconnected = await ref.read(syncClientProvider.notifier).autoConnectToPairedHost();
        if (!reconnected || _activeChannel == null) {
          AppLogger.d("LocalSyncService: Save detected, but host unreachable. Saved locally.");
          return;
        }
      } else {
        AppLogger.d("LocalSyncService: Save detected, but no active Wi-Fi connection. Waiting.");
        return;
      }
    }

    final peerUuid = ref.read(localSyncSessionProvider).peerUuid;
    if (peerUuid == null || peerUuid.isEmpty) {
      AppLogger.w("LocalSyncService: Skipping broadcast; active session has no peerUuid.");
      return;
    }

    try {
      bool hasBroadcasted = false;
      for (final processor in _processors) {
        if (_inFlightEntities.contains(processor.entityName)) {
          // Wait for the current chunk ACK before sending the next contiguous chunk.
          _needsFollowupBroadcast = true;
          continue;
        }

        final lastSentSeq = await processor.getPeerLastSentSeq(peerUuid);
        final batch = await processor.getChangesAfterSeq(
          lastSentSeq,
          limit: AppConfig.syncBatchSize,
        );

        if (batch == null || batch.items.isEmpty) continue;

        if (!hasBroadcasted) {
          hasBroadcasted = true;
          ref.read(isSyncingProvider.notifier).setSyncing(true);
          ref.read(localSyncSessionProvider.notifier).setSyncing(true);
        }

        final batchId = _uuid.v4();
        _inFlightBatches[batchId] = _InFlightBatch(
          entityName: processor.entityName,
          peerUuid: peerUuid,
          batchMaxSeq: batch.batchMaxSeq,
          hasMore: batch.hasMore,
        );
        _inFlightEntities.add(processor.entityName);

        final payload = jsonEncode({
          'type': processor.batchType,
          'batchId': batchId,
          'data': batch.items,
        });

        _activeChannel!.sink.add(payload);
        _lastActivityTime = DateTime.now();
        AppLogger.d(
          "LocalSyncService: Sent batch $batchId of ${batch.items.length} '${processor.entityName}' items "
          "(after seq $lastSentSeq -> ${batch.batchMaxSeq}, hasMore: ${batch.hasMore}).",
        );
      }
    } catch (e, st) {
      AppLogger.e("LocalSyncService: Broadcast Failed", error: e, stack: st);
      stop();
    } finally {
      ref.read(isSyncingProvider.notifier).setSyncing(false);
      ref.read(localSyncSessionProvider.notifier).setSyncing(false);
    }
  }

  /// Process incoming JSON payload from host or peer
  void _handleIncomingSyncPayload(dynamic rawMessage) async {
    try {
      final Map<String, dynamic> message = jsonDecode(rawMessage.toString());
      final type = message['type'] as String?;

      _lastActivityTime = DateTime.now();

      if (type == 'ping') {
        // Peer sent a ping -> respond with a pong immediately
        _sendPong(message['ts']);
        return;
      }

      if (type == 'pong') {
        // Peer responded to our ping -> calculate RTT latency
        final sentTs = message['ts'] as int?;
        if (sentTs != null) {
          _latencyMs = DateTime.now().millisecondsSinceEpoch - sentTs;
          _lastPingSentTime = null;
          AppLogger.d("LocalSyncService: Ping response received. RTT: ${_latencyMs}ms");

          if (_probeCompleter != null && !_probeCompleter!.isCompleted) {
            _probeCompleter!.complete(true);
          }
        }
        return;
      }

      if (type == 'disconnect') {
        AppLogger.d("LocalSyncService: Peer sent disconnect notice. Closing local channel.");
        stop();
        return;
      }

      if (type == 'validation_handshake') {
        final peerMarker = message['marker'] as Map<String, dynamic>?;
        final hasMasterPassword = ref.read(lockManagerProvider).hasMasterPassword;
        final masterKeyBytes = ref.read(lockManagerProvider).masterKeyBytes;

        if (hasMasterPassword) {
          if (peerMarker == null || masterKeyBytes == null) {
            AppLogger.w("LocalSyncService: Peer missing marker or session locked! Closing with code 4001.");
            _activeChannel?.sink.close(4001, 'Locked or Missing Marker');
            _isPeerVerified = false;
            stop(reason: SyncConnectionState.error);
            return;
          }

          final isValid = await CryptoEngine.verifyValidationMarker(peerMarker, masterKeyBytes);
          if (!isValid) {
            AppLogger.w("LocalSyncService: Mutual P2P validation marker check failed! Closing with code 4001.");
            _activeChannel?.sink.close(4001, 'Password Mismatch');
            _isPeerVerified = false;
            stop(reason: SyncConnectionState.error);
            return;
          }
        } else if (peerMarker != null) {
          AppLogger.w("LocalSyncService: Remote peer requires master password but local device has none! Closing with code 4001.");
          _activeChannel?.sink.close(4001, 'Peer Requires Master Password');
          _isPeerVerified = false;
          stop(reason: SyncConnectionState.error);
          return;
        }

        final wasVerified = _isPeerVerified;
        _isPeerVerified = true;
        AppLogger.d("LocalSyncService: Peer validation handshake succeeded.");
        if (!wasVerified) {
          broadcastLocalChanges();
        }
        return;
      }

      if (ref.read(lockManagerProvider).hasMasterPassword && !_isPeerVerified) {
        AppLogger.w("LocalSyncService: Received entity payload before peer validation! Dropping payload.");
        return;
      }

      if (ref.read(activeWorkspaceProvider.notifier).isSwitching) {
        AppLogger.d("LocalSyncService: Workspace switch in progress. Skipping incoming data payload.");
        return;
      }

      // Delegate data payload to registered processor
      for (final processor in _processors) {
        if (processor.batchType == type) {
          ref.read(isSyncingProvider.notifier).setSyncing(true);
          ref.read(localSyncSessionProvider.notifier).setSyncing(true);

          try {
            final batchId = message['batchId'] as String?;
            final dataList = (message['data'] as List).cast<Map<String, dynamic>>();
            final result = await processor.processIncomingLocalBatch(dataList);

            // Send acknowledgment back to peer with batchId and failure count
            _sendAck(
              processor.ackType,
              result.syncedUuids.map((id) => {'uuid': id}).toList(),
              batchId: batchId,
              failedCount: result.failedCount,
            );
          } finally {
            ref.read(isSyncingProvider.notifier).setSyncing(false);
            ref.read(localSyncSessionProvider.notifier).setSyncing(false);
          }
          return;
        }

        if (processor.ackType == type) {
          final batchId = message['batchId'] as String?;
          final failedCount = message['failedCount'] as int? ?? 0;
          final inFlight = batchId != null ? _inFlightBatches.remove(batchId) : null;

          if (inFlight != null) {
            _inFlightEntities.remove(inFlight.entityName);
            final activePeerUuid = ref.read(localSyncSessionProvider).peerUuid;
            if (failedCount == 0 && activePeerUuid == inFlight.peerUuid) {
              await processor.advancePeerSeq(inFlight.peerUuid, inFlight.batchMaxSeq);
              AppLogger.d(
                "LocalSyncService: Advanced '${inFlight.entityName}' cursor for ${inFlight.peerUuid} to ${inFlight.batchMaxSeq}.",
              );

              final shouldContinue = inFlight.hasMore || _needsFollowupBroadcast;
              _needsFollowupBroadcast = false;
              if (shouldContinue) {
                await broadcastLocalChanges();
              }
            } else if (failedCount > 0) {
              AppLogger.w(
                "LocalSyncService: Peer reported $failedCount failure(s) for batch $batchId; holding cursor before ${inFlight.batchMaxSeq}.",
              );
            }
          } else {
            AppLogger.w("LocalSyncService: Received ACK for unknown or stale batchId: $batchId");
          }
          return;
        }
      }

      AppLogger.w("LocalSyncService: Unhandled payload type: $type");
    } catch (e, st) {
      AppLogger.e("LocalSyncService: Error processing sync payload", error: e, stack: st);
    }
  }

  void _sendPong(dynamic ts) {
    if (_activeChannel == null) return;
    try {
      final pongPayload = jsonEncode({
        'type': 'pong',
        'ts': ts,
      });
      _activeChannel!.sink.add(pongPayload);
    } catch (e) {
      AppLogger.w("LocalSyncService: Failed to send pong: $e");
    }
  }

  void _sendAck(
    String ackType,
    List<Map<String, dynamic>> items, {
    String? batchId,
    int failedCount = 0,
  }) {
    if (_activeChannel == null) return;
    try {
      final ackPayload = jsonEncode({
        'type': ackType,
        'batchId': batchId,
        'failedCount': failedCount,
        'data': items,
      });
      _activeChannel!.sink.add(ackPayload);
    } catch (e) {
      AppLogger.w("LocalSyncService: Failed to send ACK: $e");
    }
  }
}
