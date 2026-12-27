import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:noteit/database/drift/synced_devices/synced_devices_table.dart';

import '../local_database.dart';

part 'synced_devices_dao.g.dart';

// rebuild using 'dart run build_runner build --delete-conflicting-outputs'
final syncedDevicesDaoProvider = Provider(
      (ref) => ref.watch(localDatabaseProvider).syncedDevicesDao,
);

final syncedDevicesStreamProvider = StreamProvider<List<SyncedDevice>>((ref) {
  final dao = ref.watch(syncedDevicesDaoProvider);
  return dao.watchAllDevices();
});

@DriftAccessor(tables: [SyncedDevices])
class SyncedDevicesDao extends DatabaseAccessor<LocalDatabase>
    with _$SyncedDevicesDaoMixin {
  SyncedDevicesDao(super.db);

  /// Watches all paired synced devices.
  Stream<List<SyncedDevice>> watchAllDevices() {
    return (select(syncedDevices)).watch();
  }

  /// Hard-deletes the paired device from local storage.
  Future<int> deleteDevice(String uuid) async {
    return await (delete(syncedDevices)..where((t) => t.deviceUuid.equals(uuid))).go();
  }

  // =========================================================================
  // LOCAL SYNC: DEVICE PAIRS (P2P HISTORY)
  // =========================================================================

  Future<void> upsertDeviceAsHost({
    required String uuid,
    required String name,
    String? lastKnownIp,
    int? lastKnownPort,
    String? deviceType,
    int? protocolVersion,
  }) async {
    final existing = await (select(syncedDevices)..where((t) => t.deviceUuid.equals(uuid))).getSingleOrNull();
    final now = DateTime.now().toUtc();

    if (existing != null) {
      await (update(syncedDevices)..where((t) => t.deviceUuid.equals(uuid))).write(
        SyncedDevicesCompanion.custom(
          deviceName: Variable(name),
          lastKnownIp: lastKnownIp == null ? syncedDevices.lastKnownIp : Variable(lastKnownIp),
          lastKnownPort: lastKnownPort == null ? syncedDevices.lastKnownPort : Variable(lastKnownPort),
          deviceType: deviceType == null ? syncedDevices.deviceType : Variable(deviceType),
          protocolVersion: protocolVersion == null ? syncedDevices.protocolVersion : Variable(protocolVersion),
          lastSeenAsHostAt: Variable(now),
        ),
      );
    } else {
      await into(syncedDevices).insert(
        SyncedDevicesCompanion.insert(
          deviceUuid: uuid,
          deviceName: name,
          lastKnownIp: lastKnownIp == null ? const Value.absent() : Value(lastKnownIp),
          lastKnownPort: lastKnownPort == null ? const Value.absent() : Value(lastKnownPort),
          deviceType: deviceType == null ? const Value.absent() : Value(deviceType),
          protocolVersion: protocolVersion == null ? const Value.absent() : Value(protocolVersion),
          lastSeenAsHostAt: Value(now),
          firstPairedAt: Value(now),
        ),
      );
    }
  }

  Future<void> upsertDeviceAsClient({
    required String uuid,
    required String name,
    String? lastKnownIp,
    int? lastKnownPort,
    String? deviceType,
    int? protocolVersion,
  }) async {
    final existing = await (select(syncedDevices)..where((t) => t.deviceUuid.equals(uuid))).getSingleOrNull();
    final now = DateTime.now().toUtc();

    if (existing != null) {
      await (update(syncedDevices)..where((t) => t.deviceUuid.equals(uuid))).write(
        SyncedDevicesCompanion.custom(
          deviceName: Variable(name),
          lastKnownIp: lastKnownIp == null ? syncedDevices.lastKnownIp : Variable(lastKnownIp),
          lastKnownPort: lastKnownPort == null ? syncedDevices.lastKnownPort : Variable(lastKnownPort),
          deviceType: deviceType == null ? syncedDevices.deviceType : Variable(deviceType),
          protocolVersion: protocolVersion == null ? syncedDevices.protocolVersion : Variable(protocolVersion),
          lastSeenAsClientAt: Variable(now),
        ),
      );
    } else {
      await into(syncedDevices).insert(
        SyncedDevicesCompanion.insert(
          deviceUuid: uuid,
          deviceName: name,
          lastKnownIp: lastKnownIp == null ? const Value.absent() : Value(lastKnownIp),
          lastKnownPort: lastKnownPort == null ? const Value.absent() : Value(lastKnownPort),
          deviceType: deviceType == null ? const Value.absent() : Value(deviceType),
          protocolVersion: protocolVersion == null ? const Value.absent() : Value(protocolVersion),
          lastSeenAsClientAt: Value(now),
          firstPairedAt: Value(now),
        ),
      );
    }
  }

  // =========================================================================
  // CONNECTION UTILITIES
  // =========================================================================

  /// Use this query to instantly try reconnecting to past hosts.
  Future<List<SyncedDevice>> getRecentHostsForFastReconnect() async {
    return (select(syncedDevices)
      ..where((t) => t.lastKnownIp.isNotNull() & t.lastKnownPort.isNotNull())
      ..where((t) => t.lastSeenAsHostAt.isNotNull())
      ..orderBy([(t) => OrderingTerm.desc(t.lastSeenAsHostAt)])
      ..limit(5))
        .get();
  }

  Future<SyncedDevice?> getMostRecentHost() async {
    return (select(syncedDevices)
      ..where((t) => t.lastSeenAsHostAt.isNotNull())
      ..orderBy([(t) => OrderingTerm.desc(t.lastSeenAsHostAt)])
      ..limit(1))
        .getSingleOrNull();
  }

  /// Checks if a device UUID already exists in our local pairs history.
  Future<bool> isDeviceKnown(String uuid) async {
    final countExp = syncedDevices.deviceUuid.count();
    final query = selectOnly(syncedDevices)
      ..addColumns([countExp])
      ..where(syncedDevices.deviceUuid.equals(uuid));

    final result = await query.map((row) => row.read(countExp)).getSingle();

    return (result ?? 0) > 0;
  }

  /// Checks if at least one paired device exists in local history.
  Future<bool> hasPairedDevices() async {
    final countExp = syncedDevices.deviceUuid.count();
    final query = selectOnly(syncedDevices)
      ..addColumns([countExp]);

    final result = await query.map((row) => row.read(countExp)).getSingle();

    return (result ?? 0) > 0;
  }

  // =========================================================================
  // HLC CHECKPOINT & LOCAL SEQUENCE CURSOR MANAGEMENT
  // =========================================================================

  /// Updates the last acknowledged HLC checkpoint timestamp for a paired device.
  Future<void> updateLastSyncedHlc(String deviceUuid, String hlc) async {
    await (update(syncedDevices)..where((t) => t.deviceUuid.equals(deviceUuid))).write(
      SyncedDevicesCompanion(
        lastSyncedHlc: Value(hlc),
      ),
    );
  }

  /// Retrieves the last acknowledged HLC checkpoint timestamp for a paired device.
  Future<String?> getLastSyncedHlc(String deviceUuid) async {
    final device = await (select(syncedDevices)..where((t) => t.deviceUuid.equals(deviceUuid))).getSingleOrNull();
    return device?.lastSyncedHlc;
  }

  /// Retrieves the last acknowledged `notes.localSeq` cursor for [deviceUuid].
  Future<int> getLastSentNotesSeq(String deviceUuid) async {
    final device = await (select(syncedDevices)..where((t) => t.deviceUuid.equals(deviceUuid))).getSingleOrNull();
    return device?.lastSentNotesSeq ?? 0;
  }

  /// Monotonically advances `lastSentNotesSeq` for [deviceUuid].
  Future<void> advanceLastSentNotesSeq(String deviceUuid, int ackedSeq) async {
    await transaction(() async {
      final device = await (select(syncedDevices)..where((t) => t.deviceUuid.equals(deviceUuid))).getSingleOrNull();
      if (device == null || ackedSeq <= device.lastSentNotesSeq) return;
      await (update(syncedDevices)..where((t) => t.deviceUuid.equals(deviceUuid))).write(
        SyncedDevicesCompanion(lastSentNotesSeq: Value(ackedSeq)),
      );
    });
  }

  /// Retrieves the last acknowledged `folders.localSeq` cursor for [deviceUuid].
  Future<int> getLastSentFoldersSeq(String deviceUuid) async {
    final device = await (select(syncedDevices)..where((t) => t.deviceUuid.equals(deviceUuid))).getSingleOrNull();
    return device?.lastSentFoldersSeq ?? 0;
  }

  /// Monotonically advances `lastSentFoldersSeq` for [deviceUuid].
  Future<void> advanceLastSentFoldersSeq(String deviceUuid, int ackedSeq) async {
    await transaction(() async {
      final device = await (select(syncedDevices)..where((t) => t.deviceUuid.equals(deviceUuid))).getSingleOrNull();
      if (device == null || ackedSeq <= device.lastSentFoldersSeq) return;
      await (update(syncedDevices)..where((t) => t.deviceUuid.equals(deviceUuid))).write(
        SyncedDevicesCompanion(lastSentFoldersSeq: Value(ackedSeq)),
      );
    });
  }

  /// Returns all paired devices seen as host or client at or after [cutoff].
  Future<List<SyncedDevice>> getActiveDevicesSince(DateTime cutoff) async {
    final all = await select(syncedDevices).get();
    return all.where((d) {
      final lastHost = d.lastSeenAsHostAt;
      final lastClient = d.lastSeenAsClientAt;
      final lastSeen = [lastHost, lastClient].whereType<DateTime>().fold<DateTime>(
            d.firstPairedAt,
            (latest, dt) => dt.isAfter(latest) ? dt : latest,
          );
      return !lastSeen.isBefore(cutoff);
    }).toList();
  }
}