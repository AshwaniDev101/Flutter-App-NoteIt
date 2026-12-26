import 'dart:io';
import 'dart:ui';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:noteit/core/config/config.dart';
import 'package:noteit/core/sync/sync_engine.dart';
import 'package:noteit/core/util/logger.dart';
import 'package:noteit/database/drift/synced_devices/synced_devices_dao.dart';
import 'package:noteit/database/firebase/auth/firebase_provider.dart';
import 'package:noteit/features/local_sync/data/network/local_sync_service.dart';
import 'package:noteit/features/local_sync/data/providers/local_sync_session_manager.dart';
import 'package:noteit/features/local_sync/data/providers/sync_client_provider.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../../workspace/providers/active_workspace_provider.dart';

final syncServerProvider = NotifierProvider<SyncServerNotifier, HttpServer?>(() {
  return SyncServerNotifier();
});

class _ConnectingClientInfo {
  final String uuid;
  final String name;
  final String platform;

  const _ConnectingClientInfo({
    required this.uuid,
    required this.name,
    required this.platform,
  });
}

class SyncServerNotifier extends Notifier<HttpServer?> {
  String? _currentPin;
  bool _isBusy = false; // Reserved during auth handshake and active WebSocket session
  int _connectionGeneration = 0; // Invalidates stale auth reservations and disconnect callbacks
  HttpServer? _activeServer; // Mirror for safe teardown in ref.onDispose (Riverpod 3 forbids reading `state`)

  bool get isBusy => _isBusy;
  String? get currentPin => _currentPin;

  @override
  HttpServer? build() {
    ref.onDispose(() {
      _connectionGeneration++;
      _isBusy = false;
      _activeServer?.close(force: true);
      _activeServer = null;
    });
    return null;
  }

  void updatePin(String? pin) {
    if (_currentPin == pin) return;
    _currentPin = pin;
  }

  void resetBusyLock() {
    AppLogger.d("SyncServerNotifier: Resetting busy lock manually.");
    _connectionGeneration++;
    _isBusy = false;
    ref.read(localSyncServiceProvider.notifier).stop();
  }

  Future<int> startHosting({
    required String ip,
    VoidCallback? onClientConnected,
    VoidCallback? onClientDisconnected,
  }) async {
    // --- POLICE CODE: ENFORCE MUTUAL EXCLUSIVITY ---
    // If we are currently connected as a Client, kill it before hosting.
    final isClientActive = ref.read(syncClientProvider) != null;
    if (isClientActive) {
      AppLogger.d('SyncServerNotifier: Device is acting as Client. Disconnecting before starting Host...');
      ref.read(syncClientProvider.notifier).disconnect();
    }
    // -----------------------------------------------

    if (state != null) {
      if (state!.address.host != ip && state!.address.address != ip) {
        AppLogger.d('SyncServerNotifier: Wi-Fi IP changed! Restarting server...');
        stopHosting(); // Shut down the old server automatic will start a new one below
      } else {
        AppLogger.d('SyncServerNotifier: Server already running on $ip');
        return state!.port;
      }
    }

    AppLogger.d('SyncServerNotifier: Starting Host Server...');

    final authHandler = createAuthHandler(
      onClientConnected: onClientConnected,
      onClientDisconnected: onClientDisconnected,
    );

    HttpServer server;
    try {
      server = await shelf_io.serve(authHandler, ip, AppConfig.defaultSyncPort);
    } catch (e) {
      AppLogger.w('SyncServerNotifier: Default port ${AppConfig.defaultSyncPort} in use ($e). Falling back to dynamic port...');
      server = await shelf_io.serve(authHandler, ip, 0);
    }

    final currentMode = ref.read(syncModeProvider);
    if (!currentMode.isHost) {
      AppLogger.d('SyncServerNotifier: Hosting was cancelled during startup. Closing server...');
      await server.close(force: true);
      return 0;
    }

    AppLogger.d('SyncServerNotifier: Sync server hosting at ws://${server.address.host}:${server.port}');

    _activeServer = server;
    state = server;
    return server.port;
  }

  Handler _buildWsHandler({
    required _ConnectingClientInfo clientInfo,
    required int reservationId,
    VoidCallback? onClientConnected,
    VoidCallback? onClientDisconnected,
  }) {
    return webSocketHandler((WebSocketChannel webSocketChannel, String? _) {
      if (reservationId != _connectionGeneration) {
        AppLogger.d('SyncServerNotifier: Ignoring stale WebSocket upgrade for ${clientInfo.name} (${clientInfo.uuid}).');
        webSocketChannel.sink.close();
        return;
      }

      AppLogger.d('SyncServerNotifier: A Client has connected to the Host!');

      ref.read(localSyncSessionProvider.notifier).establishSession(
        channel: webSocketChannel,
        role: SyncRole.host,
        peerUuid: clientInfo.uuid,
        peerName: clientInfo.name,
        peerPlatform: clientInfo.platform,
      );

      onClientConnected?.call();

      void handleDisconnect({Object? error}) {
        if (reservationId != _connectionGeneration) {
          AppLogger.d('SyncServerNotifier: Ignoring stale disconnect for ${clientInfo.name} (${clientInfo.uuid}).');
          return;
        }
        if (error != null) {
          AppLogger.w('SyncServerNotifier: Client connection error: $error');
        } else {
          AppLogger.d('SyncServerNotifier: Client disconnected');
        }
        _connectionGeneration++;
        _isBusy = false;
        ref.read(localSyncServiceProvider.notifier).stop();
        onClientDisconnected?.call();
      }

      webSocketChannel.sink.done
          .then((_) => handleDisconnect())
          .catchError((Object e) => handleDisconnect(error: e));
    });
  }

  /// Middleware that checks the PIN and Database before allowing WebSocket access.
  /// Reserves the host slot synchronously before awaiting DB lookups and captures
  /// client metadata per request so concurrent attempts cannot clobber each other.
  @visibleForTesting
  Handler createAuthHandler({
    VoidCallback? onClientConnected,
    VoidCallback? onClientDisconnected,
  }) {
    return (Request request) async {
      if (_isBusy) {
        AppLogger.d("SyncServerNotifier: Connection rejected. Host is currently busy syncing.");
        return Response.forbidden('Host is currently busy syncing with another device.');
      }

      final queryParams = request.requestedUri.queryParameters;

      final clientUuid = queryParams['client_uuid'];
      final clientName = queryParams['client_name'];
      final clientPin = queryParams['pin'];
      final clientProfileName = queryParams['profile_name'];
      final clientAuthEmail = queryParams['auth_email'];

      final String clientPlatform = queryParams['client_platform'] ?? 'unknown';

      final String? clientVersionStr = queryParams['v'];
      final int clientVersion = clientVersionStr != null ? (int.tryParse(clientVersionStr) ?? 0) : 0;

      if (clientUuid == null) {
        return Response.badRequest(body: 'Missing client_uuid');
      }

      // --- PROTOCOL SAFETY CHECK ---
      if (clientVersion != AppConfig.syncProtocolVersion) {
        AppLogger.d("SyncServerNotifier: Connection rejected. Client is v$clientVersion, Host is v${AppConfig.syncProtocolVersion}.");
        return Response.forbidden('Version mismatch. Please update NoteIt.');
      }

      // --- STRICT GOOGLE ACCOUNT & WORKSPACE MATCHING CHECK ---
      final activeWorkspace = ref.read(activeWorkspaceProvider);
      final hostProfileNameNorm = activeWorkspace.name.trim().toLowerCase();
      final clientProfileNameNorm = clientProfileName?.trim().toLowerCase();

      final authUser = ref.read(authStateProvider).value;
      final hostEmailNorm = authUser?.email?.trim().toLowerCase();
      final clientEmailNorm = clientAuthEmail?.trim().toLowerCase();

      final bool isNameMatched = clientProfileNameNorm != null && clientProfileNameNorm == hostProfileNameNorm;
      final bool isEmailMatched = hostEmailNorm != null && clientEmailNorm != null && hostEmailNorm == clientEmailNorm;

      if (!isNameMatched && !isEmailMatched) {
        AppLogger.d("SyncServerNotifier: Connection rejected. Client workspace '$clientProfileName' ($clientAuthEmail) does not match host workspace '${activeWorkspace.name}' ($hostEmailNorm).");
        return Response.forbidden('Workspace/Account mismatch: $clientProfileName');
      }
      // -------------------------------------

      final clientInfo = _ConnectingClientInfo(
        uuid: clientUuid,
        name: clientName ?? 'Unknown Device',
        platform: clientPlatform,
      );

      // Reserve the slot synchronously BEFORE the first await to prevent races.
      _isBusy = true;
      final reservationId = ++_connectionGeneration;
      var handedOffToSocket = false;

      try {
        final syncedDevicesDao = ref.read(syncedDevicesDaoProvider);
        final isKnown = await syncedDevicesDao.isDeviceKnown(clientInfo.uuid);

        if (reservationId != _connectionGeneration) {
          AppLogger.d("SyncServerNotifier: Auth reservation invalidated while checking device ${clientInfo.name}.");
          return Response.forbidden('Host session reset.');
        }

        if (!isKnown) {
          // Verify PIN
          if (_currentPin == null || clientPin != _currentPin) {
            AppLogger.d("SyncServerNotifier: Connection rejected. Invalid PIN or QR screen is closed. ${clientInfo.name}");
            return Response.forbidden('Invalid PIN');
          } else {
            // PIN matched! Whitelist them for next time
            AppLogger.d("SyncServerNotifier: PIN matched! Trusting ${clientInfo.name}...");

            await syncedDevicesDao.upsertDeviceAsClient(
              uuid: clientInfo.uuid,
              name: clientInfo.name,
              deviceType: clientInfo.platform,
              protocolVersion: clientVersion,
            );

            if (reservationId != _connectionGeneration) {
              AppLogger.d("SyncServerNotifier: Auth reservation invalidated while trusting device ${clientInfo.name}.");
              return Response.forbidden('Host session reset.');
            }
          }
        } else {
          AppLogger.d("SyncServerNotifier: Known device connecting (${clientInfo.name})");
        }

        final wsHandler = _buildWsHandler(
          clientInfo: clientInfo,
          reservationId: reservationId,
          onClientConnected: onClientConnected,
          onClientDisconnected: onClientDisconnected,
        );
        return await wsHandler(request);
      } on HijackException {
        // Shelf throws HijackException when upgrading the HTTP request to a WebSocket.
        // Keep _isBusy = true; ownership transfers to the socket's disconnect handler.
        handedOffToSocket = true;
        rethrow;
      } finally {
        if (!handedOffToSocket && reservationId == _connectionGeneration) {
          _isBusy = false;
        }
      }
    };
  }

  void stopHosting() {
    _connectionGeneration++;
    _isBusy = false;
    ref.read(localSyncServiceProvider.notifier).stop();
    final server = _activeServer ?? state;
    _activeServer = null;
    server?.close(force: true);
    state = null;
  }
}
